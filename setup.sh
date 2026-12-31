#!/usr/bin/env bash
# =============================================================================
# setup.sh — Initialize Nautobot Docker Compose environment
#
# 1. Validates prerequisites (Docker, Compose V2, curl, openssl).
# 2. Generates a .env file with random secrets and sensible defaults.
# 3. Sets the Nautobot version in the Dockerfile (validated against Docker Hub).
# 4. Creates named Docker volumes.
# 5. Creates required subdirectories inside the media volume.
# 6. Sets volume ownership to the nautobot user (UID 999, GID 999).
# 7. Verifies bind-mounted files are readable by the container user, and
#    repairs permissions if they aren't.
#
# Uses a temporary Alpine container for all volume filesystem operations,
# so this works identically on Linux and macOS without sudo.
#
# Usage:
#   ./setup.sh                        Latest Nautobot 3.3 on Python 3.14
#   ./setup.sh -v 3.0                 Nautobot 3.0 on Python 3.12
#   ./setup.sh -v 2.4                 Nautobot 2.4 on Python 3.12
#   ./setup.sh -v 3.3 -p 3.11        Nautobot 3.3 on Python 3.11
#   ./setup.sh --upgrade              Back up, then move a running stack to
#                                     the latest patch of its train
#   ./setup.sh --debug                Enable bash trace (set -x)
#
# Without -v, an existing install keeps the version already in .env; the
# 3.3 default applies to a new install.  The same goes for Python without -p.
# =============================================================================

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
NAUTOBOT_VERSION="3.3"
PYTHON_VERSION=""     # see default_python
VERSION_EXPLICIT=false
PYTHON_EXPLICIT=false
DEBUG_MODE=false
# --upgrade[=X.Y.Z]: in-place patch upgrade of a running stack (see the
# "Patch upgrade" block below).  Empty target = latest patch of the train.
UPGRADE=false
UPGRADE_TARGET=""
SKIP_BACKUP=""     # with --upgrade: "media" or "all"
DRY_RUN=false
# --cert [CERT KEY] [--cert-chain FILE]: install / re-check the web TLS
# certificate and apply it (see "Web TLS certificate" below).
CERT_MODE=false
CERT_SRC=""
CERT_KEY_SRC=""
CERT_CHAIN_SRC=""
# --ca FILE: install the organization's root CA (see "--ca" below).
CA_SRC=""
DO_BUILD=false
DO_START=false
DO_WAIT=false
# Profile switches: empty = leave the .env value untouched; on/off = add or
# remove that profile from COMPOSE_PROFILES in .env (see [4/7]).
PROFILE_GITLAB=""
PROFILE_FIRMWARE=""
PROFILE_ANSWER_SERVICE=""
FORGE=""
NFV_JOBS=""
NFV_SECRETS=""
PROFILE_TACACS=""
# Entra ID SSO switch (--with-sso[=oidc|saml] / --without-sso).  Empty = leave
# NAUTOBOT_SSO_BACKEND in .env untouched; oidc/saml/off = set or clear it.
SSO_MODE=""
# Optional Nautobot apps to add / remove (--with-apps= / --without-apps=),
# comma-separated.  Empty = keep the NAUTOBOT_APPS list in .env.
APPS_ADD=""
APPS_DEL=""
# Explicit device-facing firmware base URL (--firmware-url).  Empty = derive
# from the host's primary IP where needed (see FIRMWARE_BASE_URL handling).
FIRMWARE_URL=""
# Explicit answer-service image tag (--answer-service-version).  Empty = leave
# the ANSWER_SERVICE_VERSION pin in .env untouched.
ASVC_PIN=""

while [[ $# -gt 0 ]]; do
    # Arguments are parsed before 'set -u': without this check a missing
    # value made 'shift 2' fail and the loop spin forever.
    case "$1" in
        -v|--version|-p|--python)
            if [[ $# -lt 2 || -z "$2" || "$2" == -* ]]; then
                example=3.12
                [[ "$1" == -v || "$1" == --version ]] && example=3.3
                echo "ERROR: $1 needs a value (e.g. $1 ${example})." >&2
                exit 1
            fi
            ;;
    esac
    case "$1" in
        -v|--version)
            NAUTOBOT_VERSION="$2"
            VERSION_EXPLICIT=true
            shift 2
            ;;
        -p|--python)
            PYTHON_VERSION="$2"
            PYTHON_EXPLICIT=true
            shift 2
            ;;
        --upgrade|--upgrade=*)
            UPGRADE=true
            UPGRADE_TARGET="${1#--upgrade}"
            UPGRADE_TARGET="${UPGRADE_TARGET#=}"
            if [[ -n "$UPGRADE_TARGET" && ! "$UPGRADE_TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "ERROR: $1 — the target must be a patch release like --upgrade=3.3.1" >&2
                exit 1
            fi
            shift
            ;;
        --skip-backup|--skip-backup=all)
            SKIP_BACKUP=all
            shift
            ;;
        --skip-backup=media)
            SKIP_BACKUP=media
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --cert)
            CERT_MODE=true
            shift
            if [[ $# -ge 2 && "$1" != -* && "$2" != -* ]]; then
                CERT_SRC="$1"
                CERT_KEY_SRC="$2"
                shift 2
            elif [[ $# -ge 1 && "$1" != -* ]]; then
                echo "ERROR: --cert takes the certificate AND its key: ./setup.sh --cert my.crt my.key" >&2
                echo "       (or no files, to re-check and apply what is already in certs/)." >&2
                exit 1
            fi
            ;;
        --cert-chain)
            CERT_CHAIN_SRC="${2:-}"
            if [[ -z "$CERT_CHAIN_SRC" || "$CERT_CHAIN_SRC" == -* ]]; then
                echo "ERROR: --cert-chain needs a file: the CA's intermediate certificate(s)." >&2
                exit 1
            fi
            shift 2
            ;;
        --ca)
            CA_SRC="${2:-}"
            if [[ -z "$CA_SRC" || "$CA_SRC" == -* ]]; then
                echo "ERROR: --ca needs a file: your organization's root CA certificate." >&2
                exit 1
            fi
            shift 2
            ;;
        --build)
            DO_BUILD=true
            shift
            ;;
        --start)
            DO_START=true
            shift
            ;;
        --wait)
            DO_WAIT=true
            shift
            ;;
        --with-gitlab|--without-gitlab)
            new=$([[ "$1" == --without-* ]] && echo off || echo on)
            if [[ -n "$PROFILE_GITLAB" && "$PROFILE_GITLAB" != "$new" ]]; then
                echo "ERROR: --with-gitlab and --without-gitlab are contradictory." >&2
                exit 1
            fi
            PROFILE_GITLAB="$new"
            shift
            ;;
        --with-firmware|--without-firmware)
            new=$([[ "$1" == --without-* ]] && echo off || echo on)
            if [[ -n "$PROFILE_FIRMWARE" && "$PROFILE_FIRMWARE" != "$new" ]]; then
                echo "ERROR: --with-firmware and --without-firmware are contradictory." >&2
                exit 1
            fi
            PROFILE_FIRMWARE="$new"
            shift
            ;;
        --with-answer-service|--without-answer-service)
            new=$([[ "$1" == --without-* ]] && echo off || echo on)
            if [[ -n "$PROFILE_ANSWER_SERVICE" && "$PROFILE_ANSWER_SERVICE" != "$new" ]]; then
                echo "ERROR: --with-answer-service and --without-answer-service are contradictory." >&2
                exit 1
            fi
            PROFILE_ANSWER_SERVICE="$new"
            shift
            ;;
        --with-tacacs|--without-tacacs)
            new=$([[ "$1" == --without-* ]] && echo off || echo on)
            if [[ -n "$PROFILE_TACACS" && "$PROFILE_TACACS" != "$new" ]]; then
                echo "ERROR: --with-tacacs and --without-tacacs are contradictory." >&2
                exit 1
            fi
            PROFILE_TACACS="$new"
            shift
            ;;
        --with-sso|--with-sso=*|--without-sso)
            case "$1" in
                --without-sso)               new=off ;;
                --with-sso|--with-sso=oidc)  new=oidc ;;
                --with-sso=saml)             new=saml ;;
                *)
                    echo "ERROR: $1 — the SSO protocol must be oidc or saml (e.g. --with-sso=saml)." >&2
                    exit 1
                    ;;
            esac
            if [[ -n "$SSO_MODE" && "$SSO_MODE" != "$new" ]]; then
                echo "ERROR: conflicting --with-sso / --without-sso flags." >&2
                exit 1
            fi
            SSO_MODE="$new"
            shift
            ;;
        --with-apps|--with-apps=*|--without-apps|--without-apps=*)
            new="${1#*=}"
            re='^[a-z0-9-]+(,[a-z0-9-]+)*$'
            if [[ "$1" != *=* || ! "$new" =~ $re ]]; then
                echo "ERROR: $1 — give a comma-separated list, e.g. ${1%%=*}=secrets-aws,design-builder" >&2
                exit 1
            fi
            if [[ "$1" == --with-apps=* ]]; then
                APPS_ADD="${APPS_ADD},${new}"
            else
                APPS_DEL="${APPS_DEL},${new}"
            fi
            shift
            ;;
        --enable-forge|--disable-forge)
            new=$([[ "$1" == --disable-* ]] && echo off || echo on)
            if [[ -n "$FORGE" && "$FORGE" != "$new" ]]; then
                echo "ERROR: --enable-forge and --disable-forge are contradictory." >&2
                exit 1
            fi
            FORGE="$new"
            shift
            ;;
        --with-nfv-jobs)
            NFV_JOBS="on"
            shift
            ;;
        --nfv-secrets)
            NFV_SECRETS="on"
            shift
            ;;
        --firmware-url)
            FIRMWARE_URL="${2:-}"
            if [[ ! "$FIRMWARE_URL" =~ ^https?:// ]]; then
                echo "ERROR: --firmware-url must be a full base URL starting with http:// or https://" >&2
                echo "       e.g. --firmware-url https://192.0.2.10:9443/images/" >&2
                exit 1
            fi
            if [[ "$FIRMWARE_URL" != *"/images"* ]]; then
                echo "WARNING: --firmware-url has no /images path — the download endpoint serves" >&2
                echo "         files under /images/, so device URLs built from this base will 404" >&2
                echo "         unless you have customised the nginx config." >&2
            fi
            shift 2
            ;;
        --answer-service-version)
            ASVC_PIN="${2:-}"
            if [[ ! "$ASVC_PIN" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "ERROR: --answer-service-version must be a published tag like v0.1.0" >&2
                echo "       (vMAJOR.MINOR.PATCH — a nautobot-proxmox release tag)." >&2
                exit 1
            fi
            shift 2
            ;;
        --debug)
            DEBUG_MODE=true
            shift
            ;;
        -h|--help)
            cat <<'HELP'
Usage: ./setup.sh [-v VERSION] [-p PYTHON] [--with-gitlab] [--with-firmware]
                  [--with-answer-service] [--answer-service-version TAG]
                  [--with-tacacs] [--with-sso[=oidc|saml]] [--firmware-url URL]
                  [--with-apps=LIST] [--without-apps=LIST]
                  [--enable-forge] [--with-nfv-jobs] [--nfv-secrets]
                  [--build] [--start] [--wait] [--debug]
       ./setup.sh --upgrade[=X.Y.Z] [--skip-backup[=media]] [--dry-run]
       ./setup.sh --cert [CERT KEY] [--cert-chain FILE]
       ./setup.sh --ca FILE

Options:
  -v, --version VERSION   Nautobot version.  An existing install keeps the
                          version in .env unless -v is given; a new install
                          defaults to 3.3
  -p, --python  PYTHON    Python version suffix (default: the one in .env,
                          else 3.14, or 3.12 for Nautobot before 3.1)
      --upgrade[=X.Y.Z]   In-place patch upgrade of a running stack: back up
                          the database and media (./backup.sh), pull the
                          PostgreSQL 17.x / Valkey 8.x patch images, rebuild
                          on fresh base images, run the migrations once, and
                          check the running version.  Bare --upgrade = latest
                          patch of the train in .env (e.g. 3.3.0 -> 3.3.1).
                          Stays on the train and never downgrades: a minor or
                          major move is -v (README: Upgrade Nautobot).
                          GitLab and the answer service are not touched
      --skip-backup[=media]
                          With --upgrade: make no backup, or with =media only
                          one of the database.  An upgrade changes the database
                          and not the media files, so =media is enough to roll
                          back; without any backup you can't
      --dry-run           With --upgrade: print the plan, change nothing
      --cert [CERT KEY]   Install a CA-issued web certificate and its private
                          key (e.g. --cert nautobot.example.com.crt
                          nautobot.example.com.key) and apply it: checks the
                          pair (formats, match, expiry, chain, hostnames),
                          copies it to certs/ (the old pair is kept as
                          *.previous), fixes permissions, restarts only the
                          nautobot container, and confirms port 443 serves
                          it.  No rebuild.  Without files: re-check and apply
                          the pair already in certs/.  Runs on its own
      --cert-chain FILE   With --cert: the CA's intermediate certificate(s),
                          appended after your certificate
      --ca FILE           Install your organization's root CA certificate(s) as
                          certs/ca/org-ca.pem, to check the certificates of
                          other servers with (today: TACACS+ checks the AD
                          servers).  PEM, DER (.cer) or .p7b; the old file is
                          kept as org-ca.pem.previous.  Restarts only the
                          tacacs container, if it runs.  Runs on its own
      --with-gitlab       Enable the GitLab add-on: adds 'gitlab' to
                          COMPOSE_PROFILES in .env, so it starts with the
                          stack ('up -d', reboot, systemd unit)
      --without-gitlab    Disable the GitLab add-on (removes the profile
                          from .env; does not stop a running container)
      --with-firmware     Enable the firmware-server add-on (see README)
      --without-firmware  Disable the firmware-server add-on
      --with-answer-service
                          Enable the NFV answer-service add-on (bare-metal
                          Proxmox install engine).  Runs the published image
                          ghcr.io/bforejt/nautobot-proxmox-answer-service at
                          the tag ANSWER_SERVICE_VERSION pins in .env
                          (default v0.1.0): 'docker compose pull
                          answer-service && docker compose up -d' fetches
                          it.  ANSWER_SERVICE_BUILD_CONTEXT in .env builds
                          from a local checkout instead (development only;
                          see README)
      --answer-service-version TAG
                          Pin the answer-service image tag in .env
                          (ANSWER_SERVICE_VERSION), e.g. v0.1.0.  The
                          nautobot-proxmox jobs refuse a service older than
                          they require, so after a repo sync move the pin to
                          a tag they accept and pull.  Written even when
                          the profile is off (inert until it is enabled)
      --without-answer-service
                          Disable the answer-service add-on
      --enable-forge      Turn on the answer service's media forge (implies
                          --with-answer-service): generates ANSWER_ADMIN_TOKEN
                          once (never rotated automatically), writes the
                          matching secrets/answer_service_admin_token file for
                          the Nautobot job, and defaults the publish dir and
                          device-facing base URL.  Lab/build instances only —
                          the forge admin surface answers 404 everywhere else.
                          Publishing needs the firmware profile (pair with
                          --with-firmware).
      --disable-forge     Set ANSWER_ADMIN_ENABLED=false (token and secret
                          file are kept; remove them manually if desired).
      --with-nfv-jobs     Register the nautobot-proxmox repo as a jobs Git
                          Repository in Nautobot, sync it, enable its jobs,
                          and run 'Bootstrap NFV Data Model' — the whole
                          getting-started §1.  Runs after the start/wait
                          phases, so pair with --build --start --wait on a
                          fresh install, or run against an already-healthy
                          stack; idempotent.  Waits up to 5 minutes for a
                          Celery worker to register (one recreated by the
                          same run is still starting).  Works on Nautobot
                          2.4 and 3.x stacks.  Repo URL/branch overridable via
                          NFV_JOBS_REPO_URL / NFV_JOBS_REPO_BRANCH in .env.
      --nfv-secrets       Prompt (hidden input) through the standard NFV
                          secret VALUES — jumphost console password, XCC and
                          host-SSH logins, Proxmox token pair, PA-VM values,
                          the Host Baseline's AD bind password and SNMP
                          community — storing each via add-secret.sh.
                          Existing files are skipped; empty input skips one.
      --with-tacacs       Enable the TACACS+ device-AAA add-on (tac_plus-ng +
                          Active Directory users + Nautobot-rendered device
                          inventory — see README)
      --without-tacacs    Disable the TACACS+ add-on
      --with-sso[=oidc|saml]
                          Enable Microsoft Entra ID single sign-on with
                          app-role group sync (bare --with-sso = oidc).
                          Writes NAUTOBOT_SSO_BACKEND to .env; fill in the
                          AAD_* values there (see README: Entra ID SSO).
                          Needs Nautobot 2.4.49+ or 3.3.1+ — refused on
                          the 3.0, 3.1 and 3.2 trains.  --start refuses while
                          a required AAD_* value is empty
      --without-sso       Disable SSO (clears NAUTOBOT_SSO_BACKEND; the
                          AAD_* values are kept).  Local logins work either way
      --with-apps=LIST    Add optional Nautobot apps, comma-separated:
                            secrets-aws     read Secrets from AWS Secrets
                                            Manager and Parameter Store
                            design-builder  Design Builder
                            napalm-panos, napalm-ros, ...
                                            NAPALM drivers for more vendors
                                            (list: README, NAPALM Drivers)
                          Kept in .env (NAUTOBOT_APPS).  Apps are installed
                          when the image is built, so add --build --start
                          (README: Optional Apps)
      --without-apps=LIST
                          Remove optional apps.  Read "Removing an app" in the
                          README first: an app's data stays in the database
      --firmware-url URL  Device-facing firmware download base URL, written
                          to .env as FIRMWARE_BASE_URL and passed through to
                          the Nautobot worker (used by the nautobot-upgrades
                          Register Image job to build download URLs), e.g.
                          http://192.0.2.10/images/
                          Default: plain-HTTP URL derived from the host's
                          primary IP (routing table — never DNS or hostname).
                          HTTP is the default because device TLS clients
                          reject the self-signed cert; the HTTPS variant is
                          kept alongside in FIRMWARE_BASE_URL_HTTPS for the
                          Register job's per-run opt-in
      --build             After setup, run 'docker compose build' — every
                          service but the answer service, which 'up -d'
                          pulls at its pin (built too only when
                          ANSWER_SERVICE_BUILD_CONTEXT is set)
      --start             After setup (and --build if given), run
                          'docker compose up -d'
      --wait              After --start, poll the nautobot container's
                          health and block until it reports 'healthy'
                          (15 minute timeout — first-boot migrations
                          can be slow)
      --debug             Enable bash trace for troubleshooting
  -h, --help              Show this help message

Examples:
  # Default: just initialize secrets, volumes, and version selection.
  ./setup.sh

  # First-time install in one shot — set up, build, start, wait until healthy.
  ./setup.sh --build --start --wait

  # Same, with the GitLab add-on enabled persistently (starts on boot too).
  ./setup.sh --with-gitlab --build --start --wait

  # Full NFV lab in one shot: firmware server + media forge, then register/
  # sync/enable the nautobot-proxmox jobs and run their bootstrap (works on
  # 2.4 and 3.x stacks — pick the train with -v).
  ./setup.sh --with-firmware --enable-forge --build --start --wait --with-nfv-jobs
  ./setup.sh --nfv-secrets     # then supply the credential values

  # Move the answer service to a newer published tag (after syncing the
  # nautobot-proxmox jobs — they refuse an older service), then pull it.
  ./setup.sh --answer-service-version v0.2.0
  docker compose pull answer-service && docker compose up -d

  # Enable the firmware server on an existing install and start it.
  ./setup.sh --with-firmware --start

  # Same, but pin the device-facing download URL instead of auto-detecting
  # the host IP (multi-homed host, or a CA-certified DNS name).
  ./setup.sh --with-firmware --firmware-url http://192.0.2.10/images/ --start

  # Patch upgrade of a running stack (backs up first; e.g. 3.3.0 -> 3.3.1).
  ./setup.sh --upgrade --dry-run     # show the plan
  ./setup.sh --upgrade

  # Install a CA-issued web certificate (no rebuild needed).
  ./setup.sh --cert nautobot.example.com.crt nautobot.example.com.key

  # Trust certificates from your organization's own CA.
  ./setup.sh --ca example-root-ca.cer

  # Switch to a different Nautobot version on an existing install.
  ./setup.sh -v 3.0 --build --start --wait

  # Older Nautobot 2.x line.
  ./setup.sh -v 2.4 --build --start --wait

  # Turn on Entra ID SSO (OIDC), then fill in the AAD_* values in .env.
  ./setup.sh -v 3.3 --with-sso
  ./setup.sh -v 3.3 --build --start --wait

  # Pin a different Python version.
  ./setup.sh -v 3.3 -p 3.11
HELP
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Run './setup.sh --help' for usage." >&2
            exit 1
            ;;
    esac
done

if [[ -n "$CERT_CHAIN_SRC" && "$CERT_MODE" != true ]]; then
    echo "ERROR: --cert-chain only applies to --cert." >&2
    exit 1
fi
if [[ "$CERT_MODE" == true || -n "$CA_SRC" ]]; then
    if [[ ( "$CERT_MODE" == true && -n "$CA_SRC" ) || "$UPGRADE" == true || "$DO_BUILD" == true || "$DO_START" == true || "$DRY_RUN" == true \
          || "$VERSION_EXPLICIT" == true || "$PYTHON_EXPLICIT" == true || -n "$SSO_MODE$APPS_ADD$APPS_DEL" \
          || -n "$PROFILE_GITLAB$PROFILE_FIRMWARE$PROFILE_ANSWER_SERVICE$PROFILE_TACACS" \
          || -n "$FORGE$NFV_JOBS$NFV_SECRETS$FIRMWARE_URL$ASVC_PIN" ]]; then
        echo "ERROR: --cert and --ca each run on their own (they only touch certs/ and restart one" >&2
        echo "       container).  Run them separately: ./setup.sh --cert CERT KEY, ./setup.sh --ca FILE" >&2
        exit 1
    fi
fi
if [[ -n "$SKIP_BACKUP" && "$UPGRADE" != true ]]; then
    echo "ERROR: --skip-backup only applies to --upgrade." >&2
    exit 1
fi
if [[ "$DRY_RUN" == true && "$UPGRADE" != true ]]; then
    echo "ERROR: --dry-run only applies to --upgrade." >&2
    exit 1
fi
if [[ "$UPGRADE" == true ]]; then
    if [[ "$VERSION_EXPLICIT" == true || "$PYTHON_EXPLICIT" == true ]]; then
        echo "ERROR: --upgrade stays on the train and Python version in .env, so it takes" >&2
        echo "       no -v / -p.  To change trains: ./setup.sh -v <train> --build --start --wait" >&2
        echo "       (README: Upgrade Nautobot (major version))." >&2
        exit 1
    fi
    if [[ -n "$APPS_ADD$APPS_DEL" ]]; then
        echo "ERROR: --upgrade takes no --with-apps / --without-apps.  Change apps in a run of" >&2
        echo "       their own: ./setup.sh --with-apps=LIST --build --start --wait" >&2
        exit 1
    fi
    # An upgrade is build + start + wait; see the "Patch upgrade" block.
    DO_BUILD=true
    DO_START=true
    DO_WAIT=true
fi

# --wait without --start is meaningless; treat it as an alias for the pair.
if [[ "$DO_WAIT" == true && "$DO_START" != true ]]; then
    DO_START=true
fi

# The Python version for Nautobot $1 on a new install.  3.14 is also what
# networktocode/nautobot's tags without -py have since 3.1; 2.4 ends at 3.12.
default_python() {
    if [[ "$1" =~ ^([0-9]+)\.([0-9]+) ]] && (( BASH_REMATCH[1] * 100 + BASH_REMATCH[2] < 301 )); then
        echo 3.12
    else
        echo 3.14
    fi
}
[[ "$PYTHON_EXPLICIT" == true ]] || PYTHON_VERSION="$(default_python "$NAUTOBOT_VERSION")"
NAUTOBOT_IMAGE_TAG="${NAUTOBOT_VERSION}-py${PYTHON_VERSION}"

if [[ "$DEBUG_MODE" == true ]]; then
    set -x
    echo "DEBUG: Trace mode enabled."
fi

set -euo pipefail

# Trap errors and report the failing line number.
trap 'echo "ERROR: Script failed at line $LINENO.  Exit code: $?" >&2' ERR

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

echo "[1/7] Loading configuration..."

NAUTOBOT_UID=999
NAUTOBOT_GID=999
# Image for the short-lived helper containers (chown/chmod of bind mounts,
# hashing).  Pinned, so they don't run whatever 'alpine:latest' is today.
HELPER_IMAGE="${HELPER_IMAGE:-alpine:3.24}"

# Compose project name, resolved the way Compose (and reset.sh) does:
# COMPOSE_PROJECT_NAME from the shell, else from .env, else the directory
# name; lower-cased, invalid characters dropped.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(basename "$SCRIPT_DIR")"
PROJECT_NAME="${COMPOSE_PROJECT_NAME:-}"
if [[ -z "$PROJECT_NAME" && -r "${SCRIPT_DIR}/.env" ]]; then
    PROJECT_NAME="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "${SCRIPT_DIR}/.env" | tail -n 1 | tr -d "\"' \r")" || PROJECT_NAME=""
fi
PROJECT_NAME="$(echo "${PROJECT_NAME:-$PROJECT_DIR}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]//g')"

ENV_FILE="${SCRIPT_DIR}/.env"

# Every compose call goes through run_compose, with the same files a plain
# `docker compose` in this directory would use: docker-compose.yml plus a
# docker-compose.override.yml (e.g. the production Caddy overlay) when one
# exists.  Naming only the base file would recreate containers without
# the overlay (port clash with Caddy, no memory limits).
COMPOSE_FILES=( -f "${SCRIPT_DIR}/docker-compose.yml" )
for f in docker-compose.override.yml docker-compose.override.yaml; do
    if [[ -f "${SCRIPT_DIR}/${f}" ]]; then
        COMPOSE_FILES+=( -f "${SCRIPT_DIR}/${f}" )
        break
    fi
done
run_compose() {
    docker compose "${COMPOSE_FILES[@]}" "$@"
}

