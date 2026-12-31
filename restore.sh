#!/usr/bin/env bash
# =============================================================================
# restore.sh — Restore Nautobot's database, media files or secrets from backup
#
# By default, finds the most recent backup files in ./backups/.
# Use --db-file / --media-file to specify exact files.
#
# A database restore stops the RUNNING Nautobot app containers (nautobot,
# celery worker/beat) for the load and swap, then restarts exactly the ones it
# stopped.  Containers that were already down stay down.
#
# Both files are checked before anything is changed: the dump must be a
# complete pg_dump (and a valid gzip file), the media archive a readable
# tar.gz, and the dump must not come from a newer Nautobot than the target.
# The dump is loaded into a separate database and swapped in only when the
# load succeeds, so a failed load leaves the current database untouched; the
# replaced database is kept as <name>_pre_restore_<timestamp>.
#
# Usage:
#   ./restore.sh                               Restore latest db + media
#   ./restore.sh -t db                         Restore latest database only
#   ./restore.sh --db-file backups/my.sql.gz   Restore a specific DB backup
#   ./restore.sh -d /mnt/backups               Search a custom directory
#   ./restore.sh -t secrets                    Restore .env, secrets/ and certs/
#                                              on a new server, before setup.sh
# =============================================================================
set -euo pipefail

# The ERR trap does not fire when the script dies on Ctrl-C, and an interrupt
# during the long SQL load is exactly when the app is down — so INT/TERM get
# their own trap and both share this hint.
restart_hint() {
    if [[ "${DB_SWAPPING:-false}" == true ]]; then
        # Interrupted mid-swap: undo the connection block on whichever name
        # the old database has now, and say where each copy is.
        DB_SWAPPING=false
        pg "ALTER DATABASE \"${DB_NAME}\" ALLOW_CONNECTIONS true;" >/dev/null 2>&1 || true
        pg "ALTER DATABASE \"${DB_OLD}\" ALLOW_CONNECTIONS true;" >/dev/null 2>&1 || true
        echo "NOTE: stopped while swapping databases.  If ${DB_NAME} is missing, the previous" >&2
        echo "  database is ${DB_OLD} and the restored one ${DB_TMP}; rename either to ${DB_NAME}." >&2
    fi
    if [[ "${DB_LOADING:-false}" == true ]]; then
        echo "NOTE: the current database was not changed (the dump was loading into" >&2
        echo "  ${DB_TMP:-a separate database}, which the next restore drops first)." >&2
    fi
    if [[ "${APP_STOPPED:-false}" == true ]]; then
        echo "NOTE: the Nautobot app containers were stopped for this restore — restart with:" >&2
        echo "  docker compose --project-directory \"${SCRIPT_DIR}\" up -d" >&2
    fi
}
trap 'echo "ERROR: restore failed at line $LINENO (exit $?)." >&2; restart_hint' ERR
trap 'echo "Interrupted." >&2; restart_hint; exit 130' INT TERM

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
# Throwaway container that writes the media volume.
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
    echo "Run './restore.sh --help' for usage." >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
RESTORE_TYPE="all"
BACKUP_DIR="${SCRIPT_DIR}/backups"
DB_FILE=""
MEDIA_FILE=""
SECRETS_FILE=""
MEDIA_VOLUME="nautobot_media"
NAUTOBOT_UID=999
NAUTOBOT_GID=999
APP_STOPPED=false
RUNNING_APP=""
DB_LOADING=false
FORCE_VERSION=false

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

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--type)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            RESTORE_TYPE="$2"
            shift 2
            ;;
        -d|--dir)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            BACKUP_DIR="$2"
            shift 2
            ;;
        --db-file)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            DB_FILE="$2"
            shift 2
            ;;
        --media-file)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            MEDIA_FILE="$2"
            shift 2
            ;;
        --secrets-file)
            [[ $# -ge 2 && -n "$2" ]] || missing_value "$1"
            SECRETS_FILE="$2"
            shift 2
            ;;
        --force-version)
            FORCE_VERSION=true
            shift
            ;;
        -h|--help)
            echo "Usage: ./restore.sh [-t TYPE] [-d DIR] [--db-file FILE] [--media-file FILE] [--force-version]"
            echo "       ./restore.sh -t secrets [-d DIR] [--secrets-file FILE]"
            echo ""
            echo "Options:"
            echo "  -t, --type TYPE        What to restore: db, media, all (default: all), or"
            echo "                         secrets (never part of all)"
            echo "  -d, --dir  DIR         Directory to search for backups (default: ./backups)"
            echo "      --db-file FILE     Specific database backup file"
            echo "      --media-file FILE  Specific media backup file"
            echo "      --secrets-file FILE  Specific secrets backup file"
            echo "      --force-version    Restore a database backup taken on a NEWER Nautobot"
            echo "                         than the one it is restored into (refused otherwise)"
            echo "  -h, --help             Show this help message"
            echo ""
            echo "Supported formats:"
            echo "  Database: .sql.gz (gzipped) or .sql (plain)"
            echo "  Media:    .tar.gz or .tgz"
            echo "  Secrets:  .tar.gz.enc (from backup.sh; needs its passphrase)"
            echo ""
            echo "A database restore stops the running Nautobot app containers for"
            echo "the load and restarts the ones it stopped when finished.  The dump"
            echo "is loaded into a separate database first; the current database is"
            echo "replaced only if the load succeeds, and is kept as"
            echo "<name>_pre_restore_<timestamp> (drop it once the restore checks out)."
            echo ""
            echo "When no file is specified, the most recent matching backup in"
            echo "the backup directory is used automatically.  With -t all, the"
            echo "media backup from the same run as the database backup is used."
            echo ""
            echo "-t secrets puts back .env, secrets/, certs/ and the other certificate"
            echo "folders.  It is meant for a new server, before the first ./setup.sh.  On an"
            echo "existing install, stop the stack first.  What it replaces is kept in"
            echo "./.secrets-replaced_<timestamp>/."
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Run './restore.sh --help' for usage." >&2
            exit 1
            ;;
    esac
