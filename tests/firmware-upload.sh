#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Check what a firmware upload link can and can't do, against the real nginx
# image (firmware/nginx).  Run it by hand after changing anything there:
#
#   ./tests/firmware-upload.sh
#
# Needs docker, curl and openssl.  It builds its own image and uses its own
# container, volume and random localhost ports, all named $NAME, and removes
# them at the end; a running stack is not touched.
# ---------------------------------------------------------------------------
set -euo pipefail

NAME="${NAME:-firmware-upload-test}"
SRC="$(cd "$(dirname "$0")/../firmware/nginx" && pwd)"
TMP="$(mktemp -d)"
TOKEN="$(openssl rand -hex 24)"
FAILED=0

remove() { docker rm -f "$NAME" >/dev/null 2>&1 || true; docker volume rm -f "$NAME" >/dev/null 2>&1 || true; }
trap 'remove; docker image rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT

# start TOKEN [docker run option...]: a fresh container, ready when it answers.
VOLUME_MODE=""
TEMPLATE="$SRC/default.conf.template"
start() {
    local token="$1"; shift
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    docker run -d --name "$NAME" --memory 200m --oom-score-adj 1000 -p 127.0.0.1::80 -p 127.0.0.1::443 \
        -e NGINX_ENVSUBST_FILTER='^FIRMWARE_' -e FIRMWARE_SERVER_NAME=localhost -e FIRMWARE_UPLOAD_TOKEN="$token" \
        -v "$NAME:/srv$VOLUME_MODE" -v "$TEMPLATE:/etc/nginx/templates/default.conf.template:ro" \
        "$@" "$NAME" >/dev/null
    HTTP="http://$(docker port "$NAME" 80 | head -1)"
    HTTPS="https://$(docker port "$NAME" 443 | head -1)"
    for _ in $(seq 1 50); do
        curl -s -o /dev/null "$HTTP/" && return 0
        sleep 0.2
    done
    echo "nginx did not start:" >&2; docker logs "$NAME" >&2; exit 1
}

