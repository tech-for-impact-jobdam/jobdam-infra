#!/usr/bin/env bash
# Source after changing to /opt/jobdam and acquiring .deploy-fe.lock.
compose=(docker compose -p jobdam-dev -f compose.dev.yaml)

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

load_images() {
    local key value container service
    FE_IMAGE= BE_IMAGE=
    if [[ -f .images.env ]]; then
        while IFS='=' read -r key value; do
            case "$key" in
                FE_IMAGE) FE_IMAGE=$value ;;
                BE_IMAGE) BE_IMAGE=$value ;;
                *) echo "Invalid image state key" >&2; return 1 ;;
            esac
        done < .images.env
    fi
    for service in frontend backend; do
        container=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev \
            --filter label=com.docker.compose.service="$service")
        if [[ -n "$container" ]]; then
            value=$(docker inspect --format '{{.Config.Image}}' "$container")
            [[ "$(docker image inspect --format '{{.Id}}' "$value")" == \
                "$(docker inspect --format '{{.Image}}' "$container")" ]] || return 1
            if [[ "$service" == frontend ]]; then FE_IMAGE=$value; else BE_IMAGE=$value; fi
        fi
    done
    validate_image fe "$FE_IMAGE" && validate_image be "$BE_IMAGE" || {
        echo "Valid FE_IMAGE and BE_IMAGE are required in .images.env or running containers" >&2
        return 1
    }
    export FE_IMAGE BE_IMAGE
}

save_images() {
    local state
    state=$(mktemp .images.env.XXXXXX)
    printf 'FE_IMAGE=%s\nBE_IMAGE=%s\n' "$FE_IMAGE" "$BE_IMAGE" > "$state"
    chmod 600 "$state"
    mv "$state" .images.env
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
    '
}
