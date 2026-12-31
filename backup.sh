#!/usr/bin/env bash
# =============================================================================
# backup.sh — Back up Nautobot's database, media files and secrets
#
# Creates timestamped backups in ./backups/ (or a custom directory).
#   Database: pg_dump piped through gzip  -> nautobot_db_v<version>_<timestamp>.sql.gz
#   Media:    tar of the nautobot_media volume -> nautobot_media_v<version>_<timestamp>.tar.gz
#
#   Secrets:  .env, secrets/, certs/ and the other certificate folders, as an
#             encrypted tar -> nautobot_secrets_<timestamp>.tar.gz.enc
#             Only with a passphrase: run ./backup.sh --set-passphrase once.
#
# Usage:
#   ./backup.sh                  Back up everything (db + media, and the
#                                secrets once a passphrase is set)
#   ./backup.sh -t db            Database only
#   ./backup.sh -t media         Media files only
#   ./backup.sh -t secrets       Secrets only
#   ./backup.sh --set-passphrase Save the passphrase for the secrets
#   ./backup.sh -d /mnt/backups  Custom output directory
#
# The dump holds password hashes and plaintext API tokens, so every file is
# written private (mode 600, owned by the invoking user) and the default
# backup directory is kept at mode 700.  Each file is written as
# <name>.partial and renamed into place only once it is complete, so a failed
# or interrupted run never leaves a file that restore.sh would pick as latest.
# =============================================================================
set -euo pipefail
umask 077
trap 'echo "ERROR: backup failed at line $LINENO (exit $?)." >&2' ERR

# Partial files of this run, removed on any exit that did not rename them
# into place (failure, Ctrl-C, kill).
DB_PARTIAL=""
MEDIA_PARTIAL=""
SECRETS_PARTIAL=""
PASS_PARTIAL=""
cleanup_partials() {
    if [[ -n "$DB_PARTIAL" ]]; then rm -f "$DB_PARTIAL"; fi
    if [[ -n "$MEDIA_PARTIAL" ]]; then rm -f "$MEDIA_PARTIAL"; fi
    if [[ -n "$SECRETS_PARTIAL" ]]; then rm -f "$SECRETS_PARTIAL"; fi
    if [[ -n "$PASS_PARTIAL" ]]; then rm -f "$PASS_PARTIAL"; fi
}
trap cleanup_partials EXIT
trap 'echo "Interrupted." >&2; exit 130' INT TERM

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TIMESTAMP="$(date +%F_%H%M%S)"
ENV_FILE="${SCRIPT_DIR}/.env"
# Throwaway container that reads the media volume and the secrets.
HELPER_IMAGE="${HELPER_IMAGE:-alpine:3.24}"

# Read a variable out of .env the way Compose's dotenv parser resolves it
# (same parser as setup.sh).  Empty when .env or the variable is missing.
env_value() {
    local v
    v="$(grep -E "^$1=" "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
    v="${v%$'\r'}"                                  # CRLF-saved .env
    v="${v#"${v%%[![:space:]]*}"}"                  # trim leading blanks
    case "$v" in
        \"*\"*|\'*\'*)
            local q="${v:0:1}" rest
            rest="${v:1}"
            v="${rest%%${q}*}"
            ;;
        *)
            v="${v%%[[:space:]]#*}"                 # inline comment
            v="${v%"${v##*[![:space:]]}"}"          # trim trailing blanks
            ;;
    esac
    printf '%s' "$v"
}

