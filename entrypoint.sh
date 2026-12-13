#!/bin/bash
# Entrypoint for the Pelican Panel FxA image.
#
# Starts MySQL and Redis, prepares the FxA databases and keys, then runs the
# Mozilla Accounts services (auth/OAuth, content, profile, profile worker/static)
# and nginx under supervisord. All persistent state is in /home/container.

set -Eeuo pipefail

log() { printf '[fxa-pelican] %s\n' "$*"; }
die() { log "ERROR: $*"; exit 1; }
gen_secret() { od -An -tx1 -N32 /dev/urandom | tr -d ' \n'; }

if ! getent passwd "$(id -u)" >/dev/null 2>&1; then
    if [ -w /etc/passwd ]; then
        echo "container:x:$(id -u):$(id -g)::/home/container:/bin/sh" >> /etc/passwd
    else
        log "WARNING: UID $(id -u) has no passwd entry and /etc/passwd is read-only."
        log "WARNING: MySQL may refuse to start; use UID 999 in Wings or rebuild the image."
    fi
fi

cd /home/container || die "cannot cd to /home/container"
mkdir -p fxa-keys fxa-config mysql redis fxa-profile-public nginx
chmod 700 fxa-keys fxa-config

# ---------------------------------------------------------------------------
# Secrets. Generated once, kept in the server volume.
# ---------------------------------------------------------------------------
SECRETS_FILE=/home/container/.fxa_secrets
if [ ! -s "$SECRETS_FILE" ]; then
    log "Generating FxA secrets in .fxa_secrets"
    (
        umask 077
        {
            printf 'FXA_MYSQL_PASSWORD=%s\n' "$(gen_secret)"
            printf 'FXA_OAUTH_SECRET=%s\n' "$(gen_secret)"
            printf 'FXA_AUTH_SECRET=%s\n' "$(gen_secret)"
            printf 'FXA_PROFILE_SECRET=%s\n' "$(gen_secret)"
            printf 'FXA_FLOW_ID_KEY=%s\n' "$(gen_secret)"
            printf 'FXA_SESSION_TOKEN_HANDLE_KEY=%s\n' "$(gen_secret)"
            printf 'FXA_CONTENT_SESSION_SECRET=%s\n' "$(gen_secret)"
        } > "$SECRETS_FILE"
    )
fi
chmod 600 "$SECRETS_FILE" 2>/dev/null || true

read_secret() { sed -n "s/^$1=//p" "$SECRETS_FILE" | head -n 1; }
for name in FXA_MYSQL_PASSWORD FXA_OAUTH_SECRET FXA_AUTH_SECRET FXA_PROFILE_SECRET \
            FXA_FLOW_ID_KEY FXA_SESSION_TOKEN_HANDLE_KEY FXA_CONTENT_SESSION_SECRET; do
    if [ -z "${!name:-}" ]; then
        printf -v "$name" '%s' "$(read_secret "$name")"
    fi
    [ -n "${!name:-}" ] || die "$name is empty"
    export "${name?}"
done

# ---------------------------------------------------------------------------
# Public addresses and SMTP. The user sets the base domain (example.com) and
# the Sync URL; the three accounts hosts follow the upstream defaults.
# ---------------------------------------------------------------------------
FXA_BASE_DOMAIN="${FXA_BASE_DOMAIN:-}"
FXA_BASE_DOMAIN="${FXA_BASE_DOMAIN#http://}"
FXA_BASE_DOMAIN="${FXA_BASE_DOMAIN#https://}"
FXA_BASE_DOMAIN="${FXA_BASE_DOMAIN%%/*}"
FXA_BASE_DOMAIN="${FXA_BASE_DOMAIN%.}"
[ -n "$FXA_BASE_DOMAIN" ] || die "FXA_BASE_DOMAIN is required, e.g. example.com"
case "$FXA_BASE_DOMAIN" in
    *[!A-Za-z0-9.-]*) die "FXA_BASE_DOMAIN must be a domain name, e.g. example.com" ;;
esac