done

case "$RESTORE_TYPE" in
    db|media|secrets|all) ;;
    *)
        echo "ERROR: Invalid type '${RESTORE_TYPE}'. Must be db, media, secrets, or all." >&2
        exit 1
        ;;
esac
if [[ -n "$SECRETS_FILE" && "$RESTORE_TYPE" != "secrets" ]]; then
    echo "ERROR: --secrets-file needs -t secrets." >&2
    exit 1
fi

# The tier guard below reads NAUTOBOT_ENV from .env.  A .env that exists but
# cannot be read must not pass as "not set" (= lab): refuse instead.
if [[ -e "$ENV_FILE" && ( ! -f "$ENV_FILE" || ! -r "$ENV_FILE" ) ]]; then
    echo "ERROR: ${ENV_FILE} exists but cannot be read, so the environment tier" >&2
    echo "  (NAUTOBOT_ENV) cannot be checked.  Refusing to restore.  Fix its" >&2
    echo "  permissions, or run as the user that owns it." >&2
    exit 1
fi

# Database and role from .env (setup.sh writes both as "nautobot").
DB_NAME="$(env_value NAUTOBOT_DB_NAME)"; DB_NAME="${DB_NAME:-nautobot}"
DB_USER="$(env_value NAUTOBOT_DB_USER)"; DB_USER="${DB_USER:-nautobot}"
for ident in "$DB_NAME" "$DB_USER"; do
    if [[ ! "$ident" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "ERROR: NAUTOBOT_DB_NAME / NAUTOBOT_DB_USER '${ident}' in .env is not a plain identifier." >&2
        exit 1
    fi
done
DB_TMP="${DB_NAME}_restore"
DB_OLD="${DB_NAME}_pre_restore_$(date +%Y%m%d_%H%M%S)"

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
if ! docker info &>/dev/null; then
    echo "ERROR: Cannot connect to the Docker daemon." >&2
    exit 1
fi

if [[ "$RESTORE_TYPE" == "db" || "$RESTORE_TYPE" == "all" ]]; then
    if ! docker inspect --format '{{.State.Running}}' nautobot-db 2>/dev/null | grep -q true; then
        echo "ERROR: The db container is not running. Start the stack first:" >&2
        echo "  docker compose up -d" >&2
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Resolve backup files
# ---------------------------------------------------------------------------
# find_latest <dir> <pattern1> [<pattern2> ...]
# Returns the most recently modified file matching any of the given globs —
# newest across ALL patterns, not the newest of the first pattern that hits.
find_latest() {
    local dir="$1"; shift
    local pattern f n=0
    local -a files
    for pattern in "$@"; do
        # shellcheck disable=SC2231  # the pattern must glob
        for f in "${dir}"/${pattern}; do
            [[ -f "$f" ]] || continue
            files[n]="$f"
            n=$((n + 1))
        done
    done
    [[ $n -gt 0 ]] || return 0
    # The || true prevents SIGPIPE (exit 141) when head closes the pipe
    # early, which would kill the script under set -o pipefail.
    # shellcheck disable=SC2012
    ls -t -- "${files[@]}" 2>/dev/null | head -1 || true
}

# The run timestamp in a backup filename (backup.sh: ..._YYYY-MM-DD_HHMMSS.*).
backup_ts() {
    basename "$1" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}' | head -1 || true
}

DB_PATTERNS=( "nautobot_db_*.sql.gz" "nautobot_db_*.sql" "nautobot-db-*.sql.gz" "nautobot-db-*.sql" )
MEDIA_PATTERNS=( "nautobot_media_*.tar.gz" "nautobot_media_*.tgz" "nautobot-media-*.tar.gz" "nautobot-media-*.tgz" )

# ---------------------------------------------------------------------------
# Secrets (-t secrets): on its own, never part of a database restore
# ---------------------------------------------------------------------------
STAGE=""
cleanup_stage() {
    # Root-owned on Linux, so through the helper.
    if [[ -n "$STAGE" && -d "${SCRIPT_DIR}/${STAGE}" ]]; then
        docker run --rm -v "${SCRIPT_DIR}:/project" "$HELPER_IMAGE" rm -rf "/project/${STAGE:?}" || true
    fi
}

restore_secrets() {
    local names name dir tier answer replaced volume=false rc=0

    # Running containers keep the old files open, and a changed .env breaks them.
    for dir in "$SCRIPT_DIR" "$(cd "$SCRIPT_DIR" && pwd -P)"; do
        if [[ -n "$(docker ps -q --filter "label=com.docker.compose.project.working_dir=${dir}")" ]]; then
            echo "ERROR: this stack is running.  Stop it first: docker compose stop" >&2
            exit 1
        fi
    done

    if [[ -z "$SECRETS_FILE" ]]; then
        SECRETS_FILE="$(find_latest "$BACKUP_DIR" "nautobot_secrets_*.tar.gz.enc")"
    fi
    if [[ -z "$SECRETS_FILE" || ! -f "$SECRETS_FILE" ]]; then
        echo "ERROR: Secrets backup not found: ${SECRETS_FILE:-no nautobot_secrets_*.tar.gz.enc in ${BACKUP_DIR}}" >&2
        exit 1
    fi

    # The saved passphrase may be a newer one than the backup's.
    if ! passphrase_saved || ! crypt -d -in "$SECRETS_FILE" 2>/dev/null | gzip -t 2>/dev/null; then
        if [[ ! -t 0 ]]; then
            echo "ERROR: ${PASS_FILE} is missing or doesn't open this backup, and there is" >&2
            echo "  no terminal to ask for the passphrase.  Nothing changed." >&2
            exit 1
        fi
        IFS= read -rs -p "Passphrase of ${SECRETS_FILE##*/}: " SECRETS_PASS; echo >&2
        if [[ -z "$SECRETS_PASS" ]] || ! crypt -d -in "$SECRETS_FILE" 2>/dev/null | gzip -t 2>/dev/null; then
            echo "ERROR: wrong passphrase, or the file is damaged.  Nothing changed." >&2
            exit 1
        fi
    fi

    # Only what backup.sh puts in.
    if ! names="$(crypt -d -in "$SECRETS_FILE" | tar tzf -)"; then
        echo "ERROR: ${SECRETS_FILE} does not hold a readable archive.  Nothing changed." >&2
        exit 1
    fi
    while IFS= read -r name; do
        case "/${name}/" in
            */../*) ;;
            /.env/|/docker-compose.override.yml/|/Caddyfile/) continue ;;
            /secrets/*|/certs/*|/firmware/certs/*|/answer-service/certs/*) continue ;;
        esac
        echo "ERROR: the archive has a path that backup.sh does not write.  Nothing changed." >&2
        exit 1
    done <<< "$names"

    echo "Nautobot Restore"
    echo "  Secrets:  ${SECRETS_FILE}"
    echo "  Replaces .env, secrets/, certs/ and the other certificate folders, as far as"
    echo "  the backup has them."
    echo ""
    tier="$(env_value NAUTOBOT_ENV)"
    if [[ -n "$tier" && "$tier" != "lab" ]]; then
        printf "Type the environment name '%s' to continue: " "$tier"
        read -r answer
        [[ "$answer" == "$tier" ]] || { echo "Aborted."; exit 0; }
    else
        printf 'Continue? [y/N] '
        read -r answer
        [[ "$answer" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
    fi

    # Unpack in a container that sees only this folder: no path or link in the
    # archive can reach anything else.
    trap cleanup_stage EXIT
    STAGE=".secrets-restore.$$"
    (umask 077 && mkdir "${SCRIPT_DIR}/${STAGE}")
    if ! crypt -d -in "$SECRETS_FILE" | docker run --rm -i -v "${SCRIPT_DIR}/${STAGE}:/stage" "$HELPER_IMAGE" \
        sh -c 'cd /stage && tar xzf - && [ -z "$(find . ! -type f ! -type d)" ]'; then
        echo "ERROR: could not unpack the archive, or it holds links.  Nothing changed." >&2
        exit 1
    fi

    if docker volume inspect nautobot_postgres_data >/dev/null 2>&1; then volume=true; fi
    replaced=".secrets-replaced_$(date +%Y%m%d_%H%M%S)"
    docker run --rm -v "${SCRIPT_DIR}:/project" -w /project "$HELPER_IMAGE" sh -ec '
        stage=$1 replaced=$2 uid=$3 gid=$4 container_gid=$5 volume=$6; shift 6
        password() { grep "^POSTGRES_PASSWORD=" "$1" | tail -n 1; }
        if [ "$volume" = true ] && [ -f .env ] && [ -f "$stage/.env" ] \
            && [ "$(password .env)" != "$(password "$stage/.env")" ]; then
            exit 3
        fi
        mkdir -m 700 "$replaced"
        chown "$uid:$gid" "$replaced"
        for item in "$@"; do
            [ -e "$stage/$item" ] || continue
            if [ -e "$item" ]; then
                mkdir -p "$replaced/$(dirname "$item")"
                mv "$item" "$replaced/$item"
            fi
            mkdir -p "$(dirname "$item")"
            mv "$stage/$item" "$item"
            chown -R "$uid:$gid" "$item"
        done
        # The backup leaves out the files that git tracks: put them back.
        (cd "$replaced" && find . -name README.md -o -name .gitkeep -o -name .gitignore) | while read -r file; do
            mkdir -p "$(dirname "$file")"
            mv "$replaced/$file" "$file"
        done
        for item in secrets certs; do
            if [ -d "$item" ]; then chown -R "$uid:$container_gid" "$item"; fi
        done
        chown -R "$uid:$gid" "$replaced"
        # Nothing is left in it on a new server.
        find "$replaced" -depth -type d -empty -exec rmdir {} \;
    ' sh "$STAGE" "$replaced" "$(id -u)" "$(id -g)" "$NAUTOBOT_GID" "$volume" "${SECRET_ITEMS[@]}" || rc=$?
    if [[ $rc -eq 3 ]]; then
        echo "ERROR: the backup's .env has another database password than this install, and the" >&2
        echo "  existing database keeps its own.  Nothing changed.  On a new server, restore the" >&2
        echo "  secrets before the first ./setup.sh." >&2
        exit 1
    elif [[ $rc -ne 0 ]]; then
        echo "ERROR: the restore stopped part way.  Files already replaced are in ./${replaced}/." >&2
        exit 1
    fi

    echo "Secrets restored."
    if [[ -d "${SCRIPT_DIR}/${replaced}" ]]; then
        echo "  The files they replaced are in ./${replaced}/, unencrypted: delete it when all works."
    fi
    echo "  Next: ./setup.sh --build --start --wait   (keeps this .env, corrects the permissions)"
    echo "  Then: ./restore.sh                        (database and media)"
}

if [[ "$RESTORE_TYPE" == "secrets" ]]; then
    restore_secrets
    exit 0
fi

# -t all: pair the two files from the SAME backup run.  The database file
# anchors the pair (the newest one, or --db-file); the media file of that run
# is looked up next to it.  A given --media-file anchors a missing database
# file the same way.
if [[ "$RESTORE_TYPE" == "all" ]]; then
    if [[ -z "$DB_FILE" && -z "$MEDIA_FILE" ]]; then
        DB_FILE="$(find_latest "$BACKUP_DIR" "${DB_PATTERNS[@]}")"
    fi
    if [[ -n "$DB_FILE" && -z "$MEDIA_FILE" ]]; then
        PAIR_TS="$(backup_ts "$DB_FILE")"
        if [[ -n "$PAIR_TS" ]]; then
            MEDIA_FILE="$(find_latest "$(dirname "$DB_FILE")" \
                "nautobot_media_*${PAIR_TS}.tar.gz" "nautobot_media_*${PAIR_TS}.tgz" \
                "nautobot-media-*${PAIR_TS}*.tar.gz" "nautobot-media-*${PAIR_TS}*.tgz")"
        fi
    elif [[ -z "$DB_FILE" && -n "$MEDIA_FILE" ]]; then
        PAIR_TS="$(backup_ts "$MEDIA_FILE")"
        if [[ -n "$PAIR_TS" ]]; then
            DB_FILE="$(find_latest "$(dirname "$MEDIA_FILE")" \
                "nautobot_db_*${PAIR_TS}.sql.gz" "nautobot_db_*${PAIR_TS}.sql" \
                "nautobot-db-*${PAIR_TS}*.sql.gz" "nautobot-db-*${PAIR_TS}*.sql")"
        fi
    fi
fi

if [[ "$RESTORE_TYPE" == "db" || "$RESTORE_TYPE" == "all" ]]; then
    if [[ -z "$DB_FILE" ]]; then
        DB_FILE="$(find_latest "$BACKUP_DIR" "${DB_PATTERNS[@]}")"
        if [[ -z "$DB_FILE" ]]; then
            echo "ERROR: No database backup found in ${BACKUP_DIR}." >&2
            echo "  Use --db-file to specify a file, or run ./backup.sh first." >&2
            exit 1
        fi
    fi
    if [[ ! -f "$DB_FILE" ]]; then
        echo "ERROR: Database backup not found: ${DB_FILE}" >&2
        exit 1
    fi
fi

if [[ "$RESTORE_TYPE" == "media" || "$RESTORE_TYPE" == "all" ]]; then
    if [[ -z "$MEDIA_FILE" ]]; then
        MEDIA_FILE="$(find_latest "$BACKUP_DIR" "${MEDIA_PATTERNS[@]}")"
        if [[ -z "$MEDIA_FILE" ]]; then
            echo "ERROR: No media backup found in ${BACKUP_DIR}." >&2
            echo "  Use --media-file to specify a file, or run ./backup.sh first." >&2
            exit 1
        fi
    fi
    if [[ ! -f "$MEDIA_FILE" ]]; then
        echo "ERROR: Media backup not found: ${MEDIA_FILE}" >&2
        exit 1
    fi
fi

if [[ "$RESTORE_TYPE" == "all" ]]; then
    DB_TS="$(backup_ts "$DB_FILE")"
    MEDIA_TS="$(backup_ts "$MEDIA_FILE")"
    if [[ -z "$DB_TS" || "$DB_TS" != "$MEDIA_TS" ]]; then
        echo "WARNING: the database and media backups are not from the same backup run" >&2
        echo "  (${DB_TS:-no timestamp} vs ${MEDIA_TS:-no timestamp}).  Use --db-file and --media-file" >&2
        echo "  to pick a matching pair, or -t db / -t media to restore one of them." >&2
    fi
fi

# ---------------------------------------------------------------------------
# Check the files before anything is changed
# ---------------------------------------------------------------------------
read_dump() {
    if [[ "$1" == *.gz ]]; then gunzip -c "$1"; else cat "$1"; fi
}

# Compare dotted versions over the components both have, so a train such as
# 3.3 (from .env) equals 3.3.2.  Prints -1, 0 or 1.
ver_cmp() {
    local IFS=. i x y
    local -a a b
    a=( $1 ); b=( $2 )
    for (( i = 0; i < ${#a[@]} && i < ${#b[@]}; i++ )); do
        x="${a[i]%%[!0-9]*}"; y="${b[i]%%[!0-9]*}"
        x=$((10#${x:-0})); y=$((10#${y:-0}))
        if (( x > y )); then echo 1; return; fi
        if (( x < y )); then echo -1; return; fi
    done
    echo 0
}

if [[ "$RESTORE_TYPE" == "db" || "$RESTORE_TYPE" == "all" ]]; then
    echo "Checking ${DB_FILE}..."
    if [[ "$DB_FILE" == *.gz ]] && ! gzip -t "$DB_FILE" 2>/dev/null; then
        echo "ERROR: ${DB_FILE} is not a valid gzip file (truncated or corrupt) — nothing changed." >&2
        exit 1
    fi
    DUMP_TAIL="$(read_dump "$DB_FILE" | tail -n 20)"
    if ! printf '%s\n' "$DUMP_TAIL" | grep -q '^-- PostgreSQL database dump complete'; then
        echo "ERROR: ${DB_FILE} does not end with '-- PostgreSQL database dump complete':" >&2
        echo "  it is truncated, or not a pg_dump file.  Nothing changed." >&2
        exit 1
    fi

    # Nautobot version: the backup's (from its _v<version>_ filename) against
    # the target's (the running container, else NAUTOBOT_VERSION in .env).
    # An older schema is migrated forward when Nautobot starts; a newer one
    # cannot be run by older code.
    BK_VER="$(basename "$DB_FILE" | sed -n 's/.*_v\([0-9][0-9.]*[0-9]\)_.*/\1/p')"
    TGT_VER=""
    TGT_FROM=""
    if docker inspect --format '{{.State.Running}}' nautobot 2>/dev/null | grep -q true; then
        TGT_VER="$(docker exec nautobot nautobot-server version 2>/dev/null \
            | sed -n 's/^Nautobot version:[[:space:]]*\([0-9][0-9.]*\).*/\1/p' | head -1 || true)"
        TGT_FROM="running nautobot container"
    fi
    if [[ -z "$TGT_VER" ]]; then
        TGT_VER="$(env_value NAUTOBOT_VERSION)"
        TGT_VER="${TGT_VER%%-py*}"
        [[ "$TGT_VER" =~ ^[0-9]+(\.[0-9]+)*$ ]] || TGT_VER=""
        TGT_FROM="NAUTOBOT_VERSION in .env"
    fi
    TGT_VER="${TGT_VER%.}"
    if [[ -z "$BK_VER" || -z "$TGT_VER" ]]; then
        echo "  Note: cannot compare Nautobot versions (backup: ${BK_VER:-unknown}, target: ${TGT_VER:-unknown})."
    elif [[ "$(ver_cmp "$BK_VER" "$TGT_VER")" == 1 ]]; then
        if [[ "$FORCE_VERSION" == true ]]; then
            echo "WARNING: the backup is from Nautobot ${BK_VER}, newer than the target ${TGT_VER}" >&2
            echo "  (${TGT_FROM}) — restoring anyway (--force-version)." >&2
        else
            echo "REFUSING: the backup is from Nautobot ${BK_VER}, newer than the target ${TGT_VER}" >&2
            echo "  (${TGT_FROM}).  Older Nautobot code cannot run a newer database schema." >&2
            echo "  Move the stack to ${BK_VER} first (./setup.sh -v / --upgrade), or pass" >&2
            echo "  --force-version if you know better.  Nothing changed." >&2
            exit 1
        fi
    elif [[ "$(ver_cmp "$(echo "$BK_VER" | cut -d. -f1-2)" "$(echo "$TGT_VER" | cut -d. -f1-2)")" != 0 ]]; then
        echo "WARNING: the backup is from Nautobot ${BK_VER}, the target runs ${TGT_VER} (${TGT_FROM})." >&2
        echo "  Nautobot migrates the restored database forward when it starts; check the" >&2
        echo "  release notes for the versions in between." >&2
    fi

    # PostgreSQL major: the dump's (pg_dump header) against the db container's.
    DUMP_PG="$(read_dump "$DB_FILE" | head -n 40 \
        | sed -n 's/^-- Dumped from database version \([0-9][0-9]*\).*/\1/p' | head -1 || true)"
    SERVER_PG="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' nautobot-db 2>/dev/null \
        | sed -n 's/^PG_MAJOR=//p' | head -1 || true)"
    if [[ -n "$DUMP_PG" && -n "$SERVER_PG" && "$DUMP_PG" != "$SERVER_PG" ]]; then
        if (( DUMP_PG > SERVER_PG )); then
            echo "WARNING: the dump is from PostgreSQL ${DUMP_PG}, the db container runs ${SERVER_PG}:" >&2
            echo "  loading into an older PostgreSQL may fail (the current database stays intact if it does)." >&2
        else
            echo "  Note: the dump is from PostgreSQL ${DUMP_PG}; the db container runs ${SERVER_PG}."
        fi
    fi
fi

if [[ "$RESTORE_TYPE" == "media" || "$RESTORE_TYPE" == "all" ]]; then
    echo "Checking ${MEDIA_FILE}..."
    # tar reads the whole archive, so a truncated or corrupt one fails here.
    if ! tar tzf "$MEDIA_FILE" >/dev/null 2>&1; then
        echo "ERROR: ${MEDIA_FILE} is not a readable tar.gz archive (truncated or corrupt) — nothing changed." >&2
        exit 1
    fi
fi
echo ""

# ---------------------------------------------------------------------------
# Read NAUTOBOT_ENV from .env (default: lab) for the environment-tier guard
# ---------------------------------------------------------------------------
# Lighter guard than reset.sh / load-test-data.sh: no --allow-production-destroy
# override flag, since the operator already specified the backup file.  But on
# non-lab tiers we replace the y/N prompt with a typed-env-name prompt so
# muscle-memory "y" doesn't trigger.

NAUTOBOT_ENV_VALUE="$(env_value NAUTOBOT_ENV)"
NAUTOBOT_ENV_VALUE="${NAUTOBOT_ENV_VALUE:-MISSING}"

case "$NAUTOBOT_ENV_VALUE" in
    lab)
        USE_ENV_NAME_PROMPT=false
        ;;
    staging|production)
        USE_ENV_NAME_PROMPT=true
        ;;
    MISSING|"")
        echo "WARNING: NAUTOBOT_ENV not set in .env — treating as 'lab'." >&2
        echo "  Set NAUTOBOT_ENV=lab|staging|production explicitly to silence." >&2
        USE_ENV_NAME_PROMPT=false
        ;;
    *)
        echo "ERROR: NAUTOBOT_ENV='$NAUTOBOT_ENV_VALUE' is not one of lab|staging|production." >&2
        exit 1
        ;;
