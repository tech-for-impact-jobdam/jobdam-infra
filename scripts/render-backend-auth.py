#!/usr/bin/env python3
"""Materialize dev BE credentials from SSM without printing any values."""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile


PARAMETERS = {
    "/jobdam/dev/auth/otp-key": r"[0-9a-fA-F]{64}",
    "/jobdam/dev/auth/replay-key": r"[0-9a-fA-F]{64}",
    "/jobdam/dev/solapi/api-key": r"[^\s\x00]+",
    "/jobdam/dev/solapi/api-secret": r"[^\s\x00]+",
    "/jobdam/dev/solapi/sender": r"[0-9]+",
    "/jobdam/dev/openai/api-key": r"[^\s\x00]+",
    "/jobdam/dev/clova/ocr-secret": r"[^\s\x00]+",
    "/jobdam/dev/clova/ocr-invoke-url": r"https://[^\s\x00]+",
}
# Files are named after the last path segment unless overridden here.
# SOLAPI and OpenAI parameters both end in "api-key"; CLOVA files get a prefix too.
FILE_NAMES = {
    "/jobdam/dev/openai/api-key": "openai-api-key",
    "/jobdam/dev/clova/ocr-secret": "clova-ocr-secret",
    "/jobdam/dev/clova/ocr-invoke-url": "clova-ocr-invoke-url",
}


def write_file(path, content, mode):
    if path.exists() and path.read_text() == content:
        path.chmod(mode)
        return
    fd, pending = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(content)
        os.chmod(pending, mode)
        os.replace(pending, path)
    finally:
        Path(pending).unlink(missing_ok=True)


def sync(directory=Path("secrets")):
    result = subprocess.run([
        "aws", "ssm", "get-parameters", "--region", "ap-southeast-2",
        "--with-decryption", "--output", "json", "--names", *PARAMETERS,
    ], capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError("Cannot read dev auth parameters with the EC2 role.")
    values = {p["Name"]: p["Value"] for p in json.loads(result.stdout)["Parameters"]}
    sender = "/jobdam/dev/solapi/sender"
    values[sender] = values.get(sender, "").strip()
    for name, pattern in PARAMETERS.items():
        if not re.fullmatch(pattern, values.get(name, "")):
            raise ValueError(f"Missing or invalid parameter: {name}")

    # Only the subdirectory is mounted in backend. The host parent is root-only;
    # the non-root node process needs traversal and read access inside the mount.
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory.chmod(0o700)
    auth = directory / "backend-auth"
    auth.mkdir(exist_ok=True)
    auth.chmod(0o755)
    for name in PARAMETERS:
        if name.endswith("/sender"):
            write_file(directory / "solapi-sender.env", f"SOLAPI_SENDER={values[name]}\n", 0o600)
        else:
            file_name = FILE_NAMES.get(name, name.rsplit("/", 1)[1])
            write_file(auth / file_name, values[name] + "\n", 0o444)


if __name__ == "__main__":
    sync()