SYNC_PUBLIC_URL="${SYNC_PUBLIC_URL:-}"
SYNC_PUBLIC_URL="${SYNC_PUBLIC_URL%/}"
case "$SYNC_PUBLIC_URL" in
    https://*) ;;
    *) die "SYNC_PUBLIC_URL must be the public https URL of your Sync server" ;;
esac

FXA_CONTENT_URL="https://accounts.${FXA_BASE_DOMAIN}"
FXA_AUTH_URL="https://api.accounts.${FXA_BASE_DOMAIN}"
FXA_PROFILE_URL="https://profile.accounts.${FXA_BASE_DOMAIN}"
FXA_EMAIL_DOMAIN="api.accounts.${FXA_BASE_DOMAIN}"

: "${SERVER_PORT:=8000}"
# Pairing (channelserver) WebSocket service. It is only reachable through
# nginx on the single public allocation, using the pairing.<domain> Host.
: "${PAIR_PORT:=8058}"
: "${PAIR_HOSTNAME:=0.0.0.0}"
: "${PAIR_HUMAN_LOGS:=true}"
: "${PAIR_TRUSTED_PROXY_LIST:=127.0.0.1,172.16.0.0/12,10.0.0.0/8,192.168.0.0/16}"
: "${FXA_SMTP_HOST:=}"
: "${FXA_SMTP_PORT:=587}"
: "${FXA_SMTP_USER:=}"
: "${FXA_SMTP_PASS:=}"
: "${FXA_SMTP_SECURE:=false}"
: "${FXA_SMTP_REQUIRE_TLS:=}"
: "${FXA_SMTP_INSECURE_AUTH:=}"
# When no From address is configured, use the authenticated SMTP user. Many
# mail servers reject a sender the authenticated account does not own.
if [ -z "${FXA_SMTP_SENDER:-}" ]; then
    if [ -n "${FXA_SMTP_USER:-}" ]; then
        FXA_SMTP_SENDER="$FXA_SMTP_USER"
    else
        FXA_SMTP_SENDER="Firefox Accounts <no-reply@${FXA_BASE_DOMAIN}>"
    fi
fi
[ -n "$FXA_SMTP_HOST" ] || die "FXA_SMTP_HOST is required: FxA sends sign-up and sign-in codes by email"

export FXA_BASE_DOMAIN FXA_CONTENT_URL FXA_AUTH_URL FXA_PROFILE_URL FXA_EMAIL_DOMAIN \
       SYNC_PUBLIC_URL SERVER_PORT \
       PAIR_PORT PAIR_HOSTNAME PAIR_HUMAN_LOGS PAIR_TRUSTED_PROXY_LIST \
       FXA_SMTP_HOST FXA_SMTP_PORT FXA_SMTP_USER FXA_SMTP_PASS FXA_SMTP_SECURE \
       FXA_SMTP_REQUIRE_TLS FXA_SMTP_SENDER FXA_SMTP_INSECURE_AUTH
export PAIR_STATSD_HOST=""
export PAIR_IP_REPUTATION_SERVER=""