missing_value() {
    echo "ERROR: $1 requires a value." >&2
    echo "Run './backup.sh --help' for usage." >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
BACKUP_TYPE="all"
BACKUP_DIR="${SCRIPT_DIR}/backups"
MEDIA_VOLUME="nautobot_media"
SET_PASSPHRASE=false

# The encrypted secrets archive.  What it holds, where present:
SECRET_ITEMS=( .env secrets certs firmware/certs answer-service/certs docker-compose.override.yml Caddyfile )
PASS_FILE="${SCRIPT_DIR}/.backup-passphrase"
SECRETS_PASS=""     # typed in, when there is no PASS_FILE
CIPHER=( -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 )

# True when the passphrase file has a non-empty first line.
passphrase_saved() {
    local line=""
    [[ -r "$PASS_FILE" ]] && { IFS= read -r line < "$PASS_FILE" || true; }
    [[ -n "$line" ]]
}

# openssl enc with the passphrase from memory or the file, never as an
# argument (ps shows those).
crypt() {
    if [[ -n "$SECRETS_PASS" ]]; then
        openssl enc "${CIPHER[@]}" "$@" -pass fd:3 3< <(printf '%s\n' "$SECRETS_PASS")
    else
        openssl enc "${CIPHER[@]}" "$@" -pass "file:${PASS_FILE}"
    fi
}

# Ask twice; the answer is in $PASS.  Without a terminal: one line from stdin.
ask_passphrase() {
    local again
    if [[ -t 0 ]]; then
        IFS= read -rs -p "Passphrase for the secrets backup: " PASS; echo >&2
        IFS= read -rs -p "Once more: " again; echo >&2
        if [[ "$PASS" != "$again" ]]; then
            echo "ERROR: the two are not the same — nothing written." >&2
            exit 1
        fi
    else
        IFS= read -r PASS || true
    fi
    if [[ ${#PASS} -lt 12 ]]; then
        echo "ERROR: use at least 12 characters: anyone who gets the file can try passphrases" >&2
        echo "  without limit.  Nothing written." >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--type)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            BACKUP_TYPE="$2"
            shift 2
            ;;
        -d|--dir)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            BACKUP_DIR="$2"
            shift 2
            ;;
        --set-passphrase)
            SET_PASSPHRASE=true
            shift
            ;;
        -h|--help)
            echo "Usage: ./backup.sh [-t TYPE] [-d DIR]"
            echo "       ./backup.sh --set-passphrase"
            echo ""
            echo "Options:"
            echo "  -t, --type TYPE   What to back up: db, media, secrets, all (default: all)"
            echo "  -d, --dir  DIR    Output directory (default: ./backups)"
            echo "      --set-passphrase  Save the passphrase that encrypts the secrets, then exit."
            echo "                    Asks for it, or reads it from a pipe"
            echo "  -h, --help        Show this help message"
            echo ""
            echo "secrets: .env, secrets/, certs/, firmware/certs/, answer-service/certs/,"
            echo "docker-compose.override.yml and Caddyfile, encrypted.  'all' includes them once"
            echo "a passphrase is set.  Keep it in a password manager: without it, nobody can"
            echo "open the file.  The database and media files are not encrypted."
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
    db|media|secrets|all) ;;
    *)
        echo "ERROR: Invalid type '${BACKUP_TYPE}'. Must be db, media, secrets, or all." >&2
        exit 1
        ;;
esac

if [[ "$SET_PASSPHRASE" == true ]]; then
    ask_passphrase
    PASS_PARTIAL="${PASS_FILE}.partial"
    printf '%s\n' "$PASS" > "$PASS_PARTIAL"
    mv -f "$PASS_PARTIAL" "$PASS_FILE"
    PASS_PARTIAL=""
    echo "Saved in ${PASS_FILE}.  ./backup.sh now includes the secrets, encrypted."
    echo ""
    echo "KEEP THE PASSPHRASE IN A PASSWORD MANAGER TOO.  If this server is lost, so is this"
    echo "file, and nobody can open the backup without it.  Older backups keep the"
    echo "passphrase they were made with."
    exit 0
fi

DO_SECRETS=false
if [[ "$BACKUP_TYPE" == "secrets" ]]; then
    DO_SECRETS=true
    if ! passphrase_saved; then
        if [[ ! -t 0 ]]; then
            echo "ERROR: no passphrase is set.  Run './backup.sh --set-passphrase' once." >&2
            exit 1
        fi
        ask_passphrase
        SECRETS_PASS="$PASS"
    fi
elif [[ "$BACKUP_TYPE" == "all" ]] && passphrase_saved; then
    DO_SECRETS=true
fi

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

# Database and role from .env (setup.sh writes both as "nautobot").
DB_NAME="$(env_value NAUTOBOT_DB_NAME)"; DB_NAME="${DB_NAME:-nautobot}"
DB_USER="$(env_value NAUTOBOT_DB_USER)"; DB_USER="${DB_USER:-nautobot}"

# A directory this script creates is private from the start (umask 077); the
# default ./backups is tightened too, since older runs created it 755.  An
# existing custom -d directory keeps its mode (it may be a shared mount) —
# the files in it are 600 either way.
if [[ ! -d "$BACKUP_DIR" ]]; then
    mkdir -p "$BACKUP_DIR"
