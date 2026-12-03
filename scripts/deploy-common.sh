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

# App DB accounts (jobdam_app, jobdam_migrator) are created once by
# scripts/bootstrap-mysql-app-accounts.sh. Until then both Parameters are absent
# and deployments keep the previous behaviour: no DB variables, no migration.
app_db_configured() {
    [[ -f secrets/mysql-app-password && -f secrets/mysql-migrator-password ]]
}

# select_compose <array name> [directory]: base stack, plus compose.dev-db.yaml
# (backend DB credentials and the one-off migrate service) once the app account
# copies exist. Keeping them in an override means the base file never refers to
# secret files that do not exist yet.
select_compose() {
    local -n selected=$1
    local prefix=${2:+$2/}
    selected=(docker compose -p jobdam-dev -f "${prefix}compose.dev.yaml")
    if app_db_configured; then
        selected+=(-f "${prefix}compose.dev-db.yaml")
    fi
}

sync_mysql_app_secrets() (
    # Same rules as the root secret: Parameter Store is the source, an existing
    # copy is never overwritten, and DB authentication is checked when possible.
    set +x
    set -euo pipefail
    umask 077
    install -d -m 700 secrets || exit 1
    local work account missing=() container
    local accounts=(app migrator)
    work=$(mktemp -d secrets/.mysql-app.XXXXXX) || exit 1
    trap 'rm -rf -- "$work"' EXIT
    for account in "${accounts[@]}"; do
        if aws ssm get-parameter --region ap-southeast-2 \
            --name "/jobdam/dev/mysql/$account-password" --with-decryption \
            --query "Parameter.Type == 'SecureString' && Parameter.Value || ''" \
            --output text > "$work/$account" 2> "$work/error"; then
            continue
        fi
        if grep -q ParameterNotFound "$work/error"; then
            missing+=("$account")
            rm -f -- "$work/$account"
        else
            echo "Cannot retrieve MySQL $account SecureString; deployment stopped." >&2
            exit 1
        fi
    done
    if (( ${#missing[@]} == ${#accounts[@]} )); then
        if [[ -e secrets/mysql-app-password || -e secrets/mysql-migrator-password ]]; then
            echo "MySQL app Parameters are missing but local copies exist; deployment stopped." >&2
            exit 1
        fi
        echo "WARNING: App DB accounts are not configured (run bootstrap-mysql-app-accounts.sh once)." \
            "Backend runs without DB credentials and migrations are skipped." >&2
        exit 0
    fi
    if (( ${#missing[@]} > 0 )); then
        echo "MySQL ${missing[*]} Parameter is missing while the other exists; deployment stopped." >&2
        exit 1
    fi
    for account in "${accounts[@]}"; do
        if [[ "$(wc -c < "$work/$account")" -ne 65 ]] || ! LC_ALL=C grep -Eq '^[0-9a-f]{64}$' "$work/$account"; then
            echo "Invalid MySQL $account SecureString; deployment stopped." >&2
            exit 1
        fi
        if [[ -e "secrets/mysql-$account-password" ]] && ! cmp -s "$work/$account" "secrets/mysql-$account-password"; then
            echo "Parameter Store and local MySQL $account secret differ. Explicit password rotation is required." >&2
            exit 1
        fi
    done
    container=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev \
        --filter label=com.docker.compose.service=db) || exit 1
    if [[ -n "$container" ]]; then
        for account in "${accounts[@]}"; do
            # '%' accounts also match 127.0.0.1 inside the DB container.
            # Password travels over stdin; only the account name is an argument.
            if ! docker exec -i "$container" sh -c \
                'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysql --protocol=TCP -h 127.0.0.1 -u "$1" --connect-timeout=3 -Nse "SELECT 1" jobdam' \
                sh "jobdam_$account" < "$work/$account" > /dev/null; then
                echo "MySQL rejected the stored jobdam_$account credential; deployment stopped." >&2
                exit 1
            fi
        done
    fi
    # Install only after both values passed every check.
    for account in "${accounts[@]}"; do
        if [[ ! -e "secrets/mysql-$account-password" ]]; then
            chmod 444 "$work/$account" || exit 1
            mv "$work/$account" "secrets/mysql-$account-password" || exit 1
        fi
        # 0444 like the root copy: Compose file secrets are plain bind mounts that
        # keep host ownership, and backend/migrate run as the image's non-root
        # `node` user. Host users cannot reach the file: secrets/ itself is 0700.
        chmod 444 "secrets/mysql-$account-password" || exit 1
    done
    echo "MySQL app and migrator credentials loaded from Parameter Store and verified."
)

sync_provider_secrets() {
    set +x
    python3 scripts/render-provider-secrets.py --service "${1:-all}"
}

# backup_app_db <label>: root mysqldump of the jobdam DB before a migration.
# Prints the backup path on stdout; keeps the newest 10 backups.
backup_app_db() (
    set +x
    set -euo pipefail
    umask 077
    local label=$1 available target pending old
    install -d -m 700 backups || exit 1
    available=$(df --output=avail -k backups | tail -n 1 | tr -d ' ')
    if (( available < 524288 )); then
        echo "Less than 512 MiB free for the DB backup; deployment stopped before migration." >&2
        exit 1
    fi
    target="backups/jobdam-$(date -u +%Y%m%dT%H%M%SZ)-$label.sql"
    pending=$(mktemp backups/.jobdam-backup.XXXXXX) || exit 1
    trap 'rm -f -- "$pending"' EXIT
    # Root password on stdin only; --databases adds CREATE DATABASE/USE for restore.
    if ! "${compose[@]}" exec -T db sh -c \
        'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysqldump --protocol=SOCKET -u root --single-transaction --routines --triggers --databases jobdam' \
        < secrets/mysql-root-password > "$pending"; then
        echo "MySQL backup failed; deployment stopped before migration." >&2
        exit 1
    fi
    if [[ ! -s "$pending" ]]; then
        echo "MySQL backup is empty; deployment stopped before migration." >&2
        exit 1
    fi
    chmod 600 "$pending" || exit 1
    mv "$pending" "$target" || exit 1
    # Names start with a UTC timestamp, so reverse name order is newest first.
    while IFS= read -r old; do
        rm -f -- "$old"
    done < <(find backups -maxdepth 1 -name 'jobdam-*.sql' -type f | sort -r | tail -n +11)
    printf '%s\n' "$target"
)

validate_image() {
    local service=$1 image=$2
    [[ "$image" =~ ^578631215504\.dkr\.ecr\.ap-southeast-2\.amazonaws\.com/jobdam-${service}:[0-9a-f]{40}$ ]]
}

maintain_dev_images() {
    local directory certbot_image
    directory=$(dirname "${BASH_SOURCE[0]}")
    source "$directory/tls-common.sh"
    python3 "$directory/cleanup_dev_images.py" "$1" "$certbot_image"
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

verify_backend_db() {
    "${compose[@]}" exec -T backend node -e '
      fetch("http://127.0.0.1:4000/api/health/db", {signal: AbortSignal.timeout(8000)})
        .then(async r => {
          const body = await r.json();
          if (r.status !== 200 || body.status !== "ok" || body.service !== "jobdam-be" || body.db !== "ok") process.exit(1);
          console.log("BE DB health API verified with the app account:", JSON.stringify(body));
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

ensure_evidence_dir() {
    # BE runs as node (uid 1000) and keeps evidence photos here across redeploys.
    install -d -m 700 -o 1000 -g 1000 evidence
}
