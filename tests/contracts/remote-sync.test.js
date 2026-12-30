"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn, spawnSync } = require("node:child_process");

const ROOT = path.resolve(__dirname, "..", "..");
const shell =
  process.platform === "win32" ? "C:/Program Files/Git/usr/bin/sh.exe" : "sh";
const shellAvailable = spawnSync(shell, ["-c", "exit 0"]).status === 0;

// Each scenario owns its directory and lock, so scenarios run concurrently.
function run(command, args, { input, ...options }) {
  return new Promise((resolve) => {
    const child = spawn(command, args, options);
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", (chunk) => (stdout += chunk));
    child.stderr.setEncoding("utf8").on("data", (chunk) => (stderr += chunk));
    child.on("error", (error) =>
      resolve({ status: null, stdout, stderr, error }),
    );
    child.on("close", (status) => resolve({ status, stdout, stderr }));
    child.stdin.end(input);
  });
}

async function restore({
  fail = "",
  input = Buffer.alloc(30000),
  request = "./db/remote-restore.sh",
} = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "olx-remote-sync-test-"));
  try {
    for (const directory of ["scripts/lib", "backups", "bin"])
      fs.mkdirSync(path.join(root, directory), { recursive: true });
    fs.copyFileSync(
      path.join(ROOT, "scripts/lib/superset-stack.sh"),
      path.join(root, "scripts/lib/superset-stack.sh"),
    );
    const source = fs
      .readFileSync(path.join(ROOT, "db/remote-restore.sh"), "utf8")
      .replace("LOCK=/tmp/olx-restore.lock", 'LOCK="$REPO_DIR/fixture-lock"');
    fs.writeFileSync(path.join(root, "restore.sh"), source);
    fs.mkdirSync(path.join(root, "db"));
    fs.writeFileSync(path.join(root, "db/sync-delta.sh"), "");
    fs.writeFileSync(path.join(root, ".env"), "");
    fs.writeFileSync(
      path.join(root, "bin/docker"),
      `#!/bin/sh
printf '%s\\n' "$*" >> commands
case "$*" in
  *'bash -s check'*) [ "$MOCK_FAIL" != history ] ;;
  *'bash -s apply'*) [ "$MOCK_FAIL" != delta ] ;;
  *'pg_terminate_backend'*) [ "$MOCK_FAIL" != refresh ] ;;
  *'exec -T db pg_restore -U'*) [ "$MOCK_FAIL" != restore ] ;;
  *ANALYZE*) [ "$MOCK_FAIL" != analyze ] ;;
  *'/app/check_sync.py'*) [ "$MOCK_FAIL" != check ] ;;
  *) exit 0 ;;
esac
`,
      { mode: 0o755 },
    );
    const env = {
      ...process.env,
      PATH: [
        path.join(root, "bin"),
        ...(process.platform === "win32" ? [path.dirname(shell)] : []),
        process.env.PATH,
      ].join(path.delimiter),
      OLX_REPO_DIR: ".",
      OLX_SYNC_MAX_BYTES: "536870912",
      MOCK_FAIL: fail,
      SSH_ORIGINAL_COMMAND: request,
    };
    const result = await run(shell, ["restore.sh"], {
      cwd: root,
      input,
      timeout: 30000,
      env,
    });
    return {
      ...result,
      commands: fs.existsSync(path.join(root, "commands"))
        ? fs.readFileSync(path.join(root, "commands"), "utf8")
        : "",
      incomingRemoved: !fs.existsSync(
        path.join(root, "backups/olx-sync-incoming.dump"),
      ),
      lockRemoved: !fs.existsSync(path.join(root, "fixture-lock")),
    };
  } finally {
    assert.equal(path.dirname(path.resolve(root)), path.resolve(os.tmpdir()));
    assert.ok(path.basename(root).startsWith("olx-remote-sync-test-"));
    fs.rmSync(root, { recursive: true, force: true });
  }
}

