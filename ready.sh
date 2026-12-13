#!/bin/bash
# Waits until the FxA services and nginx answer, then prints the marker the
# Pelican egg uses as its "startup done" line.
set -u

PORT="${SERVER_PORT:?}"
DOMAIN="${FXA_BASE_DOMAIN:?}"
DEADLINE=$((SECONDS + 360))

http_up() { # any HTTP response, including 404, means the process is listening
    local url=$1
    shift
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$@" "$url" 2>/dev/null || true)
    [ -n "$code" ] && [ "$code" != "000" ]
}

while [ "$SECONDS" -lt "$DEADLINE" ]; do
    if curl -fsS --max-time 3 http://127.0.0.1:9000/__heartbeat__ >/dev/null 2>&1 &&
       curl -fsS --max-time 3 http://127.0.0.1:3030/__heartbeat__ >/dev/null 2>&1 &&
       curl -fsS --max-time 3 http://127.0.0.1:1111/__heartbeat__ >/dev/null 2>&1 &&
       http_up http://127.0.0.1:1112/__heartbeat__ &&
       http_up "http://127.0.0.1:${PORT}/__heartbeat__" -H "Host: accounts.${DOMAIN}"; then
        echo "Firefox Accounts ready on https://accounts.${DOMAIN}"
        exit 0
    fi
    sleep 2
done

echo "FxA services did not all become ready"
exit 1
