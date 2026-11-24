#!/usr/bin/env bash
# One-time setup on EC2. Not part of the automatic deployment payload.
# Creates the Dev app DB (jobdam) and its accounts, with passwords kept only in
# Parameter Store. Needs aws/ec2-mysql-app-accounts-bootstrap-policy.json
# attached temporarily (ssm:PutParameter on the two Parameters). Safe to re-run.
set +x
set -euo pipefail
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 60 9
python3 - <<'PY'
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile

HEX64 = re.compile(r"[0-9a-f]{64}")
base = ["aws", "--region", "ap-southeast-2", "ssm"]
accounts = {
    "app": ("jobdam_app", "/jobdam/dev/mysql/app-password",
            "GRANT SELECT, INSERT, UPDATE, DELETE ON jobdam.* TO 'jobdam_app'@'%';"),
    "migrator": ("jobdam_migrator", "/jobdam/dev/mysql/migrator-password",
                 "GRANT ALL PRIVILEGES ON jobdam.* TO 'jobdam_migrator'@'%';"),
}

root = Path("secrets/mysql-root-password").read_text().rstrip("\n")
if not HEX64.fullmatch(root):
    raise SystemExit("Root credential copy is missing or invalid; run a deployment first.")


def read_parameter(name):
    result = subprocess.run(base + [
        "get-parameter", "--name", name, "--with-decryption", "--output", "json"
    ], capture_output=True, text=True)
    if result.returncode == 0:
        parameter = json.loads(result.stdout)["Parameter"]
        if parameter["Type"] != "SecureString" or not HEX64.fullmatch(parameter["Value"]):
            raise SystemExit(f"Existing {name} is not a 64-hex SecureString; it has NOT been changed.")
        return parameter["Value"], parameter["Version"]
    if "ParameterNotFound" in result.stderr:
        return None, None
    raise SystemExit(f"Cannot check {name}; stopped. No secret printed.")


def create_parameter(name, user):
    request = {
        "Name": name,
        "Description": f"Jobdam Dev MySQL {user} credential",
        "Value": secrets.token_hex(32),
        "Type": "SecureString",
        "KeyId": "alias/aws/ssm",
        "Tier": "Standard",
        "Overwrite": False,
    }
    # The value goes through a 0600 file, never through argv.
    descriptor, filename = tempfile.mkstemp(prefix=".parameter-create-", dir="secrets")
    try:
        with os.fdopen(descriptor, "w") as handle:
            json.dump(request, handle)
        result = subprocess.run(base + [
            "put-parameter", "--cli-input-json", "file://" + os.path.abspath(filename),
            "--output", "json"
        ], capture_output=True, text=True)
        # A concurrent creator wins; its value is read back below.
        if result.returncode and "ParameterAlreadyExists" not in result.stderr:
            raise SystemExit(f"Creating {name} failed; no secret printed.")
    finally:
        os.unlink(filename)


passwords = {}
for key, (user, name, _) in accounts.items():
    value, version = read_parameter(name)
    if value is None:
        create_parameter(name, user)
        value, version = read_parameter(name)
        if value is None:
            raise SystemExit(f"{name} is still missing after creation; stopped.")
        print(f"Created SecureString {name}, version {version}.")
    else:
        print(f"Reusing existing SecureString {name}, version {version} (not overwritten).")
    passwords[key] = value

container = subprocess.run([
    "docker", "ps", "-q",
    "--filter", "label=com.docker.compose.project=jobdam-dev",
    "--filter", "label=com.docker.compose.service=db",
], capture_output=True, text=True, check=True).stdout.strip()
if not container:
    raise SystemExit("The Dev MySQL container is not running; stopped.")


def mysql(stdin, *args):
    # First stdin line is the password; the rest (if any) is SQL for mysql.
    return subprocess.run(
        ["docker", "exec", "-i", container, "sh", "-c",
         'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysql --connect-timeout=3 "$@"', "sh", *args],
        input=stdin, capture_output=True, text=True)


# Same statements as jobdam-be scripts/setup-local-db.ps1. Values are 64 hex
# characters, so they cannot break out of the quoted literals.
sql = ["CREATE DATABASE IF NOT EXISTS jobdam DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"]
for key, (user, _, grant) in accounts.items():
    sql += [
        f"CREATE USER IF NOT EXISTS '{user}'@'%' IDENTIFIED BY '{passwords[key]}';",
        f"ALTER USER '{user}'@'%' IDENTIFIED BY '{passwords[key]}';",
        grant,
    ]
result = mysql(root + "\n" + "\n".join(sql) + "\n", "--protocol=SOCKET", "-u", "root")
if result.returncode:
    raise SystemExit("Creating the DB or accounts failed (SQL contains passwords and is not printed).")
print("Database jobdam and accounts jobdam_app, jobdam_migrator are in place.")

for key, (user, _, _) in accounts.items():
    check = mysql(passwords[key] + "\n", "--protocol=TCP", "-h", "127.0.0.1", "-u", user,
                  "-Nse", "SELECT 1", "jobdam")
    if check.returncode or check.stdout.strip() != "1":
        raise SystemExit(f"{user} could not run SELECT 1; stopped.")
    print(f"{user}: SELECT 1 succeeded.")

probe = mysql(passwords["app"] + "\n", "--protocol=TCP", "-h", "127.0.0.1", "-u", "jobdam_app",
              "-Nse", "CREATE TABLE jobdam.__bootstrap_ddl_probe (id INT)")
if probe.returncode == 0:
    mysql(root + "\n", "--protocol=SOCKET", "-u", "root", "-e",
          "DROP TABLE IF EXISTS jobdam.__bootstrap_ddl_probe")
    raise SystemExit("jobdam_app was able to run DDL; grants are wrong. Probe table dropped.")
if "denied" not in probe.stderr:
    raise SystemExit("jobdam_app DDL probe failed for an unexpected reason; check MySQL.")
print("jobdam_app: DDL (CREATE TABLE) rejected as expected.")
print("Next: remove the temporary IAM policy. The next infra/BE deployment copies the passwords to EC2.")
PY
