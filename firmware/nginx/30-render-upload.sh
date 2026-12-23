#!/bin/sh
# ---------------------------------------------------------------------------
# Render the signed-upload locations (/upload/, HTTPS only) from
# FIRMWARE_UPLOAD_TOKEN.  Runs before nginx starts.
#
# The "Firmware: Upload Link" Job (firmware/jobs) signs a file name and an
# expiry time with the same token; nginx checks that signature here.
#
# Fails closed, and never takes device downloads down with it: whatever goes
# wrong, there is no upload.conf (the template includes it with a wildcard),
# /upload/ is a plain 404, and this script still exits 0.  That is why there
# is no `set -e`: the nginx entrypoint stops the container if a script fails.
# The token is never printed.
# ---------------------------------------------------------------------------
OUT=/etc/nginx/firmware/upload.conf
INCOMING=/srv/.incoming

off() {
    rm -f "$OUT"
    echo "firmware: upload link OFF ($1); device downloads are unaffected"
    exit 0
}

rm -f "$OUT"

# The Report and Remove Files Jobs (firmware/jobs) and nginx work next to
# Filebrowser (owner, uid 1000) through the nginx group, with uploads on or
# off.  On a volume nothing has used yet /srv belongs to root and Filebrowser
# could not write to it: the chown can go when Filebrowser goes.  The folder
# keeps the volume from being empty: Docker would reset the owner of an empty
# one for the next new container.  This fails on a read-only mount; uploads
# check it again below.
if [ "$(stat -c %u /srv)" = 0 ]; then chown 1000 /srv 2>/dev/null; fi
chgrp nginx /srv 2>/dev/null && chmod g+rwx /srv 2>/dev/null
mkdir -p "$INCOMING" 2>/dev/null

# Same rule as TOKEN_RE in firmware/jobs/__init__.py, so the Job is only
# there when its links can work.
TOKEN="${FIRMWARE_UPLOAD_TOKEN:-}"
[ -n "$TOKEN" ] || off "FIRMWARE_UPLOAD_TOKEN is not set"
case "$TOKEN" in
    *[!A-Za-z0-9]*) off "FIRMWARE_UPLOAD_TOKEN must be letters and digits only" ;;
esac
[ "${#TOKEN}" -ge 32 ] && [ "${#TOKEN}" -le 128 ] || off "FIRMWARE_UPLOAD_TOKEN must be 32 to 128 characters"

# Partial uploads wait here, on the same filesystem, so the last step is a
# rename and /images/ never serves half a file (dotfiles are denied there).
# Anything left over is from an upload cut off by the last stop.
chown nginx:nginx "$INCOMING" 2>/dev/null && chmod 700 "$INCOMING" \
    || off "/srv is not writable; the firmware volume must be mounted read-write"
rm -f "$INCOMING"/*
chgrp nginx /srv && chmod g+rwx /srv || off "could not make /srv writable for nginx"

# The name pattern is quoted because of its braces.  It has no "/", so files
# land at the top level of the volume only.
( umask 077; cat > "$OUT" <<CONF
# Generated from FIRMWARE_UPLOAD_TOKEN at container start. Do not edit.
location = /upload/ {
    if (\$https = "") { return 404; }
    limit_except GET { deny all; }
    root /usr/share/nginx/firmware;
    try_files /upload.html =404;
    types { }
    default_type text/html;
    add_header X-Content-Type-Options nosniff always;
    add_header Cache-Control no-store always;
    add_header Referrer-Policy no-referrer always;
    add_header Content-Security-Policy "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" always;
}
location ~ "^/upload/(?<fw_name>[A-Za-z0-9][A-Za-z0-9._-]{0,127})\$" {
    if (\$https = "") { return 404; }
    limit_except PUT { deny all; }
    secure_link \$http_x_upload_sig,\$http_x_upload_exp;
    secure_link_md5 "\$http_x_upload_exp \$fw_name $TOKEN";
    if (\$secure_link = "")  { return 403; }
    if (\$secure_link = "0") { return 410; }
    # Never overwrite: a link only ever creates its one file.
    if (-e \$request_filename) { return 409; }
    alias /srv/\$fw_name;
    client_max_body_size 8g;
    client_body_temp_path $INCOMING;
    dav_methods PUT;
    dav_access user:rw group:r all:r;
}
CONF
) || off "could not write $OUT"

nginx -t -q >/dev/null 2>&1 || off "nginx rejected the upload config"
echo "firmware: upload link ON (/upload/ on the HTTPS port)"
