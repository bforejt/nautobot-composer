#!/usr/bin/env bash
# =============================================================================
# reset.sh — Fully reset the Nautobot Docker Compose project
#
# Stops all containers, removes ALL project volumes — the core stack plus the
# opt-in GitLab, firmware, answer-service, and tacacs add-ons — deletes the
# .env file, and removes built images.  A full reset is the DEFAULT; use the
# --keep-* switches to exclude an add-on's containers/volumes or the .env file
# from the wipe.
#
# THIS IS DESTRUCTIVE — all Nautobot, GitLab, firmware, answer-service, and
# tacacs data will be lost (minus whatever --keep-* flags exclude).
#
# Usage:
#   ./reset.sh                  Interactive — prompts for confirmation
#   ./reset.sh --force          Skip confirmation prompt
#   ./reset.sh --rebuild        Reset and immediately re-run setup.sh
#   ./reset.sh --keep-gitlab    Reset, but leave GitLab containers + data
#   ./reset.sh --keep-firmware  Reset, but leave the firmware server + images
#   ./reset.sh --keep-answer-service
#                               Reset, but leave the answer service + data
#   ./reset.sh --keep-env       Reset, but keep .env (secrets, profiles)
#   ./reset.sh --dry-run        Show what would be removed/kept, change nothing
# =============================================================================

set -euo pipefail

trap 'echo "ERROR: Script failed at line $LINENO.  Exit code: $?" >&2' ERR

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"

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

# Compose project name — used to name Compose-managed volumes/images and to
# scope the image cleanup below.  Resolved the way Compose resolves it:
# COMPOSE_PROJECT_NAME from the shell, else from .env, else the directory
# name (lower-cased, invalid characters dropped).  Read here, before phase 3
# deletes .env.
PROJECT_DIR="$(basename "$SCRIPT_DIR")"
PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(env_value COMPOSE_PROJECT_NAME)}"
PROJECT_NAME="$(echo "${PROJECT_NAME:-$PROJECT_DIR}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]//g')"

# Also from the old .env, before it is deleted: the profile selection (which
# --rebuild re-enables, and which vouches for unlabelled GitLab volumes) and
# the Nautobot image pin (which --rebuild keeps unless -v is given).
PREV_PROFILES="$(env_value COMPOSE_PROFILES | tr -d ' ')"
PREV_PIN="$(env_value NAUTOBOT_VERSION)"
# Optional apps, in the form setup.sh --with-apps takes.  No line = an .env
# from before that switch, whose image had Design Builder.
PREV_APPS="$(env_value NAUTOBOT_APPS | tr '[:upper:]' '[:lower:]' | tr -s ', \t' ',' | sed 's/^,//; s/,$//')"
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^NAUTOBOT_APPS=' "$ENV_FILE"; then
    PREV_APPS="design-builder"
fi

# The same files a plain `docker compose` in this directory uses (as in
# setup.sh): docker-compose.yml plus docker-compose.override.yml when present.
COMPOSE_FILES=( -f "${SCRIPT_DIR}/docker-compose.yml" )
OVERRIDE_FILE=""
for f in docker-compose.override.yml docker-compose.override.yaml; do
    if [[ -f "${SCRIPT_DIR}/${f}" ]]; then
        COMPOSE_FILES+=( -f "${SCRIPT_DIR}/${f}" )
        OVERRIDE_FILE="$f"
        break
    fi
done

# Every volume the project can create, grouped by what owns it, so a reset
# wipes the ENTIRE project by default and the --keep-* switches can exclude
# an add-on's group.  Two naming schemes are in play:
#   * external volumes (created by setup.sh) use their exact names, no prefix;
#   * Compose-managed volumes (the firmware and answer-service add-ons) are
#     project-prefixed by Compose, e.g. "<project>_nautobot_firmware".
# Volumes that don't exist are skipped (see phase [2/4]), so listing ones the
# user never created is harmless.
CORE_VOLUMES=(
    # Core stack (external).  Jobs are a bind mount (./jobs), not a volume.
    "nautobot_media"
    "nautobot_git"
    "nautobot_postgres_data"
    "nautobot_redis_data"
)
if [[ -n "$OVERRIDE_FILE" ]]; then
    # The production Caddy overlay (docker-compose.override.prod.yml.example):
    # Compose-managed, project-prefixed.  Holds Caddy's ACME account and
    # certificates — a rebuild requests new ones.
    CORE_VOLUMES+=( "${PROJECT_NAME}_caddy_data" "${PROJECT_NAME}_caddy_config" )
fi
GITLAB_VOLUMES=(
    # GitLab — opt-in profile (external).  Generic names, so besides the
    # checks every volume gets (see "Volume ownership" below) an unlabelled
    # one is only this project's when gitlab is in its COMPOSE_PROFILES, and
    # the three are removed or kept together.
    "gitlab_config"
    "gitlab_logs"
    "gitlab_data"
)
FIRMWARE_VOLUMES=(
    # Firmware server — opt-in profile (Compose-managed, project-prefixed)
    "${PROJECT_NAME}_nautobot_firmware"
    "${PROJECT_NAME}_nautobot_firmware_db"
)
ANSWER_VOLUMES=(
    # NFV answer service — opt-in profile (Compose-managed, project-prefixed).
    # One-time install keys + archived install reports.  The service's other
    # durable state (./secrets/nodes/, ./answer-service/certs/) lives in host
    # bind mounts, which reset never touches.
    "${PROJECT_NAME}_nautobot_answer_data"
)
TACACS_VOLUMES=(
    # TACACS+ server — opt-in profile (Compose-managed, project-prefixed).
    # Rendered last-good config + accounting logs.  Per-device key files live
    # in the ./secrets bind mount, which reset never touches.
    "${PROJECT_NAME}_nautobot_tacacs"
)
# ALL_VOLUMES / KEPT_VOLUMES are assembled after argument parsing, once the
# --keep-* switches are known.

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------

