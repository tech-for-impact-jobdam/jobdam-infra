#!/usr/bin/env bash
set -euo pipefail

staged="${1:?Pass the staged configuration directory}"
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 60 9

compose=(docker compose -p jobdam-dev -f compose.dev.yaml)
frontend=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev \
    --filter label=com.docker.compose.service=frontend)
[[ -n "$frontend" ]] || { echo "No running frontend to preserve" >&2; exit 1; }
export FE_IMAGE
FE_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$frontend")
running_image=$(docker inspect --format '{{.Image}}' "$frontend")
[[ "$(docker image inspect --format '{{.Id}}' "$FE_IMAGE")" == "$running_image" ]] ||
    { echo "Frontend tag no longer points to the running image" >&2; exit 1; }

files=(compose.dev.yaml nginx/default.conf scripts/deploy-fe.sh)
backup=$(mktemp -d)
trap 'rm -rf -- "$backup"' EXIT
for file in "${files[@]}"; do
    cp --parents "$file" "$backup"
done

healthy() {
    for attempt in {1..20}; do
        if curl -fsS --max-time 3 -o /dev/null http://127.0.0.1/; then
            return 0
        fi
        sleep 2
    done
    return 1
}

apply() {
    "${compose[@]}" up -d --pull never frontend nginx &&
        "${compose[@]}" exec -T nginx nginx -t &&
        "${compose[@]}" exec -T nginx nginx -s reload &&
        healthy
}

bash -n "$staged/scripts/deploy-fe.sh"
staged_compose=(docker compose -p jobdam-dev -f "$staged/compose.dev.yaml")
"${staged_compose[@]}" config --quiet
"${staged_compose[@]}" run --rm --no-deps --pull never -T nginx nginx -t

copy_files() {
    local source=$1 file
    for file in "${files[@]}"; do
        cp "$source/$file" "$file" || return 1
    done
}

if copy_files "$staged" && apply; then
    echo "Infra applied. The existing frontend image was retained."
else
    echo "Infra verification failed. Restoring previous files." >&2
    if ! { copy_files "$backup" && apply; }; then
        echo "Rollback verification failed. The stack needs inspection." >&2
    fi
    exit 1
fi
