#!/usr/bin/env bash
# Incremental sync between two copies of the lean schema. Runs inside the db
# container; the home machine and the instance both pipe it to "bash -s".
#
#   create STATE NEXT_STATE DELTA   write row hashes to NEXT_STATE and the rows
#                                   that differ from STATE to DELTA; DELTA is
#                                   absent when only a full restore will do
#   apply DELTA                     apply DELTA in one transaction
#   check DUMP                      fail if restoring DUMP would lose history
#   replace DUMP                    replace the database with DUMP
#
# A delta names the fingerprint of the database it starts from and of the one
# it must produce. Applying it to anything else, or ending anywhere else, rolls
# back, so a stale or truncated delta cannot leave the copies different.
#
# Fingerprints prove the copies equal, not that the sender is right. So "apply"
# and "check" also refuse a sender that lacks history this database has, and
# report HISTORY_LOSS.
set -euo pipefail

MAGIC=olx-delta-1

run_psql() {
  # Row text must not depend on server or role settings.
  PGOPTIONS='-c TimeZone=UTC -c DateStyle=ISO -c IntervalStyle=postgres -c extra_float_digits=1' \
    psql -X -q -o /dev/null -v ON_ERROR_STOP=1 -U "$1" -d "$POSTGRES_DB"
}

# Collection never deletes these. Search price markers and raw responses are
# replaced routinely, so they are left out. Run start times tell apart databases
# that reached the same run number separately.
history_sql() {
  cat <<'SQL'
SELECT concat_ws(' ', 'listing', article_id) AS item FROM lean.listings
UNION ALL SELECT concat_ws(' ', 'price', article_id, price_date, source) FROM lean.price_history WHERE source <> 'search'
UNION ALL SELECT concat_ws(' ', 'event', id, article_id, event_type, occurred_at) FROM lean.listing_lifecycle_events
UNION ALL SELECT concat_ws(' ', 'run', id, started_at) FROM lean.scrape_runs
SQL
}

setup_sql() {
  cat <<'SQL'
-- Parents come first; deletes run in reverse.
CREATE TEMP TABLE synced (ord int, tbl text, key text);
INSERT INTO synced VALUES
  (1, 'saved_searches', 'search_key'),
  (2, 'listings', 'article_id'),
  (3, 'scrape_runs', 'id'),
  (4, 'price_history', 'id'),
  (5, 'listing_lifecycle_events', 'id'),
  (6, 'scrape_run_pages', 'run_id, page_number, attempt'),
  (7, 'raw_api_responses', 'id');
CREATE TEMP TABLE digest (tbl text, pk text, hash text);
CREATE TEMP VIEW fingerprint AS
  SELECT md5(string_agg(concat_ws(' ', tbl, pk, hash), E'\n'
                        ORDER BY tbl COLLATE "C", pk COLLATE "C")) AS value
  FROM digest;
CREATE TEMP TABLE delta (op text, tbl text, pk text, data text);
SQL
}

