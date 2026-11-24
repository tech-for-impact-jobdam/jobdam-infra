#!/usr/bin/env bash
# Source after changing to /opt/jobdam and acquiring .deploy-fe.lock.
compose=(docker compose -p jobdam-dev -f compose.dev.yaml)

validate_be_url() {
    BE_BASE_URL="$1" python3 - <<'PY'
import os, re, sys
from urllib.parse import urlsplit
value = os.environ["BE_BASE_URL"]
try:
    url = urlsplit(value)
    valid = (
        bool(value) and not re.search(r"[\s\\]", value)
        and url.scheme in ("http", "https") and bool(url.hostname)
        and not url.username and not url.password and not url.query and not url.fragment
        and (url.port is None or 1 <= url.port <= 65535)
        and re.fullmatch(r"[A-Za-z0-9.:-]+", url.hostname)
        and re.fullmatch(r"[A-Za-z0-9/._~%-]*", url.path)
    )
except ValueError:
    valid = False
sys.exit(0 if valid else 1)
PY
}

load_frontend_env() {
    local key value container
    BE_BASE_URL=
    if [[ -f .frontend.env ]]; then
        while IFS='=' read -r key value; do
            if [[ "$key" != BE_BASE_URL || -n "$BE_BASE_URL" ]]; then
                echo "Invalid frontend runtime configuration" >&2
                return 1
            fi
            BE_BASE_URL=$value
        done < .frontend.env
    else
        # One-time migration from the existing running frontend; no hardcoded URL.
        container=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev \
            --filter label=com.docker.compose.service=frontend) || return 1
        [[ -n "$container" ]] || { echo "Frontend runtime configuration is required" >&2; return 1; }
        BE_BASE_URL=$(docker exec "$container" node -p 'process.env.BE_BASE_URL || ""') || return 1
    fi
    validate_be_url "$BE_BASE_URL" || { echo "Invalid BE_BASE_URL" >&2; return 1; }
    export BE_BASE_URL
}

save_frontend_env() {
    local state
    state=$(mktemp .frontend.env.XXXXXX)
    printf 'BE_BASE_URL=%s\n' "$BE_BASE_URL" > "$state"
    chmod 600 "$state"
    mv "$state" .frontend.env
}

sync_mysql_root_secret() (
    # Subshell keeps tracing disabled and temporary files isolated from callers.
    set +x
    set -euo pipefail
    umask 077
    install -d -m 700 secrets || exit 1
    local pending container
    pending=$(mktemp secrets/.mysql-root-password.XXXXXX) || exit 1
    trap 'rm -f -- "$pending"' EXIT
    if ! aws ssm get-parameter --region ap-southeast-2 \
        --name /jobdam/dev/mysql/root-password --with-decryption \
        --query "Parameter.Type == 'SecureString' && Parameter.Value || ''" \
        --output text > "$pending"; then
        echo "Cannot retrieve MySQL root SecureString; deployment stopped." >&2
        exit 1
    fi
    if [[ "$(wc -c < "$pending")" -ne 65 ]] || ! LC_ALL=C grep -Eq '^[0-9a-f]{64}$' "$pending"; then
        echo "Invalid MySQL root SecureString; deployment stopped." >&2
        exit 1
    fi
    if [[ -e secrets/mysql-root-password ]] && ! cmp -s "$pending" secrets/mysql-root-password; then
        echo "Parameter Store and local MySQL root secret differ. Explicit password rotation is required." >&2
        exit 1
    fi
    container=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev \
        --filter label=com.docker.compose.service=db) || exit 1
    if [[ -n "$container" ]]; then
        # Password travels over stdin, never argv or a printed environment value.
        if ! docker exec -i "$container" sh -c \
            'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysql --protocol=SOCKET -u root --connect-timeout=3 -Nse "SELECT 1"' \
            < "$pending" > /dev/null; then
            echo "MySQL rejected the stored root credential; deployment stopped." >&2
            exit 1
        fi
    fi
    if [[ ! -e secrets/mysql-root-password ]]; then
        chmod 444 "$pending" || exit 1
        mv "$pending" secrets/mysql-root-password || exit 1
    fi
    # Keep the inode when the file already exists: running bind mounts use it.
    chmod 444 secrets/mysql-root-password || exit 1
    echo "MySQL root credential loaded from Parameter Store and verified."
)

validate_image() {
    local service=$1 image=$2
    [[ "$image" =~ ^578631215504\.dkr\.ecr\.ap-southeast-2\.amazonaws\.com/jobdam-${service}:[0-9a-f]{40}$ ]]
}

cleanup_service_images() {
    local service=$1 current=$2 candidates referenced image status=0
    validate_image "$service" "$current" || return 1
    candidates=$(docker image ls "${current%:*}" --format '{{.Repository}}:{{.Tag}}') || return 1
    referenced=$(docker container ls -a --format '{{.Image}}') || return 1
    while IFS= read -r image; do
        validate_image "$service" "$image" || continue
        [[ "$image" != "$current" ]] || continue
        grep -Fxq -- "$image" <<< "$referenced" && continue
        if ! docker image rm "$image"; then
            echo "Deployment verified, but cleanup failed for $image" >&2
            status=1
        fi
    done <<< "$candidates"
    return "$status"
}

