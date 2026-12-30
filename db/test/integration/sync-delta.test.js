"use strict";
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const { needsDb, reset, setupDb } = require("../helpers/db");

const SCRIPT = fs.readFileSync(
  path.resolve(__dirname, "../../sync-delta.sh"),
  "utf8",
);

function container(args, input) {
  return spawnSync(
    "docker",
    ["exec", "-i", process.env.TEST_DATABASE_CONTAINER, ...args],
    { encoding: "utf8", input },
  );
}

// A trailing CRLF is what a PowerShell pipeline appends.
const sync = (...args) => container(["bash", "-s", ...args], SCRIPT + "\r\n");

function create() {
  const result = sync("create", "/tmp/state", "/tmp/next", "/tmp/delta");
  assert.equal(result.status, 0, result.stderr);
  const delta = container(["cat", "/tmp/delta"]);
  return delta.status === 0 ? delta.stdout : null;
}

function sh(command) {
  const result = container(["sh", "-c", command]);
  assert.equal(result.status, 0, result.stderr);
}

const TABLES = {
  saved_searches: "search_key",
  listings: "article_id",
  scrape_runs: "id",
  price_history: "id",
  listing_lifecycle_events: "id",
  scrape_run_pages: "run_id, page_number, attempt",
  raw_api_responses: "id",
};

async function snapshot(pool) {
  const rows = {};
  for (const [table, key] of Object.entries(TABLES)) {
    const result = await pool.query(
      `SELECT t::text AS row FROM lean.${table} t ORDER BY ${key}`,
    );
    rows[table] = result.rows.map(({ row }) => row);
  }
  return rows;
}

// One database plays both sides: a dump of the synced tables restores the
// receiver's state before the source's changes are applied to it.
const save = () =>
  sh(
    "pg_dump -U olx -d olx -Fc --data-only -n lean -T lean.neighborhoods -f /tmp/base.dump",
  );
async function rewind(pool) {
  await reset(pool);
  sh("pg_restore -U olx -d olx --disable-triggers /tmp/base.dump");
}

async function seed(pool) {
  await reset(pool);
  // The test migrator runs as the superuser; repair grants as deployments do.
  sh("bash /docker-entrypoint-initdb.d/zz-database-roles.sh");
  sh("rm -f /tmp/state /tmp/next /tmp/delta");
  await pool.query(`
    INSERT INTO lean.saved_searches (search_key, name, url) VALUES ('k', 'Search', 'https://olx.ba');
    INSERT INTO lean.listings (article_id, url, title, deal, price, latitude, extra, search_keys)
      SELECT i, 'https://olx.ba/' || i, 'Listing ' || i, 'sale', 1000.50 * i, 44.7 + i / 7.0,
             '{"a": null}', '{k}' FROM generate_series(1, 5) i;
    INSERT INTO lean.scrape_runs (search_key, status) VALUES ('k', 'ok'), ('k', 'error');
    INSERT INTO lean.price_history (article_id, price) VALUES (1, 900), (2, NULL);
    INSERT INTO lean.listing_lifecycle_events (article_id, event_type, occurred_at) VALUES (1, 'closed', '2026-12-01');
    INSERT INTO lean.scrape_run_pages (run_id, page_number, request_url, response_state) VALUES (1, 1, 'u', 'ok'), (1, 2, 'u', 'ok');
    INSERT INTO lean.raw_api_responses (run_id, article_id, request_kind, request_url, parser_version, payload)
      VALUES (1, 1, 'detail', 'u', 'v', 'null'), (1, 2, 'detail', 'u2', 'v', '{"n": 1.10}');`);
}

const change = (pool) =>
  pool.query(`
    UPDATE lean.listings SET title = E'Tab\t"quote" \\\\ (čćž)\nline', price = NULL, extra = '{"x": [1, "é"]}',
      search_keys = '{"a,b","c\\"d"}' WHERE article_id = 2;
    INSERT INTO lean.listings (article_id, url, title, deal) VALUES (6, 'u', '', 'rent');
    INSERT INTO lean.price_history (article_id, price) VALUES (6, 10);
    INSERT INTO lean.scrape_runs (search_key) VALUES ('k');
    INSERT INTO lean.scrape_run_pages (run_id, page_number, request_url, response_state) VALUES (3, 1, 'u', 'ok');
    DELETE FROM lean.scrape_run_pages WHERE run_id = 1 AND page_number = 2;
    DELETE FROM lean.raw_api_responses WHERE id = 1;
    INSERT INTO lean.raw_api_responses (article_id, request_kind, request_url, parser_version)
      VALUES (6, 'detail', 'u6', 'v');`);

needsDb("a delta reproduces inserts, updates and deletes exactly", async () => {
  const db = await setupDb();
  try {
    await seed(db.pool);
    save();
    assert.equal(create(), null, "no previous state means a full restore");
    sh("mv /tmp/next /tmp/state");

    await change(db.pool);
    const expected = await snapshot(db.pool);
    const delta = create();
    assert.ok(delta.startsWith("olx-delta-1\t"));
    assert.equal(delta.match(/^D\t/gm).length, 2);
    assert.equal(delta.match(/^U\t/gm).length, 6);

    await rewind(db.pool);
    assert.notDeepEqual(await snapshot(db.pool), expected);
    const applied = sync("apply", "/tmp/delta");
    assert.equal(applied.status, 0, applied.stderr);
    assert.match(applied.stdout, /6 rows written, 2 deleted/);
    assert.deepEqual(await snapshot(db.pool), expected);

    // A later local insert must not collide with a synced id.
    await db.pool.query(
      "INSERT INTO lean.scrape_runs (search_key) VALUES ('k')",
    );

    // The receiver moved on, so the same delta no longer applies.
    const before = await snapshot(db.pool);
    const stale = sync("apply", "/tmp/delta");
    assert.notEqual(stale.status, 0);
    assert.match(stale.stderr, /does not start from the state/);
    assert.deepEqual(await snapshot(db.pool), before);
  } finally {
    await db.close();
  }
});