digest_sql() {
  cat <<'SQL'
TRUNCATE digest;
SELECT format('INSERT INTO digest SELECT %1$L, concat_ws('':'', %2$s), md5(t::text) FROM lean.%1$I t', tbl, key)
FROM synced ORDER BY ord \gexec
-- Everything else is "fixed": a change to the columns, the migrations or a
-- table not listed above needs a full restore.
INSERT INTO digest
SELECT 'fixed', 'columns', md5(string_agg(
         concat_ws(' ', c.relname, a.attname, format_type(a.atttypid, a.atttypmod)), ','
         ORDER BY c.relname COLLATE "C", a.attnum))
FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
WHERE c.relnamespace = 'lean'::regnamespace AND c.relkind = 'r'
  AND a.attnum > 0 AND NOT a.attisdropped;
SELECT format('INSERT INTO digest SELECT ''fixed'', %1$L, md5(string_agg(md5(t::text), '''' ORDER BY md5(t::text) COLLATE "C")) FROM lean.%1$I t', relname)
FROM pg_class
WHERE relnamespace = 'lean'::regnamespace AND relkind = 'r'
  AND relname NOT IN (SELECT tbl FROM synced) \gexec
SELECT 'INSERT INTO digest SELECT ''fixed'', ''schema_migrations'', md5(string_agg(concat_ws('' '', filename, checksum), '','' ORDER BY filename COLLATE "C")) FROM public.schema_migrations'
WHERE to_regclass('public.schema_migrations') IS NOT NULL \gexec
SQL
}

create_sql() {
  echo 'BEGIN ISOLATION LEVEL REPEATABLE READ;'
  setup_sql
  digest_sql
  echo "\\copy digest TO '$next_state'"
  [ -n "$state" ] || { echo 'COMMIT;'; return; }
  echo 'CREATE TEMP TABLE base (LIKE digest);'
  echo "\\copy base FROM '$state'"
  cat <<'SQL'
CREATE TEMP TABLE changed AS
  SELECT tbl, pk, d.hash IS NULL AS deleted
  FROM digest d FULL JOIN base b USING (tbl, pk)
  WHERE d.hash IS DISTINCT FROM b.hash;
INSERT INTO delta SELECT 'D', tbl, pk FROM changed WHERE deleted;
SELECT format('INSERT INTO delta SELECT ''U'', c.tbl, c.pk, t::text FROM lean.%1$I t JOIN changed c ON c.tbl = %1$L AND c.pk = concat_ws('':'', %2$s) AND NOT c.deleted', tbl, key)
FROM synced ORDER BY ord \gexec
SQL
  echo "INSERT INTO delta SELECT '$MAGIC', (SELECT md5(string_agg(concat_ws(' ', tbl, pk, hash), E'\\n' ORDER BY tbl COLLATE \"C\", pk COLLATE \"C\")) FROM base), value FROM fingerprint;"
  # Sorted by op, the header would not come first; receivers identify it there.
  echo "\\copy (SELECT * FROM delta WHERE NOT EXISTS (SELECT FROM changed WHERE tbl = 'fixed') ORDER BY op <> '$MAGIC', op, tbl, pk) TO '$delta'"
  echo 'COMMIT;'
}

apply_sql() {
  cat <<'SQL'
BEGIN;
SET LOCAL lock_timeout = '30s';
SQL
  setup_sql
  echo "\\copy delta FROM '$delta'"
  cat <<'SQL'
-- Block other writers; dashboards keep reading the previous state until commit.
SELECT format('LOCK TABLE %s IN SHARE ROW EXCLUSIVE MODE', string_agg('lean.' || tbl, ', ' ORDER BY ord))
FROM synced \gexec
SQL
  echo "CREATE TEMP TABLE history AS $(history_sql);"
  digest_sql
  cat <<'SQL'
DO $$ BEGIN
  IF (SELECT value FROM fingerprint) IS DISTINCT FROM (SELECT tbl FROM delta WHERE op LIKE 'olx-delta-%') THEN
    RAISE EXCEPTION 'delta does not start from the state of this database';
  END IF;
END $$;
SELECT format('DELETE FROM lean.%1$I t USING delta d WHERE d.op = ''D'' AND d.tbl = %1$L AND d.pk = concat_ws('':'', %2$s)',
              s.tbl, (SELECT string_agg('t.' || btrim(k), ', ') FROM unnest(string_to_array(s.key, ',')) k))
FROM synced s ORDER BY ord DESC \gexec
-- OFFSET 0 keeps each row parsed once instead of once per column.
SELECT format('INSERT INTO lean.%1$I SELECT (r).* FROM (SELECT data::lean.%1$I AS r FROM delta WHERE op = ''U'' AND tbl = %1$L OFFSET 0) s ON CONFLICT (%2$s) DO UPDATE SET %3$s',
              s.tbl, s.key,
              (SELECT string_agg(format('%1$I = EXCLUDED.%1$I', attname), ', ' ORDER BY attnum)
               FROM pg_attribute
               WHERE attrelid = ('lean.' || s.tbl)::regclass AND attnum > 0 AND NOT attisdropped))
FROM synced s ORDER BY ord \gexec
SELECT format('SELECT setval(pg_get_serial_sequence(%1$L, ''id''), max(id)) FROM %1$s', 'lean.' || tbl)
FROM synced WHERE key = 'id' ORDER BY ord \gexec
SQL
  echo "CREATE TEMP TABLE lost AS SELECT item FROM history EXCEPT ($(history_sql));"
  cat <<'SQL'
DO $$ BEGIN
  IF EXISTS (SELECT FROM lost) THEN
    RAISE EXCEPTION 'HISTORY_LOSS: the sender lacks % records this database has, such as "%"',
      (SELECT count(*) FROM lost), (SELECT min(item) FROM lost);
  END IF;
END $$;
SQL
  digest_sql
  cat <<'SQL'
DO $$ BEGIN
  IF (SELECT value FROM fingerprint) IS DISTINCT FROM (SELECT pk FROM delta WHERE op LIKE 'olx-delta-%') THEN
    RAISE EXCEPTION 'applying the delta did not reproduce the source database';
  END IF;
END $$;
COMMIT;
SQL
}

list_history() {
  history_sql | PGOPTIONS='-c TimeZone=UTC -c DateStyle=ISO' \
    psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$1" | LC_ALL=C sort
}

check_dump() {
  local scratch=olx_sync_check lost
  if [ "$(psql -X -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT to_regclass('lean.listings') IS NULL")" = t ]; then
    return # Nothing to lose.
  fi
  trap 'dropdb -U "$POSTGRES_USER" --if-exists olx_sync_check; rm -f /tmp/history.*' EXIT
  dropdb -U "$POSTGRES_USER" --if-exists "$scratch" 2>/dev/null
  createdb -U "$POSTGRES_USER" -T template0 "$scratch"
  psql -X -q -U "$POSTGRES_USER" -d "$scratch" -c 'CREATE SCHEMA lean'
  pg_restore -U "$POSTGRES_USER" -d "$scratch" --no-owner --no-acl --exit-on-error -n lean \
    -t listings -t price_history -t listing_lifecycle_events -t scrape_runs "$1"
  list_history "$POSTGRES_DB" > /tmp/history.live
  list_history "$scratch" > /tmp/history.dump
  LC_ALL=C comm -23 /tmp/history.live /tmp/history.dump > /tmp/history.lost
  if [ -s /tmp/history.lost ]; then
    lost=$(wc -l < /tmp/history.lost)
    echo "HISTORY_LOSS: the sender lacks $lost records this database has, such as \"$(head -n 1 /tmp/history.lost)\"" >&2
    return 1
  fi
}

# Build the new database beside the old one and swap names, so a failed restore
# leaves the old one in use. Ownership and grants need zz-database-roles.sh after.
replace_database() {
  local admin=(psql -X -q -o /dev/null -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres)
  local new=olx_sync_new old=olx_sync_old
  dropdb -U "$POSTGRES_USER" --if-exists "$new" 2>/dev/null
  createdb -U "$POSTGRES_USER" -T template0 "$new"
  # Extensions bring their own spatial_ref_sys rows; public already exists.
  pg_restore -l "$1" | grep -v -e ' SCHEMA - public ' -e ' TABLE DATA public spatial_ref_sys ' > /tmp/replace.toc
  if ! pg_restore -U "$POSTGRES_USER" -d "$new" --no-owner --no-acl --exit-on-error -L /tmp/replace.toc "$1"; then
    dropdb -U "$POSTGRES_USER" "$new"
    return 1
  fi
  "${admin[@]}" -c "ALTER DATABASE \"$POSTGRES_DB\" ALLOW_CONNECTIONS false"
  if ! "${admin[@]}" <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$POSTGRES_DB';
BEGIN;
ALTER DATABASE "$POSTGRES_DB" RENAME TO $old;
ALTER DATABASE $new RENAME TO "$POSTGRES_DB";
COMMIT;
SQL
  then
    "${admin[@]}" -c "ALTER DATABASE \"$POSTGRES_DB\" ALLOW_CONNECTIONS true"
    dropdb -U "$POSTGRES_USER" "$new"
    return 1
  fi
  dropdb -U "$POSTGRES_USER" "$old"
}

main() {
  case "$1" in
    create)
      state=$2 next_state=$3 delta=$4
      rm -f "$delta" "$next_state"
      # Without a readable previous state there is nothing to compare against.
      [ -s "$state" ] && awk -F '\t' 'NF != 3 { exit 1 }' "$state" || state=
      create_sql | run_psql "$POSTGRES_USER"
      [ -s "$delta" ] || rm -f "$delta"
      ;;
    apply)
      delta=$2
      # The writer role can change rows but not the schema.
      apply_sql | run_psql "${POSTGRES_APP_USER:-olx_app}"
      awk -F '\t' '$1 == "U" { u++ } $1 == "D" { d++ }
                   END { printf "Applied delta: %d rows written, %d deleted\n", u, d }' "$delta"
      ;;
    check) check_dump "$2" ;;
    replace) replace_database "$2" ;;
    *) echo "Usage: sync-delta.sh create STATE NEXT_STATE DELTA | apply DELTA | check DUMP | replace DUMP" >&2; exit 2 ;;
  esac
}

main "$@"
exit # Piped from PowerShell, a trailing CRLF would otherwise run as a command.
