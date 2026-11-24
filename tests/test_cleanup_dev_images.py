import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import cleanup_dev_images as cleanup


def image(*tags, digests=()):
    return {"tags": list(tags), "digests": list(digests)}


class CleanupTests(unittest.TestCase):
    def test_record_then_clean_after_retag(self):
        pin = "certbot/certbot@sha256:current"
        images = {
            "active": image("mysql:8"),
            "stopped": image("nginx:previous"),
            "pinned": image(digests=["docker.io/" + pin]),
            "old-certbot": image(digests=["certbot/certbot@sha256:old"]),
            "previous": image("nginx:stable-alpine"),
            "old-fe": image(cleanup.REGISTRY + "/jobdam-fe:old"),
            "unknown": image(),
            "other-registry": image(digests=["mysql:5000/unrelated@sha256:old"]),
            "shared": image("mysql:old", "other/team:backup"),
        }
        def docker(*args):
            return {
                ("compose", "-p", "jobdam-dev", "-f", "compose.dev.yaml", "config", "--images"): ["mysql:8", "nginx:stable-alpine"],
                ("image", "inspect", "--format", "{{.Id}}", "mysql:8", "nginx:stable-alpine"): ["active", "new"],
                ("container", "ls", "--all", "--quiet"): ["stopped-container"],
                ("container", "inspect", "--format", "{{.Image}}", "stopped-container"): ["stopped"],
            }[args]

        with tempfile.TemporaryDirectory() as tmp, patch.object(cleanup, "STATE", Path(tmp) / "ids"), \
             patch.object(cleanup, "inventory", return_value=images), patch.object(cleanup, "docker", docker), \
             patch.object(cleanup.subprocess, "run") as remove:
            cleanup.maintain("record", pin)
            remove.assert_not_called()
            images["previous"] = image()
            images["new"] = image("nginx:stable-alpine")
            cleanup.maintain("clean", pin)
            self.assertCountEqual(
                [call.args[0] for call in remove.call_args_list],
                [["docker", "image", "rm", ref] for ref in
                 ("previous", cleanup.REGISTRY + "/jobdam-fe:old", "certbot/certbot@sha256:old")],
            )

    def test_certbot_upgrade_before_first_renewal(self):
        images = {"previous": image(digests=["certbot/certbot@sha256:old"])}
        with patch.object(cleanup, "docker", side_effect=[["mysql:8"], ["db"], []]):
            self.assertEqual(cleanup.protected_ids(images, "certbot/certbot@sha256:new"), {"db", "previous"})
