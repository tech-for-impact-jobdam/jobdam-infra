#!/usr/bin/env bash
# One-time migration on EC2. Not part of the automatic deployment payload.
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
import subprocess
import tempfile

name = "/jobdam/dev/mysql/root-password"
secret = Path("secrets/mysql-root-password").read_text().rstrip("\n")
if not re.fullmatch(r"[0-9a-f]{64}", secret):
    raise SystemExit("Existing root credential is missing or invalid; migration stopped.")
base = ["aws", "--region", "ap-southeast-2", "ssm"]

def read_parameter():
    return subprocess.run(base + [
        "get-parameter", "--name", name, "--with-decryption", "--output", "json"
    ], capture_output=True, text=True)

def assert_matches(result):
    if result.returncode:
        raise SystemExit("Parameter retrieval failed; no secret printed.")
    parameter = json.loads(result.stdout)["Parameter"]
    if parameter["Type"] != "SecureString" or parameter["Value"] != secret:
        raise SystemExit("Existing parameter differs; it has NOT been overwritten.")
    return parameter["Version"]

result = read_parameter()
if result.returncode == 0:
    version = assert_matches(result)
elif "ParameterNotFound" in result.stderr:
    request = {
        "Name": name,
        "Description": "Jobdam Dev MySQL root credential; imported without changing MySQL password",
        "Value": secret,
        "Type": "SecureString",
        "KeyId": "alias/aws/ssm",
        "Tier": "Standard",
        "Overwrite": False,
    }
    descriptor, filename = tempfile.mkstemp(prefix=".parameter-import-", dir="secrets")
    try:
        with os.fdopen(descriptor, "w") as handle:
            json.dump(request, handle)
        uploaded = subprocess.run(base + [
            "put-parameter", "--cli-input-json", "file://" + os.path.abspath(filename),
            "--output", "json"
        ], capture_output=True, text=True)
        if uploaded.returncode:
            raise SystemExit("Parameter creation failed; no secret printed.")
    finally:
        os.unlink(filename)
    version = assert_matches(read_parameter())
else:
    raise SystemExit("Cannot check Parameter Store; migration stopped.")

print(f"Verified SecureString {name}, version {version}, equals the existing credential.")
print("MySQL password and original runtime file were not changed.")
PY