esac

# psql against the maintenance database; the first error fails the call.
pg() {
    docker exec nautobot-db psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d postgres -At \
        -c 'SET client_min_messages = warning' -c "$1"
}

# Restart exactly the app containers this script stopped.
restart_app() {
    if [[ "$APP_STOPPED" != true ]]; then
        return 0
    fi
    echo "Restarting Nautobot app containers: ${RUNNING_APP}"
    # `start`, NOT `up -d`: up may recreate containers or even the project
    # network on unrelated config drift (e.g. a pending NAUTOBOT_NETWORK_SUBNET
    # change) — mid-restore is no place for that.  A start failure must not
    # report the completed restore as failed, so it downgrades to a warning.
    # shellcheck disable=SC2086  # intentional word-splitting of service names
    if ! docker compose --project-directory "$SCRIPT_DIR" start ${RUNNING_APP}; then
        echo "WARNING: could not restart: ${RUNNING_APP}" >&2
        echo "  Start manually:  docker compose --project-directory \"${SCRIPT_DIR}\" up -d" >&2
    fi
    APP_STOPPED=false
}

# ---------------------------------------------------------------------------
# Confirmation
# ---------------------------------------------------------------------------
echo "Nautobot Restore"
echo ""
if [[ "$RESTORE_TYPE" == "db" || "$RESTORE_TYPE" == "all" ]]; then
    echo "  Database:    ${DB_FILE}"