needsDb("a delta that lost rows rolls back", async () => {
  const db = await setupDb();
  try {
    await seed(db.pool);
    save();
    create();
    sh("mv /tmp/next /tmp/state");
    await change(db.pool);
    create();
    await rewind(db.pool);
    const before = await snapshot(db.pool);
    sh("sed -i '/^D/d' /tmp/delta");
    const result = sync("apply", "/tmp/delta");
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /did not reproduce the source/);
    assert.deepEqual(await snapshot(db.pool), before);
  } finally {
    await db.close();
  }
});

needsDb("schema and boundary changes require a full restore", async () => {
  const db = await setupDb();
  try {
    await seed(db.pool);
    create();
    sh("mv /tmp/next /tmp/state");
    assert.equal(create().trim().split("\n").length, 1, "header only");

    await db.pool.query("ALTER TABLE lean.listings ADD COLUMN sync_test int");
    assert.equal(create(), null);
    await db.pool.query("ALTER TABLE lean.listings DROP COLUMN sync_test");
    assert.notEqual(create(), null);

    await db.pool.query(
      "INSERT INTO lean.neighborhoods (name, boundary) SELECT 'sync-test', boundary FROM lean.neighborhoods LIMIT 1",
    );
    assert.equal(create(), null);
    await db.pool.query(
      "DELETE FROM lean.neighborhoods WHERE name = 'sync-test'",
    );

    sh("echo damaged > /tmp/state");
    assert.equal(create(), null);
  } finally {
    await reset(db.pool);
    await db.close();
  }
});

needsDb("a sender that lacks history is refused", async () => {
  const db = await setupDb();
  const dump = (name) => sh(`pg_dump -U olx -d olx -Fc -f /tmp/${name}`);
  try {
    await seed(db.pool);
    dump("same.dump");
    assert.equal(sync("check", "/tmp/same.dump").status, 0);
    create();
    sh("mv /tmp/next /tmp/state");
    save();

    // Routine cleanup of search markers and raw payloads is not history loss.
    await db.pool.query(
      "DELETE FROM lean.price_history; DELETE FROM lean.raw_api_responses",
    );
    dump("routine.dump");
    create();
    await rewind(db.pool);
    assert.equal(sync("check", "/tmp/routine.dump").status, 0);
    const routine = sync("apply", "/tmp/delta");
    assert.equal(routine.status, 0, routine.stderr);

    // Same run number, different run: the sender was rebuilt separately.
    await rewind(db.pool);
    await db.pool.query(
      "UPDATE lean.scrape_runs SET started_at = started_at + interval '1 hour' WHERE id = 2",
    );
    dump("diverged.dump");
    create();
    await rewind(db.pool);
    const before = await snapshot(db.pool);
    for (const result of [
      sync("check", "/tmp/diverged.dump"),
      sync("apply", "/tmp/delta"),
    ]) {
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /HISTORY_LOSS: the sender lacks 1 records/);
    }
    assert.deepEqual(await snapshot(db.pool), before);

    await reset(db.pool);
    dump("empty.dump");
    await rewind(db.pool);
    assert.match(sync("check", "/tmp/empty.dump").stderr, /HISTORY_LOSS/);
    const left = await db.pool.query(
      "SELECT 1 FROM pg_database WHERE datname LIKE 'olx_sync%'",
    );
    assert.equal(left.rowCount, 0);
  } finally {
    await reset(db.pool);
    await db.close();
  }
});

needsDb("a pulled dump replaces the database or changes nothing", async () => {
  // The swap closes every connection, so pools are opened per step.
  const withDb = async (callback) => {
    const db = await setupDb();
    db.pool.on("error", () => {});
    try {
      return await callback(db.pool);
    } finally {
      await db.close();
    }
  };
  const expected = await withDb(async (pool) => {
    await seed(pool);
    const rows = await snapshot(pool);
    sh("pg_dump -U olx -d olx -Fc -f /tmp/pull.dump");
    create();
    sh("mv /tmp/next /tmp/state");
    await change(pool);
    return rows;
  });
  sh("head -c 30000 /tmp/pull.dump > /tmp/broken.dump");
  const changed = await withDb(snapshot);
  assert.notEqual(sync("replace", "/tmp/broken.dump").status, 0);
  assert.deepEqual(await withDb(snapshot), changed);

  const replaced = sync("replace", "/tmp/pull.dump");
  assert.equal(replaced.status, 0, replaced.stderr);
  sh("bash /docker-entrypoint-initdb.d/zz-database-roles.sh");
  assert.deepEqual(await withDb(snapshot), expected);
  assert.equal(create().trim().split("\n").length, 1, "copies match");
  // Runtime roles work again and new ids follow the pulled ones.
  sh(
    `psql -U olx_app -d olx -v ON_ERROR_STOP=1 -c "INSERT INTO lean.scrape_runs (search_key) VALUES ('k')"`,
  );
  sh(
    'psql -U olx_reporting -d olx -v ON_ERROR_STOP=1 -c "SELECT 1 FROM lean.listings"',
  );
  await withDb(reset);
});
