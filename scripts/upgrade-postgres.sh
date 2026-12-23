#!/usr/bin/env bash
# Move the database cluster to the PostgreSQL major pinned in docker-compose.yml.
# Does nothing unless the volume holds only the previous major's cluster.
#
# Each major lives in its own directory of the volume (18/docker, 19/docker).
# The old cluster is copied into a staging directory, compared, and renamed into
# place only when complete; it is never modified beyond a normal start and stop.
set -euo pipefail
export MSYS_NO_PATHCONV=1 # keep Git Bash from rewriting container paths

cd "$(dirname "${BASH_SOURCE[0]}")/.."
. scripts/lib/superset-stack.sh
configure_superset_stack

# When bumping the major: the major being left, and the last image that ran it.
OLD_MAJOR=18
OLD_IMAGE=ghcr.io/baosystems/postgis:18-3.6@sha256:a018b2e910dcae6c5390c438187b260732218866d4b4aa4d0650cbab58ed4e81

old_container=pik-postgres-upgrade-old
volume=$(read_env_value POSTGRES_VOLUME_NAME)
volume=${volume:-olx-price-ext_pgdata_pg18}

# Runs in the new image with the data volume and database environment.
in_new_image() {
  docker compose run --rm --no-deps -T -e "OLD_MAJOR=$OLD_MAJOR" --entrypoint bash db -c "$1" </dev/null
}

state=$(in_new_image '
  if [ ! -s "$PGDATA/PG_VERSION" ] && [ -s "/var/lib/postgresql/$OLD_MAJOR/docker/PG_VERSION" ]; then
    echo upgrade-needed
  fi')
case "$state" in
  *upgrade-needed*) ;;
  *) echo "✓ No PostgreSQL major upgrade needed"; exit 0 ;;
esac

echo "▶ Upgrading the PostgreSQL $OLD_MAJOR cluster in volume $volume"
docker compose stop db
# Two servers on one data directory would corrupt it.
if [ -n "$(docker ps -q --filter "volume=$volume")" ]; then
  echo "✗ Another container is using volume $volume; stop it first." >&2
  exit 1
fi

cleanup() {
  docker stop "$old_container" >/dev/null 2>&1 || true
  docker rm -f "$old_container" >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

in_new_image '
  set -eu
  rm -rf "$PGDATA.staging" /var/lib/postgresql/upgrade-socket
  install -d -o postgres -g postgres -m 700 "$PGDATA.staging" /var/lib/postgresql/upgrade-socket'

# Reachable only through a socket in the shared volume, whose local access
# needs no password.
docker run -d --name "$old_container" --network none \
  -v "$volume:/var/lib/postgresql" --entrypoint gosu "$OLD_IMAGE" \
  postgres postgres -D "/var/lib/postgresql/$OLD_MAJOR/docker" \
  -c listen_addresses= -c unix_socket_directories=/var/lib/postgresql/upgrade-socket >/dev/null

if ! in_new_image '
  set -euo pipefail
  as_postgres() { gosu postgres "$@"; }
  old=/var/lib/postgresql/upgrade-socket
  new=/tmp
  staging="$PGDATA.staging"

  for _ in $(seq 1 60); do
    pg_isready -q -h "$old" -U "$POSTGRES_USER" -d postgres && break
    sleep 1
  done
  pg_isready -h "$old" -U "$POSTGRES_USER" -d postgres

  as_postgres initdb -D "$staging" --username="$POSTGRES_USER" --auth-local=trust --auth-host=scram-sha-256 >/dev/null
  printf "\nhost all all all scram-sha-256\n" >> "$staging/pg_hba.conf"
  as_postgres pg_ctl -D "$staging" -w -l /tmp/new.log \
    -o "-c listen_addresses= -c unix_socket_directories=$new" start >/dev/null

  # Leave out two kinds of statement: creating the bootstrap role, which initdb
  # did, and grants on extension functions, which newer extension versions may
  # have dropped. The role script below applies current grants instead.
  # template_postgis is an unused template that the old image generated.
  echo "  copying roles and databases"
  pg_dumpall --exclude-database=template_postgis -h "$old" -U "$POSTGRES_USER" |
    LC_ALL=C grep -avE "^CREATE ROLE \"?$POSTGRES_USER\"?;\$|^(GRANT|REVOKE) .* ON FUNCTION public\." |
    psql -X -q -v ON_ERROR_STOP=1 -h "$new" -U "$POSTGRES_USER" -d postgres >/dev/null
  PGHOST=$new bash /docker-entrypoint-initdb.d/zz-database-roles.sh

  # Exact row counts of every table that does not belong to an extension.
  row_counts() {
    local host=$1 db
    psql -X -At -h "$host" -U "$POSTGRES_USER" -d postgres \
      -c "SELECT datname FROM pg_database WHERE datallowconn AND datname <> \$\$template_postgis\$\$ ORDER BY datname COLLATE \"C\"" |
    while IFS= read -r db; do
      echo "database $db"
      psql -X -At -v ON_ERROR_STOP=1 -h "$host" -U "$POSTGRES_USER" -d "$db" </dev/null -c "
        SELECT n.nspname, c.relname,
               (xpath(\$\$/row/n/text()\$\$, query_to_xml(format(\$\$SELECT count(*) AS n FROM %I.%I\$\$,
                 n.nspname, c.relname), false, true, \$\$\$\$)))[1]
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind = \$\$r\$\$ AND n.nspname !~ \$\$^(pg_|information_schema)\$\$
          AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = \$\$pg_class\$\$::regclass
                          AND d.objid = c.oid AND d.deptype = \$\$e\$\$)
        ORDER BY n.nspname COLLATE \"C\", c.relname COLLATE \"C\""
    done
  }
  row_counts "$old" > /tmp/old.counts
  row_counts "$new" > /tmp/new.counts
  diff /tmp/old.counts /tmp/new.counts
  grep -q "^database $POSTGRES_DB\$" /tmp/new.counts
  echo "  row counts match in $(grep -vc "^database " /tmp/new.counts) tables"

  vacuumdb -q --all --analyze-only -h "$new" -U "$POSTGRES_USER"
  as_postgres pg_ctl -D "$staging" -m fast -w stop >/dev/null
  # A refused start of the new image leaves an empty directory behind.
  [ ! -d "$PGDATA" ] || rmdir "$PGDATA"
  mv -T "$staging" "$PGDATA"
'; then
  docker logs --tail 40 "$old_container" >&2 || true
  echo "✗ PostgreSQL upgrade failed; the $OLD_MAJOR cluster is unchanged." >&2
  exit 1
fi

docker stop "$old_container" >/dev/null
in_new_image 'rm -rf /var/lib/postgresql/upgrade-socket'
echo "✓ PostgreSQL upgraded; the $OLD_MAJOR cluster remains in the volume for rollback"