# ---------------------------------------------------------------------------
# FxA service settings (the same values the upstream compose file uses).
# ---------------------------------------------------------------------------
export NODE_ENV=prod
export IP_ADDRESS=0.0.0.0
export PUBLIC_URL="$FXA_AUTH_URL"
export OAUTH_URL="$FXA_AUTH_URL"
export CONTENT_SERVER_URL="$FXA_CONTENT_URL"
export FXA_OPENID_ISSUER="$FXA_CONTENT_URL"
export ISSUER="$FXA_EMAIL_DOMAIN"
export PROFILE_SERVER_URL="http://127.0.0.1:1111"
export SYNC_TOKENSERVER_URL="$SYNC_PUBLIC_URL"
export CLIENT_ADDRESS_DEPTH=2
export FXA_EXPIRATION_ACCESS_TOKEN="${FXA_ACCESS_TOKEN_LIFETIME:-60 minutes}"
export LASTACCESSTIME_UPDATES_SAMPLE_RATE=1
export SERVICES_WITH_EMAIL_VERIFICATION="32aaeb6f1c21316a,98e6508e88680e1a"
export OAUTH_SERVER_SECRET_KEY="$FXA_OAUTH_SECRET"
export OAUTH_SERVER_SECRETS="$FXA_OAUTH_SECRET"
export AUTH_SERVER_SECRETS="$FXA_OAUTH_SECRET"
export AUTH_SERVER_SHARED_SECRET="$FXA_AUTH_SECRET"
export PROFILE_SERVER_AUTH_SECRET_BEARER_TOKEN="$FXA_PROFILE_SECRET"
export FLOW_ID_KEY="$FXA_FLOW_ID_KEY"
export SESSION_TOKEN_HANDLE_KEY="$FXA_SESSION_TOKEN_HANDLE_KEY"
export SECRET_KEY_FILE=/home/container/fxa-keys/secret-key.json
export PUBLIC_KEY_FILE=/home/container/fxa-keys/public-key.json
export VAPID_KEYS_FILE=/home/container/fxa-keys/vapid-keys.json
export FXA_OPENID_KEYFILE=/home/container/fxa-keys/openid-key.json
export FXA_OPENID_NEWKEYFILE=/home/container/fxa-keys/openid-newKey.json
export FXA_OPENID_OLDKEYFILE=/home/container/fxa-keys/openid-oldKey.json
export DB=mysql
export MYSQL_HOST=127.0.0.1
export MYSQL_PORT=3306
export MYSQL_USERNAME=fxa
export MYSQL_PASSWORD="$FXA_MYSQL_PASSWORD"
export AUTH_MYSQL_HOST=127.0.0.1 AUTH_MYSQL_PORT=3306 AUTH_MYSQL_USERNAME=fxa AUTH_MYSQL_PASSWORD="$FXA_MYSQL_PASSWORD"
export OAUTH_MYSQL_HOST=127.0.0.1 OAUTH_MYSQL_PORT=3306 OAUTH_MYSQL_USERNAME=fxa OAUTH_MYSQL_PASSWORD="$FXA_MYSQL_PASSWORD"
export PROFILE_MYSQL_HOST=127.0.0.1 PROFILE_MYSQL_PORT=3306 PROFILE_MYSQL_USERNAME=fxa PROFILE_MYSQL_PASSWORD="$FXA_MYSQL_PASSWORD"
export PUSHBOX_MYSQL_HOST=127.0.0.1 PUSHBOX_MYSQL_PORT=3306 PUSHBOX_MYSQL_USERNAME=fxa PUSHBOX_MYSQL_PASSWORD="$FXA_MYSQL_PASSWORD"
export PUSHBOX_ENABLED=true
export DB_AUTO_UPDATE_CLIENTS=true
export REDIS_HOST=127.0.0.1
export ACCESS_TOKEN_REDIS_HOST=127.0.0.1
export REFRESH_TOKEN_REDIS_HOST=127.0.0.1
export CUSTOMS_REDIS_HOST=127.0.0.1
export RATELIMIT_REDIS_HOST=127.0.0.1
export METRICS_REDIS_HOST=127.0.0.1
export AUTH_CACHE_REDIS_HOST=127.0.0.1
export RECOVERY_PHONE_REDIS_HOST=127.0.0.1
export PASSKEY_REDIS_HOST=127.0.0.1
export SMTP_HOST="$FXA_SMTP_HOST"
export SMTP_PORT="$FXA_SMTP_PORT"
export SMTP_USER="$FXA_SMTP_USER"
export SMTP_PASS="$FXA_SMTP_PASS"
export SMTP_SECURE="$FXA_SMTP_SECURE"
export SMTP_SENDER="$FXA_SMTP_SENDER"
export SMTP_INSECURE_AUTH="$FXA_SMTP_INSECURE_AUTH"
export FXA_SMTP_REQUIRE_TLS
export FIRESTORE_ENABLED=false
export SNS_TOPIC_ARN=disabled
export GEODB_ENABLED=false
export CUSTOMS_SERVER_URL=none
export RECOVERY_PHONE__ENABLED=false
export RECOVERY_PHONE__TWILIO__CREDENTIAL_MODE=
export ACCOUNT_EVENTS_ENABLED=false
export IP_PROFILING_RECENCY=0
export LOG_LEVEL="${FXA_LOG_LEVEL:-INFO}"
export CONTENT_SESSION_SECRET="$FXA_CONTENT_SESSION_SECRET"
export FXA_URL="$FXA_AUTH_URL"
export FXA_OAUTH_URL="$FXA_AUTH_URL"
export FXA_PROFILE_URL="$FXA_PROFILE_URL"
export FXA_PROFILE_IMAGES_URL="$FXA_PROFILE_URL/img"
export PAIRING_SERVER_BASE_URI="wss://pairing.${FXA_BASE_DOMAIN}"
export FEATURE_FLAGS_REDIS_HOST=127.0.0.1
export GLEAN_SERVER_ENDPOINT="$FXA_CONTENT_URL"
export AUTH_SECRET_BEARER_TOKEN="$FXA_PROFILE_SECRET"
export AUTH_SERVER_URL="http://127.0.0.1:9000/v1"
export OAUTH_SERVER_URL="http://127.0.0.1:9000/v1"
export WORKER_URL="http://127.0.0.1:1113"
export IMG=local
export IMG_URL="$FXA_PROFILE_URL/img/a/{id}"
export IMG_PROVIDERS_FXA="^${FXA_PROFILE_URL}/img/a/[0-9a-f]{32}$"
export EVENTS_ENABLED=false
export WORKER_HOST=0.0.0.0
export HOST=0.0.0.0

