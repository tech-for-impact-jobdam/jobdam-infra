#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec 9>.deploy-fe.lock
flock -w 60 9

export FE_IMAGE="${1:?Pass the ECR frontend image address}"
if [[ ! "$FE_IMAGE" =~ ^[0-9]{12}\.dkr\.ecr\.ap-southeast-2\.amazonaws\.com/jobdam-fe:[0-9a-f]{40}$ ]]; then
    echo "Invalid frontend image address" >&2
    exit 1
fi

registry="${FE_IMAGE%%/*}"
aws ecr get-login-password --region ap-southeast-2 |
    docker login --username AWS --password-stdin "$registry"
trap 'docker logout "$registry" >/dev/null 2>&1 || true' EXIT

docker compose -p jobdam-dev -f compose.dev.yaml pull frontend
docker compose -p jobdam-dev -f compose.dev.yaml up -d frontend nginx

for attempt in {1..30}; do
    if curl --fail --silent --max-time 3 --output /dev/null http://127.0.0.1/; then
        echo "Frontend responded through Nginx."
        exit 0
    fi
    sleep 2
done

docker compose -p jobdam-dev -f compose.dev.yaml ps
echo "Frontend did not respond through Nginx." >&2
exit 1