load_images() {
    local key value container service
    FE_IMAGE= BE_IMAGE=
    # Only the initial infra rollout supplies this value; later deployments read state.
    RECOMMENDATION_IMAGE=${RECOMMENDATION_IMAGE:-}
    if [[ -f .images.env ]]; then
        while IFS='=' read -r key value; do
            case "$key" in
                FE_IMAGE) FE_IMAGE=$value ;;
                BE_IMAGE) BE_IMAGE=$value ;;
                RECOMMENDATION_IMAGE) RECOMMENDATION_IMAGE=$value ;;
                *) echo "Invalid image state key" >&2; return 1 ;;
            esac
        done < .images.env
    fi
    for service in frontend backend recommendation; do
        container=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev \
            --filter label=com.docker.compose.service="$service")
        if [[ -n "$container" ]]; then
            value=$(docker inspect --format '{{.Config.Image}}' "$container")
            [[ "$(docker image inspect --format '{{.Id}}' "$value")" == \
                "$(docker inspect --format '{{.Image}}' "$container")" ]] || return 1
            case "$service" in
                frontend) FE_IMAGE=$value ;;
                backend) BE_IMAGE=$value ;;
                recommendation) RECOMMENDATION_IMAGE=$value ;;
            esac
        fi
    done
    validate_image fe "$FE_IMAGE" && validate_image be "$BE_IMAGE" || {
        echo "Valid FE_IMAGE and BE_IMAGE are required in .images.env or running containers" >&2
        return 1
    }
    if [[ -n "$RECOMMENDATION_IMAGE" ]]; then
        validate_image recommendation "$RECOMMENDATION_IMAGE" || {
            echo "Invalid recommendation image" >&2; return 1;
        }
    fi
    export FE_IMAGE BE_IMAGE RECOMMENDATION_IMAGE
    load_frontend_env
}

save_images() {
    local state
    state=$(mktemp .images.env.XXXXXX)
    printf 'FE_IMAGE=%s\nBE_IMAGE=%s\n' "$FE_IMAGE" "$BE_IMAGE" > "$state"
    if [[ -n "${RECOMMENDATION_IMAGE:-}" ]]; then
        printf 'RECOMMENDATION_IMAGE=%s\n' "$RECOMMENDATION_IMAGE" >> "$state"
    fi
    chmod 600 "$state"
    mv "$state" .images.env
    save_frontend_env
}

ecr_login() {
    local registry=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com
    aws ecr get-login-password --region ap-southeast-2 |
        docker login --username AWS --password-stdin "$registry"
}

verify_frontend() {
    local attempt
    for attempt in {1..30}; do
        if [[ "$(curl --silent --max-time 3 --resolve jobdam-dev.duckdns.org:443:127.0.0.1 \
            --output /dev/null --write-out '%{http_code}' https://jobdam-dev.duckdns.org/)" == 200 ]]; then
            return 0
        fi
        sleep 2
    done
    return 1
}

verify_internal() {
    "${compose[@]}" exec -T frontend node -e '
      fetch(process.env.BE_BASE_URL + "/health", {signal: AbortSignal.timeout(5000)})
        .then(async r => {
          const body = await r.json();
          if (r.status !== 200 || body.status !== "ok" || body.service !== "jobdam-be") process.exit(1);
          console.log("FE -> BE HTTP verified:", JSON.stringify(body));
        }).catch(e => {console.error(e.message); process.exit(1)});
    ' &&
    "${compose[@]}" exec -T backend node --input-type=module -e '
      import net from "node:net";
      const socket = net.createConnection({host: process.env.DB_HOST, port: Number(process.env.DB_PORT)});
      const timer = setTimeout(() => {socket.destroy(); process.exit(1)}, 5000);
      socket.once("connect", () => {
        clearTimeout(timer);
        socket.destroy();
        console.log("BE -> MySQL TCP verified (no app credentials or DB queries).");
      });
      socket.on("error", e => {console.error(e.message); process.exit(1)});
    ' &&
    verify_recommendation
}

verify_recommendation() {
    "${compose[@]}" exec -T backend node -e '
      fetch(process.env.RECOMMENDATION_BASE_URL + "/health", {signal: AbortSignal.timeout(5000)})
        .then(async r => {
          const body = await r.json();
          if (r.status !== 200 || body.status !== "ok" || body.service !== "jobdam-recommendation") process.exit(1);
          console.log("BE -> recommendation internal HTTP verified:", JSON.stringify(body));
        }).catch(() => process.exit(1));
    '
}

verify_backend_recommendation() {
    "${compose[@]}" exec -T backend node -e '
      fetch("http://127.0.0.1:4000/api/health/recommendation", {signal: AbortSignal.timeout(8000)})
        .then(async r => {
          const body = await r.json();
          if (r.status !== 200 || body.status !== "ok" || body.service !== "jobdam-be" || body.recommendation !== "ok") process.exit(1);
          console.log("BE recommendation health API verified:", JSON.stringify(body));
        }).catch(() => process.exit(1));
    '
}