FORCE=false
REBUILD=false
ALLOW_PROD_DESTROY=false
KEEP_GITLAB=false
KEEP_FIRMWARE=false
KEEP_ANSWER_SERVICE=false
KEEP_TACACS=false
KEEP_ENV=false
DRY_RUN=false
# Forwarded to setup.sh on --rebuild.  Empty arrays = use setup.sh defaults.
SETUP_VERSION_ARGS=()
SETUP_PYTHON_ARGS=()

usage() {
    cat <<EOF
Usage: $0 [--force] [--keep-gitlab] [--keep-firmware] [--keep-answer-service]
          [--keep-tacacs] [--keep-env] [--dry-run]
          [--allow-production-destroy] [--rebuild [-v VERSION] [-p PYTHON]]

  --force                       Skip the standard 'type "reset" to confirm'
                                prompt.  Has NO effect on the production
                                env-name prompt — that one is unconditional.
  --keep-gitlab                 Leave the GitLab add-on alone: its container
                                keeps running and gitlab_config/logs/data
                                volumes are not removed.
  --keep-firmware               Leave the firmware add-on alone: its containers
                                keep running, the nautobot_firmware* volumes
                                and the built firmware-download image survive.
                                NOTE: unless you also pass --keep-env, the
                                regenerated .env gets a NEW firmware admin
                                password that the surviving Filebrowser DB
                                does not know — the OLD password stays valid.
  --keep-answer-service         Leave the answer-service add-on alone: its
                                container keeps running, the
                                nautobot_answer_data volume (one-time install
                                keys, install reports) and a pre-pin local
                                build survive (the pulled ghcr.io image is
                                never swept).  The firmware volume it mounts
                                is kept too, even without --keep-firmware.  Host bind mounts (./secrets,
                                ./answer-service/certs) are never touched by
                                reset either way.
                                NOTE: the core reset wipes Nautobot's DB, so
                                the kept container's ANSWER_NAUTOBOT_TOKEN is
                                stale — set a fresh token in .env and restart
                                the service after the rebuild.
  --keep-tacacs                 Leave the TACACS+ add-on alone: its container
                                keeps running, the nautobot_tacacs volume
                                (rendered config, accounting logs) and built
                                image survive.  Per-device key files live in
                                the ./secrets/tacacs bind mount, never touched
                                by reset either way.
                                NOTE: without --keep-env, the regenerated .env
                                gets a NEW TACACS_DEFAULT_KEY (the kept
                                container keeps serving the OLD key until it is
                                recreated — re-sync device configs first) AND a
                                stale TACACS_NAUTOBOT_TOKEN, since the core
                                reset wipes Nautobot's DB: set a fresh token in
                                .env and recreate the container to resume
                                Nautobot reconciliation.
  --keep-env                    Keep the .env file (secrets, passwords,
                                COMPOSE_PROFILES selection).
  --dry-run                     Print what would be stopped/removed/kept and
                                exit without changing anything.  Skips all
                                confirmation prompts; ignores --rebuild.
  --allow-production-destroy    Permit reset when NAUTOBOT_ENV is 'staging' or
                                'production'.  Even with this flag, you must
                                type the env name to confirm.  Without this
                                flag, reset.sh refuses on non-lab tiers.
  --rebuild                     After reset, run 'setup.sh --build --start --wait'
                                to bring the stack back up automatically.
                                Profiles enabled in the old .env are re-enabled
                                (forwarded to setup.sh as --with-* flags), and
                                its NAUTOBOT_VERSION is kept (forwarded as
                                -v/-p) unless -v is given.
  -v, --version VERSION         Nautobot version to rebuild against (passed to
                                setup.sh).  Only valid with --rebuild.
  -p, --python  PYTHON          Python version suffix (passed to setup.sh).
                                Only valid with --rebuild.
  -h, --help                    Show this help message

Examples:
  ./reset.sh                                   # lab: confirm, then full reset
  ./reset.sh --force                           # lab: silent full reset
  ./reset.sh --force --rebuild                 # lab: silent nuke + rebuild
  ./reset.sh --rebuild -v 2.4                  # lab: confirm, rebuild on 2.4
  ./reset.sh --keep-firmware --keep-env        # reset core, keep firmware + secrets
  ./reset.sh --dry-run --keep-gitlab           # preview a GitLab-sparing reset
  ./reset.sh --allow-production-destroy        # production: type env-name to confirm
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --force)
            FORCE=true
            shift
            ;;
        --rebuild)
            REBUILD=true
            shift
            ;;
        --allow-production-destroy)
            ALLOW_PROD_DESTROY=true
            shift
            ;;
        --keep-gitlab)
            KEEP_GITLAB=true
            shift
            ;;
        --keep-firmware)
            KEEP_FIRMWARE=true
            shift
            ;;
        --keep-answer-service)
            KEEP_ANSWER_SERVICE=true
            shift
            ;;
        --keep-tacacs)
            KEEP_TACACS=true
            shift
            ;;
        --keep-env)
            KEEP_ENV=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -v|--version)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "ERROR: $1 requires a non-empty value." >&2
                exit 1
            fi
            SETUP_VERSION_ARGS=( -v "$2" )
            shift 2
            ;;
        -p|--python)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "ERROR: $1 requires a non-empty value." >&2
                exit 1
            fi
            SETUP_PYTHON_ARGS=( -p "$2" )
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# -v / -p only make sense when we're going to invoke setup.sh.  Catch the
# nonsensical combo early rather than silently ignoring the flags.
if [[ "$REBUILD" != true ]]; then
    if [[ ${#SETUP_VERSION_ARGS[@]} -gt 0 || ${#SETUP_PYTHON_ARGS[@]} -gt 0 ]]; then
        echo "ERROR: -v and -p are only meaningful with --rebuild." >&2
        usage >&2
        exit 1
    fi
elif [[ "$KEEP_ENV" != true ]]; then
    # setup.sh would refuse an unknown app only after everything is deleted.
    KNOWN_APPS=" $(cat "${SCRIPT_DIR}"/requirements-*.x.txt | sed -n 's/^#@\([a-z0-9-]*\) .*/\1/p' | tr '\n' ' ')"
    set -f   # split on purpose; a '*' in .env must not match files
    for app in ${PREV_APPS//,/ }; do
        if [[ "$KNOWN_APPS" != *" $app "* ]]; then
            echo "ERROR: NAUTOBOT_APPS in .env names '${app}', which is not an optional app" >&2
            echo "       (README: Optional Apps).  Remove it there.  Nothing was changed." >&2
            exit 1
        fi
    done
    set +f
fi

# The tier guard reads NAUTOBOT_ENV from .env.  A .env that exists but cannot
# be read must not pass as "not set" (= lab): refuse instead.
if [[ -e "$ENV_FILE" && ( ! -f "$ENV_FILE" || ! -r "$ENV_FILE" ) ]]; then
    echo "ERROR: ${ENV_FILE} exists but cannot be read, so the environment tier" >&2
    echo "  (NAUTOBOT_ENV) cannot be checked.  Refusing to reset.  Fix its" >&2
    echo "  permissions, or run as the user that owns it." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Assemble the deletion scope from the --keep-* switches
# ---------------------------------------------------------------------------

# Volumes to remove (phase 2) — also drives the phantom-container sweep in
# phase 1: containers attached only to kept volumes are never scanned, so
# kept add-ons keep running through the reset.
ALL_VOLUMES=( "${CORE_VOLUMES[@]}" )
KEPT_SUMMARY=()

# Compose services of the kept add-ons: their containers are left out of the
# phantom-container sweep in phase 1, and a volume one of them mounts is kept.
KEPT_SERVICES=" "
if [[ "$KEEP_GITLAB" == true ]]; then
    KEPT_SUMMARY+=( "GitLab add-on (container + volumes: ${GITLAB_VOLUMES[*]})" )
    KEPT_SERVICES+="gitlab "
fi
# (Non-kept GitLab volumes are added after the preflight — see "GitLab
# volume ownership" below.)

if [[ "$KEEP_FIRMWARE" == true ]]; then
    KEPT_SUMMARY+=( "Firmware add-on (containers, volumes: ${FIRMWARE_VOLUMES[*]}, built image)" )
    KEPT_SERVICES+="firmware-filebrowser firmware-download "
else
    ALL_VOLUMES+=( "${FIRMWARE_VOLUMES[@]}" )
fi

if [[ "$KEEP_ANSWER_SERVICE" == true ]]; then
    KEPT_SUMMARY+=( "Answer-service add-on (container, volume: ${ANSWER_VOLUMES[*]}, any pre-pin local build)" )
    KEPT_SERVICES+="answer-service answer-service-preflight "
else
    ALL_VOLUMES+=( "${ANSWER_VOLUMES[@]}" )
fi

if [[ "$KEEP_TACACS" == true ]]; then
    KEPT_SUMMARY+=( "TACACS+ add-on (container, volume: ${TACACS_VOLUMES[*]}, built image)" )
    KEPT_SERVICES+="tacacs "
else
    ALL_VOLUMES+=( "${TACACS_VOLUMES[@]}" )
fi

if [[ "$KEEP_ENV" == true ]]; then
    KEPT_SUMMARY+=( ".env file (secrets, COMPOSE_PROFILES)" )
fi

# Profiles handed to `docker compose down` in phase 1.  Non-kept profiles are
# activated explicitly so their containers are stopped even if COMPOSE_PROFILES
# in .env doesn't list them (ad-hoc `--profile X up` starts).  Kept profiles
# are omitted — and because an explicit COMPOSE_PROFILES env var overrides the
# .env file, `down` won't touch them even when .env enables them.
DOWN_PROFILES=()
[[ "$KEEP_GITLAB"         != true ]] && DOWN_PROFILES+=( gitlab )
[[ "$KEEP_FIRMWARE"       != true ]] && DOWN_PROFILES+=( firmware )
[[ "$KEEP_ANSWER_SERVICE" != true ]] && DOWN_PROFILES+=( answer-service )
[[ "$KEEP_TACACS"         != true ]] && DOWN_PROFILES+=( tacacs )
DOWN_PROFILES_CSV="$(IFS=,; echo "${DOWN_PROFILES[*]-}")"

if [[ "$DRY_RUN" == true ]]; then
    echo "==========================================="
    echo "  DRY RUN — nothing will be changed"
    echo "==========================================="
fi

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------

if ! command -v docker &>/dev/null; then
    echo "ERROR: docker is not installed or not in PATH." >&2
    exit 1
fi
if ! docker info &>/dev/null; then
    echo "ERROR: cannot reach the Docker daemon, so volume ownership cannot be" >&2
    echo "  checked.  Start Docker (or fix its permissions) and run reset.sh again." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Volume ownership — decided before anything is stopped or removed
# ---------------------------------------------------------------------------
# The core and GitLab volumes have fixed, unprefixed names, so a second
# checkout on this host (another clone, a worktree) sees the same volumes.
# setup.sh labels the volumes it creates com.nautobot-composer.project=
# <project>, but a project name is not a checkout (two clones in folders of
# the same name share it), and volumes from before the label have none.  So
# each existing volume is checked against:
#   * its label — another project's name means it is not ours;
#   * the containers that mount it — Compose records each one's checkout
#     folder (com.docker.compose.project.working_dir).  A folder that still
#     exists, is not this one and holds a compose file is a live checkout:
#     not ours.  A folder that is gone is a phantom of a deleted clone, swept
#     in [1/4] as before;
#   * for an unlabelled core volume, evidence that this checkout was ever
#     installed: its .env, or a container of this folder using the volume.
# A core volume that is not ours REFUSES the whole reset: wiping the rest
# (and .env, with the database password) around a kept database helps no
# one.  An add-on or GitLab volume that is not ours is skipped instead.
SCRIPT_REAL="$(cd "$SCRIPT_DIR" && pwd -P)"

compose_dir() {
    local f
    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
        [[ -f "$1/$f" ]] && return 0
    done
    return 1
}

# Print "<class>|<name>|<project>|<service>|<checkout folder>" for a container;
# class is ours, foreign (another live checkout), phantom, plain (not Compose)
# or unknown (could not be inspected — treated like foreign).
container_class() {
    local info name proj svc wd cls
    if ! info="$(docker inspect "$1" --format '{{.Name}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null)"; then
        printf 'unknown|%s|||\n' "$1"
        return 0
    fi
    IFS='|' read -r name proj svc wd <<< "$info"
    name="${name#/}"
    [[ "$proj" == "<no value>" ]] && proj=""
    [[ "$svc" == "<no value>" ]] && svc=""
    [[ "$wd" == "<no value>" ]] && wd=""
    if [[ -z "$wd" ]]; then
        cls=plain
    elif [[ -d "$wd" && ( "$wd" -ef "$SCRIPT_DIR" || "$wd" -ef "$SCRIPT_REAL" ) ]]; then
        cls=ours
    elif [[ -d "$wd" ]] && compose_dir "$wd"; then
        cls=foreign
    else
        cls=phantom
    fi
    printf '%s|%s|%s|%s|%s\n' "$cls" "$name" "$proj" "$svc" "$wd"
}

# Set VERDICT (remove|foreign) and REASON for an existing volume of the
# given kind (core, gitlab or addon).
volume_verdict() {
    local vol="$1" kind="$2" owner cid cls cname cwd has_ours=false
    VERDICT=remove
    REASON=""
    if ! owner="$(docker volume inspect -f '{{index .Labels "com.nautobot-composer.project"}}' "$vol" 2>/dev/null)"; then
        VERDICT=foreign
        REASON="its label could not be read"
        return 0
    fi
    [[ "$owner" == "<no value>" ]] && owner=""
    if [[ -n "$owner" && "$owner" != "$PROJECT_NAME" ]]; then
        VERDICT=foreign
        REASON="labelled for project '${owner}'"
        return 0
    fi
    while IFS= read -r cid; do
        [[ -z "$cid" ]] && continue
        IFS='|' read -r cls cname _ _ cwd <<< "$(container_class "$cid")"
        if [[ "$cls" == foreign ]]; then
            VERDICT=foreign
            REASON="used by container ${cname} of the checkout at ${cwd}"
            return 0
        elif [[ "$cls" == unknown ]]; then
            VERDICT=foreign
            REASON="used by container ${cname}, which could not be inspected"
            return 0
        fi
        [[ "$cls" == ours ]] && has_ours=true
    done < <(docker ps -aq --filter "volume=${vol}" 2>/dev/null || true)
    [[ -n "$owner" ]] && return 0
    if [[ "$kind" == core && ! -f "$ENV_FILE" && "$has_ours" != true ]]; then
        VERDICT=foreign
        REASON="unlabelled, and this checkout has no .env and no container using it"
    elif [[ "$kind" == gitlab && ",${PREV_PROFILES}," != *,gitlab,* ]]; then
        VERDICT=foreign
        REASON="unlabelled, and gitlab is not in this checkout's COMPOSE_PROFILES"
    fi
    return 0
}

REFUSE_NOTES=()   # why a real reset refuses
REFUSE_HINTS=()   # what resolves it
SKIP_NOTES=()     # add-on / GitLab volumes left in place, with the reason
GITLAB_FOREIGN=false

# Another live checkout with the same Compose project name: 'compose down -p
# <name>' in [1/4] would stop its stack, and the project-prefixed add-on
# volumes are shared too.
while IFS= read -r cid; do
    [[ -z "$cid" ]] && continue
    IFS='|' read -r cls cname _ _ cwd <<< "$(container_class "$cid")"
    if [[ "$cls" == foreign ]]; then
        REFUSE_NOTES+=( "container ${cname} belongs to the checkout at ${cwd}, which has the same Compose project name ('${PROJECT_NAME}')" )
        if [[ ${#REFUSE_HINTS[@]} -eq 0 ]]; then
            REFUSE_HINTS+=( "Give one of the two checkouts its own COMPOSE_PROJECT_NAME in .env, or run reset.sh from the checkout you mean to reset." )
        fi
    fi
done < <(docker ps -aq --filter "label=com.docker.compose.project=${PROJECT_NAME}" 2>/dev/null || true)

# Core and add-on volumes (ALL_VOLUMES holds the candidates so far).  A volume
# that does not exist stays listed ([2/4] reports it as not found).
CANDIDATE_VOLUMES=( "${ALL_VOLUMES[@]}" )
ALL_VOLUMES=()
for vol in "${CANDIDATE_VOLUMES[@]}"; do
    if ! docker volume inspect "$vol" &>/dev/null; then
        ALL_VOLUMES+=( "$vol" )
        continue
    fi
    kind=addon
    [[ " ${CORE_VOLUMES[*]} " == *" ${vol} "* ]] && kind=core
    volume_verdict "$vol" "$kind"
    if [[ "$VERDICT" == remove ]]; then
        ALL_VOLUMES+=( "$vol" )
    elif [[ "$kind" == core ]]; then
        REFUSE_NOTES+=( "${vol} — ${REASON}" )
        if [[ "$REASON" == labelled* ]]; then
            REFUSE_HINTS+=( "If ${vol} really is this checkout's (its folder was renamed, or COMPOSE_PROJECT_NAME changed), remove it yourself: docker volume rm ${vol}" )
        elif [[ "$REASON" == unlabelled* ]]; then
            REFUSE_HINTS+=( "If ${vol} really is this checkout's (its .env was deleted), restore .env from a backup, or remove it yourself: docker volume rm ${vol}" )
        fi
    else
        SKIP_NOTES+=( "${vol} — skipped (${REASON})" )
    fi
done

# GitLab: all three or none — a partly wiped GitLab does not start.
if [[ "$KEEP_GITLAB" != true ]]; then
    GL_TAKE=()
    for vol in "${GITLAB_VOLUMES[@]}"; do
        if ! docker volume inspect "$vol" &>/dev/null; then
            GL_TAKE+=( "$vol" )
            continue
        fi
        volume_verdict "$vol" gitlab
        if [[ "$VERDICT" == remove ]]; then
            GL_TAKE+=( "$vol" )
        else
            GITLAB_FOREIGN=true
            SKIP_NOTES+=( "${vol} — skipped (${REASON}; if it is this checkout's: docker volume rm ${vol})" )
        fi
    done
    if [[ "$GITLAB_FOREIGN" == true ]]; then
        for vol in ${GL_TAKE[@]+"${GL_TAKE[@]}"}; do
            if docker volume inspect "$vol" &>/dev/null; then
                SKIP_NOTES+=( "${vol} — skipped (kept with the other GitLab volumes)" )
            fi
        done
    else
        ALL_VOLUMES+=( ${GL_TAKE[@]+"${GL_TAKE[@]}"} )
    fi
fi

if [[ ${#REFUSE_NOTES[@]} -gt 0 ]]; then
    {
        echo ""
        if [[ "$DRY_RUN" == true ]]; then
            echo "A real reset would REFUSE: it would touch another checkout's stack."
        else
            echo "REFUSING: this reset would touch another checkout's stack."
        fi
        for note in "${REFUSE_NOTES[@]}"; do
            echo "  - ${note}"
        done
        echo ""
        echo "  This checkout: ${SCRIPT_DIR} (Compose project '${PROJECT_NAME}')."
        echo "  Run reset.sh from the checkout that owns the stack.  Nothing was changed."
        for hint in ${REFUSE_HINTS[@]+"${REFUSE_HINTS[@]}"}; do
            echo "  ${hint}"
        done
    } >&2
    if [[ "$DRY_RUN" == true ]]; then
        exit 0
    fi
    exit 1
fi

# The removal plan, for the confirmation prompts below.
print_volume_plan() {
    echo "  - These Docker volumes:"
    for vol in "${ALL_VOLUMES[@]}"; do
        echo "      $vol"
    done
    if [[ ${#SKIP_NOTES[@]} -gt 0 ]]; then
        echo "  NOT these volumes:"
        for note in "${SKIP_NOTES[@]}"; do
            echo "      $note"
        done
    fi
}

# ---------------------------------------------------------------------------
# Read NAUTOBOT_ENV from .env (default: lab) for the environment-tier guard
# ---------------------------------------------------------------------------

NAUTOBOT_ENV_VALUE="$(grep -E '^NAUTOBOT_ENV=' "$ENV_FILE" 2>/dev/null \
    | tail -1 \
    | cut -d= -f2- \
    | tr -d '"' \
    || true)"
NAUTOBOT_ENV_VALUE="${NAUTOBOT_ENV_VALUE:-MISSING}"

case "$NAUTOBOT_ENV_VALUE" in
    lab)
        # Lab tier — proceed with the existing confirmation flow below.
        ;;
    staging|production)
        # Dry-run is read-only, so previewing is allowed on any tier.
        if [[ "$DRY_RUN" == true ]]; then
            echo "  Note: NAUTOBOT_ENV=$NAUTOBOT_ENV_VALUE — a real reset requires --allow-production-destroy."
        # Non-lab tier — refuse outright unless the operator passed the
        # explicit override flag.  No --force shortcut here on purpose.
        elif [[ "$ALLOW_PROD_DESTROY" != true ]]; then
            echo "REFUSING: NAUTOBOT_ENV=$NAUTOBOT_ENV_VALUE — destructive operations" >&2
            echo "  blocked by default for non-lab deployments." >&2
            echo "" >&2
            echo "  If you really mean to destroy this deployment:" >&2
            echo "    1. Back up first:    ./backup.sh" >&2
            echo "    2. Re-run with:      --allow-production-destroy" >&2
            echo "       (you'll be prompted to type '$NAUTOBOT_ENV_VALUE' to confirm)" >&2
            exit 1
        else
            # Override given.  Replace the standard 'type "reset"' prompt with a
            # stricter env-name prompt.  --force does NOT skip this — production
            # destruction is never fully non-interactive by design.
            echo "==========================================="
            echo "  WARNING: $NAUTOBOT_ENV_VALUE TIER"
            echo "==========================================="
            echo ""
            echo "All Nautobot data and the .env file will be permanently destroyed."
            print_volume_plan
            echo ""
            printf 'Type %q to confirm: ' "$NAUTOBOT_ENV_VALUE"
            read -r confirm
            if [[ "$confirm" != "$NAUTOBOT_ENV_VALUE" ]]; then
                echo "Aborted."
                exit 0
            fi
            echo ""
            # Skip the standard prompt below; the env-name prompt replaces it.
            FORCE=true
        fi
        ;;
    MISSING|"")
        echo "WARNING: NAUTOBOT_ENV not set in .env — treating as 'lab'." >&2
        echo "  Set NAUTOBOT_ENV=lab|staging|production explicitly to silence." >&2
        ;;
    *)
        echo "ERROR: NAUTOBOT_ENV='$NAUTOBOT_ENV_VALUE' is not one of lab|staging|production." >&2
        exit 1
        ;;
esac

# Catch the nonsensical case of --allow-production-destroy on a lab (or
# missing) tier — the flag is only meaningful for staging/production.
# Don't error out (it's a no-op, not a hazard), but warn so the operator
# knows the flag had no effect.
if [[ "$ALLOW_PROD_DESTROY" == true && "$NAUTOBOT_ENV_VALUE" != "staging" && "$NAUTOBOT_ENV_VALUE" != "production" ]]; then
    echo "  Note: --allow-production-destroy ignored for NAUTOBOT_ENV='$NAUTOBOT_ENV_VALUE'."
fi

# ---------------------------------------------------------------------------
# Confirmation (lab tier only — non-lab uses the env-name prompt above)
# ---------------------------------------------------------------------------

if [[ "$FORCE" != true && "$DRY_RUN" != true ]]; then
    echo "========================================"
    echo "  NAUTOBOT FULL RESET"
    echo "========================================"
    echo ""
    echo "This will permanently destroy:"
    echo "  - All running Nautobot containers"
    echo "  - Any container still attached to the volumes below, including"
    echo "    leftovers of deleted clones (force-removed; never kept add-ons, another"
    echo "    checkout's containers, or other projects' containers on GitLab volumes)"
    print_volume_plan
    if [[ "$KEEP_ENV" != true ]]; then
        echo "  - The .env file (secrets, passwords, API tokens)"
    fi
    echo "  - Locally built Nautobot images"
    if [[ ${#KEPT_SUMMARY[@]} -gt 0 ]]; then
        echo ""
        echo "KEPT (per --keep-* flags):"
        for item in "${KEPT_SUMMARY[@]}"; do
            echo "  - $item"
        done
    fi
    echo ""
    echo "ALL OTHER NAUTOBOT DATA WILL BE LOST."
    echo ""
    read -rp "Type 'reset' to confirm: " confirm
    if [[ "$confirm" != "reset" ]]; then
        echo "Aborted."
        exit 0
    fi
    echo ""
fi

# ---------------------------------------------------------------------------
# Stop and remove containers
# ---------------------------------------------------------------------------

echo "[1/4] Stopping containers..."

# Try the standard Compose-managed cleanup first.  Note: we deliberately do
# NOT silence stderr — if `down` hits a real error (daemon issues, etc.),
# the user should see it.  A failure is reported, but the orphan-cleanup
# below still runs.
#
# COMPOSE_PROFILES is passed explicitly (overriding any value in .env) so
# that non-kept add-on profiles are always brought down, while kept ones are
# invisible to `down` even when .env enables them.  --remove-orphans (which
# would also remove kept-profile containers as strays) is only safe when
# nothing is being kept.
DOWN_ARGS=( -p "$PROJECT_NAME" "${COMPOSE_FILES[@]}" down )
if [[ "$KEEP_GITLAB" != true && "$KEEP_FIRMWARE" != true \
    && "$KEEP_ANSWER_SERVICE" != true && "$KEEP_TACACS" != true ]]; then
    DOWN_ARGS+=( --remove-orphans )
fi
if [[ "$DRY_RUN" == true ]]; then
    echo "  (dry-run) would run: COMPOSE_PROFILES='${DOWN_PROFILES_CSV}' docker compose ${DOWN_ARGS[*]}"
else
    if COMPOSE_PROFILES="$DOWN_PROFILES_CSV" docker compose "${DOWN_ARGS[@]}"; then
        echo "  docker compose down complete."
    else
        down_rc=$?
        echo "  WARNING: docker compose down failed (exit ${down_rc}) — continuing; the" >&2
        echo "  sweep below force-removes containers still holding project volumes." >&2
        if [[ ${#KEPT_SUMMARY[@]} -gt 0 ]]; then
            echo "  (Expected if a kept add-on still uses the project network.)" >&2
        fi
    fi
fi

# `compose down` only stops containers Docker considers part of the current
# Compose project (auto-derived from directory name or COMPOSE_PROJECT_NAME).
# Our volumes are external (intentional — they outlive `down` so data
# survives normal stack restarts).  But that same property means the volumes
# can be held by phantom containers from a previous project context: a
# different worktree, a renamed parent dir, a different shell with
# COMPOSE_PROJECT_NAME set, an older clone that's since been removed.
# Detect those phantoms before phase 2 tries to delete the volumes — that's
# what produces the otherwise-mysterious "volume is in use" error.

#
# Two kinds of container are never swept: a kept add-on's container of this
# project (e.g. answer-service under --keep-answer-service mounts the firmware
# volume), and another project's container on a GitLab volume.  The volume
# such a container mounts is left in place instead (SKIP_VOLS).
ORPHAN_CONTAINERS=()
SKIP_VOLS=" "
for vol in "${ALL_VOLUMES[@]}"; do
    vol_cids=()
    vol_blocked=false
    while IFS= read -r cid; do
        [[ -z "$cid" ]] && continue
        cinfo="$(docker inspect "$cid" --format '{{.Name}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null || echo "${cid}||")"
        IFS='|' read -r cname cproj csvc <<< "$cinfo"
        cname="${cname#/}"
        [[ "$cproj" == "<no value>" ]] && cproj=""
        [[ "$csvc" == "<no value>" ]] && csvc=""
        if [[ "$cproj" == "$PROJECT_NAME" && -n "$csvc" && "$KEPT_SERVICES" == *" $csvc "* ]]; then
            echo "  $vol — mounted by kept container $cname (service $csvc): volume kept."
            vol_blocked=true
        elif [[ " ${GITLAB_VOLUMES[*]} " == *" $vol "* && "$cproj" != "$PROJECT_NAME" ]]; then
            echo "  $vol — mounted by $cname (project=${cproj:-none}), not this project's: volume skipped."
            vol_blocked=true
        else
            vol_cids+=( "$cid" )
        fi
    done < <(docker ps -aq --filter "volume=$vol" 2>/dev/null || true)
    if [[ "$vol_blocked" == true ]]; then
        SKIP_VOLS+="$vol "
    elif [[ ${#vol_cids[@]} -gt 0 ]]; then
        ORPHAN_CONTAINERS+=( "${vol_cids[@]}" )
    fi
done

if [[ ${#ORPHAN_CONTAINERS[@]} -gt 0 ]]; then
    # Deduplicate (a container can mount more than one of our volumes).
    UNIQUE_ORPHANS=()
    while IFS= read -r cid; do
        [[ -n "$cid" ]] && UNIQUE_ORPHANS+=( "$cid" )
    done < <(printf '%s\n' "${ORPHAN_CONTAINERS[@]}" | sort -u)

    echo ""
    echo "  Found ${#UNIQUE_ORPHANS[@]} container(s) still attached to project volumes:"
    for cid in "${UNIQUE_ORPHANS[@]}"; do
        info="$(docker inspect "$cid" \
            --format '{{.Name}} (project={{index .Config.Labels "com.docker.compose.project"}}, image={{.Config.Image}})' \
            2>/dev/null || echo "$cid (inspect failed)")"
        echo "    $info"
    done

    if [[ "$DRY_RUN" == true ]]; then
        echo "  (dry-run) would force-remove the ${#UNIQUE_ORPHANS[@]} container(s) above."
    else
        if [[ "$FORCE" != true ]]; then
            echo ""
            echo "  These containers must be force-removed before the volumes can be deleted."
            printf "  Proceed? [y/N] "
            read -r orphan_confirm
            if [[ ! "$orphan_confirm" =~ ^[Yy]$ ]]; then
                echo "  Aborted by user — volumes left in place." >&2
                exit 1
            fi
        fi

        docker rm -f "${UNIQUE_ORPHANS[@]}" >/dev/null
        echo "  Force-removed ${#UNIQUE_ORPHANS[@]} container(s)."
    fi
else
    echo "  No phantom containers found on project volumes."
fi

# The Compose network can linger when `down` ran while opt-in profile
# containers (gitlab/firmware/answer-service) were still attached — `down` cannot remove an
# in-use network, and the orphan sweep above removes containers but not
# networks.  Now that all project containers are gone, remove it best-effort so
# nothing is left behind.  Harmless if it was already removed or never created;
# Compose recreates it on the next `up`.
NETWORK="${PROJECT_NAME}_default"
if docker network inspect "$NETWORK" &>/dev/null; then
    if [[ "$DRY_RUN" == true ]]; then
        echo "  (dry-run) would remove project network: $NETWORK (best-effort)"
    elif docker network rm "$NETWORK" &>/dev/null; then
        echo "  Removed project network: $NETWORK"
    else
        # Expected when --keep-* left add-on containers running on it.
        echo "  Note: could not remove network $NETWORK (still in use?) — skipped."
    fi
fi

# ---------------------------------------------------------------------------
# Remove project volumes (core + opt-in GitLab/firmware/answer-service/tacacs)
# ---------------------------------------------------------------------------

echo ""
echo "[2/4] Removing Docker volumes..."

for vol in "${ALL_VOLUMES[@]}"; do
    if [[ "$SKIP_VOLS" == *" $vol "* ]]; then
        echo "  $vol — kept (in use by a container that is not removed, see [1/4])"
    elif docker volume inspect "$vol" &>/dev/null; then
        if [[ "$DRY_RUN" == true ]]; then
            echo "  $vol — would be removed"
        else
            docker volume rm "$vol" >/dev/null
            echo "  $vol — removed"
        fi
    else
        echo "  $vol — not found (skipped)"
    fi
done
if [[ "$KEEP_GITLAB" == true ]]; then
    for vol in "${GITLAB_VOLUMES[@]}"; do
        echo "  $vol — kept (--keep-gitlab)"
    done
fi
if [[ ${#SKIP_NOTES[@]} -gt 0 ]]; then
    for note in "${SKIP_NOTES[@]}"; do
        echo "  $note"
    done
fi
if [[ "$KEEP_FIRMWARE" == true ]]; then
    for vol in "${FIRMWARE_VOLUMES[@]}"; do
        echo "  $vol — kept (--keep-firmware)"
    done
fi
if [[ "$KEEP_ANSWER_SERVICE" == true ]]; then
    for vol in "${ANSWER_VOLUMES[@]}"; do
        echo "  $vol — kept (--keep-answer-service)"
    done
fi
if [[ "$KEEP_TACACS" == true ]]; then
    for vol in "${TACACS_VOLUMES[@]}"; do
        echo "  $vol — kept (--keep-tacacs)"
    done
fi

# ---------------------------------------------------------------------------
# Remove .env file
# ---------------------------------------------------------------------------

echo ""
echo "[3/4] Removing .env file..."

# PREV_PROFILES was read from .env at the top, before it is deleted, so
# --rebuild can re-enable the same add-ons via setup.sh --with-* flags.
SETUP_PROFILE_ARGS=()
if [[ ",${PREV_PROFILES}," == *,gitlab,* ]]; then
    if [[ "$GITLAB_FOREIGN" == true ]]; then
        # setup.sh would start GitLab on the volumes another checkout owns;
        # --without-gitlab also takes it out of a kept .env (--keep-env).
        SETUP_PROFILE_ARGS+=( --without-gitlab )
        echo "  Note: GitLab volumes belong to another checkout, so --rebuild turns the"
        echo "        gitlab add-on off.  Enable it later with: ./setup.sh --with-gitlab"
    else
        SETUP_PROFILE_ARGS+=( --with-gitlab )
    fi
fi
[[ ",${PREV_PROFILES}," == *,firmware,*       ]] && SETUP_PROFILE_ARGS+=( --with-firmware )
[[ ",${PREV_PROFILES}," == *,answer-service,* ]] && SETUP_PROFILE_ARGS+=( --with-answer-service )
[[ ",${PREV_PROFILES}," == *,tacacs,*         ]] && SETUP_PROFILE_ARGS+=( --with-tacacs )

if [[ "$KEEP_ENV" == true ]]; then
    echo "  $ENV_FILE — kept (--keep-env)"
elif [[ ! -f "$ENV_FILE" ]]; then
    echo "  .env not found (skipped)"
elif [[ "$DRY_RUN" == true ]]; then
    echo "  $ENV_FILE — would be removed"
else
    rm "$ENV_FILE"
    echo "  $ENV_FILE — removed"
    if [[ "$KEEP_FIRMWARE" == true ]]; then
        echo ""
        echo "  NOTE: --keep-firmware preserved the Filebrowser database, which still"
        echo "        holds the OLD firmware admin password.  The password in a freshly"
        echo "        generated .env will NOT be applied to the existing database."
        echo "        Keep using the old credentials, or remove the"
        echo "        ${PROJECT_NAME}_nautobot_firmware_db volume to re-bootstrap."
    fi
fi

# ---------------------------------------------------------------------------
# Remove built images
# ---------------------------------------------------------------------------

echo ""
echo "[4/4] Removing built images..."

# Compose labels the images it builds com.docker.compose.project=<project>,
# so the sweep selects on that label (a name glob such as <project>-* would
# also catch another project whose name merely starts the same way).  Built
# images are tagged <project>-<service>.  This includes the firmware-download
# image (built from its in-repo Dockerfile, no explicit image: name) — kept
# back under --keep-firmware, since a kept-but-imageless add-on couldn't
# restart after an image prune.  The answer service now runs the PULLED
# ghcr.io/bforejt/nautobot-proxmox-answer-service:<pin> image (decision #56),
# which carries no such label and is never swept; a <project>-answer-service
# image is a build from before the pin (or a dev build before image: existed)
# and is swept unless --keep-answer-service.
IMAGE_REFS=()
while IFS=' ' read -r repo tag id; do
    [[ -z "$id" ]] && continue
    if [[ "$KEEP_FIRMWARE" == true && "$repo" == "${PROJECT_NAME}-firmware-download" ]]; then
        echo "  $repo — kept (--keep-firmware)"
        continue
    fi
    if [[ "$KEEP_ANSWER_SERVICE" == true && "$repo" == "${PROJECT_NAME}-answer-service" ]]; then
        echo "  $repo — kept (--keep-answer-service)"
        continue
    fi
    if [[ "$KEEP_TACACS" == true && "$repo" == "${PROJECT_NAME}-tacacs" ]]; then
        echo "  $repo — kept (--keep-tacacs)"
        continue
    fi
    # By tag, so an image with several tags is untagged one tag at a time
    # (`docker rmi <id>` refuses those); untagged images by id.
    if [[ "$repo" == "<none>" || "$tag" == "<none>" ]]; then
        IMAGE_REFS+=( "$id" )
    else
        IMAGE_REFS+=( "${repo}:${tag}" )
    fi
done < <(docker images --filter "label=com.docker.compose.project=${PROJECT_NAME}" \
    --format '{{.Repository}} {{.Tag}} {{.ID}}' 2>/dev/null || true)

if [[ ${#IMAGE_REFS[@]} -gt 0 ]]; then
    if [[ "$DRY_RUN" == true ]]; then
        echo "  (dry-run) would remove ${#IMAGE_REFS[@]} image(s) for project ${PROJECT_NAME}: ${IMAGE_REFS[*]}"
    else
        removed=0
        for ref in "${IMAGE_REFS[@]}"; do
            if docker rmi "$ref" >/dev/null 2>&1; then
                removed=$((removed + 1))
            else
                echo "  $ref — could not be removed (in use?)"
            fi
        done
        if [[ $removed -gt 0 ]]; then
            echo "  Removed ${removed} image(s) for project: $PROJECT_NAME"
        else
            echo "  No images removed."
        fi
    fi
else
    echo "  No project images found (skipped)"
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

echo ""
if [[ "$DRY_RUN" == true ]]; then
    echo "Dry run complete — nothing was changed."
    if [[ "$REBUILD" == true ]]; then
        echo "  Note: --rebuild ignored in dry-run mode."
    fi
    exit 0
fi
echo "Reset complete."

if [[ "$REBUILD" == true ]]; then
    # Rebuild on the version the old .env pinned (e.g. 2.4-py3.11), not
    # setup.sh's default train, unless -v was given.  With --keep-env,
    # setup.sh reads the pin from .env itself.
    if [[ ${#SETUP_VERSION_ARGS[@]} -eq 0 && "$KEEP_ENV" != true && -n "$PREV_PIN" ]]; then
        if [[ "$PREV_PIN" == *-py* ]]; then
            SETUP_VERSION_ARGS=( -v "${PREV_PIN%%-py*}" )
            if [[ ${#SETUP_PYTHON_ARGS[@]} -eq 0 ]]; then
                SETUP_PYTHON_ARGS=( -p "${PREV_PIN##*-py}" )
            fi
        else
            SETUP_VERSION_ARGS=( -v "$PREV_PIN" )
        fi
        echo ""
        echo "Keeping the previous version from .env (NAUTOBOT_VERSION=${PREV_PIN})."
    fi
    echo ""
    # Use ${arr[*]:-} for the display, and the ${arr[@]+"${arr[@]}"} idiom for
    # the exec.  Older bash (e.g. macOS's bundled 3.2) treats expansion of an
    # empty array under `set -u` as an unbound-variable error; both forms above
    # are bash 3.2-safe and emit nothing when the array is empty.
    # With --keep-env, setup.sh reads the optional apps from .env itself.
    if [[ "$KEEP_ENV" != true && -n "$PREV_APPS" ]]; then
        SETUP_PROFILE_ARGS+=( "--with-apps=${PREV_APPS}" )
    fi
    # SETUP_PROFILE_ARGS re-enables the profiles captured from the old .env
    # (harmlessly redundant with --keep-env, where .env still has them).
    echo "Running setup.sh ${SETUP_VERSION_ARGS[*]:-} ${SETUP_PYTHON_ARGS[*]:-} ${SETUP_PROFILE_ARGS[*]:-} --build --start --wait..."
    echo ""
    exec "${SCRIPT_DIR}/setup.sh" \
        ${SETUP_VERSION_ARGS[@]+"${SETUP_VERSION_ARGS[@]}"} \
        ${SETUP_PYTHON_ARGS[@]+"${SETUP_PYTHON_ARGS[@]}"} \
        ${SETUP_PROFILE_ARGS[@]+"${SETUP_PROFILE_ARGS[@]}"} \
        --build --start --wait
else
    echo ""
    echo "To reinitialize:"
    echo "  ./setup.sh --build --start --wait"
fi