# Volume names — must match the keys in docker-compose.yml volumes section.
# These are external volumes (external: true), so Compose uses the names as-is
# with no project prefix.
MEDIA_VOLUME="nautobot_media"
GIT_VOLUME="nautobot_git"
POSTGRES_VOLUME="nautobot_postgres_data"
REDIS_VOLUME="nautobot_redis_data"
GITLAB_CONFIG_VOLUME="gitlab_config"
GITLAB_LOGS_VOLUME="gitlab_logs"
GITLAB_DATA_VOLUME="gitlab_data"

ALL_VOLUMES=(
    "$MEDIA_VOLUME"
    "$GIT_VOLUME"
    "$POSTGRES_VOLUME"
    "$REDIS_VOLUME"
    "$GITLAB_CONFIG_VOLUME"
    "$GITLAB_LOGS_VOLUME"
    "$GITLAB_DATA_VOLUME"
)

# Jobs are bind-mounted from ./jobs instead of a named volume, so
# setup.sh just ensures the directory exists with correct ownership.
JOBS_HOST_DIR="${SCRIPT_DIR}/jobs"

# Secret files for Nautobot's built-in "text file" secrets provider,
# bind-mounted read-only to /opt/nautobot/secrets (see secrets/README.md).
SECRETS_HOST_DIR="${SCRIPT_DIR}/secrets"

# Web TLS cert/key served by uWSGI, bind-mounted over the image's self-signed
# pair (see certs/README.md).  setup.sh generates a self-signed fallback here
# if the files are absent, so the bind mount source always exists.
CERTS_HOST_DIR="${SCRIPT_DIR}/certs"
CERT_FILE="${CERTS_HOST_DIR}/nautobot.crt"
CERT_KEY="${CERTS_HOST_DIR}/nautobot.key"
# The organization's CA, for checking other servers' certificates.  In its own
# directory, so that a container can mount it without the key above.
CA_DIR="${CERTS_HOST_DIR}/ca"
CA_FILE="${CA_DIR}/org-ca.pem"

# Subdirectories Nautobot expects inside the media volume.
MEDIA_SUBDIRS=(
    "devicetype-images"
    "image-attachments"
    "health_check_storage_test"
)

echo "  Project name:  $PROJECT_NAME"
echo "  Script dir:    $SCRIPT_DIR"
echo "  .env file:     $ENV_FILE"

# ---------------------------------------------------------------------------
# Helper: generate random strings
#
# NOTE: tr ... | head pipelines trigger SIGPIPE when head closes early.
# With pipefail enabled, this returns non-zero and kills the script.
# Wrapping in a subshell with || true on the tr side avoids this.
# ---------------------------------------------------------------------------

generate_alphanum() {
    local len="${1:-8}"
    # Read extra bytes to ensure we get enough alphanumeric chars after filtering.
    local result
    result="$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'a-zA-Z0-9' | head -c "$len")" || true
    if [[ ${#result} -lt $len ]]; then
        echo "ERROR: Failed to generate ${len}-char alphanumeric string." >&2
        exit 1
    fi
    echo "$result"
}

# SHA-512 crypt ($6$…) of $1, for password hashes we store instead of cleartext.
# Uses host openssl when it supports `passwd -6` (OpenSSL); falls back to an
# OpenSSL helper container on hosts whose openssl is LibreSSL (macOS ships it as
# /usr/bin/openssl and it lacks -6).  Prints the hash on success, nothing on
# failure — callers check for an empty result.
sha512_crypt() {
    local pw="$1" h
    # The password goes in on stdin / by environment name, never on a
    # command line (visible to every user in 'ps').
    if printf 'probe\n' | openssl passwd -6 -stdin >/dev/null 2>&1; then
        h="$(printf '%s\n' "$pw" | openssl passwd -6 -stdin 2>/dev/null)" || h=""
    else
        h="$(PW="$pw" docker run --rm -e PW "$HELPER_IMAGE" sh -c \
            'apk add --no-cache -q openssl >/dev/null 2>&1 && printf "%s\n" "$PW" | openssl passwd -6 -stdin' 2>/dev/null)" || h=""
    fi
    [[ "$h" == \$6\$* ]] && printf '%s' "$h"
    # Always succeed: callers detect failure via the empty result, and a bare
    # `VAR="$(sha512_crypt …)"` assignment must not trip `set -e` when hashing
    # fails (empty output would otherwise return non-zero from the `[[ ]]`).
    return 0
}

generate_secret_key() {
    openssl rand -base64 48 2>/dev/null
}

generate_api_token() {
    openssl rand -hex 20 2>/dev/null
}

# ---------------------------------------------------------------------------
# Helper: firmware base URLs (FIRMWARE_BASE_URL / FIRMWARE_BASE_URL_HTTPS)
#
# The firmware add-on needs an EXTERNAL, device-reachable address to build
# the download URLs stored in Nautobot (SoftwareImageFile.download_url, via
# the nautobot-upgrades Register Image job reading FIRMWARE_BASE_URL from
# the worker environment).  The host's DNS name / `hostname` output is
# deliberately NOT used: lab devices dial back by IP and rarely resolve lab
# names.  Instead the primary IP comes from the routing table — the address
# this host actually uses to reach the network — and --firmware-url
# overrides it for multi-homed hosts or CA-certified DNS names.
#
# The DEFAULT base URL uses plain HTTP: device HTTPS clients (e.g. IOS-XE
# `copy https:`) validate the server certificate against their trustpoints
# and reject the self-signed cert the download endpoint generates, so HTTPS
# URLs only work once a CA-issued cert the devices trust is installed.  The
# HTTPS variant is still written alongside (FIRMWARE_BASE_URL_HTTPS) so the
# Register Image job can opt in per run.
# ---------------------------------------------------------------------------

# TACACS_OPEN_DEFAULT for a NEW .env.  Docker Desktop's port publishing
# rewrites device source IPs, so the catch-all client (any IP + the shared
# default key) is required there.  A native Linux engine preserves them
# (iptables DNAT), so per-device allow-listing works and the catch-all, an
# open door for anyone holding that one key, stays off.
tacacs_open_default() {
    if docker info --format '{{.OperatingSystem}}' 2>/dev/null | grep -qi 'docker desktop'; then
        echo true
    else
        echo false
    fi
}

detect_primary_ip() {
    case "$(uname -s)" in
        Darwin)
            local iface
            iface="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')" || true
            [[ -n "$iface" ]] && ipconfig getifaddr "$iface" 2>/dev/null
            ;;
        *)
            ip -4 route get 1.1.1.1 2>/dev/null \
                | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'
            ;;
    esac
}
PRIMARY_IP="$(detect_primary_ip || true)"

# Host part of a URL: strips scheme, path, and port.  (No IPv6-literal
# handling — lab URLs here are IPv4 or DNS names.)
host_of_url() {
    local host="${1#*://}"
    host="${host%%/*}"
    echo "${host%%:*}"
}

# Host part of the --firmware-url override (for FIRMWARE_SERVER_NAME, so the
# nginx server_name and the self-signed cert SAN match the stored URLs).
FIRMWARE_URL_HOST=""
if [[ -n "$FIRMWARE_URL" ]]; then
    FIRMWARE_URL_HOST="$(host_of_url "$FIRMWARE_URL")"
fi

# The resolved DEFAULT (HTTP) base URL for a given HTTP port: the explicit
# --firmware-url override wins verbatim (whatever scheme the user chose),
# else it is built from the detected primary IP.  Empty when neither is
# available — the Register job treats an empty FIRMWARE_BASE_URL as unset
# and asks for a per-run URL rather than storing one devices can't reach.
firmware_base_url_for_port() {
    local port="$1"
    if [[ -n "$FIRMWARE_URL" ]]; then
        echo "$FIRMWARE_URL"
    elif [[ -n "$PRIMARY_IP" ]]; then
        # Omit the port when it is the scheme default (80) — some HTTP
        # consumers of these URLs cannot handle an explicit port at all.
        if [[ "$port" == "80" ]]; then
            echo "http://${PRIMARY_IP}/images/"
        else
            echo "http://${PRIMARY_IP}:${port}/images/"
        fi
    fi
}

# The HTTPS variant for a given HTTPS port.  Host precedence: an explicit
# --firmware-url on this run, then the caller-supplied fallback host ($2 —
# used to follow the host of an existing customised FIRMWARE_BASE_URL, so a
# CA-certified DNS name is never replaced with a fabricated IP URL), then
# the detected primary IP.
firmware_https_url_for_port() {
    local port="$1" host="${FIRMWARE_URL_HOST:-${2:-$PRIMARY_IP}}"
    if [[ -n "$host" ]]; then
        if [[ "$port" == "443" ]]; then
            echo "https://${host}/images/"
        else
            echo "https://${host}:${port}/images/"
        fi
    fi
}

# Replace VAR=... in .env (BSD/GNU sed compatible).  Values here are URLs,
# IPs, and hostnames — no '|' or '&', the two characters special to this
# sed expression.
set_env_var() {
    sed -i.bak "s|^$1=.*|$1=$2|" "$ENV_FILE"
    rm -f "${ENV_FILE}.bak"
}

# Entra ID SSO variables (README: Entra ID SSO).  Written empty — SSO stays
# off until './setup.sh --with-sso' sets NAUTOBOT_SSO_BACKEND, and the AAD_*
# values are tenant-specific, so there is nothing sensible to default.
SSO_ENV_KEYS=(
    NAUTOBOT_SSO_BACKEND
    AAD_ROLES_GROUP_NAME AAD_SUPERUSER_GROUPS AAD_STAFF_GROUPS
    AAD_OAUTH2_TENANT_ID AAD_OAUTH2_KEY AAD_OAUTH2_SECRET
    AAD_SAML_SP_ENTITY_ID AAD_SAML_IDP_ENTITY_ID AAD_SAML_IDP_SSO_URL AAD_SAML_IDP_CERT
)
SSO_ENV_HEADER='# ---------------------------------------------------------------------------
# Entra ID single sign-on (optional — README: Entra ID SSO; env.example)
# NAUTOBOT_SSO_BACKEND: empty (off), oidc or saml — set it with
# ./setup.sh --with-sso[=saml] / --without-sso.  Needs Nautobot 2.4.49+
# or 3.3.1+.
# ---------------------------------------------------------------------------'

# Image tags that can carry a release Entra SSO supports (nautobot_config.py:
# SSO_MIN_VERSIONS).  A floating train (2.4, 3.3...) resolves to its latest
# patch, which is above the floor.  Unparseable tags pass: nautobot_config.py
# checks the running version at startup either way.
sso_version_supported() {
    local ver="${1%%-*}" maj min pat
    IFS=. read -r maj min pat _ <<< "$ver"
    [[ "$maj" =~ ^[0-9]+$ && "$min" =~ ^[0-9]+$ ]] || return 0
    pat="${pat%%[!0-9]*}"
    if (( maj > 3 || (maj == 3 && min >= 4) )); then
        return 0
    elif (( maj == 3 && min == 3 )); then
        [[ -z "$pat" ]] || (( pat >= 1 ))
    elif (( maj == 2 && min == 4 )); then
        [[ -z "$pat" ]] || (( pat >= 49 ))
    else
        return 1
    fi
}

# Read a variable out of .env the way Compose's dotenv parser resolves it.
# A naive `cut | tr -d '" '` disagrees with Compose on four spellings that
# occur in real files — single quotes, a trailing CR from a CRLF-saved
# file, tabs, and inline `# comments` — and every such disagreement makes
# the decisions below (migrate? append?) fire against the wrong value.
env_value() {
    local v
    v="$(grep -E "^$1=" "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
    v="${v%$'\r'}"                                  # CRLF-saved .env
    v="${v#"${v%%[![:space:]]*}"}"                  # trim leading blanks
    case "$v" in
        \"*\"*|\'*\'*)
            # Quoted: take what is inside the first matching pair (a '#'
            # inside quotes is data, not a comment).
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

# ---------------------------------------------------------------------------
# Web TLS certificate helpers (./setup.sh --cert, and a check on every run)
# ---------------------------------------------------------------------------
# uWSGI serves HTTPS from two files bind-mounted from certs/: nautobot.crt
# (your certificate, then the CA's intermediate certificates, PEM) and
# nautobot.key (its private key, PEM, no passphrase).  It reads them once at
# startup and exits if it cannot use them, which also takes the web UI down.
# So --cert checks everything uWSGI needs before swapping files, accepts the
# shapes CA-issued files commonly come in (PEM or DER, PKCS#7 bundles,
# Windows line endings, RSA/EC, PKCS#1/PKCS#8 keys) and writes them out in
# the one shape uWSGI wants.

# Can the container user read this file?  Checked from inside a container
# as UID/GID 999: the ground truth, also under Docker Desktop and SELinux.
check_bind_file_readable() {
    docker run --rm --user "${NAUTOBOT_UID}:${NAUTOBOT_GID}" \
        -v "$1:/check:ro" \
        "$HELPER_IMAGE" sh -c 'cat /check >/dev/null' &>/dev/null
}

# The same for a file inside a bind-mounted directory ($1 = host directory,
# $2 = path below it).  Mounted as the directory, the way compose mounts it,
# so a directory the container user cannot enter is caught too (mounting
# the file alone would skip that).
check_bind_dir_file_readable() {
    docker run --rm --user "${NAUTOBOT_UID}:${NAUTOBOT_GID}" \
        -v "$1:/check:ro" \
        "$HELPER_IMAGE" sh -c 'cat "/check/$1" >/dev/null' sh "$2" &>/dev/null
}

# Keep only the PEM certificate blocks of a stream (drops bag attributes,
# text dumps, keys and CR characters).
UTF8_BOM="$(printf '\357\273\277')"
pem_certs_only() {
    LC_ALL=C sed "1s/^${UTF8_BOM}//" | tr -d '\r' \
        | awk '{ gsub(/-----END CERTIFICATE-----/, "-----END CERTIFICATE-----\n"); print }' \
        | awk '/-----BEGIN CERTIFICATE-----/ {p=1} p && NF {print} /-----END CERTIFICATE-----/ {p=0}'
}

# $1 (any common certificate encoding) -> $2 (PEM certificates).
cert_to_pem() {
    if grep -q -- '-----BEGIN CERTIFICATE-----' "$1" 2>/dev/null; then
        pem_certs_only < "$1" > "$2"
    elif grep -q -- '-----BEGIN PKCS7-----' "$1" 2>/dev/null; then
        openssl pkcs7 -in "$1" -print_certs 2>/dev/null | pem_certs_only > "$2"
    elif openssl x509 -inform DER -in "$1" -out "$2" 2>/dev/null; then
        :
    else
        openssl pkcs7 -inform DER -in "$1" -print_certs 2>/dev/null | pem_certs_only > "$2" || true
    fi
    [[ -s "$2" ]]
}

# $1 -> $2 (unencrypted PEM key).  0 ok, 2 passphrase-protected, 3 not a
# key (a certificate or a certificate request), 1 unreadable.
key_to_pem() {
    if LC_ALL=C grep -qE -- "^(${UTF8_BOM})?(-----BEGIN ENCRYPTED PRIVATE KEY-----|Proc-Type: 4,ENCRYPTED)" "$1" 2>/dev/null; then
        return 2
    fi
    if grep -q -- 'PRIVATE KEY-----' "$1" 2>/dev/null; then
        # PEM text: drop a byte-order mark and Windows line endings first.
        LC_ALL=C sed "1s/^${UTF8_BOM}//" "$1" | tr -d '\r' > "$2.in"
        openssl pkey -in "$2.in" -passin pass: -out "$2" 2>/dev/null && { rm -f "$2.in"; return 0; }
        rm -f "$2.in"
        return 1
    fi
    if grep -qE -- '-----BEGIN (CERTIFICATE|TRUSTED CERTIFICATE|CERTIFICATE REQUEST|NEW CERTIFICATE REQUEST)-----' "$1" 2>/dev/null; then
        return 3
    fi
    openssl pkey -inform DER -in "$1" -passin pass: -out "$2" 2>/dev/null && return 0
    # Binary (DER) key that is passphrase-protected (PKCS#8 encryption).
    openssl asn1parse -inform DER -in "$1" 2>/dev/null | grep -qiE 'PBES2|pbeWith|pkcs5' && return 2
    return 1
}

cert_subject() { openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject= *//'; }
cert_issuer()  { openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer= *//'; }
# DNS:/IP Address: entries of the Subject Alternative Name, one per line.
cert_sans() {
    openssl x509 -in "$1" -noout -text 2>/dev/null \
        | awk '/X509v3 Subject Alternative Name/ {getline; print; exit}' \
        | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -E '^(DNS|IP Address):' || true
}
# Does a SAN entry ($2, e.g. "DNS:*.example.com") cover host $1?
san_covers() {
    local host name
    host="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "$2" in
        "IP Address:"*) [[ "${2#IP Address:}" == "$host" ]] ;;
        DNS:*)
            name="$(printf '%s' "${2#DNS:}" | tr '[:upper:]' '[:lower:]')"
            if [[ "$name" == \*.* ]]; then
                [[ "$host" == *."${name#\*.}" && "${host%."${name#\*.}"}" != *.* ]]
            else
                [[ "$name" == "$host" ]]
            fi
            ;;
        *) return 1 ;;
    esac
}

# The image the nautobot container runs (or, before the first start, its
# cached base image); empty if neither is here.
cert_check_image() {
    local img t
    img="$(docker inspect -f '{{.Image}}' nautobot 2>/dev/null || true)"
    if [[ -z "$img" ]]; then
        t="$(env_value NAUTOBOT_VERSION)"
        if [[ -n "$t" ]] && docker image inspect "networktocode/nautobot:${t}" &>/dev/null; then
            img="networktocode/nautobot:${t}"
        fi
    fi
    printf '%s' "$img"
}

# Load the pair with the TLS library inside the Nautobot image — the one
# uWSGI uses — which also enforces its security level (e.g. it rejects RSA
# keys under 2048 bits, and the 2.4 image SHA-1 signatures) where the
# host's openssl may not.  0 loads, 1 rejected (reason printed), 2 no image
# here to test with, 4 could not test (Docker error; NOTE printed).
cert_load_check() {
    local img out
    img="$(cert_check_image)"
    [[ -n "$img" ]] || return 2
    if out="$(docker run --rm --network none --user 0 --entrypoint python \
            -v "$1:/c/crt:ro" -v "$2:/c/key:ro" "$img" -c '
import ssl, sys
try:
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain("/c/crt", "/c/key")
except ssl.SSLError as e:
    print("TLS-REJECTED:", e)
    sys.exit(1)' 2>&1)"; then
        echo "  OK    Nautobot's TLS library loads the pair"
        return 0
    fi
    if [[ "$out" != *TLS-REJECTED:* ]]; then
        echo "  NOTE  could not test the pair with Nautobot's TLS library (Docker said:"
        echo "          $(printf '%s' "$out" | tail -1))"
        return 4
    fi
    out="${out#*TLS-REJECTED: }"
    echo "  FAIL  Nautobot's TLS library (what uWSGI uses) rejects the pair:"
    echo "          ${out}"
    case "$out" in
        *"PEM lib"*|*"no start line"*)
            echo "        The files are not in the plain PEM layout uWSGI reads (e.g. binary DER,"
            echo "        or two certificates run together).  './setup.sh --cert' with no files"
            echo "        rewrites them." ;;
        *KEY_TOO_SMALL*|*"key too small"*)
            echo "        The key is too short: RSA needs at least 2048 bits.  Create a new key"
            echo "        and request (CSR) and have the certificate re-issued." ;;
        *MD_TOO_WEAK*|*"md too weak"*)
            echo "        The certificate is signed with an outdated algorithm (e.g. SHA-1);"
            echo "        ask the CA to re-issue it with SHA-256." ;;
    esac
    return 1
}

# cert_check CERT KEY CHAIN OUTDIR [ro]: check a pair and write the version uWSGI
# wants to OUTDIR/nautobot.crt (leaf first, then the intermediates) and
# OUTDIR/nautobot.key.  CHAIN may be empty.  Prints what it finds; returns
# non-zero if uWSGI could not serve the pair.
cert_check() {
    local crt="$1" key="$2" chain="$3" out="$4" ro="${5:-}" work="$4/work"
    local n i leaf="" rc f sub iss cur next url sans host hosts covered steps root
    mkdir -p "$work"

    # Certificate(s)
    if [[ ! -f "$crt" ]]; then
        echo "  FAIL  certificate: ${crt} is not a file."; return 1
    fi
    if ! cert_to_pem "$crt" "$work/in.pem"; then
        if grep -q -- 'PRIVATE KEY-----' "$crt" 2>/dev/null; then
            echo "  FAIL  ${crt} holds a private key, not a certificate — are the two files swapped?"
        elif grep -q -- '-----BEGIN TRUSTED CERTIFICATE-----' "$crt" 2>/dev/null; then
            echo "  FAIL  ${crt} is in OpenSSL's 'trusted certificate' layout.  Convert it first:"
            echo "          openssl x509 -in ${crt} -out plain.crt"
        else
            echo "  FAIL  ${crt} is not a certificate openssl can read (PEM, DER or PKCS#7)."
            echo "        A .pfx / .p12 bundle holds both halves; extract them with:"
            echo "          openssl pkcs12 -in bundle.pfx -nodes -out bundle.pem   (asks for its password)"
            echo "          ./setup.sh --cert bundle.pem bundle.pem"
        fi
        return 1
    fi
    if [[ -n "$chain" ]]; then
        if ! cert_to_pem "$chain" "$work/chain.pem"; then
            echo "  FAIL  --cert-chain ${chain} holds no certificate openssl can read."; return 1
        fi
        cat "$work/chain.pem" >> "$work/in.pem"
    fi
    n="$(awk -v d="$work" '/-----BEGIN CERTIFICATE-----/ {n++; f=sprintf("%s/c%d.pem", d, n)} f {print > f} /-----END CERTIFICATE-----/ {close(f); f=""} END {print n+0}' "$work/in.pem")"
    for (( i = 1; i <= n; i++ )); do
        if ! openssl x509 -in "$work/c$i.pem" -noout 2>/dev/null; then
            echo "  FAIL  certificate #$i in the file is damaged (openssl cannot parse it)."; return 1
        fi
    done

    # Private key
    key_to_pem "$key" "$out/nautobot.key" && rc=0 || rc=$?
    case "$rc" in
        0) ;;
        2) echo "  FAIL  ${key} is protected by a passphrase, which uWSGI cannot type at startup."
           echo "        Write an unprotected copy (openssl asks for the passphrase), then use that:"
           echo "          openssl pkey -in ${key} -out nautobot-nopass.key"
           return 1 ;;
        3) echo "  FAIL  ${key} is a certificate or a certificate request (CSR), not a private key."
           echo "        The key is the file created together with the CSR; the CA never sees it."
           return 1 ;;
        *) echo "  FAIL  ${key} is not a private key openssl can read (missing, empty or damaged)."
           return 1 ;;
    esac
    openssl pkey -in "$out/nautobot.key" -pubout -out "$work/key.pub" 2>/dev/null

    # Which certificate belongs to this key: that one goes first.
    for (( i = 1; i <= n; i++ )); do
        openssl x509 -in "$work/c$i.pem" -noout -pubkey > "$work/c$i.pub" 2>/dev/null || true
        if cmp -s "$work/c$i.pub" "$work/key.pub"; then leaf="$i"; break; fi
    done
    if [[ -z "$leaf" ]]; then
        echo "  FAIL  the key does not belong to the certificate (they come from different requests)."
        echo "        Certificate: $(cert_subject "$work/c1.pem")"
        return 1
    fi
    cp "$work/c$leaf.pem" "$out/nautobot.crt"
    for (( i = 1; i <= n; i++ )); do
        [[ "$i" == "$leaf" ]] || cat "$work/c$i.pem" >> "$out/nautobot.crt"
    done
    if [[ "$leaf" != 1 ]]; then
        if [[ -n "$ro" ]]; then
            echo "  FAIL  your certificate is not first in the file; uWSGI needs it first."
            echo "        './setup.sh --cert' (no files) rewrites the file in the right order."
            return 1
        else
            echo "  NOTE  your certificate was not first in the file; it is put first."
        fi
    fi
    echo "  OK    key matches the certificate: $(cert_subject "$work/c$leaf.pem")"
    echo "        issued by $(cert_issuer "$work/c$leaf.pem")"

    # Validity dates
    if ! openssl x509 -in "$work/c$leaf.pem" -noout -checkend 0 >/dev/null 2>&1; then
        f="$(openssl x509 -in "$work/c$leaf.pem" -noout -enddate | sed 's/notAfter=//')"
        if [[ -n "$ro" || "${CERT_ALLOW_EXPIRED:-}" == true ]]; then
            # uWSGI still starts with it; browsers reject it.
            echo "  WARN  the certificate expired: ${f}.  Nautobot starts, but browsers"
            echo "        and API clients reject it: install a renewed one."
        else
            echo "  FAIL  the certificate expired: ${f}.  Get it renewed by your CA."
            return 1
        fi
    elif ! openssl x509 -in "$work/c$leaf.pem" -noout -checkend 2592000 >/dev/null 2>&1; then
        echo "  WARN  the certificate expires within 30 days: $(openssl x509 -in "$work/c$leaf.pem" -noout -enddate | sed 's/notAfter=//')"
    else
        echo "  OK    valid until $(openssl x509 -in "$work/c$leaf.pem" -noout -enddate | sed 's/notAfter=//')"
    fi

    # Chain: browsers need every intermediate between your certificate and
    # the root they trust; the root itself is optional.
    sub="$(cert_subject "$work/c$leaf.pem")"
    iss="$(cert_issuer "$work/c$leaf.pem")"
    if [[ "$sub" == "$iss" ]]; then
        echo "  WARN  the certificate is self-signed: browsers will warn unless it is"
        echo "        imported as trusted on every client."
    else
        awk '/-----BEGIN CERTIFICATE-----/ {n++} n > 1 {print}' "$out/nautobot.crt" > "$work/rest.pem"
        if [[ -s "$work/rest.pem" ]]; then
            openssl verify -untrusted "$work/rest.pem" "$work/c$leaf.pem" >/dev/null 2>&1 && rc=0 || rc=1
        else
            openssl verify "$work/c$leaf.pem" >/dev/null 2>&1 && rc=0 || rc=1
        fi
        if [[ "$rc" == 0 ]]; then
            echo "  OK    chain complete: verifies against this host's trusted CAs"
        else
            # Walk up through the certificates in the file.
            cur="$work/c$leaf.pem"
            steps=0
            root=false
            while (( steps++ < n )); do     # bounded: CAs can cross-sign each other
                iss="$(cert_issuer "$cur")"
                [[ "$iss" == "$(cert_subject "$cur")" ]] && { root=true; break; }
                next=""
                for (( i = 1; i <= n; i++ )); do
                    [[ "$work/c$i.pem" != "$cur" && "$(cert_subject "$work/c$i.pem")" == "$iss" ]] && { next="$work/c$i.pem"; break; }
                done
                [[ -n "$next" ]] || break
                cur="$next"
            done
            if [[ "$root" == false && "$cur" == "$work/c$leaf.pem" ]]; then
                url="$(openssl x509 -in "$cur" -noout -text 2>/dev/null | sed -n 's/.*CA Issuers - URI:[[:space:]]*//p' | head -1)"
                echo "  WARN  the file has only your certificate, not the CA certificate that issued it:"
                echo "          ${iss}"
                echo "        Clients other than browsers (scripts, API clients, other servers)"
                echo "        will then fail with \"unable to get local issuer certificate\".  Get the"
                echo "        CA's intermediate certificate (your CA's download page${url:+, or ${url}})"
                echo "        and add it:  ./setup.sh --cert CERT KEY --cert-chain intermediate.crt"
                echo "        (Only skip this if that CA is itself a root your clients trust.)"
            elif [[ "$root" == false ]]; then
                echo "  OK    chain includes the CA certificate(s); it ends below the root:"
                echo "          ${iss}"
                echo "        That is normal when the root is your organisation's (or a public) root"
                echo "        CA that clients already trust — this host just doesn't."
            else
                echo "  OK    chain complete up to a root in the file (not trusted by this host —"
                echo "        normal for a private / enterprise CA your clients trust)"
            fi
        fi
    fi

    # Names: the address users browse to must be in the certificate.
    sans="$(cert_sans "$work/c$leaf.pem")"
    if [[ -z "$sans" ]]; then
        echo "  WARN  the certificate lists no Subject Alternative Names; browsers ignore the"
        echo "        Common Name and will reject it.  Ask the CA to include the DNS names."
    else
        echo "  OK    names in the certificate: $(printf '%s' "$sans" | sed 's/^DNS://; s/^IP Address:/IP /' | paste -sd, - | sed 's/,/, /g')"
        hosts="$(env_value NAUTOBOT_ALLOWED_HOSTS | tr ', ' '\n\n' | grep -v '^$' || true)"
        while IFS= read -r host; do
            [[ -z "$host" || "$host" == '*' || "$host" == .* || "$host" == localhost || "$host" == 127.0.0.1 ]] && continue
            [[ "$host" == *:* || "$host" == \[* ]] && continue     # IPv6: not compared
            covered=false
            while IFS= read -r f; do
                san_covers "$host" "$f" && { covered=true; break; }
            done <<< "$sans"
            [[ "$covered" == true ]] || echo "  WARN  NAUTOBOT_ALLOWED_HOSTS has '${host}', which the certificate does not cover."
        done <<< "$hosts"
        if [[ "$(env_value NAUTOBOT_ALLOWED_HOSTS)" == '*' ]]; then
            echo "        NAUTOBOT_ALLOWED_HOSTS is '*': browse to one of the names above."
        fi
    fi
    rm -rf "$work"
    return 0
}

