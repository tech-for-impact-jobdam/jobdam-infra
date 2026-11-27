import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "api_secret", Path(__file__).resolve().parents[1] / "scripts/render-api-secret.py"
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ApiSecretTest(unittest.TestCase):
    def response(self, value="a" * 64, kind="SecureString", code=0):
        return subprocess.CompletedProcess([], code, json.dumps({
            "Parameter": {"Type": kind, "Value": value}
        }), "")

    def test_render_and_repeated_fetch(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "secrets"
            with patch.object(module.subprocess, "run", return_value=self.response()):
                module.sync_secret(directory)
                module.sync_secret(directory)
            self.assertEqual((directory / "dev-api-key").read_text(), "a" * 64 + "\n")
            self.assertEqual((directory / "dev-api-key.sha256").read_text(), hashlib.sha256(b"a" * 64).hexdigest() + "\n")
            self.assertEqual((directory / "nginx/dev-api-key.map").read_text(), '"~^' + "a" * 64 + '$" 1;\n')

    def test_failure_cannot_replace_live_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "secrets"
            with patch.object(module.subprocess, "run", return_value=self.response()):
                module.sync_secret(directory)
            for result in [self.response(code=1), self.response(kind="String"),
                           self.response(value='"; return 200; #'), self.response(value="b" * 64)]:
                with patch.object(module.subprocess, "run", return_value=result):
                    with self.assertRaises(RuntimeError):
                        module.sync_secret(directory)
                self.assertEqual((directory / "dev-api-key").read_text(), "a" * 64 + "\n")
                self.assertEqual((directory / "nginx/dev-api-key.map").read_text(), '"~^' + "a" * 64 + '$" 1;\n')
            self.assertFalse(list(directory.rglob(".pending-*")))