# Telemetry, metrics and error reporting off.
set -a
. /fxa-pelican/config/no-telemetry.env
set +a
export GLEAN_SERVER_ENDPOINT="$FXA_CONTENT_URL"

# ---------------------------------------------------------------------------
# Seed writable content/profile directories from the image.
# ---------------------------------------------------------------------------
CONTENT_VERSION=$(node -p "require('/fxa/packages/fxa-content-server/package.json').version" 2>/dev/null || echo unknown)
if [ ! -f /home/container/fxa-content-settings/.version ] || \
   [ "$(cat /home/container/fxa-content-settings/.version 2>/dev/null)" != "$CONTENT_VERSION" ]; then
    log "Seeding content server assets (${CONTENT_VERSION})"
    rm -rf /home/container/fxa-content-settings
    mkdir -p /home/container/fxa-content-settings
    cp -a /fxa-content-settings/. /home/container/fxa-content-settings/
    printf '%s' "$CONTENT_VERSION" > /home/container/fxa-content-settings/.version
fi
cp -an /fxa-profile-public/. /home/container/fxa-profile-public/ 2>/dev/null || true

# ---------------------------------------------------------------------------
# MySQL.
# ---------------------------------------------------------------------------
MYSQL_DATA=/home/container/mysql
MYSQL_LOG=/home/container/mysql.log
MYSQL_SOCKET=/tmp/mysql.sock

if [ ! -d "$MYSQL_DATA/mysql" ]; then
    log "Initializing MySQL in $MYSQL_DATA"
    rm -rf "$MYSQL_DATA"
    mkdir -p "$MYSQL_DATA"
    if ! mysqld --no-defaults --initialize-insecure --datadir="$MYSQL_DATA" \
            --user="$(id -u)" --log-error="$MYSQL_LOG" --secure-file-priv=""; then
        tail -n 50 "$MYSQL_LOG" 2>/dev/null || true
        die "MySQL initialization failed"
    fi
fi

rm -f "$MYSQL_DATA/mysqld.pid" "$MYSQL_SOCKET"
log "Starting MySQL"
mysqld --no-defaults --datadir="$MYSQL_DATA" --socket="$MYSQL_SOCKET" \
    --port=3306 --bind-address=127.0.0.1 --pid-file="$MYSQL_DATA/mysqld.pid" \
    --log-error="$MYSQL_LOG" --log-bin-trust-function-creators=ON \
    --secure-file-priv="" --skip-name-resolve &
MYSQL_PID=$!

ready=0
for _ in $(seq 1 90); do
    if mysqladmin --no-defaults --host=localhost --socket="$MYSQL_SOCKET" -uroot ping >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
[ "$ready" = 1 ] || { tail -n 50 "$MYSQL_LOG" 2>/dev/null || true; die "MySQL did not become ready"; }

