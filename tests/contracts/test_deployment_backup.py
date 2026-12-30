"""Exercise Superset deployment gates and backup failures without live services."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
if not (ROOT / "scripts/deploy-stack.sh").exists():
    ROOT = Path("/repo")


class DeploymentContracts(unittest.TestCase):
    def test_shell_assets_have_valid_syntax(self):
        for shell, file in [("bash", "scripts/deploy-stack.sh"),
                            ("bash", "scripts/upgrade-postgres.sh"),
                            ("bash", "scripts/superset-readiness.sh"),
                            ("bash", "superset/init.sh"),
                            ("bash", "superset/run-alert-checker.sh"),
                            ("sh", "scripts/lib/superset-stack.sh"),
                            ("bash", "db/sync-delta.sh"), ("sh", "db/backup.sh"), ("sh", "db/remote-restore.sh")]:
            result = subprocess.run([shell, "-n", str(ROOT / file)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "scripts/lib").mkdir(parents=True)
        (self.root / "config").mkdir()
        (self.root / "config/searches.json").write_text("{}")
        for name in ("deploy-stack.sh", "upgrade-postgres.sh", "superset-readiness.sh", "lib/superset-stack.sh"):
            shutil.copy(ROOT / "scripts" / name, self.root / "scripts" / name)
        shutil.copy(ROOT / "docker-compose.yml", self.root)
        for name in ("superset/superset_config.py", "db/init-lean/01-schema.sql"):
            (self.root / name).parent.mkdir(parents=True)
            (self.root / name).write_text("fixture\n")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        docker = self.bin / "docker"
        docker.write_text('''#!/bin/sh
printf '%s\\n' "$*" >> "$COMMAND_LOG"
case "$*" in
  *upgrade-needed*) [ "${MOCK_OLD_CLUSTER:-0}" = 0 ] || echo upgrade-needed ;;
  *validate_viewer.py*) [ "${MOCK_FAIL_PARITY:-0}" = 0 ] || exit 44 ;;
  *'ps -q '*) echo container ;;
  'inspect '*) echo "${MOCK_HEALTH:-healthy}" ;;
  'image inspect '*) echo "${MOCK_IMAGE:-image-1}" ;;
esac
''')
        docker.chmod(0o755)
        self.env = {**os.environ, "PATH": str(self.bin) + ":" + os.environ["PATH"],
                    "DEPLOY_DIR": str(self.root), "COMMAND_LOG": str(self.root / "commands")}
        for key in ("FULL_DEPLOY", "COMPOSE_PROFILES", "COMPOSE_FILE", "SUPERSET_ROOT_URL", "SUPERSET_DOMAIN", "SUPERSET_COOKIE_SECURE"):
            self.env.pop(key, None)

    def tearDown(self):
        self.tmp.cleanup()

    def configure(self):
        required = ["POSTGRES_PASSWORD", "POSTGRES_MIGRATOR_PASSWORD", "POSTGRES_APP_PASSWORD",
                    "POSTGRES_REPORTING_PASSWORD", "POSTGRES_BACKUP_PASSWORD",
                    "SUPERSET_META_PASSWORD", "SUPERSET_ADMIN_PASSWORD", "SUPERSET_SECRET_KEY"]
        lines = [f"{name}=fixture-value" for name in required]
        lines.extend(["SUPERSET_BIND=127.0.0.1", "SUPERSET_DOMAIN=dashboard.example.com",
                      "SUPERSET_ROOT_URL=https://dashboard.example.com/", "SUPERSET_COOKIE_SECURE=true"])
        (self.root / ".env").write_text("\n".join(lines) + "\n")

    def run_deploy(self, *args):
        return subprocess.run(["bash", str(self.root / "scripts/deploy-stack.sh"), *args],
                              env=self.env, capture_output=True, text=True)

    def test_superset_preflight_checks_configuration(self):
        self.configure()
        result = self.run_deploy("--check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "commands").read_text().strip(), "compose config --quiet")

    def test_public_bind_fails_before_any_docker_operation(self):
        self.configure()
        file = self.root / ".env"
        file.write_text(file.read_text().replace("SUPERSET_BIND=127.0.0.1", "SUPERSET_BIND=0.0.0.0"))
        self.assertNotEqual(self.run_deploy("--check").returncode, 0)
        self.assertFalse((self.root / "commands").exists())

    def test_invalid_origin_and_insecure_cookies_fail_before_docker(self):
        for key, value in [("SUPERSET_DOMAIN", "localhost"),
                           ("SUPERSET_ROOT_URL", "http://dashboard.example.com/"),
                           ("SUPERSET_ROOT_URL", "https://other.example.com/"),
                           ("SUPERSET_COOKIE_SECURE", "false")]:
            with self.subTest(key=key, value=value):
                self.configure()
                file = self.root / ".env"
                lines = file.read_text().splitlines()
                file.write_text("\n".join(f"{key}={value}" if line.startswith(key + "=") else line
                                          for line in lines) + "\n")
                self.assertNotEqual(self.run_deploy("--check").returncode, 0)
                self.assertFalse((self.root / "commands").exists())

    def test_failed_viewer_parity_gate_fails_the_deployment(self):
        self.configure()
        self.env["MOCK_FAIL_PARITY"] = "1"
        result = self.run_deploy()
        self.assertNotEqual(result.returncode, 0)
        commands = (self.root / "commands").read_text()
        self.assertIn("validate_viewer.py", commands)
        self.assertNotIn("benchmark_viewer.py", commands)
        self.assertNotIn("Stack healthy", result.stdout)

    def test_postgres_upgrade_stops_the_deployment_while_the_volume_is_in_use(self):
        self.configure()
        self.env["MOCK_OLD_CLUSTER"] = "1"  # the docker mock also reports a running container
        result = self.run_deploy()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Another container is using volume", result.stderr)
        commands = (self.root / "commands").read_text()
        self.assertIn("compose stop db", commands)
        self.assertNotIn("up -d db", commands)
        self.assertNotIn("run -d --name", commands)

    def test_deploy_builds_before_starting_and_grants_access_before_checks(self):
        self.configure()
        result = self.run_deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = (self.root / "commands").read_text()
        self.assertIn("up -d --no-deps db db-backup\n", commands)
        self.assertIn("up -d --no-deps --force-recreate superset superset-alert-check\n", commands)
        # Images are built once, before anything runs them.
        self.assertEqual(commands.count(" build "), 1)
        self.assertNotIn("--build", commands)
        build = commands.index("compose --profile migrate build migrator superset")
        repair = commands.index("zz-database-roles.sh")
        migrate = commands.index("compose --profile migrate run")
        init = commands.index("run --rm superset-init")
        start = commands.index("up -d --no-deps db db-backup\n")
        self.assertLess(build, migrate)
        self.assertLess(build, init)
        self.assertLess(repair, migrate)
        self.assertLess(migrate, start)
        self.assertLess(init, start)
        # Superset services depend on superset-init; anything after the explicit
        # run must skip dependencies or Compose reruns the init.
        later = [line for line in commands[init:].splitlines()[1:]
                 if line.startswith("compose run") or line.startswith("compose up")]
        self.assertTrue(later)
        for line in later:
            self.assertIn("--no-deps", line)
        # validate_access.py prepares the roles itself; no separate access job runs.
        self.assertNotIn("run --rm --no-deps superset-access\n", commands)
        self.assertLess(commands.index("inspect "), commands.index("db-backup --once"))
        self.assertLess(commands.index("db-backup --once"), commands.index("validate_viewer.py"))
        self.assertLess(commands.index("validate_viewer.py"), commands.index("benchmark_viewer.py"))
        self.assertLess(commands.index("benchmark_viewer.py"), commands.index("validate_access.py"))

    def redeploy(self, **env):
        """Deploy again and return the result and only this run's commands."""
        (self.root / "commands").unlink()
        self.env.update(env)
        result = self.run_deploy()
        for key in env:
            del self.env[key]
        return result, (self.root / "commands").read_text()

    def test_unchanged_superset_keeps_running(self):
        self.configure()
        self.assertEqual(self.run_deploy().returncode, 0)
        result, commands = self.redeploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("✓ Stack healthy — deployed unknown ", result.stdout)
        for skipped in ("superset-init", "--force-recreate", "validate_viewer.py"):
            self.assertNotIn(skipped, commands)
        for kept in (" build ", "zz-database-roles.sh", "compose --profile migrate run", "db-backup --once"):
            self.assertIn(kept, commands)

    def test_any_superset_input_change_runs_the_full_deployment(self):
        self.configure()
        self.assertEqual(self.run_deploy().returncode, 0)
        for env in ({"FULL_DEPLOY": "1"}, {"MOCK_IMAGE": "image-2"}, {}):
            with self.subTest(env=env):
                result, commands = self.redeploy(**env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("validate_viewer.py", commands)
        for name in ("superset/superset_config.py", "db/init-lean/01-schema.sql", "docker-compose.yml", ".env"):
            with self.subTest(file=name):
                with (self.root / name).open("a") as file:
                    file.write("\n# changed\n")
                result, commands = self.redeploy()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("validate_viewer.py", commands)
        self.assertNotIn("validate_viewer.py", self.redeploy()[1])

    def test_failed_deployment_is_not_recorded_as_verified(self):
        self.configure()
        self.assertEqual(self.run_deploy().returncode, 0)
        result, _ = self.redeploy(FULL_DEPLOY="1", MOCK_FAIL_PARITY="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("validate_viewer.py", self.redeploy()[1])

    def test_superset_profile_is_selected(self):
        self.configure()
        command = '. scripts/lib/superset-stack.sh; configure_superset_stack; printf "%s|%s" "$COMPOSE_FILE" "$COMPOSE_PROFILES"'
        result = subprocess.run(["sh", "-c", command], cwd=self.root, env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "docker-compose.yml|superset")


class BackupContracts(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for name in ("backups", "home", "bin"):
            (self.root / name).mkdir()
        (self.root / "home/state.json").write_text('{}')
        for name, body in {
            "pg_dump": 'for arg do target=$arg; done; printf valid > "$target"; [ "${FAIL_DUMP:-0}" = 0 ]',
            "pg_restore": 'for arg do target=$arg; done; [ "${FAIL_VERIFY:-0}" = 0 ] && [ "$(cat "$target")" = valid ]',
        }.items():
            file = self.root / "bin" / name
            file.write_text("#!/bin/sh\n" + body + "\n")
            file.chmod(0o755)
        self.env = {**os.environ, "PATH": str(self.root / "bin") + ":" + os.environ["PATH"],
                    "BACKUP_DIR": str(self.root / "backups"), "SUPERSET_HOME": str(self.root / "home"),
                    "BACKUP_RETENTION_DAYS": "0", "SUPERSET_META_DB": "superset_meta"}

    def tearDown(self):
        self.tmp.cleanup()

    def backup(self, flag):
        return subprocess.run(["sh", str(ROOT / "db/backup.sh"), flag], env=self.env,
                              capture_output=True, text=True)

    def test_superset_backups_include_databases_and_home(self):
        result = self.backup("--once")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.backup("--check").returncode, 0)
        self.assertEqual(len(list((self.root / "backups").glob("*.dump"))), 2)
        self.assertEqual(len(list((self.root / "backups").glob("*.tar.gz"))), 1)

    def test_failed_dump_preserves_previous_archive_and_cleans_own_partial(self):
        self.assertEqual(self.backup("--once").returncode, 0)
        before = {p.name: p.read_bytes() for p in (self.root / "backups").glob("*.dump")}
        other = self.root / "backups/another-job.partial"
        other.write_text("keep")
        self.env["FAIL_DUMP"] = "1"
        self.assertNotEqual(self.backup("--once").returncode, 0)
        self.assertEqual(before, {p.name: p.read_bytes() for p in (self.root / "backups").glob("*.dump")})
        self.assertTrue(other.exists())
        self.assertFalse(list((self.root / "backups").glob("*.partial.*")))

    def test_corrupted_home_archive_fails_health_even_with_fresh_dumps(self):
        self.assertEqual(self.backup("--once").returncode, 0)
        next((self.root / "backups").glob("*.tar.gz")).write_text("corrupt")
        self.assertNotEqual(self.backup("--check").returncode, 0)

    def test_failed_archive_validation_never_replaces_a_good_backup(self):
        self.assertEqual(self.backup("--once").returncode, 0)
        before = {p.name: p.read_bytes() for p in (self.root / "backups").glob("*.dump")}
        self.env["FAIL_VERIFY"] = "1"
        self.assertNotEqual(self.backup("--once").returncode, 0)
        self.assertEqual(before, {p.name: p.read_bytes() for p in (self.root / "backups").glob("*.dump")})
        self.assertFalse(list((self.root / "backups").glob("*.partial.*")))


if __name__ == "__main__":
    unittest.main()
