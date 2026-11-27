#!/usr/bin/env python3
"""Fetch the external Dev API key without emitting credentials."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

PARAMETER = "/jobdam/dev/nginx/api-key"


def atomic_write(path, value, mode=0o600):
    fd, temporary = tempfile.mkstemp(prefix=".pending-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(value)
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def sync_secret(directory=Path("secrets")):
    result = subprocess.run([
        "aws", "ssm", "get-parameter", "--region", "ap-southeast-2",
        "--name", PARAMETER, "--with-decryption", "--output", "json"
    ], capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError("Cannot retrieve Dev API key; deployment stopped.")
    parameter = json.loads(result.stdout)["Parameter"]
    value = parameter["Value"]
    if parameter["Type"] != "SecureString" or not re.fullmatch(r"[0-9a-f]{64}", value):
        raise RuntimeError("Invalid Dev API SecureString; deployment stopped.")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(directory, 0o700)
    key_file = directory / "dev-api-key"
    if key_file.exists() and key_file.read_text() != value + "\n":
        raise RuntimeError("Dev API key differs; explicit key rotation is required.")
    nginx_dir = directory / "nginx"
    nginx_dir.mkdir(mode=0o700, exist_ok=True)
    os.chmod(nginx_dir, 0o700)
    # Regex map entry is case-sensitive (literal nginx map keys are not).
    atomic_write(nginx_dir / "dev-api-key.map", f'"~^{value}$" 1;\n')
    if not key_file.exists():
        atomic_write(key_file, value + "\n")
    os.chmod(key_file, 0o600)
    # The non-root BE reads only the digest via a read-only Compose secret.
    atomic_write(directory / "dev-api-key.sha256", hashlib.sha256(value.encode()).hexdigest() + "\n", 0o444)


if __name__ == "__main__":
    try:
        sync_secret()
    except Exception:
        raise SystemExit("Dev API key retrieval/validation failed; deployment stopped.")
    print("Dev API SecureString loaded; private nginx map prepared.")