log "Creating FxA databases and user"
mysql --no-defaults --host=localhost --socket="$MYSQL_SOCKET" -uroot <<SQL
CREATE DATABASE IF NOT EXISTS fxa;
CREATE DATABASE IF NOT EXISTS fxa_oauth;
CREATE DATABASE IF NOT EXISTS fxa_profile;
CREATE DATABASE IF NOT EXISTS pushbox;
CREATE USER IF NOT EXISTS 'fxa'@'%' IDENTIFIED BY '${FXA_MYSQL_PASSWORD}';
ALTER USER 'fxa'@'%' IDENTIFIED BY '${FXA_MYSQL_PASSWORD}';
GRANT ALL PRIVILEGES ON fxa.* TO 'fxa'@'%';
GRANT ALL PRIVILEGES ON fxa_oauth.* TO 'fxa'@'%';
GRANT ALL PRIVILEGES ON fxa_profile.* TO 'fxa'@'%';
GRANT ALL PRIVILEGES ON pushbox.* TO 'fxa'@'%';
FLUSH PRIVILEGES;
SQL

# ---------------------------------------------------------------------------
# Redis.
# ---------------------------------------------------------------------------
REDIS_DIR=/home/container/redis
log "Starting Redis"
redis-server --bind 127.0.0.1 --port 6379 --dir "$REDIS_DIR" \
    --save "" --appendonly no --daemonize no --protected-mode yes &
REDIS_PID=$!
redis_ready=0
for _ in $(seq 1 30); do
    if redis-cli -h 127.0.0.1 -p 6379 ping >/dev/null 2>&1; then
        redis_ready=1
        break
    fi
    sleep 1
done
[ "$redis_ready" = 1 ] || die "Redis did not become ready"

# ---------------------------------------------------------------------------
# Database migrations and keys.
# ---------------------------------------------------------------------------
log "Running FxA database migrations"
( cd /fxa/packages/db-migrations && node bin/patcher.mjs ) || die "FxA database migrations failed"

log "Generating FxA keys and OAuth client configuration"
(
    cd /fxa/packages/fxa-auth-server/dist/packages/fxa-auth-server
    export CONFIG_FILES=/home/container/fxa-keys/oauth-clients.json
    node /fxa-pelican/config/oauth-clients.js /home/container/fxa-keys/oauth-clients.json
    node scripts/gen_keys.js
    node scripts/oauth_gen_keys.js
    node scripts/gen_vapid_keys.js
) || die "FxA key generation failed"

log "Preparing the content server configuration"
(
    cd /fxa/packages/fxa-content-server
    PUBLIC_URL="$FXA_CONTENT_URL" \
        node /fxa-pelican/config/content-server.js /home/container/fxa-config/content-server.json
) || die "Content server preparation failed"

# ---------------------------------------------------------------------------
# nginx: one listener, routed by Host header.
# ---------------------------------------------------------------------------
cat > /home/container/nginx/nginx.conf <<EOF
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;