# Ownership: host user can edit; container GID (999) can read the keys via
# group (keys 640, certificates 644).  Helper container, so no sudo.
fix_cert_perms() {
    docker run --rm \
        -v "${CERTS_HOST_DIR}:/certs" \
        "$HELPER_IMAGE" sh -c "
            chown -R ${EUID:-$(id -u)}:${NAUTOBOT_GID} /certs
            chmod 750 /certs
            for f in /certs/*.crt /certs/*.crt.previous; do [ -f \"\$f\" ] && chmod 644 \"\$f\"; done
            for f in /certs/*.key /certs/*.key.previous; do [ -f \"\$f\" ] && chmod 640 \"\$f\"; done
            true
        "
}

# ---------------------------------------------------------------------------
# --cert: check, install and apply the web certificate, then exit
# ---------------------------------------------------------------------------
if [[ "$CERT_MODE" == true ]]; then
    echo ""
    echo "Web TLS certificate (--cert)..."
    for tool in docker openssl; do
        command -v "$tool" &>/dev/null || { echo "ERROR: --cert needs ${tool} in PATH." >&2; exit 1; }
    done
    if ! docker info &>/dev/null; then
        echo "ERROR: cannot connect to the Docker daemon (needed to set the files' permissions)." >&2
        exit 1
    fi
    if [[ -z "$CERT_SRC" ]]; then
        CERT_SRC="$CERT_FILE"
        CERT_KEY_SRC="$CERT_KEY"
        echo "  Checking the pair already in certs/ ..."
    else
        echo "  Checking ${CERT_SRC} and ${CERT_KEY_SRC} ..."
    fi
    mkdir -p "$CERTS_HOST_DIR"
    if [[ ! -w "$CERTS_HOST_DIR" ]]; then
        echo "ERROR: ${CERTS_HOST_DIR} is not writable by $(id -un) ($(ls -ld "$CERTS_HOST_DIR"))." >&2
        echo "       It was probably created by a run as root.  Fix with:" >&2
        echo "         sudo chown -R $(id -un) '${CERTS_HOST_DIR}'" >&2
        echo "       then re-run.  Nothing was changed." >&2
        exit 1
    fi
    # Stage inside certs/ (same filesystem for the final mv; a path Docker
    # Desktop shares), private to this user: it holds the unencrypted key.
    CERT_UMASK="$(umask)"
    umask 077
    CERT_STAGE="$(mktemp -d "${CERTS_HOST_DIR}/.stage.XXXXXX")"
    trap 'rm -rf "$CERT_STAGE"' EXIT
    # Going back to the replaced pair is allowed even if it has expired.
    CERT_ALLOW_EXPIRED=false
    [[ "$CERT_SRC" -ef "${CERT_FILE}.previous" ]] && CERT_ALLOW_EXPIRED=true
    if ! cert_check "$CERT_SRC" "$CERT_KEY_SRC" "$CERT_CHAIN_SRC" "$CERT_STAGE"; then
        echo "" >&2
        echo "ERROR: the pair was not installed (see FAIL above); nothing was changed." >&2
        exit 1
    fi
    cert_load_check "$CERT_STAGE/nautobot.crt" "$CERT_STAGE/nautobot.key" && rc=0 || rc=$?
    if [[ "$rc" == 1 ]]; then
        echo "" >&2
        echo "ERROR: the pair was not installed (see FAIL above); nothing was changed." >&2
        exit 1
    elif [[ "$rc" == 2 ]]; then
        echo "  NOTE  no Nautobot image here yet to test the pair with; it is loaded when"
        echo "        Nautobot first starts."
    fi

    # Recreating nautobot (below) also deploys anything pending for it.  A
    # rebuilt image not yet running is a version change: leave that to
    # --upgrade, with its backup, rather than slip it in with a certificate.
    # A stopped stack is left stopped (and needs none of this).
    CERT_LIVE=true
    if [[ -z "$(run_compose ps -q 2>/dev/null || true)" || -z "$(run_compose ps -a -q nautobot 2>/dev/null || true)" ]]; then
        CERT_LIVE=false
    fi
    CERT_RUN_ID="$(docker inspect -f '{{.Image}}' nautobot 2>/dev/null || true)"
    CERT_REF="$(docker inspect -f '{{.Config.Image}}' nautobot 2>/dev/null || true)"
    if [[ "$CERT_LIVE" == true && -n "$CERT_RUN_ID" && -n "$CERT_REF" ]]; then
        CERT_NEW_ID="$(docker image inspect -f '{{.Id}}' "$CERT_REF" 2>/dev/null || true)"
        if [[ -n "$CERT_NEW_ID" && "$CERT_NEW_ID" != "$CERT_RUN_ID" ]]; then
            echo "ERROR: a rebuilt Nautobot image (${CERT_REF}) is built but not running yet." >&2
            echo "       Restarting nautobot for the certificate would deploy it as well.  Deploy" >&2
            echo "       it first (./setup.sh --upgrade, or docker compose up -d), then re-run" >&2
            echo "       --cert.  Nothing was changed." >&2
            exit 1
        fi
    fi

    # Install.  A directory Docker made at a missing mount source is
    # removed (it is empty).  The pair being replaced is kept as *.previous
    # — unless it is the same certificate (e.g. re-run to add the chain),
    # so the previous *working* pair is not lost.
    for f in "$CERT_FILE" "$CERT_KEY"; do
        if [[ -d "$f" ]] && ! rmdir "$f" 2>/dev/null; then
            echo "ERROR: ${f} is a directory (Docker creates one when the stack starts before" >&2
            echo "       setup.sh) and could not be removed.  Remove it, then re-run." >&2
            exit 1
        fi
    done
    cert_fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'; }
    if [[ -s "$CERT_FILE" && -s "$CERT_KEY" ]] \
       && [[ "$(cert_fp "$CERT_FILE")" != "$(cert_fp "$CERT_STAGE/nautobot.crt")" ]]; then
        if ! { cp "$CERT_FILE" "${CERT_FILE}.previous" && cp "$CERT_KEY" "${CERT_KEY}.previous"; }; then
            echo "ERROR: could not keep the current pair as *.previous; nothing was changed." >&2
            exit 1
        fi
        echo "  Previous pair kept as certs/nautobot.crt.previous and certs/nautobot.key.previous"
    fi
    if ! { mv -f "$CERT_STAGE/nautobot.crt" "$CERT_FILE" && mv -f "$CERT_STAGE/nautobot.key" "$CERT_KEY"; }; then
        echo "ERROR: could not write certs/nautobot.crt / nautobot.key ($(ls -l "$CERTS_HOST_DIR" | tail -n +2 | tr '\n' ';'))." >&2
        exit 1
    fi
    umask "$CERT_UMASK"
    CERT_GO_BACK=""
    [[ -s "${CERT_FILE}.previous" ]] && CERT_GO_BACK="./setup.sh --cert certs/nautobot.crt.previous certs/nautobot.key.previous"
    if fix_cert_perms && check_bind_file_readable "$CERT_KEY" && check_bind_file_readable "$CERT_FILE"; then
        echo "  Installed certs/nautobot.crt and certs/nautobot.key (readable by the container user)"
    else
        echo "ERROR: the new files are in place, but the container user (UID ${NAUTOBOT_UID}) cannot" >&2
        echo "       read them: $(ls -l "$CERT_KEY")" >&2
        echo "       On SELinux-enforcing hosts: sudo chcon -Rt container_file_t '${CERTS_HOST_DIR}'" >&2
        echo "       Then re-run: ./setup.sh --cert" >&2
        exit 1
    fi

    # Apply: uWSGI reads the files once at startup, and the file bind
    # mounts follow the replaced files only into a new container — so
    # recreate nautobot alone.  No rebuild: nothing about certificates is in
    # the image.
    if [[ "$CERT_LIVE" == false ]]; then
        if [[ "$(docker inspect --format '{{.State.Running}}' nautobot 2>/dev/null || true)" == true ]]; then
            echo "" >&2
            echo "WARNING: the files are installed, but the running 'nautobot' container is not" >&2
            echo "         part of this compose project (or 'docker compose ps' failed), so it was" >&2
            echo "         not restarted and still serves the old certificate.  Recreate it the" >&2
            echo "         way it was started, e.g.: docker compose up -d --force-recreate --no-deps nautobot" >&2
            exit 1
        fi
        echo ""
        echo "Done.  The stack is not running; Nautobot serves the certificate when it starts."
        exit 0
    fi
    echo ""
    echo "Restarting the nautobot container with the new certificate..."
    if ! run_compose up -d --force-recreate --no-deps nautobot; then
        echo "ERROR: could not restart nautobot (see above).${CERT_GO_BACK:+  To go back: ${CERT_GO_BACK}}" >&2
        exit 1
    fi
    if [[ ${#COMPOSE_FILES[@]} -gt 2 ]]; then
        echo ""
        echo "Done.  docker-compose.override.yml is in use: if it puts a proxy such as"
        echo "Caddy in front, browsers see the proxy's certificate, not this one."
        exit 0
    fi
    # Confirm port 443 serves the new certificate (Nautobot first runs its
    # startup checks, which can take a few minutes).  Stop early if the
    # container is crash-looping.
    CERT_WANT="$(cert_fp "$CERT_FILE")"
    echo "  Waiting for https://localhost/ to serve it (up to 5 minutes)..."
    CERT_DEADLINE=$(( $(date +%s) + 300 ))
    CERT_GOT=""
    CERT_STATE=""
    while (( $(date +%s) < CERT_DEADLINE )); do
        CERT_GOT="$(openssl s_client -connect 127.0.0.1:443 </dev/null 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//' || true)"
        [[ "$CERT_GOT" == "$CERT_WANT" ]] && break
        CERT_STATE="$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' nautobot 2>/dev/null || true)"
        case "$CERT_STATE" in
            running\ 0|"") ;;
            *) break ;;      # restarting, exited, or restarted at least once
        esac
        sleep 5
    done
    if [[ "$CERT_GOT" == "$CERT_WANT" ]]; then
        echo "  OK    port 443 serves the new certificate."
        echo ""
        echo "Done.  Browse to https://<a name in the certificate>/"
        exit 0
    fi
    if [[ -n "$CERT_STATE" && "$CERT_STATE" != "running 0" ]]; then
        echo "ERROR: the nautobot container is not staying up (${CERT_STATE% *}, restarts: ${CERT_STATE##* }).  Recent log lines:" >&2
    else
        echo "ERROR: port 443 does not serve the new certificate after 5 minutes.  Recent log lines:" >&2
    fi
    run_compose logs --tail 200 nautobot 2>&1 | grep -iE 'ssl|cert|key|error' | tail -15 >&2 || true
    [[ -n "$CERT_GO_BACK" ]] && echo "  To go back to the previous pair:  ${CERT_GO_BACK}" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# --ca: check and install the organization's CA, then exit
# ---------------------------------------------------------------------------
# ca_check FILE WORKDIR: write the usable CA certificates of FILE to
# WORKDIR/org-ca.pem.  Exports often have more in them (expired CAs, a server's
# certificate), so those are left out.  At least one root must remain: many
# programs trust nothing that an intermediate signed without its root.
ca_check() {
    local work="$2" n i c text roots=0
    if [[ ! -f "$1" || ! -r "$1" ]]; then
        echo "  FAIL  ${1} is not a readable file."; return 1
    fi
    if ! cert_to_pem "$1" "$work/in.pem"; then
        echo "  FAIL  ${1} has no certificate in PEM, DER or .p7b format."; return 1
    fi
    n="$(awk -v d="$work" '/-----BEGIN CERTIFICATE-----/ {n++} {print > (d "/c" n ".pem")} END {print n+0}' "$work/in.pem")"
    : > "$work/org-ca.pem"
    for (( i = 1; i <= n; i++ )); do
        c="$work/c$i.pem"
        text="$(openssl x509 -in "$c" -noout -text 2>/dev/null || true)"
        if [[ "$text" != *CA:TRUE* ]]; then
            echo "  SKIP  not a CA, but a server's or a damaged certificate: $(cert_subject "$c")"
            continue
        elif ! openssl x509 -in "$c" -noout -checkend 0 >/dev/null 2>&1; then
            echo "  SKIP  expired: $(cert_subject "$c")"
            continue
        elif [[ "$(cert_subject "$c")" == "$(cert_issuer "$c")" ]]; then
            roots=$((roots + 1))
            echo "  OK    root CA: $(cert_subject "$c")"
        else
            echo "  OK    intermediate CA: $(cert_subject "$c")"
            echo "          signed by: $(cert_issuer "$c")"
        fi
        cat "$c" >> "$work/org-ca.pem"
    done
    if [[ "$roots" == 0 ]]; then
        echo "  FAIL  there is no valid root CA in the file: one that is its own issuer.  Export the"
        echo "        root as well; the 'signed by' lines above, if any, say which one is missing."
        return 1
    fi
}

if [[ -n "$CA_SRC" ]]; then
    echo ""
    echo "Organization CA (--ca)..."
    command -v openssl &>/dev/null || { echo "ERROR: --ca needs openssl in PATH." >&2; exit 1; }
    mkdir -p "$CA_DIR" 2>/dev/null || true
    if [[ ! -w "$CA_DIR" ]]; then
        echo "ERROR: ${CA_DIR} is not writable by $(id -un).  Fix with:" >&2
        echo "         sudo chown -R $(id -un) '${CA_DIR}'" >&2
        echo "       then re-run.  Nothing was changed." >&2
        exit 1
    fi
    CA_STAGE="$(mktemp -d "${CA_DIR}/.stage.XXXXXX")"
    trap 'rm -rf "$CA_STAGE"' EXIT
    echo "  Checking ${CA_SRC} ..."
    if ! ca_check "$CA_SRC" "$CA_STAGE"; then
        echo "" >&2
        echo "ERROR: the CA was not installed (see FAIL above); nothing was changed." >&2
        exit 1
    fi
    if [[ -s "$CA_FILE" ]] && ! cmp -s "$CA_FILE" "$CA_STAGE/org-ca.pem"; then
        cp "$CA_FILE" "${CA_FILE}.previous"
        echo "  Previous file kept as certs/ca/org-ca.pem.previous"
    fi
    chmod 644 "$CA_STAGE/org-ca.pem"
    mv -f "$CA_STAGE/org-ca.pem" "$CA_FILE"
    echo "  Installed certs/ca/org-ca.pem"

    # TACACS+ uses only the first CA file it finds.
    CA_NAMED="$(env_value TACACS_AD_CA_FILE)"
    if [[ -n "$CA_NAMED" ]]; then
        if [[ "$CA_NAMED" != /certs/ca/org-ca.pem ]]; then
            echo "  NOTE  TACACS+ doesn't use it: TACACS_AD_CA_FILE in .env names another file."
        fi
    elif [[ -e "${SECRETS_HOST_DIR}/tacacs/ad-ca.pem" ]]; then
        echo "  NOTE  TACACS+ doesn't use it while secrets/tacacs/ad-ca.pem exists.  To switch, delete"
        echo "        that file, then: docker compose restart tacacs"
    fi
    if [[ "$(env_value TACACS_AD_TLS_VERIFY | tr '[:upper:]' '[:lower:]')" == false ]]; then
        echo "  NOTE  TACACS_AD_TLS_VERIFY=false in .env: TACACS+ checks no certificate.  Remove that"
        echo "        line, then: docker compose up -d --no-deps tacacs"
    fi
    if [[ -z "$(run_compose ps -q --status running tacacs 2>/dev/null || true)" ]]; then
        echo ""
        echo "Done.  The TACACS+ server is not running; it uses the CA when it starts.  If its image"
        echo "was built before --ca existed, rebuild it once: docker compose build tacacs"
        exit 0
    fi
    echo ""
    echo "Restarting the tacacs container (no TACACS+ logins for a few seconds)..."
    if ! run_compose up -d --force-recreate --no-deps tacacs; then
        echo "ERROR: could not restart tacacs (see above)." >&2
        exit 1
    fi
    if ! run_compose exec -T tacacs grep -q /certs/ca/org-ca.pem /usr/local/bin/tacacs-entrypoint.py; then
        echo "ERROR: the CA is installed, but the tacacs image is too old to use it.  Rebuild it once:" >&2
        echo "         docker compose up -d --build --no-deps tacacs" >&2
        exit 1
    fi
    echo ""
    echo "Done.  To check the AD servers' certificates with it: ./tacacs/troubleshoot.sh"
    exit 0
fi

# ---------------------------------------------------------------------------
# Version selection
# ---------------------------------------------------------------------------
# -v / -p win.  Otherwise an existing install keeps the image tag already in
# .env, so a run that only adds a profile (or turns on SSO) never moves the
# stack to another train; the 3.3 default applies to a new install.  -v alone
# keeps the Python version in .env.
ENV_PIN="$(env_value NAUTOBOT_VERSION)"
if [[ "$ENV_PIN" == *-py* && "$PYTHON_EXPLICIT" != true ]]; then
    PYTHON_VERSION="${ENV_PIN##*-py}"
    NAUTOBOT_IMAGE_TAG="${NAUTOBOT_VERSION}-py${PYTHON_VERSION}"
fi
if [[ -n "$ENV_PIN" && "$VERSION_EXPLICIT" != true ]]; then
    NAUTOBOT_VERSION="${ENV_PIN%%-py*}"
    if [[ "$ENV_PIN" != *-py* && "$PYTHON_EXPLICIT" != true ]]; then
        NAUTOBOT_IMAGE_TAG="$ENV_PIN"
    else
        NAUTOBOT_IMAGE_TAG="${NAUTOBOT_VERSION}-py${PYTHON_VERSION}"
    fi
    echo "  Image tag:     networktocode/nautobot:${NAUTOBOT_IMAGE_TAG} (from .env; -v changes it)"
else
    echo "  Image tag:     networktocode/nautobot:${NAUTOBOT_IMAGE_TAG}"
fi
# What [4/7] writes to .env.  The same as the image tag, except that a patch
# upgrade of a floating train keeps the floating pin (see below).
PIN_TAG="$NAUTOBOT_IMAGE_TAG"

# "3.3.1-py3.12" -> "3.3-py3.12": the train an image tag belongs to (a tag
# without -py, from an old hand-edited .env, gets this run's Python).
tag_train() {
    local v="${1%%-py*}" maj min py="-py${PYTHON_VERSION}"
    [[ "$1" == *-py* ]] && py="-py${1##*-py}"
    IFS=. read -r maj min _ <<< "$v"
    printf '%s.%s%s' "$maj" "${min:-}" "$py"
}

# The Nautobot version the running container reports ("" if unknown).
running_nautobot_version() {
    local out v
    out="$(docker exec nautobot nautobot-server version 2>/dev/null || true)"
    v="$(printf '%s\n' "$out" | sed -n 's/^Nautobot version:[[:space:]]*//p' | head -1)"
    [[ -n "$v" ]] || v="$(printf '%s\n' "$out" | grep -oE '[0-9]+(\.[0-9]+)+' | head -1 || true)"
    v="${v%%[!0-9.]*}"                    # 3.3.0b2 -> 3.3.0
    printf '%s' "$v"
}