fi
if [[ "$RESTORE_TYPE" == "media" || "$RESTORE_TYPE" == "all" ]]; then
    echo "  Media:       ${MEDIA_FILE}"
fi
echo "  Environment: ${NAUTOBOT_ENV_VALUE}"
echo ""
echo "WARNING: This will overwrite current data."
if [[ "$RESTORE_TYPE" == "db" || "$RESTORE_TYPE" == "all" ]]; then
    echo "  The current database is kept as ${DB_OLD}."
fi
if [[ "$RESTORE_TYPE" == "media" || "$RESTORE_TYPE" == "all" ]]; then
    echo "  The current media files are replaced; this cannot be undone."
fi
echo ""

if [[ "$USE_ENV_NAME_PROMPT" == true ]]; then
    printf 'Type %q to confirm restore on the %s tier: ' "$NAUTOBOT_ENV_VALUE" "$NAUTOBOT_ENV_VALUE"
    read -r CONFIRM
    if [[ "$CONFIRM" != "$NAUTOBOT_ENV_VALUE" ]]; then
        echo "Aborted."
        exit 0
    fi
else
    printf "Continue? [y/N] "
    read -r CONFIRM
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        echo "Aborted."
        exit 0
    fi
fi
echo ""

# ---------------------------------------------------------------------------
# Database restore
# ---------------------------------------------------------------------------
if [[ "$RESTORE_TYPE" == "db" || "$RESTORE_TYPE" == "all" ]]; then
    echo "Restoring database from ${DB_FILE}..."

    # Postgres refuses to rename a database that has live sessions, and the
    # stack holds one even at idle (celery beat's scheduler polls the DB).
    # Quiesce the app containers (straggler sessions are ended at the swap
    # below), or the swap fails with "database is being accessed by other
    # users" — and a running app would keep writing to the old database.
    # Only the containers that are RUNNING are recorded and stopped, so the
    # restart below never boots a container the operator had deliberately
    # down (and a stack with no app containers — e.g. mid Postgres upgrade,
    # after `docker compose down` — skips the stop/start entirely).
    for pair in "nautobot:nautobot" "celery_worker:nautobot-celery-worker" \
                "celery_beat:nautobot-celery-beat"; do
        if docker inspect --format '{{.State.Running}}' "${pair#*:}" 2>/dev/null | grep -q true; then
            RUNNING_APP="${RUNNING_APP}${pair%%:*} "
        fi
    done
    if [[ -n "$RUNNING_APP" ]]; then
        echo "  Stopping Nautobot app containers (restarted after the restore): ${RUNNING_APP}"
        APP_STOPPED=true
        # shellcheck disable=SC2086  # intentional word-splitting of service names
        docker compose --project-directory "$SCRIPT_DIR" stop ${RUNNING_APP}
    fi

    # Load into a separate database; the current one is replaced only once
    # the whole dump has loaded (ON_ERROR_STOP: the first error fails it).
    echo "  Loading SQL dump into a new database (${DB_TMP})..."
    pg "DROP DATABASE IF EXISTS \"${DB_TMP}\" WITH (FORCE);"
    pg "CREATE DATABASE \"${DB_TMP}\" OWNER \"${DB_USER}\" TEMPLATE template0;"
    DB_LOADING=true
    if ! read_dump "$DB_FILE" \
        | docker exec -i nautobot-db psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_TMP" >/dev/null; then
        DB_LOADING=false
        echo "ERROR: the SQL load failed (see the psql error above).  The current ${DB_NAME}" >&2
        echo "  database was not changed." >&2
        pg "DROP DATABASE IF EXISTS \"${DB_TMP}\" WITH (FORCE);" || true
        restart_app
        exit 1
    fi
    DB_LOADING=false

    # Swap: block new sessions to the current database, end the remaining
    # ones, rename it out of the way, then rename the restored one in.
    echo "  Swapping in the restored database..."
    had_old=false
    if [[ "$(pg "SELECT 1 FROM pg_database WHERE datname = '${DB_NAME}';")" == 1 ]]; then
        had_old=true
        DB_SWAPPING=true
        pg "ALTER DATABASE \"${DB_NAME}\" ALLOW_CONNECTIONS false;"
        renamed=false
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            pg "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
                WHERE datname = '${DB_NAME}' AND pid <> pg_backend_pid();" >/dev/null || true
            if pg "ALTER DATABASE \"${DB_NAME}\" RENAME TO \"${DB_OLD}\";" 2>/dev/null; then
                renamed=true
                break
            fi
            sleep 1
        done
        if [[ "$renamed" != true ]]; then
            DB_SWAPPING=false
            pg "ALTER DATABASE \"${DB_NAME}\" ALLOW_CONNECTIONS true;" || true
            echo "ERROR: sessions kept reconnecting to ${DB_NAME}, so it could not be replaced." >&2
            echo "  The current database is unchanged; the restored copy is in ${DB_TMP}." >&2
            restart_app
            exit 1
        fi
        pg "ALTER DATABASE \"${DB_OLD}\" ALLOW_CONNECTIONS true;" || true
    fi
    if ! pg "ALTER DATABASE \"${DB_TMP}\" RENAME TO \"${DB_NAME}\";"; then
        DB_SWAPPING=false
        echo "ERROR: could not rename ${DB_TMP} to ${DB_NAME}.  Put the old database back with:" >&2
        echo "  docker exec nautobot-db psql -U ${DB_USER} -d postgres -c 'ALTER DATABASE \"${DB_OLD}\" RENAME TO \"${DB_NAME}\";'" >&2
        restart_hint
        exit 1
    fi
    DB_SWAPPING=false
    echo "  Database restored."
    if [[ "$had_old" == true ]]; then
        echo "  The previous database is kept as ${DB_OLD}.  Once the restore checks out, drop it:"
        echo "    docker exec nautobot-db psql -U ${DB_USER} -d postgres -c 'DROP DATABASE \"${DB_OLD}\";'"
    fi
