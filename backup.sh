#!/usr/bin/env bash
# =============================================================================
# backup.sh — Back up Nautobot database and/or media files
#
# Creates timestamped backups in ./backups/ (or a custom directory).
#   Database: pg_dump piped through gzip  -> nautobot_db_v<version>_<timestamp>.sql.gz
#   Media:    tar of the nautobot_media volume -> nautobot_media_v<version>_<timestamp>.tar.gz
#
# Deliberately NOT backed up: .env and ./secrets/ (plaintext credentials —
# keep their source of truth in a password manager/vault; see secrets/README.md).
#
# Usage:
#   ./backup.sh                  Back up everything (db + media)
#   ./backup.sh -t db            Database only
#   ./backup.sh -t media         Media files only
#   ./backup.sh -d /mnt/backups  Custom output directory
# =============================================================================
set -euo pipefail
trap 'echo "ERROR: backup failed at line $LINENO (exit $?)." >&2' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TIMESTAMP="$(date +%F_%H%M%S)"

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
BACKUP_TYPE="all"
BACKUP_DIR="${SCRIPT_DIR}/backups"
MEDIA_VOLUME="nautobot_media"

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--type)
            BACKUP_TYPE="$2"
            shift 2
            ;;
        -d|--dir)
            BACKUP_DIR="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: ./backup.sh [-t TYPE] [-d DIR]"
            echo ""
            echo "Options:"
            echo "  -t, --type TYPE   What to back up: db, media, all (default: all)"
            echo "  -d, --dir  DIR    Output directory (default: ./backups)"
            echo "  -h, --help        Show this help message"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Run './backup.sh --help' for usage." >&2
            exit 1
            ;;
    esac
done

case "$BACKUP_TYPE" in
    db|media|all) ;;
    *)
        echo "ERROR: Invalid type '${BACKUP_TYPE}'. Must be db, media, or all." >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
if ! docker info &>/dev/null; then
    echo "ERROR: Cannot connect to the Docker daemon." >&2
    exit 1
fi

if [[ "$BACKUP_TYPE" == "db" || "$BACKUP_TYPE" == "all" ]]; then
    if ! docker inspect --format '{{.State.Running}}' nautobot-db 2>/dev/null | grep -q true; then
        echo "ERROR: The db container is not running. Start the stack first:" >&2
        echo "  docker compose up -d" >&2
        exit 1
    fi
fi

mkdir -p "$BACKUP_DIR"

# Get the running Nautobot version for the backup filename.  `nautobot-server
# version` prints several "Label: value" lines (version, Django, config path);
# only the version number may reach the filename, and it must stay
# filename-safe — a stray '/' or space here breaks the redirect below.
# With the container stopped, a NAUTOBOT_VER from the environment names the
# files instead (setup.sh --upgrade backs up with Nautobot stopped).
if docker inspect --format '{{.State.Running}}' nautobot 2>/dev/null | grep -q true; then
    VER_OUT="$(docker exec nautobot nautobot-server version 2>/dev/null || true)"
    NAUTOBOT_VER="$(printf '%s\n' "$VER_OUT" | sed -n 's/^Nautobot version:[[:space:]]*//p' | head -1)"
    if [[ -z "$NAUTOBOT_VER" ]]; then
        # Bare or reworded output: first version-looking token.
        NAUTOBOT_VER="$(printf '%s\n' "$VER_OUT" | grep -oE '[0-9]+(\.[0-9]+)+' | head -1 || true)"
    fi
fi
NAUTOBOT_VER="${NAUTOBOT_VER:-}"
NAUTOBOT_VER="${NAUTOBOT_VER//[^A-Za-z0-9._-]/}"
NAUTOBOT_VER="${NAUTOBOT_VER:-unknown}"

echo "Nautobot Backup"
echo "  Version:   ${NAUTOBOT_VER}"
echo "  Type:      ${BACKUP_TYPE}"
echo "  Directory: ${BACKUP_DIR}"
echo ""

# ---------------------------------------------------------------------------
# Database backup
# ---------------------------------------------------------------------------
if [[ "$BACKUP_TYPE" == "db" || "$BACKUP_TYPE" == "all" ]]; then
    DB_FILE="${BACKUP_DIR}/nautobot_db_v${NAUTOBOT_VER}_${TIMESTAMP}.sql.gz"
    echo "Backing up database..."
    # Use docker exec (not docker compose exec) to avoid Compose status
    # messages contaminating the pg_dump output stream.
    docker exec nautobot-db \
        pg_dump -U nautobot nautobot | gzip > "$DB_FILE"
    DB_SIZE="$(du -h "$DB_FILE" | cut -f1)"
    echo "  Created: ${DB_FILE} (${DB_SIZE})"
fi

# ---------------------------------------------------------------------------
# Media backup
# ---------------------------------------------------------------------------
if [[ "$BACKUP_TYPE" == "media" || "$BACKUP_TYPE" == "all" ]]; then
    MEDIA_FILE="nautobot_media_v${NAUTOBOT_VER}_${TIMESTAMP}.tar.gz"
    echo "Backing up media files..."
    docker run --rm \
        -v "${MEDIA_VOLUME}:/data:ro" \
        -v "$(cd "$BACKUP_DIR" && pwd):/backup" \
        alpine tar czf "/backup/${MEDIA_FILE}" -C /data .
    MEDIA_SIZE="$(du -h "${BACKUP_DIR}/${MEDIA_FILE}" | cut -f1)"
    echo "  Created: ${BACKUP_DIR}/${MEDIA_FILE} (${MEDIA_SIZE})"
fi

echo ""
echo "Backup complete."
