#!/usr/bin/env bash
# =============================================================================
# clean-media.sh — Find and delete image files that nothing in Nautobot uses
#
# Deleting a location, rack or device deletes its images from the database, but
# Nautobot leaves the files.  This finds them in the media volume, in the
# folders image-attachments/, devicetype-images/ and moduletype-images/.
# Images of an object that no longer exists count as unused too.  Files from
# the last 24 hours, and all other folders (such as branding), are left alone.
#
# Usage:
#   ./clean-media.sh            List the unused files; changes nothing
#   ./clean-media.sh --delete   List them, ask, then delete them
# =============================================================================
set -euo pipefail
trap 'echo "ERROR: clean-media.sh failed at line $LINENO (exit $?)." >&2' ERR

DELETE=false
case "${1:-}" in
    "") ;;
    --delete) DELETE=true ;;
    -h|--help)
        sed -n '3,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        echo "Unknown option: $1" >&2
        echo "Run './clean-media.sh --help' for usage." >&2
        exit 1
        ;;
esac

if ! docker inspect --format '{{.State.Running}}' nautobot 2>/dev/null | grep -q true; then
    echo "ERROR: The nautobot container is not running. Start the stack first:" >&2
    echo "  docker compose up -d" >&2
    exit 1
fi

# Lists the unused files as "FILE<tab>size<tab>name".  With names on stdin
# (CLEAN_MEDIA=delete) it deletes those that are still unused.  It is passed
# with --command, because Nautobot 2.4 takes -c for its own --config-path.
IFS= read -r -d '' PROGRAM <<'EOF_PY' || true
import os
import sys
import time

from django.apps import apps
from django.conf import settings
from django.core.files.storage import FileSystemStorage, default_storage
from django.db.models import FileField

from nautobot.extras.models import ImageAttachment

FOLDERS = ("image-attachments", "devicetype-images", "moduletype-images")
delete = os.environ.get("CLEAN_MEDIA") == "delete"

if not isinstance(default_storage, FileSystemStorage):
    sys.exit("ERROR: the media files are not in the media volume here.")
if any(name.split(".")[0] == "nautobot_version_control" for name in settings.PLUGINS):
    sys.exit("ERROR: with the Version Control App, another branch may still use a file.")

root = default_storage.location
# Images whose object is gone: {file: record}.
orphans = {
    image.image.name: image
    for image in ImageAttachment.objects.all()
    if image.content_type.model_class()
    and not image.content_type.model_class()._base_manager.filter(pk=image.object_id).exists()
}
used = set()
for model in apps.get_models():
    for field in model._meta.concrete_fields:
        if isinstance(field, FileField):
            rows = model._base_manager.all()
            if model is ImageAttachment:
                rows = rows.exclude(pk__in=[image.pk for image in orphans.values()])
            used.update(os.path.normpath(name) for name in rows.values_list(field.name, flat=True) if name)

wanted = set(sys.stdin.read().splitlines()) if delete else set()
for folder in FOLDERS:
    for path, _, files in os.walk(os.path.join(root, folder)):
        for file in files:
            full = os.path.join(path, file)
            name = os.path.relpath(full, root)
            info = os.lstat(full)
            if name in used or time.time() - info.st_mtime < 24 * 3600 or not name.isprintable():
                continue
            if delete:
                if name not in wanted:
                    continue
                if name in orphans:
                    orphans[name].delete()  # deletes the file too
                else:
                    os.remove(full)
            print("FILE", info.st_size, name, sep="\t")
print("DONE")
EOF_PY

# Print the files and their total; stop unless the program came to its end.
show() {
    if [[ "$1" != *DONE ]]; then
        echo "ERROR: the check did not finish." >&2
        exit 1
    fi
    printf '%s\n' "$1" | awk -F '\t' -v what="$2" '
        $1 == "FILE" { n++; sum += $2; printf "  %9.1f KB  %s\n", $2 / 1024, $3 }
        END { printf "%s: %d file(s), %.1f MB\n", what, n, sum / 1048576 }'
}

FOUND="$(docker exec nautobot nautobot-server shell --command "$PROGRAM")"
show "$FOUND" "Unused"
NAMES="$(printf '%s\n' "$FOUND" | sed -n $'s/^FILE\t[0-9]*\t//p')"
[[ -n "$NAMES" ]] || exit 0

if [[ "$DELETE" != true ]]; then
    echo "Nothing was deleted.  To delete them: ./clean-media.sh --delete"
    exit 0
fi
echo ""
echo "This can't be undone.  ./backup.sh -t media makes a copy first."
printf 'Delete these files? [y/N] '
read -r ANSWER
if [[ ! "$ANSWER" =~ ^[Yy]$ ]]; then
    echo "Aborted."
    exit 0
fi
GONE="$(printf '%s\n' "$NAMES" | docker exec -i -e CLEAN_MEDIA=delete nautobot nautobot-server shell --command "$PROGRAM")"
show "$GONE" "Deleted" | tail -n 1