# ---------------------------------------------------------------------------
# Patch upgrade (--upgrade[=X.Y.Z]) — resolve and check; nothing written yet
# ---------------------------------------------------------------------------
# Order of the whole upgrade: these checks and the plan; the SSO and Docker
# Hub checks below, against the exact target; tag the running images for
# rollback; the usual [3/7]-[7/7]; pull db/redis and build with --pull,
# all while the old stack keeps serving; stop Nautobot and the Celery
# workers; ./backup.sh of the now quiet database (nothing is lost between
# backup and cutover); start Nautobot alone, so the migrations run once
# while no old worker touches the new schema; wait for healthy; start the
# rest; check the running version.  Until Nautobot is started on the new
# image, any failure undoes the run (see upgrade_on_exit).
UP_PHASE=""        # undo (old stack intact) -> migrating -> done
UP_APPS_STOPPED=false
UP_IMAGE_REFS=()
if [[ "$UPGRADE" == true ]]; then
    up_refuse() {
        echo "ERROR: $1" >&2
        shift
        local line
        for line in "$@"; do echo "       $line" >&2; done
        echo "       Nothing was changed." >&2
        exit 1
    }
    echo ""
    echo "Patch upgrade (--upgrade): checking the running stack..."
    [[ -f "$ENV_FILE" ]] || up_refuse "--upgrade needs an existing install (no .env here)." \
        "For a new install: ./setup.sh --build --start --wait"
    if ! command -v docker &>/dev/null || ! command -v curl &>/dev/null; then
        up_refuse "--upgrade needs docker and curl in PATH."
    fi
    if [[ ! "$ENV_PIN" =~ ^([0-9]+)\.([0-9]+)(\.([0-9]+))?-py([0-9]+\.[0-9]+)$ ]]; then
        up_refuse "NAUTOBOT_VERSION in .env is '${ENV_PIN}'; --upgrade expects a train or patch" \
            "tag such as 3.3-py3.12 or 3.3.1-py3.12."
    fi
    UP_TRAIN="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    UP_PINNED_PATCH="${BASH_REMATCH[4]}"            # empty = floating train
    UP_PY="${BASH_REMATCH[5]}"
    # All of them: stopped workers can mean an earlier upgrade did not
    # finish, and then "the running version" is not the pre-upgrade one.
    for c in nautobot nautobot-celery-worker nautobot-celery-beat nautobot-db; do
        if ! docker inspect --format '{{.State.Running}}' "$c" 2>/dev/null | grep -q true; then
            up_refuse "container '${c}' is not running.  --upgrade backs up and upgrades a running" \
                "stack.  If an earlier --upgrade stopped part way, finish it (docker compose up -d)" \
                "or roll it back with the steps it printed; otherwise start the stack first."
        fi
    done
    # A PostgreSQL major change pending in docker-compose.yml would be
    # applied when db is recreated, and a new major cannot open the old
    # data directory.
    UP_PG_RUNNING="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' nautobot-db 2>/dev/null | sed -n 's/^PG_MAJOR=//p' | head -1)"
    UP_PG_COMPOSE=""
    for f in "${SCRIPT_DIR}/docker-compose.yml" "${SCRIPT_DIR}/docker-compose.override.yml" "${SCRIPT_DIR}/docker-compose.override.yaml"; do
        [[ -f "$f" ]] || continue
        v="$(sed -n 's/^[[:space:]]*image:[[:space:]]*postgres:\([0-9][0-9]*\).*/\1/p' "$f" | tail -1)"
        [[ -n "$v" ]] && UP_PG_COMPOSE="$v"      # the override wins, as in Compose
    done
    if [[ -n "$UP_PG_RUNNING" && -n "$UP_PG_COMPOSE" && "$UP_PG_RUNNING" != "$UP_PG_COMPOSE" ]]; then
        up_refuse "the database runs PostgreSQL ${UP_PG_RUNNING}, but docker-compose.yml now uses ${UP_PG_COMPOSE}." \
            "That is a major-version change, which needs a dump and restore first:" \
            "README: Upgrade PostgreSQL (major version)."
    fi
    UP_FROM="$(running_nautobot_version)"
    if [[ ! "$UP_FROM" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        up_refuse "could not read the running Nautobot version" \
            "(docker exec nautobot nautobot-server version)."
    fi
    UP_FROM_TRAIN="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    UP_FROM_PATCH="${BASH_REMATCH[3]}"
    if [[ "$UP_FROM_TRAIN" != "$UP_TRAIN" ]]; then
        up_refuse "Nautobot ${UP_FROM} is running, but .env selects the ${UP_TRAIN} train" \
            "(NAUTOBOT_VERSION=${ENV_PIN}).  --upgrade only moves within a train.  If .env" \
            "was changed on purpose, see README: Upgrade Nautobot (major version); if not," \
            "set NAUTOBOT_VERSION=${UP_FROM_TRAIN}-py${UP_PY} in .env and re-run."
    fi

    # Latest patch of the train, from Docker Hub's tag list (newest first,
    # so the latest is on the first page even for long-lived trains).  Only
    # X.Y.Z-pyP tags count: no pre-releases.
    UP_TRAIN_RE="${UP_TRAIN//./\\.}"
    UP_PY_RE="${UP_PY//./\\.}"
    UP_LATEST_PATCH="$(curl -fsS --max-time 30 \
        "https://hub.docker.com/v2/repositories/networktocode/nautobot/tags?page_size=100&ordering=last_updated&name=${UP_TRAIN}." 2>/dev/null \
        | grep -oE "\"name\": *\"${UP_TRAIN_RE}\.[0-9]+-py${UP_PY_RE}\"" \
        | sed -E "s/.*\"${UP_TRAIN_RE}\.([0-9]+)-py.*/\1/" | sort -n | tail -1 || true)"

    if [[ -n "$UPGRADE_TARGET" ]]; then
        if [[ "${UPGRADE_TARGET%.*}" != "$UP_TRAIN" ]]; then
            up_refuse "--upgrade=${UPGRADE_TARGET} is not on the running ${UP_TRAIN} train (Nautobot ${UP_FROM})." \
                "--upgrade applies patch releases only; for a minor or major move see" \
                "README: Upgrade Nautobot (major version)."
        fi
        UP_TO_PATCH="${UPGRADE_TARGET##*.}"
    elif [[ -n "$UP_LATEST_PATCH" ]]; then
        UP_TO_PATCH="$UP_LATEST_PATCH"
    else
        up_refuse "could not look up the latest ${UP_TRAIN} release on Docker Hub." \
            "Name the target instead, e.g. --upgrade=${UP_TRAIN}.<patch>"
    fi
    UP_TO="${UP_TRAIN}.${UP_TO_PATCH}"
    if (( 10#$UP_TO_PATCH < 10#$UP_FROM_PATCH )); then
        up_refuse "${UP_TO} is older than the running ${UP_FROM}; --upgrade never downgrades." \
            "To go back after an upgrade, use the rollback steps it printed" \
            "(README: Upgrade Nautobot (patch release))."
    fi

    # .env keeps its pin style: a floating train stays floating when the
    # target is its latest patch (the --pull build fetches exactly that);
    # an exact pin, or an older target, is written as the exact tag.
    if [[ -z "$UP_PINNED_PATCH" && "$UP_TO_PATCH" == "$UP_LATEST_PATCH" ]]; then
        PIN_TAG="${UP_TRAIN}-py${UP_PY}"
    else
        PIN_TAG="${UP_TO}-py${UP_PY}"
        if [[ -z "$UP_PINNED_PATCH" && -z "$UP_LATEST_PATCH" ]]; then
            echo "  NOTE: Docker Hub's tag list was unavailable, so it is unknown whether"
            echo "        ${UP_TO} is the latest ${UP_TRAIN} release; .env pins it exactly."
        fi
    fi
    # The checks below (SSO floor, Docker Hub) judge the exact release.
    NAUTOBOT_VERSION="$UP_TO"
    PYTHON_VERSION="$UP_PY"
    NAUTOBOT_IMAGE_TAG="${UP_TO}-py${UP_PY}"

    UP_FREE_KB="$(df -Pk "$SCRIPT_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
    echo ""
    echo "  Upgrade plan:"
    echo "    Nautobot     ${UP_FROM} -> ${UP_TO}   (.env: NAUTOBOT_VERSION=${PIN_TAG})"
    if [[ "$UP_TO" == "$UP_FROM" ]]; then
        echo "                 already on ${UP_TO}: the run still refreshes the PostgreSQL / Valkey"
        echo "                 patch images and rebuilds on fresh base images"
    fi
    if [[ -n "$UP_LATEST_PATCH" && "$UP_TO_PATCH" != "$UP_LATEST_PATCH" ]]; then
        echo "                 (the latest on the ${UP_TRAIN} train is ${UP_TRAIN}.${UP_LATEST_PATCH})"
    fi
    echo "    1. pull PostgreSQL / Valkey patch images; rebuild Nautobot and the other"
    echo "       locally built images on fresh base images (--pull) — the stack keeps"
    echo "       running meanwhile"
    echo "    2. stop Nautobot and the Celery workers (a job still running after 10 s"
    case "$SKIP_BACKUP" in
        all)
            echo "       is stopped).  NO BACKUP (--skip-backup): once step 3 has begun, only"
            echo "       a backup of your own can bring back ${UP_FROM}" ;;
        media)
            echo "       is stopped), then back up the database only (--skip-backup=media)" ;;
        *)
            echo "       is stopped), then back up the database and media with ./backup.sh" ;;
    esac
    echo "    3. start Nautobot alone (it runs the database migrations) and wait"
    echo "       until it is healthy"
    echo "    4. start the rest of the stack and check the running version"
    echo "    If anything fails before step 3, the run is undone and the old version"
    echo "    is started again."
    echo "    Not touched: GitLab (needs its own upgrade path and backup) and the"
    echo "    answer service (pinned by ANSWER_SERVICE_VERSION)"
    if [[ "$SKIP_BACKUP" != all && "$UP_FREE_KB" =~ ^[0-9]+$ ]]; then
        echo "    Free disk where the backup goes: $(( UP_FREE_KB / 1048576 )) GB"
        if (( UP_FREE_KB < 5 * 1048576 )); then
            echo "    WARNING: under 5 GB free — the backup and the image rebuild may not fit." >&2
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Entra ID SSO pre-check — before anything is written
# ---------------------------------------------------------------------------
# NAUTOBOT_SSO_BACKEND persists in .env, so check the state this run WOULD
# leave behind (this run's flag, else the existing .env value) against this
# run's version: a later './setup.sh -v 3.1' must not leave SSO on for a
# train that cannot run it.  Refusing here, before .env or anything else is
# touched, leaves a working install as it was.
case "$SSO_MODE" in
    oidc|saml) SSO_BACKEND="$SSO_MODE" ;;
    off)       SSO_BACKEND="" ;;
    *)         SSO_BACKEND="$(env_value NAUTOBOT_SSO_BACKEND | tr '[:upper:]' '[:lower:]')" ;;
esac
SSO_MISSING=()
if [[ -n "$SSO_BACKEND" ]]; then
    case "$SSO_BACKEND" in
        oidc) SSO_REQUIRED=( AAD_OAUTH2_TENANT_ID AAD_OAUTH2_KEY AAD_OAUTH2_SECRET ) ;;
        saml) SSO_REQUIRED=( AAD_SAML_SP_ENTITY_ID AAD_SAML_IDP_ENTITY_ID AAD_SAML_IDP_SSO_URL AAD_SAML_IDP_CERT ) ;;
        *)
            echo "ERROR: NAUTOBOT_SSO_BACKEND in .env must be empty, oidc or saml (found '${SSO_BACKEND}')." >&2
            exit 1
            ;;
    esac
    if ! sso_version_supported "$NAUTOBOT_IMAGE_TAG"; then
        echo "ERROR: Entra ID SSO (NAUTOBOT_SSO_BACKEND=${SSO_BACKEND}) needs Nautobot 2.4.49+" >&2
        echo "       or 3.3.1+, but this run selects ${NAUTOBOT_IMAGE_TAG} — Nautobot would refuse to start." >&2
        echo "       Pick a supported train (e.g. -v 3.3) or turn SSO off with --without-sso." >&2
        echo "       Nothing was changed." >&2
        exit 1
    fi
    # No xtrace while the values are read: --debug must not print secrets.
    { set +x; } 2>/dev/null
    for key in "${SSO_REQUIRED[@]}"; do
        [[ -n "$(env_value "$key")" ]] || SSO_MISSING+=( "$key" )
    done
    [[ "$DEBUG_MODE" == true ]] && set -x
    if [[ ${#SSO_MISSING[@]} -gt 0 && "$DO_START" == true ]]; then
        echo "ERROR: Entra ID SSO (${SSO_BACKEND}) is on but these .env values are empty:" >&2
        echo "       ${SSO_MISSING[*]}" >&2
        echo "       Nautobot refuses to start without them.  Fill them in (README: Entra ID SSO)" >&2
        echo "       or run with --without-sso, then re-run.  Nothing was changed." >&2
        exit 1
    fi
fi

# Optional apps (--with-apps= / --without-apps=): work out the new list and
# refuse unknown names before writing; [4/7] stores it.  The known names are
# the "#@<name>" lines of this major's requirements file, or of the one in use
# when the version in .env has none (e.g. "latest").
apps_has() { [[ " $1 " == *" $2 "* ]]; }   # apps_has "LIST" NAME
apps_list() { printf '%s' "$1" | tr '[:upper:],\t' '[:lower:]  '; }
APPS_FILE="${SCRIPT_DIR}/requirements-${NAUTOBOT_VERSION%%.*}.x.txt"
[[ -f "$APPS_FILE" ]] || APPS_FILE="${SCRIPT_DIR}/requirements.txt"
APPS_KNOWN="$(sed -n 's/^#@\([a-z0-9-]*\) .*/\1/p' "$APPS_FILE" 2>/dev/null | sort -u | tr '\n' ' ' || true)"
APPS_OLD="$(apps_list "$(env_value NAUTOBOT_APPS)")"
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^NAUTOBOT_APPS=' "$ENV_FILE"; then
    # .env from before the switch: that install has Design Builder.  Keep it.
    if apps_has "$APPS_KNOWN" design-builder; then APPS_OLD="design-builder"; fi
fi
APPS_ADD="$(apps_list "$APPS_ADD")"
APPS_DEL="$(apps_list "$APPS_DEL")"
set -f   # the lists are split on purpose; a '*' in .env must not match files
for app in $APPS_ADD; do
    if apps_has "$APPS_DEL" "$app"; then
        echo "ERROR: '${app}' is in both --with-apps and --without-apps.  Nothing was changed." >&2
        exit 1
    fi
done
for app in $APPS_OLD $APPS_ADD $APPS_DEL; do
    # A name that .env has and this run removes may be unknown.
    if ! apps_has "$APPS_KNOWN" "$app" && ! { apps_has "$APPS_OLD" "$app" && apps_has "$APPS_DEL" "$app"; }; then
        echo "ERROR: '${app}' is not an optional app for Nautobot ${NAUTOBOT_VERSION%%-*}.  Known: ${APPS_KNOWN:-none}" >&2
        echo "       Other apps are added by hand (README: Installing Nautobot Apps)." >&2
        if apps_has "$APPS_OLD" "$app"; then
            echo "       It comes from the NAUTOBOT_APPS line in .env; remove it there." >&2
        fi
        echo "       Nothing was changed." >&2
        exit 1
    fi
done
set +f
APPS_NEW=""; APPS_CHANGED=false
for app in $APPS_KNOWN; do
    if apps_has "$APPS_DEL" "$app"; then
        if apps_has "$APPS_OLD" "$app"; then
            APPS_CHANGED=true
            if [[ "$app" != napalm-* ]]; then   # a driver has no data
                echo "  WARNING: removing the app ${app}.  Its data stays in the database, and what uses" >&2
                echo "           it stops working (README: Optional Apps, Removing an app)." >&2
            fi
        fi
    elif apps_has "$APPS_OLD $APPS_ADD" "$app"; then
        APPS_NEW="${APPS_NEW:+${APPS_NEW},}${app}"
        if ! apps_has "$APPS_OLD" "$app"; then APPS_CHANGED=true; fi
    fi
done

# Web certificate pre-check: half a pair in certs/ would stop the run at
# [6/7] (setup.sh never generates over it), so refuse before writing.
if [[ ( -s "$CERT_FILE" && ! -s "$CERT_KEY" ) || ( -s "$CERT_KEY" && ! -s "$CERT_FILE" ) ]] \
   && [[ ! -d "$CERT_FILE" && ! -d "$CERT_KEY" ]]; then
    echo "ERROR: only one of certs/nautobot.crt and certs/nautobot.key is present.  Install" >&2
    echo "       the pair with './setup.sh --cert CERT KEY', or remove the lone file to get a" >&2
    echo "       self-signed pair.  Nothing was changed." >&2
    exit 1
fi

ENV_BACKUP=""        # copy of .env taken before [3/7], the first step that writes it
MIGRATION_NOTES=()   # one line per behaviour change or warning, summarised at the end

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------

echo ""
echo "[2/7] Preflight checks..."

# --- Docker CLI ---
if ! command -v docker &>/dev/null; then
    echo "  FAIL: docker is not installed or not in PATH." >&2
    echo "" >&2
    echo "  Install Docker from https://docs.docker.com/get-docker/" >&2
    echo "    macOS/Windows: Install Docker Desktop." >&2
    echo "    Linux:         Follow the Docker Engine install guide for your distro." >&2
    exit 1
fi
echo "  docker:   $(docker --version)"

# --- Verify this is Docker from docker.com (not a snap or distro repackage) ---
# Snap Docker and distro packages often lag behind, lack Compose V2, and can
# behave differently with volumes and permissions.
DOCKER_SERVER_VERSION="$(docker version --format '{{.Server.Platform.Name}}' 2>/dev/null || true)"
if [[ -n "$DOCKER_SERVER_VERSION" ]]; then
    echo "  engine:   $DOCKER_SERVER_VERSION"
else
    # Older Docker versions don't expose Platform.Name — fall back to a
    # best-effort snap check on Linux.
    if command -v snap &>/dev/null && snap list docker &>/dev/null 2>&1; then
        echo "  WARNING: Docker appears to be installed via snap." >&2
        echo "           The snap package is not officially supported and may cause" >&2
        echo "           issues with volume permissions and Compose V2." >&2
        echo "           Recommended: remove the snap and install Docker Engine from" >&2
        echo "           https://docs.docker.com/engine/install/" >&2
    fi
fi

# --- Docker daemon connectivity ---
if ! docker info &>/dev/null; then
    echo "  FAIL: Cannot connect to the Docker daemon." >&2
    echo "" >&2
    case "$(uname -s)" in
        Linux)
            echo "  Possible fixes:" >&2
            echo "    1. Start the daemon:    sudo systemctl start docker" >&2
            echo "    2. Add yourself to the docker group (avoids sudo):" >&2
            echo "         sudo usermod -aG docker \$USER" >&2
            echo "         newgrp docker   # apply immediately, or log out and back in" >&2
            ;;
        Darwin)
            echo "  Possible fixes:" >&2
            echo "    1. Open Docker Desktop from /Applications and wait for it to start." >&2
            echo "    2. Or start it from the CLI:  open -a Docker" >&2
            ;;
        MINGW*|MSYS*|CYGWIN*)
            echo "  Possible fixes:" >&2
            echo "    1. Start Docker Desktop from the Start menu." >&2
            echo "    2. In Docker Desktop settings, enable WSL integration for your distro." >&2
            ;;
        *)
            echo "  Ensure the Docker daemon is running and your user has access." >&2
            ;;
    esac
    exit 1
fi
echo "  daemon:   running"

# --- Warn when running as root ---
# Nothing here needs root (volume operations go through helper containers),
# and running under sudo leaves every file this script or a root git clone
# creates owned by root.  That has two failure modes later:
#   1. A non-root 'docker compose up' cannot read a root-owned .env (mode 600).
#   2. A root-owned nautobot_config.py without world-read crashes every
#      Nautobot container at startup, because the containers run as UID 999
#      and bind mounts pass host permissions through verbatim.
# Step [7/7] detects and repairs case 2, but flag the root cause up front.
if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    echo "  WARNING: Running as root.  This script does not need root — volume" >&2
    echo "           operations use helper containers.  Files created now will be" >&2
    echo "           root-owned; if you later run 'docker compose' as a non-root" >&2
    echo "           user, it will not be able to read the root-owned .env." >&2
    echo "           Recommended: re-run as a regular user in the docker group." >&2
fi

# --- Docker Compose V2 ---
# This project uses `docker compose` (V2 plugin), not the deprecated
# standalone `docker-compose` (V1 Python package).
if ! docker compose version &>/dev/null; then
    echo "  FAIL: 'docker compose' (Compose V2) is not available." >&2
    echo "" >&2
    echo "  Docker Compose V2 is included with Docker Desktop and can be added" >&2
    echo "  to Docker Engine via the docker-compose-plugin package." >&2
    echo "  See: https://docs.docker.com/compose/install/" >&2
    exit 1
fi
echo "  compose:  $(docker compose version --short)"

# --- curl ---
if ! command -v curl &>/dev/null; then
    echo "  FAIL: curl is required but not found in PATH." >&2
    exit 1
fi
echo "  curl:     $(curl --version | head -1)"

# --- openssl ---
if ! command -v openssl &>/dev/null; then
    echo "  FAIL: openssl is required but not found in PATH." >&2
    exit 1
fi
echo "  openssl:  $(openssl version)"

# --- Validate the Nautobot image tag exists on Docker Hub ---
DOCKER_HUB_URL="https://hub.docker.com/v2/repositories/networktocode/nautobot/tags/${NAUTOBOT_IMAGE_TAG}"
HTTP_STATUS="$(curl -s -m 15 -o /dev/null -w "%{http_code}" "$DOCKER_HUB_URL" 2>/dev/null)" || true
if [[ "$HTTP_STATUS" == "200" ]]; then
    echo "  image:    networktocode/nautobot:${NAUTOBOT_IMAGE_TAG} (verified on Docker Hub)"
elif [[ "$HTTP_STATUS" == "404" ]]; then
    echo "  FAIL: Image tag 'networktocode/nautobot:${NAUTOBOT_IMAGE_TAG}' not found on Docker Hub." >&2
    echo "" >&2
    echo "  Check available tags at:" >&2
    echo "    https://hub.docker.com/r/networktocode/nautobot/tags" >&2
    echo "  Not every Nautobot version has an image for Python ${PYTHON_VERSION}; -p picks another (e.g. -p 3.12)." >&2
    exit 1
elif docker image inspect "networktocode/nautobot:${NAUTOBOT_IMAGE_TAG}" &>/dev/null; then
    # Offline, proxied or rate-limited: a re-run must not need Docker Hub.
    echo "  image:    networktocode/nautobot:${NAUTOBOT_IMAGE_TAG} (Docker Hub unreachable, HTTP ${HTTP_STATUS:-000}; using the local copy)"
else
    echo "  WARN: could not check 'networktocode/nautobot:${NAUTOBOT_IMAGE_TAG}' on Docker Hub (HTTP ${HTTP_STATUS:-000})"
    echo "        and it is not here yet; the build will need to pull it."
fi

