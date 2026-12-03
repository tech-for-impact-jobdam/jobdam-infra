import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    "provider_secrets",
    Path(__file__).resolve().parents[1] / "scripts/render-provider-secrets.py",
)
provider = importlib.util.module_from_spec(spec)
spec.loader.exec_module(provider)


class ProviderSecretsTest(unittest.TestCase):
    def test_renders_service_specific_files_without_printing_values(self):
        values = {
            name: f"value-{index}-secret"
            for index, name in enumerate(
                [*provider.BACKEND_PARAMETERS, *provider.RECOMMENDATION_PARAMETERS],
                start=1,
            )
        }
        values["/jobdam/dev/provider/commute-cache-hash-salt"] = "s" * 32
        result = subprocess.CompletedProcess(
            [],
            0,
            json.dumps(
                {
                    "Parameters": [
                        {"Name": name, "Type": "SecureString", "Value": value}
                        for name, value in values.items()
                    ]
                }
            ),
            "",
        )

        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(provider.subprocess, "run", return_value=result):
                provider.sync(Path(tmp))

            backend = (Path(tmp) / "backend-provider.env").read_text()
            recommendation = (Path(tmp) / "recommendation-openai.env").read_text()
            self.assertIn("KAKAO_REST_API_KEY=value-1-secret", backend)
            self.assertIn("COMMUTE_CACHE_HASH_SALT=" + "s" * 32, backend)
            self.assertNotIn("OPENAI_EMBEDDING_MODEL", backend)
            self.assertIn("OPENAI_API_KEY=value-5-secret", recommendation)
            self.assertIn("OPENAI_EMBEDDING_MODEL=text-embedding-3-small", recommendation)

    def test_does_not_publish_when_a_parameter_is_missing(self):
        result = subprocess.CompletedProcess(
            [],
            0,
            json.dumps({"Parameters": [], "InvalidParameters": ["missing"]}),
            "",
        )
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(provider.subprocess, "run", return_value=result):
                with self.assertRaises(RuntimeError):
                    provider.sync(Path(tmp))
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_can_render_only_the_requested_service(self):
        name = next(iter(provider.RECOMMENDATION_PARAMETERS))
        result = subprocess.CompletedProcess(
            [],
            0,
            json.dumps(
                {"Parameters": [{"Name": name, "Type": "SecureString", "Value": "openai-key"}]}
            ),
            "",
        )
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(provider.subprocess, "run", return_value=result):
                provider.sync(Path(tmp), ("recommendation",))
            self.assertTrue((Path(tmp) / "recommendation-openai.env").exists())
            self.assertFalse((Path(tmp) / "backend-provider.env").exists())

