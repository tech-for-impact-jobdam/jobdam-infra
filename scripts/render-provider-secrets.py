#!/usr/bin/env python3
"""Materialize provider credentials from SSM without printing secret values."""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import argparse
from pathlib import Path

REGION = "ap-southeast-2"

BACKEND_PARAMETERS = {
    "/jobdam/dev/provider/kakao-rest-api-key": ("KAKAO_REST_API_KEY", r"[^\s\x00]+"),
    "/jobdam/dev/provider/kakao-mobility-rest-api-key": (
        "KAKAO_MOBILITY_REST_API_KEY",
        r"[^\s\x00]+",
    ),
    "/jobdam/dev/provider/openrouteservice-api-key": (
        "OPENROUTESERVICE_API_KEY",
        r"[^\s\x00]+",
    ),
    "/jobdam/dev/provider/commute-cache-hash-salt": (
        "COMMUTE_CACHE_HASH_SALT",
        r"[^\s\x00]{16,}",
    ),
    "/jobdam/dev/provider/openai-be-api-key": ("OPENAI_API_KEY", r"[^\s\x00]+"),
}

RECOMMENDATION_PARAMETERS = {
    "/jobdam/dev/provider/openai-recommendation-api-key": (
        "OPENAI_API_KEY",
        r"[^\s\x00]+",
    ),
}

GROUPS = {
    "backend": BACKEND_PARAMETERS,
    "recommendation": RECOMMENDATION_PARAMETERS,
}


def fetch(names: list[str]) -> dict[str, dict[str, str]]:
    result = subprocess.run(
        [
            "aws",
            "ssm",
            "get-parameters",
            "--region",
            REGION,
            "--names",
            *names,
            "--with-decryption",
            "--output",
            "json",
        ],
        check=False,
        capture_output=True,
        text=True,
        env={**os.environ, "AWS_PAGER": ""},
    )
    if result.returncode != 0:
        raise RuntimeError("Cannot retrieve provider SecureStrings; deployment stopped.")
    payload = json.loads(result.stdout)
    invalid = set(payload.get("InvalidParameters", []))
    if invalid or len(payload.get("Parameters", [])) != len(names):
        raise RuntimeError("A required provider SecureString is missing; deployment stopped.")
    values = {}
    for parameter in payload["Parameters"]:
        if parameter.get("Type") != "SecureString":
            raise RuntimeError("A provider parameter is not a SecureString; deployment stopped.")
        values[parameter["Name"]] = parameter["Value"]
    return values


def write_env(path: Path, values: list[tuple[str, str]]) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            for name, value in values:
                output.write(f"{name}={value}\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        os.chmod(path, 0o600)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def sync(directory: Path = Path("secrets"), services: tuple[str, ...] = ("backend", "recommendation")) -> None:
    definitions = {
        parameter: definition
        for service in services
        for parameter, definition in GROUPS[service].items()
    }
    values = fetch(list(definitions))
    rendered: dict[str, str] = {}
    for parameter, (environment, pattern) in definitions.items():
        value = values[parameter].strip()
        if not re.fullmatch(pattern, value):
            raise RuntimeError(f"Invalid provider value for {environment}; deployment stopped.")
        rendered[parameter] = value

    if "backend" in services:
        write_env(
            directory / "backend-provider.env",
            [
                (environment, rendered[parameter])
                for parameter, (environment, _) in BACKEND_PARAMETERS.items()
            ],
        )
    if "recommendation" in services:
        write_env(
            directory / "recommendation-openai.env",
            [
                (environment, rendered[parameter])
                for parameter, (environment, _) in RECOMMENDATION_PARAMETERS.items()
            ]
            + [("OPENAI_EMBEDDING_MODEL", "text-embedding-3-small")],
        )
    print("Provider credentials loaded from Parameter Store into service-specific secret files.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--service",
        choices=["backend", "recommendation", "all"],
        default="all",
    )
    args = parser.parse_args()
    try:
        services = ("backend", "recommendation") if args.service == "all" else (args.service,)
        sync(services=services)
    except (OSError, RuntimeError, json.JSONDecodeError, KeyError) as error:
        raise SystemExit(str(error))