report() {   # report WHAT EXPECTED GOT
    if [[ "$2" == "$3" ]]; then echo "  ok    $1 ($3)"; else echo "  FAIL  $1: expected $2, got $3"; FAILED=1; fi
}
check() {    # check EXPECTED_STATUS WHAT curl-args...
    local want="$1" what="$2"; shift 2
    report "$what" "$want" "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 30 "$@" || true)"
}
sign() {     # sign EXPIRES NAME [TOKEN]: the same formula as firmware/jobs
    printf '%s' "$1 $2 ${3-$TOKEN}" | openssl md5 -binary | openssl base64 | tr '+/' '-_' | tr -d '='
}
put() {      # put EXPECTED_STATUS WHAT SIGNED_NAME [PATH] [curl-args...]: PUT with a valid signature for SIGNED_NAME
    local want="$1" what="$2" name="$3" path="${4:-$3}"
    shift 3; [[ $# -eq 0 ]] || shift
    check "$want" "$what" -H "X-Upload-Exp: $LATER" -H "X-Upload-Sig: $(sign "$LATER" "$name")" \
        --path-as-is -T "$FILE" "$@" "$HTTPS/upload/$path"
}
upload_is_off() {
    check 200 "$1: device download works" "$HTTP/images/existing.bin"
    check 404 "$1: no upload page" "$HTTPS/upload/"
    check 404 "$1: signed upload" -H "X-Upload-Exp: $LATER" -H "X-Upload-Sig: $(sign "$LATER" new.bin "$2")" \
        -T "$FILE" "$HTTPS/upload/new.bin"
}

LATER=$(( $(date +%s) + 1800 )); PAST=$(( $(date +%s) - 5 ))
head -c 3000000 /dev/urandom > "$TMP/new"
echo small > "$TMP/small"   # under nginx's 1 MB default, so refusals show their own status
FILE="$TMP/small"

remove
docker build -q -t "$NAME" "$SRC" >/dev/null
# A volume as File Browser (removed) left it: owned by uid 1000, not writable for nginx.
docker run --rm -v "$NAME:/srv" --entrypoint sh "$NAME" -c \
    'mkdir /srv/sub && echo old > /srv/existing.bin && echo old > /srv/sub/a.bin && chown -R 1000:1000 /srv'

echo "Upload off, device downloads on"
for bad in "" short "$(printf 'a%.0s' $(seq 1 31))" "$(printf 'a%.0s' $(seq 1 129))" "${TOKEN};" "${TOKEN} x"; do
    start "$bad"; upload_is_off "token of ${#bad} characters" "$bad"
    report "/srv group and mode, for the worker" "101 775" "$(docker exec "$NAME" stat -c '%g %a' /srv)"
    report "/srv is not empty then" 0 "$(docker exec "$NAME" test -d /srv/.incoming; echo $?)"
    docker exec "$NAME" sh -c 'chgrp 1000 /srv && chmod 755 /srv'
done
report "nginx group (group_add in docker-compose.yml)" 101 "$(docker exec "$NAME" id -g nginx)"
VOLUME_MODE=:ro; start "$TOKEN"; upload_is_off "read-only volume" "$TOKEN"; VOLUME_MODE=""
sed 's/dav_methods PUT/no_such_directive/' "$SRC/30-render-upload.sh" > "$TMP/broken.sh"; chmod +x "$TMP/broken.sh"
start "$TOKEN" -v "$TMP/broken.sh:/docker-entrypoint.d/30-render-upload.sh:ro"; upload_is_off "rejected upload config" "$TOKEN"
grep -v 'upload\*' "$SRC/default.conf.template" > "$TMP/old.template"
TEMPLATE="$TMP/old.template"; start "$TOKEN"; upload_is_off "template from before uploads" "$TOKEN"
TEMPLATE="$SRC/default.conf.template"
printf '#!/bin/sh\n' > "$TMP/none.sh"; chmod +x "$TMP/none.sh"
start "$TOKEN" -v "$TMP/none.sh:/docker-entrypoint.d/30-render-upload.sh:ro"; upload_is_off "image from before uploads" "$TOKEN"

echo "Upload on"
start "$TOKEN"
check 200 "page over HTTPS" "$HTTPS/upload/"
check 404 "page over HTTP" "$HTTP/upload/"
check 403 "POST to the page" -X POST "$HTTPS/upload/"
check 403 "no signature" -T "$FILE" "$HTTPS/upload/new.bin"
put 403 "signature for another name" other.bin new.bin
check 403 "changed expiry" -H "X-Upload-Exp: $((LATER + 1))" -H "X-Upload-Sig: $(sign "$LATER" new.bin)" -T "$FILE" "$HTTPS/upload/new.bin"
check 403 "signed with an empty token" -H "X-Upload-Exp: $LATER" -H "X-Upload-Sig: $(sign "$LATER" new.bin "")" -T "$FILE" "$HTTPS/upload/new.bin"
check 410 "expired link" -H "X-Upload-Exp: $PAST" -H "X-Upload-Sig: $(sign "$PAST" new.bin)" -T "$FILE" "$HTTPS/upload/new.bin"
check 404 "signed upload over HTTP" -H "X-Upload-Exp: $LATER" -H "X-Upload-Sig: $(sign "$LATER" new.bin)" -T "$FILE" "$HTTP/upload/new.bin"
check 413 "over 8 GB" --http1.1 -X PUT -H "Content-Length: 9663676416" -H "X-Upload-Exp: $LATER" -H "X-Upload-Sig: $(sign "$LATER" new.bin)" "$HTTPS/upload/new.bin"
put 404 "into a folder" sub/new.bin
put 400 "encoded path traversal" new.bin "..%2f..%2fetc%2fnew"
put 403 "dotfile" .htpasswd
put 409 "existing file" existing.bin
put 409 "name of a folder" sub
FILE="$TMP/new"
put 000 "cut off half way" new.bin new.bin --limit-rate 500k --max-time 2
check 404 "nothing left of it" "$HTTP/images/new.bin"
put 201 "valid link" new.bin
put 409 "same link again" new.bin
curl -s -D "$TMP/headers" -o "$TMP/back" "$HTTP/images/new.bin"
report "downloaded file is identical" same "$(cmp -s "$TMP/new" "$TMP/back" && echo same || echo different)"
report "served as a download" 2 "$(grep -ciE '^(content-type: application/octet-stream|x-content-type-options: nosniff)' "$TMP/headers")"

echo "Nothing can be changed or removed"
for url in "$HTTP/images/new.bin" "$HTTPS/images/new.bin" "$HTTPS/images/sub/" "$HTTPS/upload/new.bin" "$HTTPS/upload/"; do
    for method in DELETE MOVE COPY MKCOL PUT POST; do
        [[ "$method $url" != "PUT $HTTPS/upload/new.bin" ]] || continue   # 409, above
        check 403 "$method $url" -X "$method" -H "Destination: /images/x" \
            -H "X-Upload-Exp: $LATER" -H "X-Upload-Sig: $(sign "$LATER" new.bin)" "$url"
    done
done
check 403 "list files" "$HTTPS/images/"
check 403 "partial uploads folder" "$HTTPS/images/.incoming/"
report "files on the volume" "existing.bin new.bin sub sub/a.bin" \
    "$(docker exec "$NAME" sh -c 'cd /srv && find . -mindepth 1 ! -path "./.incoming*" | sed "s|^./||" | sort | xargs')"
report "partial uploads left" 0 "$(docker exec "$NAME" sh -c 'ls -A /srv/.incoming | wc -l' | tr -d ' ')"
report "/srv owner and mode" "1000 775" "$(docker exec "$NAME" stat -c '%u %a' /srv)"
report "token in the container log" 0 "$(docker logs "$NAME" 2>&1 | grep -c "$TOKEN" || true)"
report "signature in the container log" 0 "$(docker logs "$NAME" 2>&1 | grep -cF "$(sign "$LATER" new.bin)" || true)"

# The worker (uid 999, group 101) as in docker-compose.yml.
worker_rm() { docker run --rm --user 999 --group-add 101 -v "$NAME:/firmware" --entrypoint rm "$NAME" -f "/firmware/$1" >/dev/null 2>&1; echo $?; }
report "the worker can delete a File Browser file" 0 "$(worker_rm existing.bin)"

echo "A volume nothing has used"
remove; start "$TOKEN"; FILE="$TMP/small"
report "/srv owner, group and mode" "0 101 775" "$(docker exec "$NAME" stat -c '%u %g %a' /srv)"
put 201 "valid link" new.bin
report "the worker can delete it" 0 "$(worker_rm new.bin)"

echo
if [[ "$FAILED" == 0 ]]; then echo "All checks passed."; else echo "Some checks FAILED."; exit 1; fi
