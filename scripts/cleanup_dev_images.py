"""Track and remove unused Jobdam images while the caller holds the deployment lock."""

import argparse
import json
from pathlib import Path
import subprocess


REGISTRY = "578631215504.dkr.ecr.ap-southeast-2.amazonaws.com"
REPOSITORIES = {"mysql", "nginx", "certbot/certbot"} | {
    f"{REGISTRY}/jobdam-{name}" for name in ("fe", "be", "recommendation")
}
STATE = Path(".managed-image-ids")
IMAGE_FORMAT = '{"id":{{json .Id}},"tags":{{json .RepoTags}},"digests":{{json .RepoDigests}}}'


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True).splitlines()


def repository(ref):
    name = ref.partition("@")[0]
    if name.rfind(":") > name.rfind("/"):
        name = name.rsplit(":", 1)[0]
    return name.removeprefix("docker.io/").removeprefix("library/")


def inventory():
    ids = sorted(set(docker("image", "ls", "--quiet", "--no-trunc")))
    if not ids:
        return {}
    rows = docker("image", "inspect", "--format", IMAGE_FORMAT, *ids)
    return {img["id"]: img for img in map(json.loads, rows)}


def repos(img):
    return {repository(ref) for ref in (img["tags"] or []) + (img["digests"] or [])}


def managed_ids(images, tracked):
    # Once a mutable tag moves, Docker may have no repository name for its old ID.
    managed = set()
    for key, img in images.items():
        names = repos(img)
        if (names or key in tracked) and names <= REPOSITORIES:
            managed.add(key)
    return managed


def protected_ids(images, certbot):
    configured = docker("compose", "-p", "jobdam-dev", "-f", "compose.dev.yaml", "config", "--images")
    if not configured:
        raise RuntimeError("Cannot determine configured images")
    keep = set(docker("image", "inspect", "--format", "{{.Id}}", *configured))
    containers = docker("container", "ls", "--all", "--quiet")
    if containers:
        keep.update(docker("container", "inspect", "--format", "{{.Image}}", *containers))
    # Certbot exits after renewal. Keep its pinned digest even without a container.
    certbot_ids = {
        key for key, img in images.items()
        if any(ref.removeprefix("docker.io/") == certbot for ref in img["digests"] or [])
    }
    if not certbot_ids:
        # A newly configured digest may only be downloaded at the next renewal.
        certbot_ids = {key for key, img in images.items() if "certbot/certbot" in repos(img)}
    return keep | certbot_ids


def maintain(mode, certbot):
    images = inventory()
    tracked = set(STATE.read_text().splitlines()) if STATE.exists() else set()
    managed = managed_ids(images, tracked)
    pending = STATE.with_suffix(".tmp")
    pending.write_text("".join(key + "\n" for key in sorted(managed)))
    pending.replace(STATE)
    if mode == "record":
        return

    for key in sorted(managed - protected_ids(images, certbot)):
        img = images[key]
        # Remove by reference without force. The last tag also releases its digest.
        refs = img["tags"] or img["digests"] or [key]
        for ref in refs:
            subprocess.run(["docker", "image", "rm", ref], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["record", "clean"])
    parser.add_argument("certbot")
    args = parser.parse_args()
    maintain(args.mode, args.certbot)