fi

# ---------------------------------------------------------------------------
# Media restore
# ---------------------------------------------------------------------------
if [[ "$RESTORE_TYPE" == "media" || "$RESTORE_TYPE" == "all" ]]; then
    echo "Restoring media files from ${MEDIA_FILE}..."
    # Resolve to absolute path for the Docker bind-mount.
    MEDIA_FILE_ABS="$(cd "$(dirname "$MEDIA_FILE")" && pwd)/$(basename "$MEDIA_FILE")"
    MEDIA_FILE_NAME="$(basename "$MEDIA_FILE")"
    # Extract into a directory inside the volume first and swap only after a
    # complete extraction, so a failure (bad archive, full disk) leaves the
    # current files in place.  The filename and ids are positional arguments
    # to sh, never spliced into the script text.
    # shellcheck disable=SC2016  # $1..$3 expand inside the helper's sh
    docker run --rm \
        -v "${MEDIA_VOLUME}:/data" \
        -v "$(dirname "$MEDIA_FILE_ABS"):/backup:ro" \
        "$HELPER_IMAGE" sh -c '
            set -e
            tmp=/data/.restore-tmp
            rm -rf "$tmp"
            mkdir "$tmp"
            trap "rm -rf /data/.restore-tmp" EXIT
            tar xzf "/backup/$1" -C "$tmp"
            trap - EXIT
            find /data -mindepth 1 -maxdepth 1 ! -name .restore-tmp -exec rm -rf {} \;
            find "$tmp" -mindepth 1 -maxdepth 1 -exec mv {} /data/ \;
            rmdir "$tmp"
            chown -R "$2:$3" /data
        ' _ "$MEDIA_FILE_NAME" "$NAUTOBOT_UID" "$NAUTOBOT_GID"
    echo "  Media files restored."
fi

# ---------------------------------------------------------------------------
# Restart what we stopped
# ---------------------------------------------------------------------------
restart_app

echo ""
echo "Restore complete."