events { worker_connections 1024; }

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log /dev/stdout;
    sendfile on;
    client_body_temp_path /tmp/nginx-client;
    proxy_temp_path /tmp/nginx-proxy;
    fastcgi_temp_path /tmp/nginx-fastcgi;
    uwsgi_temp_path /tmp/nginx-uwsgi;
    scgi_temp_path /tmp/nginx-scgi;

    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
    proxy_redirect off;
    client_max_body_size 10m;

    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        ''      close;
    }

    server {
        listen ${SERVER_PORT};
        server_name accounts.${FXA_BASE_DOMAIN};
        location / { proxy_pass http://127.0.0.1:3030; }
    }

    server {
        listen ${SERVER_PORT};
        server_name api.accounts.${FXA_BASE_DOMAIN};
        location / { proxy_pass http://127.0.0.1:9000; }
    }

    server {
        listen ${SERVER_PORT};
        server_name profile.accounts.${FXA_BASE_DOMAIN};
        location /img/ { proxy_pass http://127.0.0.1:1112/; }
        location / { proxy_pass http://127.0.0.1:1111; }
    }

    server {
        listen ${SERVER_PORT};
        server_name pairing.${FXA_BASE_DOMAIN};

        location / {
            proxy_pass http://127.0.0.1:${PAIR_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
            proxy_buffering off;
            proxy_read_timeout 1h;
            proxy_send_timeout 1h;
        }
    }

    server {
        listen ${SERVER_PORT} default_server;
        return 404;
    }
}
EOF

# ---------------------------------------------------------------------------
# supervisord: FxA services + nginx (MySQL/Redis are managed here).
# ---------------------------------------------------------------------------
cat > /home/container/supervisord.conf <<'EOF'
[unix_http_server]
file=/tmp/supervisor.sock
chmod=0700

[supervisord]
logfile=/dev/stdout
logfile_maxbytes=0
pidfile=/tmp/supervisord.pid
childlogdir=/tmp
nodaemon=true

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///tmp/supervisor.sock

[program:fxa-auth]
directory=/fxa/packages/fxa-auth-server/dist/packages/fxa-auth-server
command=node bin/key_server.js
environment=NODE_ENV="prod",PUBLIC_URL="%(ENV_FXA_AUTH_URL)s",CONFIG_FILES="/home/container/fxa-keys/oauth-clients.json",CORS_ORIGIN="%(ENV_FXA_CONTENT_URL)s"
autostart=true
autorestart=true
startsecs=10
startretries=100
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:fxa-content]
directory=/fxa/packages/fxa-content-server
command=node server/bin/fxa-content-server.js
environment=NODE_ENV="production",PUBLIC_URL="%(ENV_FXA_CONTENT_URL)s",CONFIG_FILES="/home/container/fxa-config/content-server.json"
autostart=true
autorestart=true
startsecs=10
startretries=100
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:fxa-profile]
directory=/fxa/packages/fxa-profile-server
command=node bin/server.js
environment=NODE_ENV="production",PUBLIC_URL="%(ENV_FXA_PROFILE_URL)s"
autostart=true
autorestart=true
startsecs=10
startretries=100
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:fxa-profile-worker]
directory=/fxa/packages/fxa-profile-server
command=node bin/worker.js
environment=NODE_ENV="production"
autostart=true
autorestart=true
startsecs=10
startretries=100
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:fxa-profile-static]
directory=/fxa/packages/fxa-profile-server
command=node bin/_static.js
environment=NODE_ENV="production"
autostart=true
autorestart=true
startsecs=10
startretries=100
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:fxa-pairing]
directory=/fxa-pelican
command=/fxa-pelican/channelserver
environment=PAIR_HOSTNAME="%(ENV_PAIR_HOSTNAME)s",PAIR_PORT="%(ENV_PAIR_PORT)s",PAIR_HUMAN_LOGS="%(ENV_PAIR_HUMAN_LOGS)s",PAIR_TRUSTED_PROXY_LIST="%(ENV_PAIR_TRUSTED_PROXY_LIST)s",PAIR_STATSD_HOST="",PAIR_IP_REPUTATION_SERVER="",RUST_LOG="info"
autostart=true
autorestart=true
startsecs=3
startretries=100
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:nginx]
command=nginx -c /home/container/nginx/nginx.conf -g 'daemon off;'
autostart=true
autorestart=true
startsecs=5
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true

[program:ready]
command=/fxa-pelican/ready.sh
autostart=true
autorestart=false
startsecs=0
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true
EOF

cleanup() {
    trap - EXIT TERM INT
    if [ -n "${SUPERVISOR_PID:-}" ] && kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
        kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
        wait "$SUPERVISOR_PID" 2>/dev/null || true
    fi
    [ -n "${MYSQL_PID:-}" ] && kill -TERM "$MYSQL_PID" 2>/dev/null || true
    [ -n "${REDIS_PID:-}" ] && kill -TERM "$REDIS_PID" 2>/dev/null || true
    [ -n "${MYSQL_PID:-}" ] && wait "$MYSQL_PID" 2>/dev/null || true
    [ -n "${REDIS_PID:-}" ] && wait "$REDIS_PID" 2>/dev/null || true
}
trap cleanup EXIT TERM INT

log "Starting FxA services"
supervisord -c /home/container/supervisord.conf &
SUPERVISOR_PID=$!
wait "$SUPERVISOR_PID"