if [[ "$UPGRADE" == true ]]; then
    if [[ "$DRY_RUN" == true ]]; then
        echo ""
        echo "Dry run: the upgrade checks passed.  Nothing was changed."
        echo "Run './setup.sh --upgrade${UPGRADE_TARGET:+=$UPGRADE_TARGET}' to upgrade."
        exit 0
    fi

    # Keep the running images under a rollback tag: costs no disk, and a
    # rollback is a retag rather than a rebuild (the rebuilt apps would not
    # be the same versions).
    UP_ROLLBACK_TAG="pre-upgrade-${UP_FROM}"
    UP_NB_OLD_ID="$(docker inspect -f '{{.Image}}' nautobot 2>/dev/null || true)"
    UP_NB_REF="$(docker inspect -f '{{.Config.Image}}' nautobot 2>/dev/null || true)"
    for c in nautobot nautobot-celery-worker nautobot-celery-beat; do
        up_id="$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null || true)"
        up_ref="$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null || true)"
        [[ -n "$up_id" && -n "$up_ref" ]] || continue
        up_repo="$up_ref"
        [[ "${up_ref##*/}" == *:* ]] && up_repo="${up_ref%:*}"
        docker tag "$up_id" "${up_repo}:${UP_ROLLBACK_TAG}"
        UP_IMAGE_REFS+=( "${up_repo}:${UP_ROLLBACK_TAG}=${up_ref}" )
    done
    UP_DB_BACKUP=""
    UP_MEDIA_BACKUP=""

    print_rollback() {
        local r
        echo "  To roll back to ${UP_FROM}:"
        echo "    docker compose stop nautobot celery_worker celery_beat"
        if [[ ${#UP_IMAGE_REFS[@]} -gt 0 ]]; then
            for r in "${UP_IMAGE_REFS[@]}"; do
                echo "    docker tag ${r%%=*} ${r#*=}"
            done
        fi
        echo "    set NAUTOBOT_VERSION=${UP_FROM}-py${UP_PY} in .env (a later --build then stays on ${UP_FROM})"
        case "$SKIP_BACKUP" in
            all)   echo "    ./restore.sh -t db --db-file <YOUR backup from before the upgrade: this run made none>" ;;
            media) echo "    ./restore.sh -t db --db-file $(printf '%q' "$UP_DB_BACKUP")" ;;
            *)     echo "    ./restore.sh --db-file $(printf '%q' "$UP_DB_BACKUP") --media-file $(printf '%q' "$UP_MEDIA_BACKUP")" ;;
        esac
        echo "    docker compose up -d"
        echo "  Restore with the Nautobot containers stopped, as above: started, they"
        echo "  would migrate the restored database forward again."
    }
    # Undo: point the image tags back at the old images, put the old pin back
    # in .env, and restart the app containers if this run stopped them (they
    # were never recreated, so 'start' brings back the old version).  The
    # PostgreSQL / Valkey patch images already pulled are used at the next
    # recreate of db/redis; same major, so that is harmless.
    upgrade_undo() {
        local r
        if [[ ${#UP_IMAGE_REFS[@]} -gt 0 ]]; then
            for r in "${UP_IMAGE_REFS[@]}"; do
                docker tag "${r%%=*}" "${r#*=}" || true
            done
        fi
        [[ -f "$ENV_FILE" ]] && set_env_var NAUTOBOT_VERSION "$ENV_PIN"
        echo "  Undone: the Nautobot images and .env (NAUTOBOT_VERSION=${ENV_PIN}) are back on ${UP_FROM}." >&2
        if [[ "$UP_APPS_STOPPED" == true ]]; then
            if run_compose start nautobot celery_worker celery_beat; then
                echo "  Nautobot and the Celery workers were started again on ${UP_FROM}." >&2
            else
                echo "  WARNING: could not start the app containers again.  Start them with:" >&2
                echo "    docker compose start nautobot celery_worker celery_beat" >&2
            fi
        else
            echo "  The stack was not stopped and still runs ${UP_FROM}." >&2
        fi
        echo "  Already pulled or rebuilt (PostgreSQL / Valkey patch images, TACACS+ and" >&2
        echo "  firmware download) are applied at the next 'docker compose up -d'." >&2
    }
    upgrade_on_exit() {
        local rc=$?
        trap - ERR
        set +e
        # Nautobot not recreated yet (e.g. db/redis failed to come up): the
        # database was never migrated, so undo instead of advising a restore.
        if [[ "$UP_PHASE" == migrating && $rc -ne 0 && -n "$UP_NB_OLD_ID" \
              && "$(docker inspect -f '{{.Image}}' nautobot 2>/dev/null || true)" == "$UP_NB_OLD_ID" ]]; then
            UP_PHASE=undo
        fi
        if [[ "$UP_PHASE" == undo ]]; then
            echo "" >&2
            echo "The upgrade stopped before Nautobot ${UP_TO} was started; undoing it..." >&2
            upgrade_undo
        elif [[ "$UP_PHASE" == migrating && $rc -ne 0 ]]; then
            echo "" >&2
            echo "The upgrade did not finish.  Nautobot ${UP_TO} was started on the database," >&2
            echo "so the migrations may have run.  Backups: ${UP_DB_BACKUP:-none (--skip-backup)}" >&2
            if [[ -n "$UP_MEDIA_BACKUP" ]]; then
                echo "                                         ${UP_MEDIA_BACKUP}" >&2
            fi
            echo "  To go forward: if a container is still starting (Nautobot migrating), watch it" >&2
            echo "  (docker compose logs -f nautobot); once Nautobot is healthy, finish with:" >&2
            echo "    docker compose up -d" >&2
            print_rollback >&2
        fi
        exit "$rc"
    }
    UP_PHASE=undo
    trap upgrade_on_exit EXIT
fi

# ---------------------------------------------------------------------------
# Generate .env file
# ---------------------------------------------------------------------------

echo ""
echo "[3/7] Environment file..."

# A re-run migrates an existing .env in place: keep a copy first (mode 600,
# it holds secrets).  The end of the run removes it if nothing changed; a
# run that fails part way leaves it for comparison.
if [[ -f "$ENV_FILE" ]]; then
    ENV_BACKUP="${ENV_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
    ( umask 077 && cp "$ENV_FILE" "$ENV_BACKUP" )
fi

if [[ -f "$ENV_FILE" ]]; then
    echo "  .env already exists — skipping generation."
    echo "  To regenerate:  rm .env && ./setup.sh"
else
    echo "  Generating secrets..."

    SECRET_KEY="$(generate_secret_key)"
    echo "    SECRET_KEY:         generated (${#SECRET_KEY} chars)"

    # 24 alphanumeric chars ≈ 143 bits of entropy.  Alphanumeric avoids
    # quoting/escaping hazards in connection strings and shell one-liners.
    DB_PASSWORD="$(generate_alphanum 24)"
    echo "    DB_PASSWORD:        generated (${#DB_PASSWORD} chars)"

    SUPERUSER_PASSWORD="$(generate_alphanum 24)"
    REDIS_PASSWORD="$(generate_alphanum 32)"
    echo "    SUPERUSER_PASSWORD: generated (${#SUPERUSER_PASSWORD} chars)"

    API_TOKEN="$(generate_api_token)"
    echo "    API_TOKEN:          generated (${#API_TOKEN} chars)"

    # Default TACACS+ shared key for the optional tacacs add-on.  32 chars:
    # RFC 8907 §10.5.1 requires servers to support keys of at least that
    # length, and there is no reason to generate anything weaker.
    TACACS_KEY="$(generate_alphanum 32)"
    echo "    TACACS_DEFAULT_KEY: generated (${#TACACS_KEY} chars)"

    # Device-facing firmware URLs + matching server name (cert SAN).  80 /
    # 9443 are the FIRMWARE_HTTP_PORT / FIRMWARE_HTTPS_PORT defaults written
    # into the block below.  HTTP is the default URL (device TLS clients
    # reject the self-signed cert); the HTTPS variant is written alongside
    # for the Register Image job's per-run opt-in.
    FW_BASE_URL="$(firmware_base_url_for_port 80)"
    FW_HTTPS_URL="$(firmware_https_url_for_port 9443)"
    if [[ -n "$FIRMWARE_URL_HOST" ]]; then
        FW_SERVER_NAME="$FIRMWARE_URL_HOST"
    elif [[ -n "$FW_BASE_URL" ]]; then
        FW_SERVER_NAME="$PRIMARY_IP"
    else
        FW_SERVER_NAME="localhost"
    fi
    if [[ -n "$FW_BASE_URL" ]]; then
        echo "    FIRMWARE_BASE_URL:  ${FW_BASE_URL}"
        [[ -z "$FIRMWARE_URL" ]] && \
            echo "                        (host primary IP auto-detected — override with --firmware-url)"
        echo "    FIRMWARE_BASE_URL_HTTPS:  ${FW_HTTPS_URL}"
    else
        echo "    FIRMWARE_BASE_URL:  left empty — could not detect the host's primary IP."
        echo "                        Set it in .env or re-run with --firmware-url <url>."
    fi

    echo "  Writing $ENV_FILE ..."

    cat > "$ENV_FILE" <<EOF
# =============================================================================
# Nautobot Docker Compose — Environment Variables
# Generated by setup.sh on $(date -u +"%Y-%m-%d %H:%M:%S UTC")
#
# See env.example for documentation on each variable.
# =============================================================================

# ---------------------------------------------------------------------------
# Nautobot Core
# ---------------------------------------------------------------------------
# Deployment tier — gates destructive operations (reset.sh, load-test-data.sh,
# restore.sh).  Allowed values: lab, staging, production.
#   lab        — default; destructive operations proceed with normal confirms
#   staging    — destructive operations refuse without --allow-production-destroy
#   production — same as staging; the env-name typed prompt replaces the
#                generic confirmation
# Set this to 'production' once you've pivoted this deployment beyond lab use.
NAUTOBOT_ENV=lab

# Comma-separated Compose profiles to activate persistently.  Compose reads
# this file for every 'docker compose' command run in this directory, so
# profiles listed here start with a plain 'up -d', come back after reboot,
# and are covered by the optional systemd unit.  Available: gitlab, firmware,
# answer-service, tacacs.
# Manage with './setup.sh --with-<profile>' (or --without-<profile>),
# or edit directly, e.g.:  COMPOSE_PROFILES=gitlab,firmware
COMPOSE_PROFILES=

# Image tag for the upstream Nautobot base image.  Read at build time as
# a docker compose build-arg.  Set or changed via 'setup.sh -v <version>'.
NAUTOBOT_VERSION=${NAUTOBOT_IMAGE_TAG}

# Optional Nautobot apps, installed when the image is built.  Set with
# ./setup.sh --with-apps=LIST / --without-apps=LIST (README: Optional Apps).
# Keep the line: empty = none, no line = Design Builder.
NAUTOBOT_APPS=${APPS_NEW}

NAUTOBOT_SECRET_KEY=${SECRET_KEY}
NAUTOBOT_ALLOWED_HOSTS=*
# Docker network subnet for this project (see env.example / README: Networking).
# 192.0.2.0/24 is RFC 5737 TEST-NET-1 — reserved, so it won't clash with real
# company routing the way Docker's default 172.x pool can.
NAUTOBOT_NETWORK_SUBNET=192.0.2.0/24
NAUTOBOT_DEBUG=False
NAUTOBOT_LOG_LEVEL=INFO
NAUTOBOT_METRICS_ENABLED=True
NAUTOBOT_METRICS_AUTHENTICATED=True
NAUTOBOT_MAX_PAGE_SIZE=0
NAUTOBOT_INSTALLATION_METRICS_ENABLED=False

# ---------------------------------------------------------------------------
# PostgreSQL Database
# ---------------------------------------------------------------------------
POSTGRES_DB=nautobot
POSTGRES_USER=nautobot
POSTGRES_PASSWORD=${DB_PASSWORD}

NAUTOBOT_DB_NAME=nautobot
NAUTOBOT_DB_USER=nautobot
NAUTOBOT_DB_PASSWORD=${DB_PASSWORD}
NAUTOBOT_DB_HOST=db
NAUTOBOT_DB_PORT=5432
NAUTOBOT_DB_ENGINE=django.db.backends.postgresql

# ---------------------------------------------------------------------------
# Redis
# ---------------------------------------------------------------------------
NAUTOBOT_REDIS_HOST=redis
NAUTOBOT_REDIS_PORT=6379
NAUTOBOT_REDIS_PASSWORD=${REDIS_PASSWORD}
NAUTOBOT_REDIS_SSL=False
REDIS_MAXMEMORY=512mb

# ---------------------------------------------------------------------------
# Superuser — Created on First Start
# ---------------------------------------------------------------------------
NAUTOBOT_CREATE_SUPERUSER=true
NAUTOBOT_SUPERUSER_NAME=admin
NAUTOBOT_SUPERUSER_EMAIL=admin@example.com
NAUTOBOT_SUPERUSER_PASSWORD=${SUPERUSER_PASSWORD}
NAUTOBOT_SUPERUSER_API_TOKEN=${API_TOKEN}

# ---------------------------------------------------------------------------
# NAPALM (optional)
# ---------------------------------------------------------------------------
NAPALM_USERNAME=
NAPALM_PASSWORD=
NAPALM_TIMEOUT=30

# ---------------------------------------------------------------------------
# Firmware Server (optional add-on — Compose profile: firmware)
# See env.example for documentation on each variable.
# ---------------------------------------------------------------------------
FIRMWARE_BIND_ADDRESS=0.0.0.0
FIRMWARE_HTTPS_PORT=9443
FIRMWARE_HTTP_PORT=80
FIRMWARE_HTTP_LEGACY_PORT=9080
FIRMWARE_SERVER_NAME=${FW_SERVER_NAME}
FIRMWARE_ALLOWED_CIDRS=0.0.0.0/0

# Device-facing base URL for firmware downloads — passed through this
# env_file to the Nautobot Celery worker, where the nautobot-upgrades
# "Register IOS-XE Image" job builds download_url as <base>/<filename>.
# Plain HTTP by default: device HTTPS clients validate the server cert
# against their trustpoints and reject the self-signed one.  The HTTPS
# variant below is used when the job's "use HTTPS URL" option is selected
# (needs a CA-issued cert the devices trust — see README: TLS).
# Keep the host in sync with FIRMWARE_SERVER_NAME (cert SAN / server_name).
FIRMWARE_BASE_URL=${FW_BASE_URL}
FIRMWARE_BASE_URL_HTTPS=${FW_HTTPS_URL}

# ---------------------------------------------------------------------------
# TACACS+ Server (optional add-on — Compose profile: tacacs)
# See env.example for documentation on each variable.  AD and Nautobot
# settings are left empty for field configuration; until they are set the
# daemon serves a safe seed config (no device can authenticate).
# ---------------------------------------------------------------------------
TACACS_DEFAULT_KEY=${TACACS_KEY}
TACACS_OPEN_DEFAULT=$(tacacs_open_default)
TACACS_AD_URLS=
TACACS_AD_BASE_DN=
TACACS_AD_BIND_DN=
TACACS_AD_BIND_PASSWORD=
TACACS_ADMIN_GROUP=
TACACS_READONLY_GROUP=
TACACS_BREAKGLASS_USER=breakglass

${SSO_ENV_HEADER}
$(printf '%s=\n' "${SSO_ENV_KEYS[@]}")
EOF

    chmod 600 "$ENV_FILE"

    echo "  Created: $ENV_FILE  (mode 600)"
    echo ""
    echo "  ========================================="
    echo "  Nautobot admin credentials"
    echo "  ========================================="
    echo "  Username:   admin"
    echo "  Password:   ${SUPERUSER_PASSWORD}"
    echo "  API token:  ${API_TOKEN}"
    echo "  ========================================="
    echo ""
    echo "  Save these now — they are not stored elsewhere."
fi

# ---------------------------------------------------------------------------
# Configure Nautobot version (image tag in .env, requirements.txt symlink)
# ---------------------------------------------------------------------------

echo ""
echo "[4/7] Configuring Nautobot version..."

# Persist the resolved image tag in .env so docker-compose.yml's build-args
# picks it up at build time.  This replaces the older approach of rewriting
# the Dockerfile in place — that mutated a tracked file on every version
# switch and showed up as uncommitted changes in `git status`.
if [[ -f "$ENV_FILE" ]] && grep -qE '^NAUTOBOT_VERSION=' "$ENV_FILE"; then
    # Update existing line.
    sed -i.bak "s|^NAUTOBOT_VERSION=.*|NAUTOBOT_VERSION=${PIN_TAG}|" "$ENV_FILE"
    rm -f "${ENV_FILE}.bak"
    echo "  .env: NAUTOBOT_VERSION → ${PIN_TAG}"
elif [[ -f "$ENV_FILE" ]]; then
    # Append to an existing .env that predates this scheme.
    printf '\nNAUTOBOT_VERSION=%s\n' "$PIN_TAG" >> "$ENV_FILE"
    echo "  .env: NAUTOBOT_VERSION appended (${PIN_TAG})"
fi

# Backward-compat: older .env files won't have NAUTOBOT_ENV.  Append it as
# 'lab' so destructive scripts have something to read.  Never overwrite a
# value the user has set — they may already have NAUTOBOT_ENV=production.
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^NAUTOBOT_ENV=' "$ENV_FILE"; then
    printf '\nNAUTOBOT_ENV=lab\n' >> "$ENV_FILE"
    echo "  .env: NAUTOBOT_ENV appended (lab) — change to staging/production for non-lab use"
fi

# Backward-compat: older .env files predate the pinned Docker network subnet.
# Append the default; the compose file also defaults it via :- so this is just
# for discoverability.  Never overwrite a subnet the user has customised.
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^NAUTOBOT_NETWORK_SUBNET=' "$ENV_FILE"; then
    printf '\nNAUTOBOT_NETWORK_SUBNET=192.0.2.0/24\n' >> "$ENV_FILE"
    echo "  .env: NAUTOBOT_NETWORK_SUBNET appended (192.0.2.0/24)"
    echo "        Applying to a RUNNING stack needs: docker compose down && docker compose up -d"
fi

# Backward-compat: older .env files predate the optional firmware server.
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^FIRMWARE_BIND_ADDRESS=' "$ENV_FILE"; then
    # No firmware block present at all — append the whole thing.
    FW_BASE_URL="$(firmware_base_url_for_port 80)"
    FW_HTTPS_URL="$(firmware_https_url_for_port 9443)"
    if [[ -n "$FIRMWARE_URL_HOST" ]]; then
        FW_SERVER_NAME="$FIRMWARE_URL_HOST"
    elif [[ -n "$FW_BASE_URL" ]]; then
        FW_SERVER_NAME="$PRIMARY_IP"
    else
        FW_SERVER_NAME="localhost"
    fi
    cat >> "$ENV_FILE" <<EOF

# ---------------------------------------------------------------------------
# Firmware Server (optional add-on — Compose profile: firmware)
# See env.example for documentation on each variable.
# ---------------------------------------------------------------------------
FIRMWARE_BIND_ADDRESS=0.0.0.0
FIRMWARE_HTTPS_PORT=9443
FIRMWARE_HTTP_PORT=80
FIRMWARE_HTTP_LEGACY_PORT=9080
FIRMWARE_SERVER_NAME=${FW_SERVER_NAME}
FIRMWARE_ALLOWED_CIDRS=0.0.0.0/0

# Device-facing base URL for firmware downloads — passed through this
# env_file to the Nautobot Celery worker, where the nautobot-upgrades
# "Register IOS-XE Image" job builds download_url as <base>/<filename>.
# Plain HTTP by default (device TLS clients reject the self-signed cert);
# the HTTPS variant is used when the job's "use HTTPS URL" option is
# selected.  Keep hosts in sync with FIRMWARE_SERVER_NAME (cert SAN).
FIRMWARE_BASE_URL=${FW_BASE_URL}
FIRMWARE_BASE_URL_HTTPS=${FW_HTTPS_URL}
EOF
    echo "  .env: firmware-server block appended"
    echo "        FIRMWARE_BASE_URL: ${FW_BASE_URL:-<empty — set manually or re-run with --firmware-url>}"
fi

# Redis/Valkey password: .env files from before it was generated have it
# empty (Valkey then accepts anyone on the Docker network).  Generate one
# for the bundled Valkey only — an external Redis (NAUTOBOT_REDIS_HOST set
# elsewhere) keeps whatever it is configured with.
if [[ -f "$ENV_FILE" && -z "$(env_value NAUTOBOT_REDIS_PASSWORD)" \
      && "$(env_value NAUTOBOT_REDIS_HOST)" =~ ^(redis)?$ ]]; then
    if grep -qE '^NAUTOBOT_REDIS_PASSWORD=' "$ENV_FILE"; then
        set_env_var NAUTOBOT_REDIS_PASSWORD "$(generate_alphanum 32)"
    else
        printf '\nNAUTOBOT_REDIS_PASSWORD=%s\n' "$(generate_alphanum 32)" >> "$ENV_FILE"
    fi
    echo "  .env: NAUTOBOT_REDIS_PASSWORD generated (Valkey now requires it)"
    if [[ "$DO_START" == true ]]; then
        MIGRATION_NOTES+=("Valkey now requires a password (NAUTOBOT_REDIS_PASSWORD); this run's full start applies it.")
    else
        MIGRATION_NOTES+=("Valkey now requires a password (NAUTOBOT_REDIS_PASSWORD).  Apply it with a full 'docker compose up -d', never 'up -d <service>'.")
    fi
    if [[ "$DO_START" != true ]] && docker inspect nautobot-redis &>/dev/null; then
        echo "        The stack is running: apply it with a full 'docker compose up -d'"
        echo "        (all services).  'up -d <service>' would restart Valkey with the"
        echo "        password while the other containers keep the old, empty one."
    fi
fi

# Older .env files have no NAUTOBOT_METRICS_AUTHENTICATED; /metrics now
# needs a login or API token by default.  Write it down and say so.
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^NAUTOBOT_METRICS_AUTHENTICATED=' "$ENV_FILE"; then
    printf '\n# /metrics needs a login or API token; False = open to anyone who can reach it.\nNAUTOBOT_METRICS_AUTHENTICATED=True\n' >> "$ENV_FILE"
    echo "  .env: NAUTOBOT_METRICS_AUTHENTICATED=True added: Prometheus scrapers of /metrics"
    echo "        now need an API token (Authorization: Token <key>), or set it to False."
    MIGRATION_NOTES+=("/metrics now needs an API token (NAUTOBOT_METRICS_AUTHENTICATED=True); update Prometheus or set it to False.")
fi

# Backward-compat: older .env files predate the optional TACACS+ add-on, and a
# hand-created .env ("cp env.example .env") ships the block with the default
# key commented out.
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^TACACS_OPEN_DEFAULT=' "$ENV_FILE"; then
    # No tacacs block at all — append the whole thing with a generated key.
    TACACS_KEY="$(generate_alphanum 32)"
    cat >> "$ENV_FILE" <<EOF

# ---------------------------------------------------------------------------
# TACACS+ Server (optional add-on — Compose profile: tacacs)
# See env.example for documentation on each variable.  AD and Nautobot
# settings are left empty for field configuration; until they are set the
# daemon serves a safe seed config (no device can authenticate).
# ---------------------------------------------------------------------------
TACACS_DEFAULT_KEY=${TACACS_KEY}
TACACS_OPEN_DEFAULT=$(tacacs_open_default)
TACACS_AD_URLS=
TACACS_AD_BASE_DN=
TACACS_AD_BIND_DN=
TACACS_AD_BIND_PASSWORD=
TACACS_ADMIN_GROUP=
TACACS_READONLY_GROUP=
TACACS_BREAKGLASS_USER=breakglass
EOF
    echo "  .env: tacacs block appended (default device key generated, 32 chars)"
elif [[ -f "$ENV_FILE" ]] && ! grep -qE '^TACACS_DEFAULT_KEY=' "$ENV_FILE"; then
    # Block exists but the key is still unset/commented — add just the key.
    TACACS_KEY="$(generate_alphanum 32)"
    printf '\nTACACS_DEFAULT_KEY=%s\n' "$TACACS_KEY" >> "$ENV_FILE"
    echo "  .env: TACACS_DEFAULT_KEY generated and appended (32 chars)"
fi

# The optional AD settings, commented out, for a new .env and for older ones.
# Added one by one, so a line the user already has, set or commented, stays.
TAC_AD_HINTS=""
if ! grep -qE '^#?[[:space:]]*TACACS_AD_GROUP_BASE_DN=' "$ENV_FILE"; then
    TAC_AD_HINTS+='
# TACACS+: the container or OU that holds both AD groups.  Unset, a group with
# the same name in any OU gives the same access.
#TACACS_AD_GROUP_BASE_DN=CN=Users,DC=example,DC=com
'
fi
if ! grep -qE '^#?[[:space:]]*TACACS_AD_TLS_VERIFY=' "$ENV_FILE"; then
    TAC_AD_HINTS+='
# TACACS+: false accepts any certificate from the domain controller (lab only:
# someone in between could collect AD passwords).  Better: install the
# root CA of your organization: ./setup.sh --ca FILE.
#TACACS_AD_TLS_VERIFY=true
'
fi
if ! grep -qE '^#?[[:space:]]*TACACS_AD_TLS_NAME=' "$ENV_FILE"; then
    TAC_AD_HINTS+='
# TACACS+: the name in the domain controller certificate, if TACACS_AD_URLS
# uses an IP address.
#TACACS_AD_TLS_NAME=dc1.example.com
'
fi
if [[ -n "$TAC_AD_HINTS" ]]; then
    printf '%s' "$TAC_AD_HINTS" >> "$ENV_FILE"
    echo "  .env: optional TACACS+ AD settings added, commented out (group location, certificate check)"
fi

# Backward-compat: older .env files predate Entra ID SSO.  Append each key
# that is missing, one by one — never a whole block, which would put empty
# duplicates after values the user already added by hand (the last
# definition wins in a dotenv file).
SSO_MISSING_KEYS=()
for key in "${SSO_ENV_KEYS[@]}"; do
    grep -qE "^${key}=" "$ENV_FILE" || SSO_MISSING_KEYS+=( "$key" )
done
if [[ ${#SSO_MISSING_KEYS[@]} -gt 0 ]]; then
    { printf '\n%s\n' "$SSO_ENV_HEADER"; printf '%s=\n' "${SSO_MISSING_KEYS[@]}"; } >> "$ENV_FILE"
    echo "  .env: Entra ID SSO variables appended (${#SSO_MISSING_KEYS[@]}, empty — SSO stays off until --with-sso)"
fi

# Backward-compat / override: FIRMWARE_BASE_URL — the device-facing download
# URL, passed through .env (env_file) to the Celery worker where the
# nautobot-upgrades "Register IOS-XE Image" job reads it.  Cases:
#   * line missing (block pre-dates it) — append with the resolved value
#   * line present and --firmware-url given — update it
#   * line present holding the https URL a PREVIOUS setup.sh auto-generated
#     (exactly https://<current primary IP>:<FIRMWARE_HTTPS_PORT>/images/) —
#     migrate it to the new http default; a value that doesn't match that
#     pattern byte-for-byte was customised and is never touched.  ONE-SHOT:
#     the migration only fires while FIRMWARE_BASE_URL_HTTPS is absent (the
#     pre-http-default script never wrote that var, and this script appends
#     it right below), so re-pinning https via --firmware-url or a hand
#     edit sticks on every later run.
#   * line present, no flag, not the old auto value — leave it alone
# Then FIRMWARE_BASE_URL_HTTPS: append if missing (or refresh on an explicit
# --firmware-url, or backfill a value left empty when IP detection failed)
# so the Register job's per-run HTTPS opt-in has a value.  Its host follows
# the existing FIRMWARE_BASE_URL so a customised DNS name is never replaced
# with a fabricated IP URL.
FW_HTTP_PORT="$(env_value FIRMWARE_HTTP_PORT)"
FW_HTTPS_PORT="$(env_value FIRMWARE_HTTPS_PORT)"
FW_URL_TOUCHED=false
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^FIRMWARE_BASE_URL=' "$ENV_FILE"; then
    FW_BASE_URL="$(firmware_base_url_for_port "${FW_HTTP_PORT:-80}")"
    cat >> "$ENV_FILE" <<EOF

# Device-facing base URL for firmware downloads (see env.example) — read by
# the Nautobot Celery worker for the nautobot-upgrades Register Image job.
FIRMWARE_BASE_URL=${FW_BASE_URL}
EOF
    FW_URL_TOUCHED=true
    if [[ -n "$FW_BASE_URL" ]]; then
        echo "  .env: FIRMWARE_BASE_URL appended (${FW_BASE_URL})"
        [[ -z "$FIRMWARE_URL" ]] && \
            echo "        (host primary IP auto-detected — override with --firmware-url)"
    else
        echo "  .env: FIRMWARE_BASE_URL appended EMPTY — could not detect the host's primary IP."
        echo "        Set it manually or re-run with --firmware-url <url>."
    fi
elif [[ -f "$ENV_FILE" && -n "$FIRMWARE_URL" ]]; then
    set_env_var FIRMWARE_BASE_URL "$FIRMWARE_URL"
    FW_URL_TOUCHED=true
    echo "  .env: FIRMWARE_BASE_URL → ${FIRMWARE_URL}"
elif [[ -f "$ENV_FILE" && -n "$PRIMARY_IP" ]] \
    && ! grep -qE '^FIRMWARE_BASE_URL_HTTPS=' "$ENV_FILE"; then
    # One-shot migration: flip a provably auto-generated https default to
    # the new http default (device TLS clients reject the self-signed
    # cert).  Gated on FIRMWARE_BASE_URL_HTTPS being absent — only a .env
    # written before the http-default change lacks it, and it is appended
    # right below, so this can never fire twice: an https URL re-pinned
    # later (via --firmware-url or a hand edit) is left alone.
    CURRENT_BASE_URL="$(env_value FIRMWARE_BASE_URL)"
    OLD_AUTO_HTTPS="https://${PRIMARY_IP}:${FW_HTTPS_PORT:-9443}/images/"
    if [[ "$CURRENT_BASE_URL" == "$OLD_AUTO_HTTPS" ]]; then
        NEW_HTTP_URL="$(firmware_base_url_for_port "${FW_HTTP_PORT:-80}")"
        set_env_var FIRMWARE_BASE_URL "$NEW_HTTP_URL"
        FW_URL_TOUCHED=true
        echo "  .env: FIRMWARE_BASE_URL → ${NEW_HTTP_URL}"
        echo "        (one-shot migration from the auto-generated https default: device TLS"
        echo "         clients reject the self-signed cert; https stays available per run via"
        echo "         the Register job's 'use HTTPS URL' option and FIRMWARE_BASE_URL_HTTPS."
        echo "         To keep https as the default, edit FIRMWARE_BASE_URL back — this"
        echo "         migration never runs again once FIRMWARE_BASE_URL_HTTPS exists.)"
    fi
fi

# FIRMWARE_BASE_URL_HTTPS — the per-run HTTPS alternative for the Register
# job.  Follow the host of the existing FIRMWARE_BASE_URL (a customised DNS
# name or multi-homed IP) rather than fabricating one from the primary IP.
FW_BASE_HOST=""
if [[ -f "$ENV_FILE" ]]; then
    EXISTING_BASE_URL="$(env_value FIRMWARE_BASE_URL)"
    [[ -n "$EXISTING_BASE_URL" ]] && FW_BASE_HOST="$(host_of_url "$EXISTING_BASE_URL")"
fi
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^FIRMWARE_BASE_URL_HTTPS=' "$ENV_FILE"; then
    FW_HTTPS_URL="$(firmware_https_url_for_port "${FW_HTTPS_PORT:-9443}" "$FW_BASE_HOST")"
    cat >> "$ENV_FILE" <<EOF

# HTTPS variant of FIRMWARE_BASE_URL — stored per image only when the
# Register job's "use HTTPS URL" option is selected (see env.example).
FIRMWARE_BASE_URL_HTTPS=${FW_HTTPS_URL}
EOF
    echo "  .env: FIRMWARE_BASE_URL_HTTPS appended (${FW_HTTPS_URL:-<empty>})"
elif [[ -f "$ENV_FILE" ]]; then
    CURRENT_HTTPS_URL="$(env_value FIRMWARE_BASE_URL_HTTPS)"
    if [[ -n "$FIRMWARE_URL" || -z "$CURRENT_HTTPS_URL" ]]; then
        # Refresh on an explicit --firmware-url, or backfill a line left
        # empty by an earlier run where IP detection failed.
        FW_HTTPS_URL="$(firmware_https_url_for_port "${FW_HTTPS_PORT:-9443}" "$FW_BASE_HOST")"
        if [[ -n "$FW_HTTPS_URL" && "$FW_HTTPS_URL" != "$CURRENT_HTTPS_URL" ]]; then
            set_env_var FIRMWARE_BASE_URL_HTTPS "$FW_HTTPS_URL"
            if [[ -n "$FIRMWARE_URL" ]]; then
                echo "  .env: FIRMWARE_BASE_URL_HTTPS → ${FW_HTTPS_URL} (host follows --firmware-url)"
            else
                echo "  .env: FIRMWARE_BASE_URL_HTTPS backfilled (${FW_HTTPS_URL})"
            fi
        fi
    fi
fi

# One-shot host-port migration: the firmware HTTP endpoint moved from host
# port 9080 to the protocol default 80 (a consumer in the upgrade pipeline
# cannot specify a port; the Nautobot web service gave up its plain-HTTP
# 80 mapping to free it).  Migrate only the provably untouched pairing:
# FIRMWARE_HTTP_PORT still the old 9080 default AND FIRMWARE_BASE_URL empty
# or exactly the auto-generated URL for that port.  Anything customised is
# left alone with a NOTE.  Naturally one-shot: after migration the port is
# 80, so the 9080 condition never matches again.
if [[ -f "$ENV_FILE" ]] \
    && [[ "$(env_value FIRMWARE_HTTP_PORT)" == "9080" ]]; then
    CURRENT_BASE_URL="$(env_value FIRMWARE_BASE_URL)"
    OLD_AUTO_HTTP=""
    [[ -n "$PRIMARY_IP" ]] && OLD_AUTO_HTTP="http://${PRIMARY_IP}:9080/images/"
    if [[ -z "$CURRENT_BASE_URL" || ( -n "$OLD_AUTO_HTTP" && "$CURRENT_BASE_URL" == "$OLD_AUTO_HTTP" ) ]]; then
        set_env_var FIRMWARE_HTTP_PORT 80
        echo "  .env: FIRMWARE_HTTP_PORT → 80 (one-shot migration from the old 9080 default:"
        echo "        a component consuming these URLs requires the protocol-default port;"
        echo "        the Nautobot web service no longer publishes host port 80)"
        if [[ -n "$CURRENT_BASE_URL" ]]; then
            NEW_HTTP_URL="http://${PRIMARY_IP}/images/"
            set_env_var FIRMWARE_BASE_URL "$NEW_HTTP_URL"
            echo "  .env: FIRMWARE_BASE_URL → ${NEW_HTTP_URL} (follows the port migration)"
        fi
        echo "        To keep 9080 as the ONLY published HTTP port, set FIRMWARE_HTTP_PORT"
        echo "        back to 9080 — note that host port 80 is then not published at all,"
        echo "        which is what a component requiring the default port needs."
        echo "        NOTE: images already registered in Nautobot keep their STORED"
        echo "        download_url; URLs embedding :9080 continue to work through the"
        echo "        legacy compatibility port (FIRMWARE_HTTP_LEGACY_PORT, published"
        echo "        alongside 80).  Re-register images at your leisure to converge on"
        echo "        the port-less form, then retire the legacy mapping (see README)."
    else
        echo "  NOTE: the firmware HTTP endpoint now defaults to host port 80, but this .env"
        echo "        pins FIRMWARE_HTTP_PORT=9080 with a customised FIRMWARE_BASE_URL — left"
        echo "        untouched.  Edit both in .env if you want the new default."
    fi
fi

# FIRMWARE_HTTP_LEGACY_PORT — the extra publish that keeps pre-move
# download_urls (which embed :9080) working.  Write it explicitly into any
# .env that predates it, so what gets published never depends on the
# compose default.  That default is 80 (a no-op that collapses onto the
# primary publish) specifically so an unmigrated .env can't end up with no
# port-80 publish at all; the real backward-compat value belongs here.
if [[ -f "$ENV_FILE" ]] && ! grep -qE '^FIRMWARE_HTTP_LEGACY_PORT=' "$ENV_FILE"; then
    # Written UNCONDITIONALLY, including when the primary port is itself
    # still 9080: the two publishes then collapse to one (9080 only), which
    # respects a deliberately pinned port instead of forcing an unwanted
    # host-80 bind on it.  Every setup.sh-managed .env therefore states both
    # ports explicitly, and the compose defaults decide nothing.
    cat >> "$ENV_FILE" <<'EOF'

# Legacy HTTP port published alongside FIRMWARE_HTTP_PORT so download_urls
# registered before the port-80 move (they embed :9080) keep working.
# Set equal to FIRMWARE_HTTP_PORT to disable the extra publish.
FIRMWARE_HTTP_LEGACY_PORT=9080
EOF
    echo "  .env: FIRMWARE_HTTP_LEGACY_PORT appended (9080 — keeps pre-move download_urls working)"
fi

# Keep FIRMWARE_SERVER_NAME (nginx server_name + self-signed cert SAN) aligned
# with the host in FIRMWARE_BASE_URL — but only on a run that actually set the
# URL, and never clobber a name the user customised: an explicit
# --firmware-url always wins; auto-detection only replaces the shipped
# default ('localhost').
if [[ "$FW_URL_TOUCHED" == true && -f "$ENV_FILE" ]]; then
    CURRENT_FW_NAME="$(env_value FIRMWARE_SERVER_NAME)"
    NEW_FW_NAME="${FIRMWARE_URL_HOST:-$PRIMARY_IP}"
    if [[ -n "$NEW_FW_NAME" && -n "$CURRENT_FW_NAME" && "$CURRENT_FW_NAME" != "$NEW_FW_NAME" ]] \
        && [[ -n "$FIRMWARE_URL" || "$CURRENT_FW_NAME" == "localhost" ]]; then
        set_env_var FIRMWARE_SERVER_NAME "$NEW_FW_NAME"
        echo "  .env: FIRMWARE_SERVER_NAME → ${NEW_FW_NAME} (matches FIRMWARE_BASE_URL host)"
        if [[ -s "${SCRIPT_DIR}/firmware/certs/server.crt" ]]; then
            echo "        NOTE: an existing TLS cert is present and is NOT regenerated."
            echo "        For a self-signed cert with the new name/IP in its SAN, remove it"
            echo "        and restart:  rm firmware/certs/server.crt firmware/certs/server.key"
            echo "                      docker compose --profile firmware up -d firmware-download"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Compose profiles (opt-in add-ons: gitlab, firmware, answer-service, tacacs)
# ---------------------------------------------------------------------------
# COMPOSE_PROFILES in .env is the persistent switch for the add-on services:
# Compose reads it for every command run in this directory, so profiles
# listed there start on 'docker compose up -d', come back after a reboot,
# and are handled by the optional systemd unit.  --with-X / --without-X
# add/remove entries; with neither flag the existing value is left alone.

# Current value (may be absent in .env files that predate this scheme).
CURRENT_PROFILES="$(env_value COMPOSE_PROFILES)"

# Apply the requested changes to the comma-separated list.
NEW_PROFILES="$CURRENT_PROFILES"
apply_profile_switch() {
    local name="$1" mode="$2" list="$NEW_PROFILES" out=()
    [[ -z "$mode" ]] && return 0
    local IFS=','
    for p in $list; do
        [[ -n "$p" && "$p" != "$name" ]] && out+=("$p")
    done
    [[ "$mode" == "on" ]] && out+=("$name")
    NEW_PROFILES="${out[*]-}"
}
apply_profile_switch gitlab         "$PROFILE_GITLAB"
apply_profile_switch firmware       "$PROFILE_FIRMWARE"
# --enable-forge implies the answer-service profile (a forge without the
# service is meaningless); an explicit --without-answer-service conflicts.
if [[ "$FORGE" == "on" ]]; then
    if [[ "$PROFILE_ANSWER_SERVICE" == "off" ]]; then
        echo "ERROR: --enable-forge conflicts with --without-answer-service." >&2
        exit 1
    fi
    if [[ -z "$PROFILE_ANSWER_SERVICE" ]] \
       && [[ ",$(env_value COMPOSE_PROFILES)," != *,answer-service,* ]]; then
        PROFILE_ANSWER_SERVICE="on"
        echo "  --enable-forge: enabling the answer-service profile too."
    fi
fi
apply_profile_switch answer-service "$PROFILE_ANSWER_SERVICE"
apply_profile_switch tacacs         "$PROFILE_TACACS"

if [[ "$NEW_PROFILES" != "$CURRENT_PROFILES" ]] || ! grep -qE '^COMPOSE_PROFILES=' "$ENV_FILE"; then
    if grep -qE '^COMPOSE_PROFILES=' "$ENV_FILE"; then
        sed -i.bak "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=${NEW_PROFILES}|" "$ENV_FILE"
        rm -f "${ENV_FILE}.bak"
    else
        # Backward-compat: append to an existing .env that predates profiles.
        cat >> "$ENV_FILE" <<EOF

# Comma-separated Compose profiles to activate persistently (gitlab, firmware,
# answer-service, tacacs).  Manage with './setup.sh --with-<profile> / --without-<profile>'.
COMPOSE_PROFILES=${NEW_PROFILES}
EOF
    fi
    echo "  .env: COMPOSE_PROFILES → '${NEW_PROFILES}'"
fi
echo "  .env: active profiles: '${NEW_PROFILES:-none}' (add-ons start with the stack: up -d, reboot, systemd)"

# Firmware upload link: the token the Nautobot Job signs with and nginx
# checks (README: Upload by link).  Only with the firmware profile on, since
# the Job shows up in Nautobot once a token is set.  An existing one is
# kept: a new one would break the links already given out.
if [[ -f "$ENV_FILE" && ",${NEW_PROFILES}," == *,firmware,* && -z "$(env_value FIRMWARE_UPLOAD_TOKEN)" ]]; then
    FW_UPLOAD_TOKEN="$(generate_alphanum 48)"
    if grep -qE '^FIRMWARE_UPLOAD_TOKEN=' "$ENV_FILE"; then
        set_env_var FIRMWARE_UPLOAD_TOKEN "$FW_UPLOAD_TOKEN"
    else
        printf '\n# Signs firmware upload links (README: Upload by link).  Empty = off.\nFIRMWARE_UPLOAD_TOKEN=%s\n' "$FW_UPLOAD_TOKEN" >> "$ENV_FILE"
        # A new install (no backup) has nothing to migrate.
        if [[ -n "$ENV_BACKUP" ]]; then
            MIGRATION_NOTES+=("New Job 'Firmware: Upload Link' uploads firmware from the browser.  It needs a rebuilt firmware-download ('./setup.sh --build --start', unless this run does that); then enable it under Jobs.")
        fi
    fi
    echo "  .env: FIRMWARE_UPLOAD_TOKEN generated (${#FW_UPLOAD_TOKEN} chars)"
fi

# An install from before the TACACS+ Jobs has the server's volume, but not yet
# the one for its logs.
if [[ ",${NEW_PROFILES}," == *,tacacs,* ]] \
    && docker volume inspect "${PROJECT_NAME}_nautobot_tacacs" >/dev/null 2>&1 \
    && ! docker volume inspect "${PROJECT_NAME}_nautobot_tacacs_log" >/dev/null 2>&1; then
    MIGRATION_NOTES+=("New Jobs 'TACACS+: Apply and Report' and 'TACACS+: Show Logs' manage the TACACS+ server from Nautobot.  They need a rebuilt tacacs image ('./setup.sh --build --start', unless this run does that); then see the README, Manage devices from Nautobot.")
fi

# File Browser is no longer in docker-compose.yml, so Compose would leave an
# older install's container running, also after a reboot.  Remove the one of
# this checkout (another clone may share the project name); no volume is touched.
while IFS= read -r cid; do
    [[ -n "$cid" ]] || continue
    fb_dir="$(docker inspect "$cid" --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true)"
    if [[ "$fb_dir" != "$SCRIPT_DIR" && "$fb_dir" != "$(cd "$SCRIPT_DIR" && pwd -P)" ]]; then
        MIGRATION_NOTES+=("File Browser is still running for the copy of this project in '${fb_dir}'.  Run setup.sh there to remove it.")
        continue
    fi
    if ! docker rm -f "$cid" >/dev/null; then
        MIGRATION_NOTES+=("WARNING: File Browser is no longer part of this project, but its container could not be removed.  Run: docker rm -f nautobot-firmware-filebrowser")
        continue
    fi
    echo "  File Browser (the firmware web UI) is no longer part of this project: its"
    echo "        container is removed.  Your firmware files are untouched."
    MIGRATION_NOTES+=("File Browser is removed.  Use the Jobs 'Firmware: Upload Link', 'Firmware: Report' and 'Firmware: Remove Files' (enable them under Jobs).  Its login database is still there; delete it with: docker volume rm ${PROJECT_NAME}_nautobot_firmware_db")
    FB_TOKEN="$(env_value FIRMWARE_UPLOAD_TOKEN)"
    if [[ ! "$FB_TOKEN" =~ ^[A-Za-z0-9]{32,128}$ ]]; then
        MIGRATION_NOTES+=("WARNING: firmware uploads are off, and File Browser was the other way to upload.  To turn them on, empty FIRMWARE_UPLOAD_TOKEN in .env and run './setup.sh --with-firmware --build --start'.")
    elif [[ "$DO_BUILD" != true ]]; then
        MIGRATION_NOTES+=("Firmware upload links need a current firmware-download image.  If 'docker logs nautobot-firmware-download' does not say 'upload link ON', run './setup.sh --build --start'.")
    fi
done < <(docker ps -aq --filter "label=com.docker.compose.project=${PROJECT_NAME}" \
    --filter "label=com.docker.compose.service=firmware-filebrowser" 2>/dev/null || true)

# GitLab: compose runs GITLAB_VERSION, or 'latest' when unset (as it always
# did).  GitLab can't skip required upgrade stops or go back, so pin the
# version an existing install runs now; a new install gets the tested one.
GITLAB_VERSION_NEW="19.7.0-ce.0"
if [[ ",${NEW_PROFILES}," == *,gitlab,* && -z "$(env_value GITLAB_VERSION)" ]]; then
    # New install = no GitLab container and no data in its volume ([5/7]
    # creates the volume empty on every run, gitlab profile or not).  If
    # the volume can't be read, assume data: that only leaves 'latest'.
    GL_PIN=""
    GL_HAS_DATA=true
    if ! docker inspect nautobot-gitlab &>/dev/null; then
        if ! docker volume inspect "$GITLAB_DATA_VOLUME" &>/dev/null; then
            GL_HAS_DATA=false
        elif GL_LS="$(docker run --rm --network none -v "${GITLAB_DATA_VOLUME}:/d:ro" \
                "$HELPER_IMAGE" sh -c 'ls -A /d | head -n 1' 2>/dev/null)" && [[ -z "$GL_LS" ]]; then
            GL_HAS_DATA=false
        fi
    fi
    if [[ "$GL_HAS_DATA" != true ]]; then
        GL_PIN="$GITLAB_VERSION_NEW"
        echo "  .env: GITLAB_VERSION=${GL_PIN} (new GitLab install)"
    else
        # Existing data: read the version from the container that runs on
        # it, else from the local 'latest' image it was started from.
        GL_IMAGE="$(docker inspect -f '{{.Image}}' nautobot-gitlab 2>/dev/null || true)"
        if [[ -z "$GL_IMAGE" ]] && docker image inspect gitlab/gitlab-ce:latest &>/dev/null; then
            GL_IMAGE="gitlab/gitlab-ce:latest"
        fi
        GL_VER=""
        if [[ -n "$GL_IMAGE" ]]; then
            GL_VER="$(docker run --rm --network none --entrypoint cat "$GL_IMAGE" \
                /opt/gitlab/embedded/service/gitlab-rails/VERSION 2>/dev/null | tr -d '[:space:]')" || GL_VER=""
        fi
        if [[ "$GL_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            GL_PIN="${GL_VER}-ce.0"
            echo "  .env: GITLAB_VERSION=${GL_PIN} (the version installed here).  Upgrade GitLab"
            echo "        by raising it one step at a time along GitLab's upgrade path."
            MIGRATION_NOTES+=("GitLab pinned to the version it runs now (GITLAB_VERSION=${GL_PIN}).")
        else
            echo "  WARNING: GitLab data exists (${GITLAB_DATA_VOLUME}) but its version could not be read."
            echo "           It keeps running 'latest', as before.  Set GITLAB_VERSION in .env to the"
            echo "           version that created it (e.g. 18.10.3-ce.0) to stop it moving on a pull."
            MIGRATION_NOTES+=("WARNING: GitLab is not pinned (version unreadable); set GITLAB_VERSION in .env.")
        fi
    fi
    if [[ -n "$GL_PIN" ]]; then
        if grep -qE '^GITLAB_VERSION=' "$ENV_FILE"; then
            set_env_var GITLAB_VERSION "$GL_PIN"
        else
            printf '\nGITLAB_VERSION=%s\n' "$GL_PIN" >> "$ENV_FILE"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Optional apps (--with-apps= / --without-apps=)
# ---------------------------------------------------------------------------
# The list was worked out before anything was written; this only stores it.
if ! grep -qE '^NAUTOBOT_APPS=' "$ENV_FILE"; then   # .env from before the switch
    cat >> "$ENV_FILE" <<EOF

# Optional Nautobot apps, installed when the image is built.  Set with
# ./setup.sh --with-apps=LIST / --without-apps=LIST (README: Optional Apps).
# Keep the line: empty = none, no line = Design Builder.
NAUTOBOT_APPS=${APPS_NEW}
EOF
    if apps_has "${APPS_NEW//,/ }" design-builder; then
        MIGRATION_NOTES+=("Design Builder is now an optional app; this install keeps it (NAUTOBOT_APPS in .env).  README: Optional Apps.")
    fi
elif [[ "$APPS_NEW" != "$(env_value NAUTOBOT_APPS)" ]]; then
    set_env_var NAUTOBOT_APPS "$APPS_NEW"
fi
echo "  .env: optional apps: '${APPS_NEW:-none}'"
if [[ "$APPS_CHANGED" == true && "$DO_BUILD" != true ]]; then
    echo "  NOTE: apps are installed when the image is built, so this changes nothing yet."
    echo "        Apply it with:  ./setup.sh --build --start --wait"
fi

# ---------------------------------------------------------------------------
# Entra ID SSO (--with-sso[=oidc|saml] / --without-sso)
# ---------------------------------------------------------------------------
# The checks ran before anything was written (see "Entra ID SSO pre-check");
# this only applies the switch and reports what is still missing.
case "$SSO_MODE" in
    oidc|saml)
        set_env_var NAUTOBOT_SSO_BACKEND "$SSO_MODE"
        echo "  .env: NAUTOBOT_SSO_BACKEND → ${SSO_MODE}"
        ;;
    off)
        set_env_var NAUTOBOT_SSO_BACKEND ""
        echo "  .env: NAUTOBOT_SSO_BACKEND cleared — SSO off (AAD_* values kept)"
        ;;
esac
if [[ -n "$SSO_BACKEND" && ${#SSO_MISSING[@]} -gt 0 ]]; then
    echo "  NOTE: Entra ID SSO (${SSO_BACKEND}) is on; fill in these .env values before starting:"
    echo "        ${SSO_MISSING[*]}"
elif [[ -n "$SSO_BACKEND" ]]; then
    echo "  .env: Entra ID SSO on (${SSO_BACKEND})"
fi

# Echo the active environment tier so the user sees what they're operating on.
CURRENT_ENV="$(env_value NAUTOBOT_ENV)"
CURRENT_ENV="${CURRENT_ENV:-lab}"
echo "  .env: NAUTOBOT_ENV is '${CURRENT_ENV}'"
# If .env was just created above, NAUTOBOT_VERSION is already in it via
# the heredoc (see [3/6]).

# Select the version-specific requirements file based on the major version.
# requirements-2.x.txt and requirements-3.x.txt contain compatible App pins
# for their respective Nautobot major versions.
#
# Use a symlink rather than `cp` so that edits to the source file (e.g.
# adding a new App for testing) are picked up on the next build without
# re-running setup.sh.  Docker COPY follows symlinks within the build
# context and copies the resolved file content, so this works cleanly.
MAJOR_VERSION="${NAUTOBOT_VERSION%%.*}"
REQUIREMENTS_SRC="requirements-${MAJOR_VERSION}.x.txt"
REQUIREMENTS_DEST="${SCRIPT_DIR}/requirements.txt"

if [[ ! -f "${SCRIPT_DIR}/${REQUIREMENTS_SRC}" ]]; then
    echo "  WARNING: No requirements file found for Nautobot ${MAJOR_VERSION}.x" >&2
    echo "           Expected: ${SCRIPT_DIR}/${REQUIREMENTS_SRC}" >&2
    echo "           requirements.txt symlink was not (re)created." >&2
else
    # -s symbolic, -f overwrite if it exists, -n treat dest as plain file
    # (don't follow if it's already a symlink to a directory).  Relative
    # target so the symlink stays valid regardless of where the project
    # is cloned to.
    ln -sfn "$REQUIREMENTS_SRC" "$REQUIREMENTS_DEST"
    echo "  requirements.txt → ${REQUIREMENTS_SRC} (symlink)"
fi

# ---------------------------------------------------------------------------
# Create volumes
# ---------------------------------------------------------------------------

echo ""
echo "[5/7] Creating Docker volumes..."

for vol in "${ALL_VOLUMES[@]}"; do
    if docker volume inspect "$vol" &>/dev/null; then
        echo "  $vol — already exists"
    else
        # The label lets reset.sh tell this project's volumes from another
        # project's with the same name (e.g. gitlab_data).
        docker volume create --label "com.nautobot-composer.project=${PROJECT_NAME}" "$vol" >/dev/null
        echo "  $vol — created"
    fi
done

# ---------------------------------------------------------------------------
# Create subdirectories and set ownership via temporary container
# ---------------------------------------------------------------------------

echo ""
echo "[6/7] Initializing Nautobot volumes (mkdir + chown ${NAUTOBOT_UID}:${NAUTOBOT_GID})..."

MKDIR_ARGS=""
for subdir in "${MEDIA_SUBDIRS[@]}"; do
    MKDIR_ARGS="${MKDIR_ARGS} /media/${subdir}"
done

docker run --rm \
    -v "${MEDIA_VOLUME}:/media" \
    -v "${GIT_VOLUME}:/git" \
    "$HELPER_IMAGE" sh -c "
        mkdir -p ${MKDIR_ARGS}
        chown -R ${NAUTOBOT_UID}:${NAUTOBOT_GID} /media /git
    "

# Ensure the bind-mounted jobs/ directory exists and is owned by the
# nautobot user inside the container.  On macOS/Docker Desktop the
# chown is cosmetic (virtualized file sharing handles permissions);
# on Linux it is required so the container can read job files.
mkdir -p "${JOBS_HOST_DIR}"
docker run --rm \
    -v "${JOBS_HOST_DIR}:/jobs" \
    "$HELPER_IMAGE" chown -R "${NAUTOBOT_UID}:${NAUTOBOT_GID}" /jobs

# Ensure the bind-mounted secrets/ directory exists with tight-but-usable
# permissions: owner = the invoking host user (so 'add-secret.sh' and plain
# editors work without sudo), group = the container GID with read-only
# access (so the Nautobot containers can read secret files), no world
# access.  Files: 640, directory: 750.  Ownership is applied through a
# helper container (root inside) so no host sudo is needed — same pattern
# as the volume chown above; on macOS/Docker Desktop it is cosmetic.
mkdir -p "${SECRETS_HOST_DIR}"
# ./secrets/tacacs holds the TACACS+ break-glass hash and an optional AD CA, and is the
# bind SOURCE for the tacacs service's scoped, read-only /secrets/tacacs mount
# — create it now so Compose doesn't materialise a root-owned empty dir on
# first `up`.
mkdir -p "${SECRETS_HOST_DIR}/tacacs"
# ./secrets/nodes holds per-node Proxmox API tokens: the answer service
# writes the firstboot deploy token there, and the Celery worker (its own
# read-write bind mount of this directory) the service-account tokens the
# nautobot-proxmox Host Baseline job creates.  Create it now, for the same
# reason as tacacs/ — a Compose-created root-owned dir would leave the worker
# (uid 999) unable to write — and make it group-writable below.
mkdir -p "${SECRETS_HOST_DIR}/nodes"

# TACACS+ break-glass local admin — only when the tacacs add-on is enabled.
# A single LOCAL priv-15 account whose password is a SHA-512 crypt hash in
# ./secrets/tacacs/breakglass.hash.  The renderer emits it into every config
# (seed included), so it authenticates against that local hash even when AD
# and Nautobot are both down — a standing emergency login.  The hash lives in
# a FILE, not .env: a '$'-laden crypt hash cannot survive Compose's ${...}
# interpolation.  Generated once with a strong random password (printed
# below); './add-secret.sh --tacacs-breakglass' changes it.  All tiers —
# emergency device access is wanted everywhere.  The recursive chown below
# then gives the file the same 640/stack-GID ownership as the rest of secrets.
if [[ ",${NEW_PROFILES}," == *,tacacs,* ]]; then
    # The TACACS+ image used to bind to ldap:// in cleartext when validation
    # was off; the current upstream always runs StartTLS there.  Say so before
    # a rebuild turns a DC without TLS into failed device logins.
    TAC_URLS_LC="$(env_value TACACS_AD_URLS | tr '[:upper:]' '[:lower:]')"
    TAC_VERIFY_LC="$(env_value TACACS_AD_TLS_VERIFY | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if [[ "$TAC_VERIFY_LC" == false && " ${TAC_URLS_LC} " == *" ldap://"* ]]; then
        echo "  WARNING: TACACS_AD_URLS uses ldap://.  The TACACS+ image now always runs StartTLS"
        echo "           there (no cleartext LDAP): a domain controller without TLS will refuse"
        echo "           every device login after the next build.  Enable LDAPS/StartTLS on the DC."
        MIGRATION_NOTES+=("WARNING: TACACS+ now needs TLS on the domain controller for ldap:// (StartTLS).")
    fi
    # The username has no '$', so it is safe in .env (Compose reads it there).
    if ! grep -qE '^TACACS_BREAKGLASS_USER=' "$ENV_FILE"; then
        printf '\nTACACS_BREAKGLASS_USER=breakglass\n' >> "$ENV_FILE"
    fi
    BG_HASH_FILE="${SECRETS_HOST_DIR}/tacacs/breakglass.hash"
    if [[ -s "$BG_HASH_FILE" ]]; then
        echo "  TACACS+ break-glass hash present (secrets/tacacs/breakglass.hash) — leaving it untouched."
        echo "    (new password: ./add-secret.sh --tacacs-breakglass)"
    else
        BG_USER="$(env_value TACACS_BREAKGLASS_USER)"; BG_USER="${BG_USER:-breakglass}"
        BG_PW="$(generate_alphanum 20)"
        BG_HASH="$(sha512_crypt "$BG_PW")"
        if [[ -n "$BG_HASH" ]]; then
            printf '%s\n' "$BG_HASH" > "$BG_HASH_FILE"
            echo "  Generated a TACACS+ break-glass local admin (works even when AD/Nautobot are down):"
            echo "    username: ${BG_USER}"
            echo "    password: ${BG_PW}   <- save this; only the hash is stored (change it: ./add-secret.sh --tacacs-breakglass)"
        else
            echo "  WARNING: could not hash the TACACS+ break-glass password (openssl -6 unavailable)."
            echo "           Create it manually, e.g.:  openssl passwd -6 > secrets/tacacs/breakglass.hash"
        fi
    fi
fi

docker run --rm \
    -v "${SECRETS_HOST_DIR}:/secrets" \
    "$HELPER_IMAGE" sh -c "
        chown -R ${EUID:-$(id -u)}:${NAUTOBOT_GID} /secrets
        chmod 750 /secrets
        find /secrets -type d -exec chmod 750 {} +
        find /secrets -type f -exec chmod 640 {} +
        chmod 770 /secrets/nodes
    "

# Web TLS certificate: the nautobot service bind-mounts ./certs/nautobot.crt
# and ./certs/nautobot.key over uWSGI's cert paths, so those two files MUST
# exist before the stack starts.  Generate a self-signed pair if neither is
# there — the stack then serves HTTPS out of the box (with a browser
# warning); './setup.sh --cert CERT KEY' installs a CA-issued pair later.
# Never generate over half a pair: that would overwrite the user's file.
mkdir -p "${CERTS_HOST_DIR}"
for f in "$CERT_FILE" "$CERT_KEY"; do
    # Docker creates an empty directory at a missing bind-mount source when
    # the stack is started before setup.sh.
    if [[ -d "$f" ]] && ! rmdir "$f" 2>/dev/null; then
        echo "  FAIL: ${f} is a directory, not a file, and could not be removed." >&2
        echo "        Remove it, then re-run setup.sh." >&2
        exit 1
    fi
done
if [[ -s "$CERT_FILE" && -s "$CERT_KEY" ]]; then
    echo "  Web TLS cert present (certs/nautobot.crt) — leaving it untouched."
    # Anything but the self-signed pair setup.sh generates (CN=localhost)
    # is checked, read-only: the files as they are on disk are what uWSGI
    # loads, so a pair that only works after --cert rewrites it is flagged.
    if ! [[ "$(cert_subject "$CERT_FILE")" =~ CN\ ?=\ ?localhost$ \
            && "$(cert_subject "$CERT_FILE")" == "$(cert_issuer "$CERT_FILE")" ]]; then
        # The stage holds an unprotected copy of the key: private, and
        # removed even on Ctrl-C.
        CERT_UMASK="$(umask)"
        umask 077
        CERT_STAGE="$(mktemp -d "${CERTS_HOST_DIR}/.stage.XXXXXX" 2>/dev/null || mktemp -d)"
        trap 'rm -rf "$CERT_STAGE"; exit 130' INT TERM
        CERT_FIX="./setup.sh --cert CERT KEY"
        CERT_REPORT="$(cert_check "$CERT_FILE" "$CERT_KEY" "" "$CERT_STAGE" ro 2>&1)" && rc=0 || rc=$?
        if [[ "$rc" == 0 ]]; then
            # The files passed the checks: if uWSGI still can't load them,
            # rewriting them is the fix.
            CERT_FIX="./setup.sh --cert   (no files: rewrites the pair in certs/)"
            CERT_REPORT="${CERT_REPORT}
$(cert_load_check "$CERT_FILE" "$CERT_KEY" 2>&1)" && rc=0 || rc=$?
            [[ "$rc" == 2 || "$rc" == 4 ]] && rc=0
            if [[ "$rc" == 0 ]] && ! { cmp -s "$CERT_STAGE/nautobot.crt" "$CERT_FILE" \
                    && LC_ALL=C head -1 "$CERT_KEY" | grep -qE '^-----BEGIN [A-Z ]*PRIVATE KEY-----$' \
                    && ! LC_ALL=C grep -q "$(printf '\r')" "$CERT_KEY"; }; then
                CERT_REPORT="${CERT_REPORT}
  NOTE  './setup.sh --cert' (no files) would rewrite them in the plain PEM layout uWSGI reads."
            fi
        fi
        rm -rf "$CERT_STAGE"
        trap - INT TERM
        umask "$CERT_UMASK"
        printf '%s\n' "$CERT_REPORT" | sed 's/^/  /'
        if [[ "$rc" != 0 ]]; then
            echo "  WARNING: uWSGI cannot serve this pair, so the web UI will not start." >&2
            echo "           Fix it with: ${CERT_FIX}" >&2
        fi
    fi
elif [[ -s "$CERT_FILE" || -s "$CERT_KEY" ]]; then
    echo "  FAIL: only one of certs/nautobot.crt and certs/nautobot.key is present." >&2
    echo "        Install the pair with './setup.sh --cert CERT KEY', or remove the" >&2
    echo "        lone file to get a self-signed pair." >&2
    exit 1
else
    echo "  Generating a self-signed web TLS cert (certs/nautobot.crt) ..."
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$CERT_KEY" -out "$CERT_FILE" -days 825 \
        -subj "/CN=localhost" \
        -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null
    echo "    Self-signed — browsers will warn.  Install a CA-issued cert with:"
    echo "      ./setup.sh --cert your.crt your.key"
fi
fix_cert_perms

# ---------------------------------------------------------------------------
# Answer service image pin (--answer-service-version).  Written whether or
# not the profile is enabled — like --firmware-url, the value is inert until
# it is — so the flag is never silently dropped.  docker-compose.yml reads
# ANSWER_SERVICE_VERSION (default v0.1.0) for both the image tag and the
# fallback git build context.
# ---------------------------------------------------------------------------
if [[ -n "$ASVC_PIN" ]]; then
    if grep -qE '^ANSWER_SERVICE_VERSION=' "$ENV_FILE"; then
        set_env_var ANSWER_SERVICE_VERSION "$ASVC_PIN"
    else
        printf '\nANSWER_SERVICE_VERSION=%s\n' "$ASVC_PIN" >> "$ENV_FILE"
    fi
    echo "  .env: ANSWER_SERVICE_VERSION=${ASVC_PIN}"
    if [[ ",${NEW_PROFILES}," != *,answer-service,* ]]; then
        echo "        (answer-service profile not enabled — the pin takes effect with"
        echo "         --with-answer-service)"
    fi
fi

# ---------------------------------------------------------------------------
# Answer service one-time setup — only when its profile is enabled.
#   (1) image pin (ANSWER_SERVICE_VERSION) + pull recipe; a local build-
#       context override is checked for existence (warn only)
#   (2) TLS keypair -> answer-service/certs + SHA256 fingerprint -> .env
#   (3) root password hash for installed nodes -> secrets/root_password_hash
# The answer service can't start without ANSWER_NAUTOBOT_TOKEN / ANSWER_PUBLIC_URL
# either — those are operator-supplied (a Nautobot token, a LAN URL), so we
# can't generate them, but we flag them if missing.
# ---------------------------------------------------------------------------
if [[ ",${NEW_PROFILES}," == *,answer-service,* ]]; then
    echo ""
    echo "  Answer service enabled — preparing its prerequisites..."

    # (1) Image.  The service runs the PUBLISHED image at the tag pinned by
    # ANSWER_SERVICE_VERSION (nautobot-proxmox decision #56; compose default
    # v0.1.0).  One tag releases both halves of that repo, and the jobs
    # refuse a service older than they require — so a repo sync
    # (--with-nfv-jobs) is followed by moving the pin and pulling.  Nothing
    # to generate here: print the effective pin and the recipe.  A LOCAL
    # ANSWER_SERVICE_BUILD_CONTEXT (path) is development-only but still
    # checked, so `up --build` doesn't fail cryptically on a missing sibling
    # checkout; unset, the fallback build context is the same tag over git.
    ASVC_PIN_SET="$(env_value ANSWER_SERVICE_VERSION)"
    echo "    image: ghcr.io/bforejt/nautobot-proxmox-answer-service:${ASVC_PIN_SET:-v0.1.0}"
    if [[ -z "$ASVC_PIN_SET" ]]; then
        echo "      (compose default — pin it explicitly with --answer-service-version vX.Y.Z"
        echo "       or ANSWER_SERVICE_VERSION in .env)"
    fi
    echo "      pull:  docker compose pull answer-service && docker compose up -d"
    echo "      (after syncing the nautobot-proxmox jobs, move the pin to a tag they"
    echo "       accept and pull again — the jobs refuse an older service)"
    ASVC_CTX="$(env_value ANSWER_SERVICE_BUILD_CONTEXT)"
    if [[ -n "$ASVC_CTX" ]]; then
        case "$ASVC_CTX" in
            http://*|https://*|git@*|ssh://*)
                echo "    build context override: ${ASVC_CTX}"
                echo "      (fetched over git at build time — the docker daemon needs network)"
                ;;
            *)
                case "$ASVC_CTX" in
                    /*) ASVC_CTX_ABS="$ASVC_CTX" ;;
                    *)  ASVC_CTX_ABS="${SCRIPT_DIR}/${ASVC_CTX}" ;;
                esac
                if [[ -f "${ASVC_CTX_ABS}/answer_service/Dockerfile" ]]; then
                    echo "    build context override OK: ${ASVC_CTX}"
                    echo "      (development build — unversioned local source, tagged with the"
                    echo "       pinned image name; a plain pull skips a tag already present, so"
                    echo "       'docker compose pull --policy always answer-service && docker"
                    echo "       compose up -d' puts the published image back)"
                else
                    echo "    WARNING: build context '${ASVC_CTX}' not found (expected a"
                    echo "             nautobot-proxmox checkout with answer_service/Dockerfile)."
                    echo "             'docker compose --profile answer-service up -d --build' will fail"
                    echo "             until it exists — or unset ANSWER_SERVICE_BUILD_CONTEXT in .env"
                    echo "             to pull the pinned image (no checkout needed)."
                fi
                ;;
        esac
    fi

    # (2) TLS keypair (nodes pin it by fingerprint).  NEVER regenerate an
    # existing cert — its fingerprint is baked into any prepared installer media.
    ASVC_CERT_DIR="${SCRIPT_DIR}/answer-service/certs"
    mkdir -p "$ASVC_CERT_DIR"
    if [[ -s "${ASVC_CERT_DIR}/answer-service.crt" && -s "${ASVC_CERT_DIR}/answer-service.key" ]]; then
        echo "    answer-service TLS cert present — leaving it untouched."
    else
        echo "    Generating answer-service TLS keypair (answer-service/certs) ..."
        openssl req -x509 -newkey rsa:2048 -nodes -days 730 \
            -subj "/CN=answer-service" \
            -keyout "${ASVC_CERT_DIR}/answer-service.key" \
            -out "${ASVC_CERT_DIR}/answer-service.crt" 2>/dev/null
    fi
    # Fingerprint (SHA256 of the DER cert) -> .env, always matching the cert on
    # disk.  Same hex `sha256sum` produces (what prepare-install-iso expects).
    # '|| ASVC_FP=""' keeps a failed pipeline (e.g. a corrupt cert) from
    # aborting the script under 'set -e' — the guard below handles the empty case.
    ASVC_FP="$(openssl x509 -in "${ASVC_CERT_DIR}/answer-service.crt" -outform der 2>/dev/null \
        | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')" || ASVC_FP=""
    if [[ -n "$ASVC_FP" ]]; then
        if grep -qE '^ANSWER_CERT_FINGERPRINT=' "$ENV_FILE"; then
            set_env_var ANSWER_CERT_FINGERPRINT "$ASVC_FP"
        else
            printf '\nANSWER_CERT_FINGERPRINT=%s\n' "$ASVC_FP" >> "$ENV_FILE"
        fi
        echo "    ANSWER_CERT_FINGERPRINT set in .env (${ASVC_FP:0:16}…)"
    fi

    # (3) Root password hash for installed bare-metal nodes.  Generate a strong
    # random one if absent (printed once below); replace the file to change it.
    # Only write the file when hashing succeeds, so a failure never leaves a
    # 0-byte hash that the '-s' guard would then treat as "absent" forever.
    ROOT_HASH_FILE="${SECRETS_HOST_DIR}/root_password_hash"
    if [[ -s "$ROOT_HASH_FILE" ]]; then
        echo "    root password hash present (secrets/root_password_hash) — leaving it untouched."
    else
        ASVC_ROOT_PW="$(generate_alphanum 20)"
        ASVC_ROOT_HASH="$(sha512_crypt "$ASVC_ROOT_PW")"
        if [[ -n "$ASVC_ROOT_HASH" ]]; then
            printf '%s\n' "$ASVC_ROOT_HASH" > "$ROOT_HASH_FILE"
            echo "    Generated a root password for INSTALLED NODES (hash in secrets/root_password_hash):"
            echo "      root password: ${ASVC_ROOT_PW}   <- save this; replace the hash file to change it"
        else
            echo "    WARNING: could not generate the node root password hash (openssl -6 unavailable)."
            echo "             Create it manually, e.g.:  openssl passwd -6 > secrets/root_password_hash"
        fi
    fi
    # The container mounts these two files (not all of ./secrets).  A
    # missing bind source would become an empty directory, so make sure
    # both exist: an empty hash file reads as "not provisioned" (and is
    # regenerated on the next run); root_ssh_keys is used only when
    # ANSWER_ROOT_SSH_KEYS_FILE=/secrets/root_ssh_keys.
    for f in "$ROOT_HASH_FILE" "${SECRETS_HOST_DIR}/root_ssh_keys"; do
        [[ -d "$f" ]] && { rmdir "$f" 2>/dev/null || true; }
        [[ -e "$f" ]] || (umask 077; : > "$f")
    done
    # Older layouts mounted all of ./secrets, so the keys file could be any
    # path under /secrets.  Only /secrets/root_ssh_keys is mounted now, and
    # the answer service skips an unreadable file without an error.
    ASVC_KEYS_PATH="$(env_value ANSWER_ROOT_SSH_KEYS_FILE)"
    if [[ -n "$ASVC_KEYS_PATH" && "$ASVC_KEYS_PATH" != /secrets/root_ssh_keys ]]; then
        echo "    WARNING: ANSWER_ROOT_SSH_KEYS_FILE=${ASVC_KEYS_PATH} is not mounted any more, so new"
        echo "             nodes would get no root SSH keys.  Move the file to secrets/root_ssh_keys"
        echo "             and set ANSWER_ROOT_SSH_KEYS_FILE=/secrets/root_ssh_keys."
        MIGRATION_NOTES+=("WARNING: ANSWER_ROOT_SSH_KEYS_FILE must be /secrets/root_ssh_keys (file: secrets/root_ssh_keys).")
    fi

    # Ownership: a non-root answer-service container in the stack GID can read
    # the key/hash (640) while the host user keeps edit access — like ./secrets.
    docker run --rm \
        -v "${ASVC_CERT_DIR}:/tls" \
        -v "${SECRETS_HOST_DIR}:/secrets" \
        "$HELPER_IMAGE" sh -c "
            chown -R ${EUID:-$(id -u)}:${NAUTOBOT_GID} /tls
            chmod 750 /tls
            [ -f /tls/answer-service.crt ] && chmod 644 /tls/answer-service.crt
            [ -f /tls/answer-service.key ] && chmod 640 /tls/answer-service.key
            for f in /secrets/root_password_hash /secrets/root_ssh_keys; do
                if [ -f \$f ]; then
                    chown ${EUID:-$(id -u)}:${NAUTOBOT_GID} \$f
                    chmod 640 \$f
                fi
            done
            true
        "

    # (4) ANSWER_PUBLIC_URL — derive a default from the host's primary IP,
    # exactly like FIRMWARE_BASE_URL does (routing table, never DNS).  Only
    # when empty: a value the operator set (multi-homed host, DNS name, or a
    # mgmt VLAN the nodes live on) is never touched.  NOTE: this URL gets
    # baked into prepared installer media, so a DHCP-ish host IP is a hazard —
    # the printed line says how to override.
    if [[ -z "$(env_value ANSWER_PUBLIC_URL)" ]]; then
        if [[ -n "$PRIMARY_IP" ]]; then
            ASVC_PORT="$(env_value ANSWER_PORT)"
            ASVC_URL="https://${PRIMARY_IP}:${ASVC_PORT:-8800}"
            if grep -qE '^ANSWER_PUBLIC_URL=' "$ENV_FILE"; then
                set_env_var ANSWER_PUBLIC_URL "$ASVC_URL"
            else
                printf '\nANSWER_PUBLIC_URL=%s\n' "$ASVC_URL" >> "$ENV_FILE"
            fi
            echo "    ANSWER_PUBLIC_URL auto-detected: ${ASVC_URL}"
            echo "      (host primary IP — override in .env for multi-homed hosts or a DNS"
            echo "       name; it is baked into prepared installer media, so prefer a"
            echo "       stable address)"
        else
            echo "    ACTION NEEDED: set ANSWER_PUBLIC_URL in .env (e.g. https://<host-ip>:8800)"
            echo "                   — could not detect the host's primary IP."
        fi
    fi

    # (5) ANSWER_NAUTOBOT_TOKEN — on the lab tier, default to the superuser
    # API token setup.sh already generated (it's in the same .env, so this
    # copies a value the operator can already see — no new exposure).  The
    # value is written visibly so swapping in a scoped service-account token
    # later is a one-line edit.  Non-lab tiers get no automatic admin token:
    # least-privilege is worth the manual step there.
    if [[ -z "$(env_value ANSWER_NAUTOBOT_TOKEN)" ]]; then
        ASVC_TIER="$(env_value NAUTOBOT_ENV)"
        ASVC_SU_TOKEN="$(env_value NAUTOBOT_SUPERUSER_API_TOKEN)"
        if [[ "${ASVC_TIER:-lab}" == "lab" && -n "$ASVC_SU_TOKEN" ]]; then
            if grep -qE '^ANSWER_NAUTOBOT_TOKEN=' "$ENV_FILE"; then
                set_env_var ANSWER_NAUTOBOT_TOKEN "$ASVC_SU_TOKEN"
            else
                printf '\nANSWER_NAUTOBOT_TOKEN=%s\n' "$ASVC_SU_TOKEN" >> "$ENV_FILE"
            fi
            echo "    ANSWER_NAUTOBOT_TOKEN defaulted to the superuser API token (lab tier)."
            echo "      For staging/production, replace it with a scoped service-account token."
        else
            echo "    ACTION NEEDED: set ANSWER_NAUTOBOT_TOKEN in .env (a Nautobot API token"
            echo "                   — not auto-filled on the '${ASVC_TIER:-lab}' tier)."
        fi
    fi

    # (6) Media forge (--enable-forge / --disable-forge).  Opt-in per run:
    # forge OFF is the correct posture everywhere except the lab/build
    # instance that prepares installer media.  Idempotent, and an existing
    # admin token is NEVER rotated here (a running container and the
    # Nautobot-side secret file hold copies) — delete the .env value and the
    # secrets file to force a new one.
    if [[ "$FORGE" == "on" ]]; then
        echo ""
        echo "  Media forge (--enable-forge):"
        if [[ ",${NEW_PROFILES}," != *,firmware,* ]]; then
            echo "    WARNING: the firmware profile is not enabled — the forge publishes"
            echo "             into the firmware server's volume.  Pair with --with-firmware."
        fi
        FORGE_TOKEN="$(env_value ANSWER_ADMIN_TOKEN)"
        if [[ -z "$FORGE_TOKEN" ]]; then
            FORGE_TOKEN="$(generate_alphanum 48)"
            echo "    Generated a new ANSWER_ADMIN_TOKEN."
        else
            echo "    ANSWER_ADMIN_TOKEN present — reusing (never rotated automatically)."
        fi
        if grep -qE '^ANSWER_ADMIN_ENABLED=' "$ENV_FILE"; then
            set_env_var ANSWER_ADMIN_ENABLED true
        else
            printf '\nANSWER_ADMIN_ENABLED=true\n' >> "$ENV_FILE"
        fi
        if grep -qE '^ANSWER_ADMIN_TOKEN=' "$ENV_FILE"; then
            set_env_var ANSWER_ADMIN_TOKEN "$FORGE_TOKEN"
        else
            printf 'ANSWER_ADMIN_TOKEN=%s\n' "$FORGE_TOKEN" >> "$ENV_FILE"
        fi
        # Publish dir: the writable firmware-volume mount inside the container.
        if [[ -z "$(env_value ANSWER_FIRMWARE_PUBLISH_DIR)" ]]; then
            if grep -qE '^ANSWER_FIRMWARE_PUBLISH_DIR=' "$ENV_FILE"; then
                set_env_var ANSWER_FIRMWARE_PUBLISH_DIR /firmware-publish
            else
                printf 'ANSWER_FIRMWARE_PUBLISH_DIR=/firmware-publish\n' >> "$ENV_FILE"
            fi
            echo "    ANSWER_FIRMWARE_PUBLISH_DIR=/firmware-publish (firmware volume mount)."
        fi
        # Device-facing base for registered download_urls — reuse the firmware
        # server's derived plain-HTTP base (XCC1 needs plain HTTP) when unset.
        if [[ -z "$(env_value ANSWER_FIRMWARE_BASE_URL)" ]]; then
            FORGE_BASE="$(env_value FIRMWARE_BASE_URL)"
            if [[ -n "$FORGE_BASE" ]]; then
                if grep -qE '^ANSWER_FIRMWARE_BASE_URL=' "$ENV_FILE"; then
                    set_env_var ANSWER_FIRMWARE_BASE_URL "$FORGE_BASE"
                else
                    printf 'ANSWER_FIRMWARE_BASE_URL=%s\n' "$FORGE_BASE" >> "$ENV_FILE"
                fi
                echo "    ANSWER_FIRMWARE_BASE_URL defaulted from FIRMWARE_BASE_URL: ${FORGE_BASE}"
            else
                echo "    ACTION NEEDED: set ANSWER_FIRMWARE_BASE_URL in .env (device-facing"
                echo "                   plain-HTTP base, e.g. http://<host-ip>/images) — the"
                echo "                   firmware profile's FIRMWARE_BASE_URL is empty."
            fi
        fi
        # The SAME bearer as a text-file secret: the PrepareInstallerMedia job
        # authenticates through the bootstrap-created Secret record that reads
        # this file.  No trailing newline (the provider serves bytes as-is).
        FORGE_SECRET_FILE="${SECRETS_HOST_DIR}/answer_service_admin_token"
        if [[ -s "$FORGE_SECRET_FILE" && "$(cat "$FORGE_SECRET_FILE")" == "$FORGE_TOKEN" ]]; then
            echo "    secrets/answer_service_admin_token in sync."
        else
            printf '%s' "$FORGE_TOKEN" > "$FORGE_SECRET_FILE"
            docker run --rm -v "${SECRETS_HOST_DIR}:/secrets" "$HELPER_IMAGE" sh -c "
                chown ${EUID:-$(id -u)}:${NAUTOBOT_GID} /secrets/answer_service_admin_token
                chmod 640 /secrets/answer_service_admin_token
                true
            "
            echo "    secrets/answer_service_admin_token written."
        fi
        echo "    Forge ON.  Apply: docker compose --profile answer-service up -d"
        echo "      then re-run 'Bootstrap NFV Data Model' and run 'Prepare Installer Media (Media Forge)'."
    elif [[ "$FORGE" == "off" ]]; then
        if grep -qE '^ANSWER_ADMIN_ENABLED=' "$ENV_FILE"; then
            set_env_var ANSWER_ADMIN_ENABLED false
        else
            printf '\nANSWER_ADMIN_ENABLED=false\n' >> "$ENV_FILE"
        fi
        echo ""
        echo "  Media forge disabled (ANSWER_ADMIN_ENABLED=false; the admin token and"
        echo "    secrets file are kept — remove them manually if you want them gone)."
        echo "    Apply with: docker compose up -d"
    fi
fi

# ---------------------------------------------------------------------------
# NFV secrets entry (--nfv-secrets): prompt through the standard secret
# VALUES (the RECORDS are created by the nautobot-proxmox bootstrap job).
# Existing files are skipped; empty input skips one.  Hidden input on a TTY;
# non-interactive stdin is consumed line-by-line in the printed order.
# ---------------------------------------------------------------------------
if [[ "$NFV_SECRETS" == "on" ]]; then
    echo ""
    echo "  NFV secret values (--nfv-secrets)  [empty = skip; existing files skipped]:"
    for sname in jumphost_console_password xcc_username xcc_password \
                 host_ssh_username host_ssh_password \
                 proxmox_token_id proxmox_token_secret \
                 pa_admin_password pa_authcode \
                 scm_registration_pin_id scm_registration_pin_value \
                 ad_bind_password snmp_community; do
        if [[ -s "${SECRETS_HOST_DIR}/${sname}" ]]; then
            echo "    ${sname}: present — skipped."
            continue
        fi
        printf '    %s: ' "$sname"
        if [[ -t 0 ]]; then
            read -rs sval; echo ""
        else
            read -r sval || sval=""
        fi
        if [[ -n "$sval" ]]; then
            printf '%s' "$sval" | "${SCRIPT_DIR}/add-secret.sh" "$sname" >/dev/null
            echo "      stored (secrets/${sname})."
        else
            echo "      skipped."
        fi
        sval=""
    done
fi

echo "  Done."

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo ""
echo "Volume status:"
echo ""

docker run --rm \
    -v "${MEDIA_VOLUME}:/media" \
    -v "${GIT_VOLUME}:/git" \
    -v "${JOBS_HOST_DIR}:/jobs" \
    -v "${SECRETS_HOST_DIR}:/secrets" \
    "$HELPER_IMAGE" sh -c "
        echo '  ${MEDIA_VOLUME}  owner='\$(stat -c '%u:%g' /media);
        for d in /media/*/; do
            echo '    '\$(basename \$d)'/  owner='\$(stat -c '%u:%g' \$d);
        done;
        echo '  ${GIT_VOLUME}  owner='\$(stat -c '%u:%g' /git);
        echo '  ./jobs (bind mount)  owner='\$(stat -c '%u:%g' /jobs);
        echo '  ./secrets (bind mount)  owner='\$(stat -c '%u:%g' /secrets);
    "

# ---------------------------------------------------------------------------
# Verify bind-mounted files are readable by the container user
# ---------------------------------------------------------------------------

echo ""
echo "[7/7] Verifying container access to bind-mounted files..."

# docker-compose.yml bind-mounts ./nautobot_config.py into every Nautobot
# container, and those containers run as UID ${NAUTOBOT_UID}, not root.
# Bind mounts pass host ownership and permissions through verbatim, so a
# config file that is not world-readable (e.g. the repo was cloned as root
# with a restrictive umask) crashes every container at startup with:
#   PermissionError: [Errno 13] Permission denied: '/opt/nautobot/nautobot_config.py'
# Test readability AS the container UID from inside a container — that is
# the ground truth, and it also behaves correctly on macOS/Docker Desktop,
# where file sharing virtualizes ownership.  If unreadable, repair via a
# helper container (same no-sudo pattern as the volume chown above).
CONFIG_HOST_FILE="${SCRIPT_DIR}/nautobot_config.py"

# (check_bind_file_readable: defined with the certificate helpers above.)
if check_bind_file_readable "$CONFIG_HOST_FILE"; then
    echo "  nautobot_config.py — readable by container user (UID ${NAUTOBOT_UID})"
else
    echo "  nautobot_config.py — NOT readable by container user (UID ${NAUTOBOT_UID})"
    echo "  Repairing: adding world-read (chmod o+r) via helper container..."
    docker run --rm -v "${CONFIG_HOST_FILE}:/check" "$HELPER_IMAGE" chmod o+r /check || true
    if check_bind_file_readable "$CONFIG_HOST_FILE"; then
        echo "  Repaired — nautobot_config.py is now readable."
    else
        echo "  FAIL: nautobot_config.py is still not readable as UID ${NAUTOBOT_UID}." >&2
        echo "" >&2
        echo "  Current state:  $(ls -l "$CONFIG_HOST_FILE")" >&2
        echo "  Without this the nautobot, celery_worker, and celery_beat" >&2
        echo "  containers will crash-loop with:" >&2
        echo "    PermissionError: [Errno 13] Permission denied: '/opt/nautobot/nautobot_config.py'" >&2
        echo "" >&2
        echo "  Fix manually and re-run:" >&2
        echo "    sudo chmod 644 '${CONFIG_HOST_FILE}'" >&2
        echo "  On SELinux-enforcing hosts you may also need:" >&2
        echo "    sudo chcon -t container_file_t '${CONFIG_HOST_FILE}'" >&2
        exit 1
    fi
fi

# docker-compose.yml also bind-mounts ./templates (the SSO-first login page).
# Not fatal if unreadable: nautobot_config.py then leaves it off the template
# path and Nautobot shows its stock login page, with no error anywhere.  So
# repair it the same way, and only warn if that fails.
TEMPLATES_HOST_DIR="${SCRIPT_DIR}/templates"
if [[ -d "$TEMPLATES_HOST_DIR" ]]; then
    if check_bind_dir_file_readable "$TEMPLATES_HOST_DIR" sso/login.html; then
        echo "  templates/ — readable by container user (UID ${NAUTOBOT_UID})"
    else
        echo "  templates/ — NOT readable by container user (UID ${NAUTOBOT_UID})"
        echo "  Repairing: adding world-read (chmod -R o+rX) via helper container..."
        docker run --rm -v "${TEMPLATES_HOST_DIR}:/check" "$HELPER_IMAGE" chmod -R o+rX /check || true
        if check_bind_dir_file_readable "$TEMPLATES_HOST_DIR" sso/login.html; then
            echo "  Repaired — templates/ is now readable."
            # Read once at startup, and 'up -d' leaves an unchanged container
            # running: say so again at the end, below any build output.
            MIGRATION_NOTES+=("templates/ was not readable by Nautobot; now repaired.  With SSO on, apply it with 'docker compose restart nautobot'.")
        else
            echo "  WARNING: templates/sso/login.html is still not readable as UID ${NAUTOBOT_UID}." >&2
            echo "           Nautobot still works; with SSO on it shows its stock login page" >&2
            echo "           instead of the SSO-first one.  Fix manually:" >&2
            echo "             sudo chmod -R o+rX '${TEMPLATES_HOST_DIR}'" >&2
            echo "           On SELinux-enforcing hosts you may also need:" >&2
            echo "             sudo chcon -Rt container_file_t '${TEMPLATES_HOST_DIR}'" >&2
        fi
    fi
fi

# The same for the composer's own Jobs: if Nautobot can't read them, they are
# just missing.
for JOBS_DIR in firmware/jobs tacacs/jobs; do
    if [[ -d "${SCRIPT_DIR}/${JOBS_DIR}" ]] && ! check_bind_dir_file_readable "${SCRIPT_DIR}/${JOBS_DIR}" __init__.py; then
        echo "  ${JOBS_DIR}/ — NOT readable by container user (UID ${NAUTOBOT_UID})"
        echo "  Repairing: adding world-read (chmod -R o+rX) via helper container..."
        docker run --rm -v "${SCRIPT_DIR}/${JOBS_DIR}:/check" "$HELPER_IMAGE" chmod -R o+rX /check || true
        if check_bind_dir_file_readable "${SCRIPT_DIR}/${JOBS_DIR}" __init__.py; then
            echo "  Repaired — ${JOBS_DIR}/ is now readable."
            MIGRATION_NOTES+=("${JOBS_DIR}/ was not readable by Nautobot; now repaired.  Apply it with 'docker compose restart nautobot celery_worker celery_beat'.")
        else
            echo "  WARNING: ${JOBS_DIR}/ is still not readable as UID ${NAUTOBOT_UID}, so its" >&2
            echo "           Jobs will be missing in Nautobot.  Fix manually:" >&2
            echo "             sudo chmod -R o+rX '${SCRIPT_DIR}/${JOBS_DIR}'" >&2
        fi
    fi
done

echo ""
echo "Setup complete."

# ---------------------------------------------------------------------------
# Optional build / start / wait phases
# ---------------------------------------------------------------------------

if [[ "$DO_BUILD" == true ]]; then
    echo ""
    # --pull refreshes the base images.  With SSO on, a floating train cached
    # locally (e.g. an old 2.4) can predate the release SSO needs, and
    # Nautobot would then refuse to start; an upgrade needs the new release.
    PULL_FLAG=""
    PULL_WHY=""
    if [[ "$UPGRADE" == true ]]; then
        PULL_FLAG="--pull"
        PULL_WHY="fresh base images for the upgrade"
        echo "Pulling the PostgreSQL and Valkey patch images (docker compose pull db redis)..."
        run_compose pull db redis
        echo ""
    elif [[ "$(tag_train "$NAUTOBOT_IMAGE_TAG")" != "$(tag_train "$ENV_PIN")" ]]; then
        # Another train (-v): build on its current release, not a cached
        # one.  The same train keeps the cached base, so only --upgrade,
        # with its backup, moves a stack to a newer patch release.
        PULL_FLAG="--pull"
        PULL_WHY="new version"
    elif [[ -n "$SSO_BACKEND" ]]; then
        # SSO needs a minimum release: refresh only a cached base below it.
        cached="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' \
            "networktocode/nautobot:${NAUTOBOT_IMAGE_TAG}" 2>/dev/null || true)"
        cached="${cached#v}"
        if [[ -n "$cached" ]] && ! sso_version_supported "$cached"; then
            PULL_FLAG="--pull"
            PULL_WHY="the cached ${cached} is below what SSO needs"
        fi
    fi
    if [[ -z "$PULL_FLAG" && -n "$ENV_PIN" ]]; then
        echo "  (Building on the cached base image; './setup.sh --upgrade' moves to the"
        echo "   latest patch release, with a backup.)"
    fi
    # The answer service is PULLED at its pin (docker-compose.yml: image +
    # pull_policy missing); its build section is only the registry-unreachable
    # fallback.  A bare `compose build` would build it from the git tag and
    # tag the result with the pinned image name — after which a plain `pull`
    # skips it as already present and the host runs a local build believing
    # it is on the published image.  So build every OTHER service and let
    # `up -d` pull the pin.  A local ANSWER_SERVICE_BUILD_CONTEXT means the
    # service is being developed here: then it is built like the rest.
    if [[ ",${NEW_PROFILES}," == *,answer-service,* && -z "$(env_value ANSWER_SERVICE_BUILD_CONTEXT)" ]]; then
        echo "Building the stack's images (docker compose build; the answer service is"
        echo "  pulled at its pin by 'docker compose up -d', not built)..."
        BUILD_SERVICES=()
        while IFS= read -r svc; do
            [[ -z "$svc" || "$svc" == "answer-service" ]] && continue
            BUILD_SERVICES+=( "$svc" )
        done < <(run_compose config --services)
        if [[ ${#BUILD_SERVICES[@]} -gt 0 ]]; then
            run_compose build ${PULL_FLAG} "${BUILD_SERVICES[@]}"
        fi
    else
        echo "Building the Nautobot image (docker compose build${PULL_FLAG:+ ${PULL_FLAG} — ${PULL_WHY}})..."
        run_compose build ${PULL_FLAG}
    fi
fi

if [[ "$DO_START" == true ]]; then
    echo ""
    if [[ "$UPGRADE" == true ]]; then
        # The new image must carry the target release before anything is
        # stopped (Docker Hub's floating tag can lag a new patch).
        if [[ -n "$UP_NB_REF" ]]; then
            UP_BUILT="$(docker run --rm --network none --entrypoint nautobot-server "$UP_NB_REF" version 2>/dev/null \
                | sed -n 's/^Nautobot version:[[:space:]]*//p' | head -1 || true)"
            UP_BUILT="${UP_BUILT%%[!0-9.]*}"
            if [[ -n "$UP_BUILT" && "$UP_BUILT" != "$UP_TO" ]]; then
                echo "ERROR: the new image carries Nautobot ${UP_BUILT}, not ${UP_TO}." >&2
                if [[ "$PIN_TAG" != *.*.*-py* ]]; then
                    echo "       Docker Hub's floating ${UP_TRAIN} tag may not point at ${UP_TO} yet;" >&2
                    echo "       './setup.sh --upgrade=${UP_TO}' pins the exact release." >&2
                fi
                exit 1
            fi
        fi
        # Stop the app containers, then back up the quiet database: the
        # backup is the exact state the new version migrates from.
        echo "Stopping Nautobot and the Celery workers (docker compose stop)..."
        UP_APPS_STOPPED=true
        run_compose stop nautobot celery_worker celery_beat
        echo ""
        if [[ "$SKIP_BACKUP" == all ]]; then
            echo "Making no backup (--skip-backup)."
        else
            UP_BACKUP_TYPE=all
            if [[ "$SKIP_BACKUP" == media ]]; then UP_BACKUP_TYPE=db; fi
            echo "Backing up before the upgrade (./backup.sh -t ${UP_BACKUP_TYPE})..."
            UP_BACKUP_LOG="$(mktemp)"
            # NAUTOBOT_VER names the files: backup.sh cannot ask the stopped container.
            if ! NAUTOBOT_VER="$UP_FROM" "${SCRIPT_DIR}/backup.sh" -t "$UP_BACKUP_TYPE" 2>&1 | tee "$UP_BACKUP_LOG"; then
                rm -f "$UP_BACKUP_LOG"
                echo "ERROR: the backup failed, so the upgrade stops here." >&2
                if [[ -z "$SKIP_BACKUP" ]]; then
                    echo "       If only the media files failed, run the same command with" >&2
                    echo "       --skip-backup=media added, to go on without them." >&2
                fi
                exit 1
            fi
            UP_DB_BACKUP="$(sed -n 's/^  Created: \(.*nautobot_db_[^/]*\.sql\.gz\) (.*)$/\1/p' "$UP_BACKUP_LOG" | tail -1)"
            UP_MEDIA_BACKUP="$(sed -n 's/^  Created: \(.*nautobot_media_[^/]*\.tar\.gz\) (.*)$/\1/p' "$UP_BACKUP_LOG" | tail -1)"
            rm -f "$UP_BACKUP_LOG"
            if [[ -z "$UP_DB_BACKUP" || ( -z "$UP_MEDIA_BACKUP" && "$SKIP_BACKUP" != media ) ]]; then
                echo "ERROR: backup.sh did not report every file it should make, so the" >&2
                echo "       upgrade stops here." >&2
                exit 1
            fi
        fi
        # Migrations run in each Nautobot container's entrypoint
        # (post_upgrade).  Start Nautobot alone so they run once, with no
        # old-version worker running against the new schema meanwhile.
        echo ""
        echo "Starting Nautobot ${UP_TO} alone (it runs the database migrations; db and"
        echo "  redis are recreated on their new images)..."
        UP_PHASE=migrating
        run_compose up -d nautobot
    else
        echo "Starting the stack (docker compose up -d)..."
        run_compose up -d
    fi
fi

if [[ "$DO_WAIT" == true ]]; then
    echo ""
    echo "Waiting for the nautobot container to report healthy..."
    echo "  (15-minute timeout — first-boot migrations can be slow)"

    # Poll Docker's healthcheck status.  This works whether the user
    # specified `container_name: nautobot` (current default) or relies
    # on Compose's auto-naming.  We resolve the container by service
    # name through Compose, then ask Docker for its current health.
    deadline=$(($(date +%s) + 900))
    last_status=""
    while true; do
        cid="$(run_compose ps -q nautobot 2>/dev/null || true)"
        if [[ -z "$cid" ]]; then
            echo "  ERROR: nautobot container not found — did 'compose up -d' succeed?" >&2
            exit 1
        fi

        status="$(docker inspect --format='{{.State.Health.Status}}' "$cid" 2>/dev/null || echo unknown)"
        if [[ "$status" != "$last_status" ]]; then
            # Newline before the first status, then carriage return for updates.
            [[ -n "$last_status" ]] && echo
            printf '  status: %s' "$status"
            last_status="$status"
        else
            printf '.'
        fi

        case "$status" in
            healthy)
                echo
                echo "  nautobot is healthy."
                break
                ;;
            unhealthy)
                echo
                echo "  ERROR: nautobot reported unhealthy.  Recent logs:" >&2
                run_compose logs --tail 50 nautobot >&2
                exit 1
                ;;
        esac

        if [[ $(date +%s) -ge $deadline ]]; then
            echo
            echo "  ERROR: timed out after 15 minutes.  Recent logs:" >&2
            run_compose logs --tail 50 nautobot >&2
            exit 1
        fi
        sleep 5
    done
fi

if [[ "$UPGRADE" == true ]]; then
    echo ""
    echo "Starting the rest of the stack (docker compose up -d)..."
    run_compose up -d
    UP_NOW="$(running_nautobot_version)"
    UP_DOWN=()
    for c in nautobot-celery-worker nautobot-celery-beat; do
        docker inspect --format '{{.State.Running}}' "$c" 2>/dev/null | grep -q true || UP_DOWN+=( "$c" )
    done
    echo ""
    if [[ "$UP_NOW" == "$UP_FROM" && "$UP_NOW" != "$UP_TO" ]]; then
        # The build got the old release (Docker Hub's floating tag lags the
        # new patch): nothing was migrated, nothing to roll back.
        UP_PHASE=done
        echo "WARNING: Nautobot still reports ${UP_FROM}, not ${UP_TO}: the build received the" >&2
        echo "         old release.  The stack is running ${UP_FROM}; nothing needs rolling back." >&2
        if [[ "$PIN_TAG" != *.*.*-py* ]]; then
            echo "         Docker Hub's floating ${UP_TRAIN} tag may not point at ${UP_TO} yet;" >&2
            echo "         './setup.sh --upgrade=${UP_TO}' pins the exact release." >&2
        fi
        exit 1
    fi
    if [[ "$UP_NOW" != "$UP_TO" ]]; then
        echo "ERROR: Nautobot reports '${UP_NOW:-unknown}', not ${UP_TO}." >&2
        exit 1
    fi
    if [[ ${#UP_DOWN[@]} -gt 0 ]]; then
        echo "ERROR: Nautobot ${UP_TO} is up, but not running: ${UP_DOWN[*]}" >&2
        echo "       Check: docker compose logs --tail 100 celery_worker celery_beat" >&2
        exit 1
    fi
    UP_PHASE=done
    echo "Upgrade complete: Nautobot ${UP_FROM} -> ${UP_TO}."
    echo "  Backups: ${UP_DB_BACKUP:-none (--skip-backup)}"
    if [[ -n "$UP_MEDIA_BACKUP" ]]; then echo "           ${UP_MEDIA_BACKUP}"; fi
    print_rollback
    echo "  Once you are happy with ${UP_TO}, free the old images:"
    if [[ ${#UP_IMAGE_REFS[@]} -gt 0 ]]; then
        for r in "${UP_IMAGE_REFS[@]}"; do
            echo "    docker image rm ${r%%=*}"
        done
    fi
    echo "  Backups are not pruned automatically: clear old ones from ./backups/ yourself."
fi

# ---------------------------------------------------------------------------
# NFV jobs bring-up (--with-nfv-jobs): the API half of the nautobot-proxmox
# getting-started §1 — register the Git Repository (matched by remote URL so
# an existing record under any name is reused), sync, enable the repo's
# jobs, run the bootstrap job.  Requires a HEALTHY stack; degrades to
# printed instructions otherwise.  Idempotent throughout.
# ---------------------------------------------------------------------------
if [[ "$NFV_JOBS" == "on" ]]; then
    echo ""
    echo "  NFV jobs bring-up (--with-nfv-jobs):"
    if ! docker compose exec -T nautobot curl -sf http://localhost:8080/health/ >/dev/null 2>&1; then
        echo "    Stack not healthy — skipped.  Bring it up first, then re-run:"
        echo "      ./setup.sh --with-nfv-jobs        (or pair with --start --wait)"
    elif [[ -z "$(env_value NAUTOBOT_SUPERUSER_API_TOKEN)" ]]; then
        echo "    Skipped: NAUTOBOT_SUPERUSER_API_TOKEN is empty in .env."
    else
        NFV_NB_VER="$(env_value NAUTOBOT_VERSION)"
        if [[ -n "$NFV_NB_VER" && "$NFV_NB_VER" != 2.4* && "$NFV_NB_VER" != 3* ]]; then
            echo "    WARNING: this stack is Nautobot ${NFV_NB_VER} — the nautobot-proxmox"
            echo "             jobs are validated on 2.4 and 3.x (that repo's Requirements)."
            echo "             Proceeding, but expect failures on other versions."
        fi
        NFV_TOKEN="$(env_value NAUTOBOT_SUPERUSER_API_TOKEN)" \
        NFV_REPO_URL="$(env_value NFV_JOBS_REPO_URL)" \
        NFV_REPO_BRANCH="$(env_value NFV_JOBS_REPO_BRANCH)" \
        python3 - <<'NFVPY' || echo "    ACTION NEEDED: bring-up incomplete — see messages above."
import json, os, ssl, sys, time, urllib.error, urllib.request

CTX = ssl._create_unverified_context()
TOKEN = os.environ["NFV_TOKEN"]
REPO_URL = os.environ.get("NFV_REPO_URL") or "https://github.com/bforejt/nautobot-proxmox.git"
BRANCH = os.environ.get("NFV_REPO_BRANCH") or "main"
BASE = "https://localhost/api"
# --wait only covers the web container.  When `up -d` has just (re)created
# the Celery worker, it needs ~30-60 s more to register, and until then
# Nautobot answers every enqueue (sync, job run) with 503 "No celery workers
# running".  Retry that for this long before refusing.
WORKER_WAIT = 300

def detail_of(err):
    try:
        d = json.loads(err.read() or b"{}")
        return str(d.get("detail", d) if isinstance(d, dict) else d)[:200]
    except Exception:
        return ""

# Fail closed with a named refusal, not a traceback, on any API error.  The
# token is only ever in the request headers, never in what is printed.
def refuse(exc_type, exc, tb):
    if isinstance(exc, urllib.error.HTTPError):
        print(f"    REFUSED (Nautobot API error): {getattr(exc, 'nb_call', exc.url)} "
              f"-> HTTP {exc.code} {exc.reason}. {detail_of(exc)}".rstrip())
    elif isinstance(exc, urllib.error.URLError):
        print(f"    REFUSED (Nautobot API unreachable): {BASE} — {exc.reason}")
    else:
        sys.__excepthook__(exc_type, exc, tb)
sys.excepthook = refuse

def nb(method, path, data=None):
    req = urllib.request.Request(
        BASE + path,
        data=json.dumps(data).encode() if data is not None else None,
        headers={"Authorization": f"Token {TOKEN}", "Content-Type": "application/json"},
        method=method)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=30) as r:
            return json.loads(r.read()) if r.status != 204 else {}
    except urllib.error.HTTPError as e:
        e.nb_call = f"{method} {path}"
        raise

def enqueue(method, path, data, what):
    """POST that queues Celery work, retried while no worker is registered."""
    deadline = time.time() + WORKER_WAIT
    waiting = False
    while True:
        try:
            return nb(method, path, data)
        except urllib.error.HTTPError as e:
            if e.code != 503:
                raise
            if time.time() >= deadline:
                print(f"    REFUSED (no Celery worker): Nautobot still answers 503 to the {what} "
                      f"request after {WORKER_WAIT} s. {detail_of(e)}".rstrip())
                print("      Check:  docker compose ps celery_worker")
                print("              docker compose logs --tail 100 celery_worker")
                print("      Re-run './setup.sh --with-nfv-jobs' once it is healthy.")
                sys.exit(1)
            if not waiting:
                print(f"    waiting for a Celery worker (up to {WORKER_WAIT} s) — "
                      "Nautobot answered 503, the worker is still starting...", flush=True)
                waiting = True
            time.sleep(5)

def status_of(result_id):
    d = nb("GET", f"/extras/job-results/{result_id}/")
    st = d["status"]
    return st["value"] if isinstance(st, dict) else st

def wait_result(result_id, what, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        st = status_of(result_id)
        if st in ("SUCCESS", "FAILURE", "ERRORED"):
            return st
        time.sleep(5)
    return "TIMEOUT"

# 1. Git repository — match by remote URL (any record name), else create.
repos = nb("GET", "/extras/git-repositories/?limit=100")["results"]
repo = next((r for r in repos
             if r["remote_url"].rstrip("/").removesuffix(".git")
             == REPO_URL.rstrip("/").removesuffix(".git")), None)
if repo:
    print(f"    repo: reusing {repo['name']!r} ({repo['remote_url']}, branch {repo['branch']})")
else:
    repo = nb("POST", "/extras/git-repositories/", {
        "name": "nautobot-proxmox", "remote_url": REPO_URL,
        "branch": BRANCH, "provided_contents": ["extras.job"]})
    print(f"    repo: created {repo['name']!r} (branch {BRANCH})")

# 2. Sync.
sync = enqueue("POST", f"/extras/git-repositories/{repo['id']}/sync/", None, "repo sync")
st = wait_result(sync["job_result"]["id"], "sync", 180)
print(f"    sync: {st}")
if st != "SUCCESS":
    sys.exit(1)

# 3. Enable the repo's jobs (module names live under the repo slug).
slug = repo.get("slug") or nb("GET", f"/extras/git-repositories/{repo['id']}/").get("slug", "")
jobs = nb("GET", "/extras/jobs/?limit=300")["results"]
mine = [j for j in jobs if j.get("module_name", "").startswith(f"{slug}.")
        and j.get("installed", True)]  # skip stale records of removed jobs
enabled = 0
for j in mine:
    if not j.get("enabled"):
        nb("PATCH", f"/extras/jobs/{j['id']}/", {"enabled": True})
        enabled += 1
print(f"    jobs: {len(mine)} from this repo, {enabled} newly enabled")
if not mine:
    print("    WARNING: no jobs registered from the repo — check the sync log in Nautobot.")
    sys.exit(1)

# 4. Run the bootstrap job.
boot = next((j for j in mine if j.get("name") == "Bootstrap NFV Data Model"), None)
if boot is None:
    print("    WARNING: 'Bootstrap NFV Data Model' not found among the repo's jobs.")
    sys.exit(1)
run = enqueue("POST", f"/extras/jobs/{boot['id']}/run/", {"data": {}}, "bootstrap run")
st = wait_result(run["job_result"]["id"], "bootstrap", 120)
print(f"    bootstrap: {st}")
if st != "SUCCESS":
    sys.exit(1)
print("    NFV jobs bring-up complete — supply secret VALUES (--nfv-secrets /")
print("      add-secret.sh) and create your Devices per the repo's getting-started.")
NFVPY
    fi
fi
# ---------------------------------------------------------------------------
# What this run changed for an existing install
# ---------------------------------------------------------------------------

if [[ -n "$ENV_BACKUP" ]]; then
    if cmp -s "$ENV_FILE" "$ENV_BACKUP"; then
        rm -f "$ENV_BACKUP"
    else
        echo ""
        echo ".env was changed; the previous copy is ${ENV_BACKUP#"${SCRIPT_DIR}/"}"
    fi
fi
if (( ${#MIGRATION_NOTES[@]} > 0 )); then
    echo ""
    echo "Changes for this install (README: Updating this repository on an existing install):"
    for note in "${MIGRATION_NOTES[@]}"; do
        echo "  - ${note}"
    done
fi

# ---------------------------------------------------------------------------
# Final next-steps message
# ---------------------------------------------------------------------------

echo ""
if [[ "$DO_START" == true ]]; then
    echo "Stack is running.  Verify with:"
    echo "  docker compose ps"
    echo "  curl -fsSLk https://localhost/health/"
else
    echo "Next steps:"
    echo "  1. Review .env and adjust NAUTOBOT_ALLOWED_HOSTS for production."
    if [[ ",${NEW_PROFILES}," == *,answer-service,* ]]; then
        echo "  2. Build:    ./setup.sh --build   (a bare 'docker compose build' would also"
        echo "               build the answer service from its tag instead of pulling the pin)"
    else
        echo "  2. Build:    docker compose build"
    fi
    echo "  3. Start:    docker compose up -d"
    echo "  Or rerun:    ./setup.sh --build --start --wait"
fi
echo ""
