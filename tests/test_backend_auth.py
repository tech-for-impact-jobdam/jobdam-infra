import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "backend_auth", Path(__file__).resolve().parents[1] / "scripts/render-backend-auth.py"
)
auth = importlib.util.module_from_spec(spec)
spec.loader.exec_module(auth)


class BackendAuthTest(unittest.TestCase):
    def test_validates_all_parameters_before_publishing_and_handles_rotation(self):
        values = {
            "/jobdam/dev/auth/otp-key": "a" * 64,
            "/jobdam/dev/auth/replay-key": "b" * 64,
            "/jobdam/dev/solapi/api-key": "test-key",
            "/jobdam/dev/solapi/api-secret": "test-secret",
            "/jobdam/dev/solapi/sender": " 01000000000\r\n",
            "/jobdam/dev/openai/api-key": "openai-test-key",
        }

        def sync(directory):
            result = subprocess.CompletedProcess([], 0, json.dumps({
                "Parameters": [{"Name": k, "Value": v} for k, v in values.items()]
            }))
            with patch.object(auth.subprocess, "run", return_value=result):
                auth.sync(directory)

        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "secrets"
            sync(directory)
            sender = directory / "solapi-sender.env"
            self.assertEqual(sender.read_text(), "SOLAPI_SENDER=01000000000\n")
            key = directory / "backend-auth/api-key"
            # The OpenAI key gets its own file instead of overwriting SOLAPI's api-key.
            openai = directory / "backend-auth/openai-api-key"
            self.assertEqual(key.read_text(), "test-key\n")
            self.assertEqual(openai.read_text(), "openai-test-key\n")
            values["/jobdam/dev/solapi/api-key"] = "updated"
            del values["/jobdam/dev/auth/otp-key"]
            with self.assertRaises(ValueError):
                sync(directory)
            self.assertEqual(key.read_text(), "test-key\n")
            values["/jobdam/dev/auth/otp-key"] = "a" * 64
            sync(directory)
            self.assertEqual(key.read_text(), "updated\n")
            # A missing OpenAI key stops publishing and keeps the previous file.
            del values["/jobdam/dev/openai/api-key"]
            with self.assertRaises(ValueError):
                sync(directory)
            self.assertEqual(openai.read_text(), "openai-test-key\n")