test.describe("remote sync", { concurrency: true }, () => {
  test(
    "remote sync checks restored data without changing Superset metadata",
    { skip: !shellAvailable ? "POSIX shell unavailable" : false },
    async () => {
      const result = await restore();
      assert.equal(result.status, 0, result.error?.message || result.stderr);
      assert.match(result.stdout, /RESTORE_OK/);
      assert.doesNotMatch(result.stderr, /null byte/);
      assert.match(result.stdout, /RESTORE_STAGE restore-and-grants \d+s/);
      assert.match(result.stdout, /RESTORE_STAGE dashboard-query-check \d+s/);
      const commands = result.commands;
      const repair = commands.indexOf("zz-database-roles.sh");
      const audit = commands.indexOf("awk");
      const reset = commands.indexOf("DROP SCHEMA IF EXISTS lean");
      const snapshot = commands.indexOf("pg_dump");
      assert.ok(snapshot >= 0 && snapshot < reset);
      const analyze = commands.indexOf("ANALYZE");
      const refresh = commands.indexOf("pg_terminate_backend");
      const check = commands.indexOf("/app/check_sync.py");
      const finalRepair = commands.lastIndexOf("zz-database-roles.sh");
      assert.ok(repair >= 0 && repair < audit && audit < reset);
      assert.ok(
        finalRepair > reset &&
          analyze > finalRepair &&
          refresh > analyze &&
          check > refresh,
      );
      assert.ok(!/run --rm --no-deps superset-access\n/.test(commands));
      assert.ok(result.incomingRemoved && result.lockRemoved);
    },
  );

  test(
    "remote sync still succeeds when planner statistics cannot be refreshed",
    { skip: !shellAvailable ? "POSIX shell unavailable" : false },
    async () => {
      const result = await restore({ fail: "analyze" });
      assert.equal(result.status, 0, result.error?.message || result.stderr);
      assert.match(result.stderr, /RESTORE_WARN: could not refresh planner/);
      assert.match(result.stdout, /RESTORE_OK/);
    },
  );

  test(
    "remote sync withholds success on restore, refresh or query failure",
    { skip: !shellAvailable ? "POSIX shell unavailable" : false },
    async () => {
      const failures = ["restore", "refresh", "check"];
      const results = await Promise.all(
        failures.map((fail) => restore({ fail })),
      );
      for (const [index, result] of results.entries()) {
        const fail = failures[index];
        assert.notEqual(result.status, 0, fail);
        assert.doesNotMatch(result.stdout, /RESTORE_OK/);
        assert.match(result.stderr, /RESTORE_ERROR/);
        if (fail !== "check")
          assert.ok(!result.commands.includes("/app/check_sync.py"), fail);
        assert.ok(result.incomingRemoved && result.lockRemoved, fail);
      }
    },
  );

  test(
    "a delta updates the database in place or leaves it unchanged",
    { skip: !shellAvailable ? "POSIX shell unavailable" : false },
    async () => {
      const input = "olx-delta-1\tbase\ttarget\t\\N\n";
      const [applied, rejected] = await Promise.all([
        restore({ input }),
        restore({ input, fail: "delta" }),
      ]);
      assert.equal(applied.status, 0, applied.stderr);
      assert.match(applied.stdout, /RESTORE_OK/);
      assert.match(applied.commands, /\/app\/check_sync\.py/);
      assert.notEqual(rejected.status, 0);
      assert.match(rejected.stderr, /RESTORE_ERROR/);
      assert.doesNotMatch(rejected.commands, /check_sync/);
      for (const result of [applied, rejected]) {
        assert.doesNotMatch(result.commands, /DROP SCHEMA|pg_restore/);
        assert.ok(result.incomingRemoved && result.lockRemoved);
      }
    },
  );

  test(
    "a dump that lacks history is refused unless explicitly allowed",
    { skip: !shellAvailable ? "POSIX shell unavailable" : false },
    async () => {
      const [refused, allowed] = await Promise.all([
        restore({ fail: "history" }),
        restore({
          fail: "history",
          request: "./db/remote-restore.sh --allow-history-loss",
        }),
      ]);
      assert.notEqual(refused.status, 0);
      assert.match(refused.stderr, /RESTORE_ERROR: archive refused/);
      assert.doesNotMatch(refused.commands, /DROP SCHEMA|stop scraper/);
      assert.equal(allowed.status, 0, allowed.stderr);
      assert.match(allowed.commands, /DROP SCHEMA/);
    },
  );

  test(
    "a pull only reads the database",
    { skip: !shellAvailable ? "POSIX shell unavailable" : false },
    async () => {
      const result = await restore({
        input: "",
        request: "./db/remote-restore.sh --pull",
      });
      assert.equal(result.status, 0, result.stderr);
      assert.equal(result.stdout, "", "only the archive may reach stdout");
      assert.match(result.commands, /^compose exec -T db pg_dump [^\n]*\n$/);
      assert.ok(result.lockRemoved);
    },
  );
});