elif [[ "$BACKUP_DIR" == "${SCRIPT_DIR}/backups" ]]; then
    chmod 700 "$BACKUP_DIR"
fi
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"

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
    DB_PARTIAL="${DB_FILE}.partial"
    echo "Backing up database..."
    # Use docker exec (not docker compose exec) to avoid Compose status
    # messages contaminating the pg_dump output stream.  pipefail makes a
    # pg_dump failure fail the pipeline even though gzip succeeds.
    if ! docker exec nautobot-db \
        pg_dump -U "$DB_USER" "$DB_NAME" | gzip > "$DB_PARTIAL"; then
        echo "ERROR: pg_dump failed — no database backup written." >&2
        exit 1
    fi
    mv -f "$DB_PARTIAL" "$DB_FILE"
    DB_PARTIAL=""
    DB_SIZE="$(du -h "$DB_FILE" | cut -f1)"
    echo "  Created: ${DB_FILE} (${DB_SIZE})"
fi

# ---------------------------------------------------------------------------
# Media backup
# ---------------------------------------------------------------------------
if [[ "$BACKUP_TYPE" == "media" || "$BACKUP_TYPE" == "all" ]]; then
    MEDIA_FILE="nautobot_media_v${NAUTOBOT_VER}_${TIMESTAMP}.tar.gz"
    MEDIA_PARTIAL="${BACKUP_DIR}/${MEDIA_FILE}.partial"
    echo "Backing up media files..."
    # The helper streams the archive to stdout and this shell writes the
    # file, so it is owned by the invoking user with mode 600 (umask) —
    # a file written by the root helper through a bind mount would be
    # root-owned on Linux.
    if ! docker run --rm \
        -v "${MEDIA_VOLUME}:/data:ro" \
        "$HELPER_IMAGE" tar czf - -C /data . > "$MEDIA_PARTIAL"; then
        echo "ERROR: media archive failed — no media backup written." >&2
        exit 1
    fi
    mv -f "$MEDIA_PARTIAL" "${BACKUP_DIR}/${MEDIA_FILE}"
    MEDIA_PARTIAL=""
    MEDIA_SIZE="$(du -h "${BACKUP_DIR}/${MEDIA_FILE}" | cut -f1)"
    echo "  Created: ${BACKUP_DIR}/${MEDIA_FILE} (${MEDIA_SIZE})"
fi

# ---------------------------------------------------------------------------
# Secrets backup (encrypted)
# ---------------------------------------------------------------------------
if [[ "$DO_SECRETS" == true ]]; then
    PRESENT=()
    for item in "${SECRET_ITEMS[@]}"; do
        if [[ -e "${SCRIPT_DIR}/${item}" ]]; then PRESENT+=( "$item" ); fi
    done
    SECRETS_FILE="${BACKUP_DIR}/nautobot_secrets_${TIMESTAMP}.tar.gz.enc"
    SECRETS_PARTIAL="${SECRETS_FILE}.partial"
    echo "Backing up secrets and certificates (encrypted)..."
    # The helper is root, so it can read files that this user can't.  Nothing
    # unencrypted is written.  -h: a link is stored as the file it points to.
    if ! docker run --rm -v "${SCRIPT_DIR}:/src:ro" "$HELPER_IMAGE" \
        tar czhf - -C /src --exclude README.md --exclude .gitkeep --exclude .gitignore "${PRESENT[@]}" \
        | crypt -salt > "$SECRETS_PARTIAL"; then
        echo "ERROR: the secrets archive failed — no secrets backup written." >&2
        exit 1
    fi
    # openssl doesn't notice every damage; gzip's checksum does.
    if ! crypt -d -in "$SECRETS_PARTIAL" | gzip -t; then
        echo "ERROR: the secrets archive can't be read back — no secrets backup written." >&2
        exit 1
    fi
    mv -f "$SECRETS_PARTIAL" "$SECRETS_FILE"
    SECRETS_PARTIAL=""
    echo "  Created: ${SECRETS_FILE} ($(du -h "$SECRETS_FILE" | cut -f1))"
elif [[ "$BACKUP_TYPE" == "all" ]]; then
    echo "NOTE: .env, secrets/ and certs/ are not in this backup.  To include them,"
    echo "  encrypted, run once: ./backup.sh --set-passphrase"
fi

echo ""
echo "Backup complete."
