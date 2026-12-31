# Nautobot Docker Compose — Network Source of Truth

Production-ready Docker Compose deployment for [Nautobot 3.x](https://docs.nautobot.com/projects/core/en/stable/), the open-source Network Source of Truth and Automation Platform. Supports Nautobot 3.0 through 3.3 and 2.4 via the `setup.sh -v` flag (default: 3.3).

> [!IMPORTANT]
> **`main` has changed a lot since version 1.0. Decide before you pull it:**
>
> - **To keep things as they are, use 1.0** (tag `v1.0.0`): `git fetch --tags && git checkout v1.0.0`. For a new clone, add `--branch v1.0.0`.
> - **To move to `main`, read the changes below first.** We tried to keep it compatible with existing installs, but that is **not guaranteed**. Take a backup (`./backup.sh`, plus a copy of `.env`, `secrets/` and `certs/`, which the 1.0 version does not cover), and try the update in a lab first. The full list and the steps are in [Updating this repository on an existing install](#updating-this-repository-on-an-existing-install).
>
> If you have already run a newer `main`, checking out 1.0 changes only the code, not your `.env`, database or volumes.
>
> **New since 1.0**
>
> - [Entra ID sign-in](#entra-id-sso-optional) (OIDC or SAML) with group sync. Needs Nautobot 2.4.49+ or 3.3.1+.
> - [`setup.sh --upgrade`](#upgrade-nautobot-patch-release) for patch releases, with a backup and rollback steps, and [`setup.sh --cert`](#web-tls-certificate) to install your own web certificate.
> - [`setup.sh --ca`](#organization-ca) to install your organization's root CA. The TACACS+ server checks the domain controllers with it.
> - TACACS+: [manage the devices and their keys in Nautobot](#manage-devices-from-nautobot), with a Job to apply them and one to show the server's logs. [`tacacs/troubleshoot.sh`](#tacacs-every-ad-login-fails-with-no-answer-from-ldap-backend) finds out why AD logins fail, [`TACACS_AD_TLS_ALLOW_SHORT_KEY`](#configure-field) accepts a domain controller's 1024-bit certificate for now, and `./add-secret.sh --tacacs-breakglass` changes the [break-glass password](#break-glass-local-admin).
> - Firmware jobs: [upload from the browser by link](#upload-by-link), and [report on or remove files](#report-and-remove-files).
> - [Backups](#backup--restore) can include `.env`, `secrets/` and the certificates, encrypted: run `./backup.sh --set-passphrase` once. [`clean-media.sh`](#unused-image-files) finds and deletes image files that nothing uses anymore.
> - [Optional apps](#optional-apps) with `setup.sh --with-apps`, including [AWS secrets](#aws-secrets), and [NAPALM drivers](#napalm-drivers) for Palo Alto, MikroTik, Aruba and other vendors.
>
> **Removed since 1.0**
>
> - **File Browser**, the firmware web page on port 8088. Nautobot jobs now upload, list and delete firmware files. If you still want File Browser, stay on 1.0. See [File Browser was removed](#file-browser-was-removed) for what you lose and what to do on an existing install.
>
> **Works differently from 1.0**
>
> - **After the pull:** the first `docker compose up -d` recreates the Nautobot, database and Valkey containers once, plus the firmware and answer service ones if you use them (a short outage; data is kept). Login cookies are HTTPS-only.
> - **After you re-run `setup.sh`:** Valkey gets a password, `/metrics` needs authentication, and GitLab is pinned to the version you run.
> - **Design Builder is no longer installed by default.** Existing installs keep it until you remove it; a fresh `.env` starts without it.
> - **TACACS+:** devices not turned on for TACACS+ in Nautobot (the *TACACS+ enabled* checkbox) are refused unless `TACACS_OPEN_DEFAULT=true` is in `.env`. Once the image is rebuilt, with `TACACS_AD_TLS_VERIFY=false`, `ldap://` uses StartTLS, so a domain controller without TLS refuses every login. The new Jobs, `--ca` and the short key setting need that image too: `./setup.sh --build --start`.
> - **Python 3.14** is the default for a new install on Nautobot 3.1 or later. Existing installs keep the version they have until you [change it](#change-the-python-version).
> - **Golden Config** logs in with the device's Secrets Group (access type Generic); `NAPALM_*` from `.env` is only for what the group doesn't have, and for devices without a group.
> - **Answer service:** only three paths under `secrets/` are mounted, so a root SSH keys file kept elsewhere must be moved.
> - **`reset.sh`** refuses to touch volumes that belong to another checkout.
>
> This software is provided **as is, with no warranty of any kind** (see [LICENSE](LICENSE)).

## Stack Components

| Component | Image | Purpose |
|-----------|-------|---------|
| **Nautobot** | Custom (based on `networktocode/nautobot:3.3-py3.14`) | Web UI, REST/GraphQL API, application server |
| **Celery Worker** | Same custom image | Background task execution (jobs, webhooks, Git sync) |
| **Celery Beat** | Same custom image | Scheduled task orchestration |
| **PostgreSQL 17** | `postgres:17-alpine` | Primary relational database |
| **Valkey 8** | `valkey/valkey:8-alpine` | Caching, Celery broker, and lock backend (BSD-licensed Redis fork) |
| **GitLab CE** | `gitlab/gitlab-ce:${GITLAB_VERSION}` (`setup.sh` pins `19.7.0-ce.0` on a new GitLab, the running version on an existing one) | Git repository server for config backups (opt-in) |
| **nginx** | Custom (based on `nginx:1.30-alpine`) | Network-restricted device-download endpoint for firmware, and signed-link uploads (opt-in) |
| **Answer Service** | `ghcr.io/bforejt/nautobot-proxmox-answer-service:<pin>` (published by the [nautobot-proxmox](https://github.com/bforejt/nautobot-proxmox) repo's tag workflow, pinned by `ANSWER_SERVICE_VERSION`; built locally only for development) | SoT-driven bare-metal Proxmox install engine (opt-in — [Answer Service](#answer-service-optional)) |
| **tac_plus-ng** | Custom (built from a pinned [event-driven-servers](https://github.com/tacplus-ng/event-driven-servers) commit) | TACACS+ device AAA — AD-backed users, Nautobot-rendered device inventory (opt-in — [TACACS+ Server](#tacacs-server-optional)) |

## Prerequisites

- **Docker Engine (CE) or Docker Desktop** from [docker.com](https://docs.docker.com/get-docker/). Snap-packaged or distro-repackaged Docker is not supported — it often lacks Compose V2 and can cause volume permission issues.
- **Docker Compose V2** (the `docker compose` CLI plugin, included with Docker Desktop and the `docker-compose-plugin` package on Linux).
- **openssl** (used by `setup.sh` to generate secrets).

## Quick Start

```bash
# Clone and enter the project
git clone <your-repo-url> && cd nautobot-composer

# One-liner: generate secrets, create volumes, build the image, start the stack,
# and block until Nautobot reports healthy (15-min timeout for first-boot migrations).
chmod +x setup.sh
./setup.sh --build --start --wait
```

That's it. Setup writes `NAUTOBOT_VERSION` and other settings into `.env`, symlinks `requirements.txt` to the version-specific App pins, creates the Docker volumes, builds the image, brings the stack up, and polls the healthcheck until everything is ready.

If you'd rather drive each step yourself:

```bash
./setup.sh                  # initialize only (no build, no start)
docker compose build
docker compose up -d
docker compose ps           # watch until nautobot is "healthy"
```

The setup script prints admin credentials to the console. **Save them — they are not stored elsewhere.**

To re-run setup after deleting `.env`: `rm .env && ./setup.sh`

Nautobot will be available at:
- **HTTPS (self-signed):** `https://localhost`

The web UI is HTTPS-only: the plain-HTTP mapping was removed so host port 80 stays free for the [firmware server's](#firmware-server-optional) HTTP download endpoint, whose consumers can't always specify a port. The default certificate is self-signed (browser warning); install your own with `./setup.sh --cert CERT KEY` — see [Web TLS Certificate](#web-tls-certificate).

### setup.sh switches

`./setup.sh --help` has the details and more examples. The choices are stored in `.env`, so a later run doesn't need them again. After a switch marked *start*, add `--start` (or run `docker compose up -d`); after one marked *build*, add `--build --start`.

| Switch | What it does |
|---|---|
| **Run** | |
| `--build` | Build the images |
| `--start` | Start the stack |
| `--wait` | Start it and wait until Nautobot is healthy |
| `--debug` | Print every command the script runs. The output can contain passwords, so don't share it |
| `-h`, `--help` | Show the help |
| **Version** | |
| `-v`, `--version VERSION` | Nautobot version, such as `3.3` or `2.4` (*build*) |
| `-p`, `--python VERSION` | [Python version](#change-the-python-version) of the Nautobot image, such as `3.14` (*build*) |
| `--upgrade[=X.Y.Z]` | [Patch upgrade](#upgrade-nautobot-patch-release) of a running stack, with a backup. Add `--dry-run` to only see the plan |
| `--skip-backup=media`, `--skip-backup` | With `--upgrade`: back up only the database, or nothing |
| **Certificates** (each runs on its own) | |
| `--cert [CERT KEY]` | Install your [web certificate](#web-tls-certificate). Without files: check and apply the pair in `certs/` |
| `--cert-chain FILE` | With `--cert`: the CA's intermediate certificate |
| `--ca FILE` | Install your [organization's root CA](#organization-ca) |
| **Sign-in and apps** | |
| `--with-sso[=oidc\|saml]`, `--without-sso` | [Entra ID sign-in](#entra-id-sso-optional) (*start*) |
| `--with-apps=LIST`, `--without-apps=LIST` | [Optional apps](#optional-apps) and [NAPALM drivers](#napalm-drivers) (*build*) |
| **Add-ons** (*build*) | A `--without-…` switch doesn't stop a container that is running |
| `--with-gitlab`, `--without-gitlab` | [GitLab](#gitlab-optional) |
| `--with-firmware`, `--without-firmware` | [Firmware server](#firmware-server-optional) |
| `--firmware-url URL` | The [download address](#device-download-url) devices use, if the detected one is wrong |
| `--with-tacacs`, `--without-tacacs` | [TACACS+ server](#tacacs-server-optional) |
| `--with-answer-service`, `--without-answer-service` | [Answer service](#answer-service-optional) |
| `--answer-service-version TAG` | Its image version, such as `v0.1.0` |
| `--enable-forge`, `--disable-forge` | Its media forge |
| **NFV** (see the next section) | |
| `--with-nfv-jobs` | Add the nautobot-proxmox jobs to a running Nautobot |
| `--nfv-secrets` | Ask for the secrets those jobs need |

### NFV convenience flags (nautobot-proxmox integration)

The nautobot-proxmox jobs run on **Nautobot 2.4 and 3.x** (validated on
2.4.30 and 3.2 — see that repo's Requirements); pick your train with `-v`.
Three `setup.sh` flags collapse its getting-started into commands:
`--with-nfv-jobs` registers the repo as a jobs Git Repository, syncs it,
enables its jobs, and runs its bootstrap (runs after the start/wait phases
and waits up to 5 minutes for a Celery worker to register; idempotent; repo
URL/branch via `NFV_JOBS_REPO_*` in `.env`);
`--nfv-secrets` prompts (hidden input) through the standard secret values,
storing each via `add-secret.sh` (the Host Baseline job's per-user SNMPv3
passphrases, `snmpv3_<user>_auth` / `_priv`, are site-specific names —
supply those with `./add-secret.sh` directly); `--enable-forge` activates the answer
service's media forge (pair with `--with-firmware` — it publishes into the
firmware server's volume; see the Answer Service section). The canonical
full-lab bring-up:

```bash
./setup.sh --with-firmware --enable-forge --build --start --wait --with-nfv-jobs
./setup.sh --nfv-secrets     # then supply the credential values
```

**Keep the two halves in step.** The jobs Nautobot syncs from the repo and
the answer-service image are released together under one tag, and this
stack runs the image at a pinned version (`ANSWER_SERVICE_VERSION` in
`.env`, default `v0.1.0`). After the Proxmox repo is synced in Nautobot —
by `--with-nfv-jobs` or a manual sync — the pinned service must be pulled to
a version the jobs accept: the jobs' version handshake (`GET /info`
`version` against the jobs' minimum) refuses an older service before any
BMC or node is touched. Move the pin with
`./setup.sh --answer-service-version vX.Y.Z`, then
`docker compose pull answer-service && docker compose up -d`. What any
deployment of the install loop must provide, and how this stack satisfies
each item, is the Proxmox repo's `docs/platform-contract.md`.

## Project Structure

```
nautobot-composer/
├── docker-compose.yml        # Service definitions (5 core services; opt-in gitlab/firmware/answer-service/tacacs profiles)
├── docker-compose.override.prod.yml.example  # Production overlay (Caddy TLS + resource limits)
├── firmware/                 # Firmware server config (profile: firmware)
│   ├── nginx/                #   Dockerfile, server template, startup scripts, upload page
│   ├── jobs/                 #   Upload Link, Report and Remove Files Jobs (bind-mounted into the Jobs directory)
│   └── certs/                #   TLS material (generated/real; gitignored)
├── tacacs/                   # TACACS+ server config (profile: tacacs)
│   ├── Dockerfile            #   tac_plus-ng built from a pinned commit + AD/MAVIS backend
│   ├── render.py             #   Nautobot -> tac_plus-ng config renderer (-P validate, SIGHUP)
│   ├── entrypoint.py         #   supervises the daemon, applies the Job's device list
│   ├── jobs/                 #   Apply and Report, Show Logs Jobs (bind-mounted into the Jobs directory)
│   ├── healthcheck.py        #   TCP/49 liveness probe
│   ├── troubleshoot.sh       #   Finds out why AD logins fail (run it on the host)
│   └── ad_login_test.py      #   Tests one login straight against AD, from any computer
├── Dockerfile                # Custom Nautobot image with Apps
├── requirements.txt          # Symlink → requirements-{major}.x.txt (set by setup.sh)
├── requirements-3.x.txt      # App pins for Nautobot 3.x
├── requirements-2.x.txt      # App pins for Nautobot 2.x
├── nautobot_config.py        # Nautobot application configuration
├── templates/sso/login.html  # SSO-first login page (used only with SSO on; bind-mounted)
├── setup.sh                  # Initialization (secrets, volumes, version, optional --build/--start/--wait)
├── reset.sh                  # Full destructive reset (containers, volumes, .env, images; --keep-* to exclude, --dry-run to preview)
├── backup.sh                 # Back up database, media files and (encrypted) secrets
├── restore.sh                # Restore database, media or secrets from backup
├── clean-media.sh            # Find and delete image files that nothing in Nautobot uses
├── load-test-data.sh         # One-shot synthetic data loader (fresh-install only)
├── add-secret.sh             # Create/rotate a secret file for the text-file provider (hidden prompt or stdin); change the TACACS+ break-glass password
├── install-systemd.sh        # Optional Linux systemd service installer
├── systemd/
│   └── nautobot-composer.service   # Systemd unit template
├── jobs/                     # Custom Nautobot Jobs (bind-mounted into containers)
├── secrets/                  # Secret files for Nautobot's text-file provider (bind-mounted read-only; values gitignored)
├── certs/                    # Web TLS cert/key for the Nautobot UI (self-signed fallback by setup.sh; values gitignored)
│   └── ca/                   #   Your organization's root CA (./setup.sh --ca FILE)
├── env.example               # Template for .env with documentation
├── .env                      # Local secrets and overrides (git-ignored, generated by setup.sh)
├── .gitignore
├── LICENSE
└── README.md
```

## Included Apps

The project includes version-specific requirements files (`requirements-2.x.txt`, `requirements-3.x.txt`) with compatible App pins for each Nautobot major version. `setup.sh` links `requirements.txt` to the correct file based on the `-v` flag.

The default (3.x) image ships with these Nautobot Apps:

| App | Package | Purpose |
|-----|---------|---------|
| Nornir Plugin | `nautobot-plugin-nornir` | Network automation framework (required by Golden Config) |
| Golden Config | `nautobot-golden-config` | Configuration backup, compliance, and intended state |
| SSoT | `nautobot-ssot` | Single Source of Truth data synchronization |
| Device Lifecycle | `nautobot-device-lifecycle-mgmt` | Hardware/software lifecycle tracking |
| BGP Models | `nautobot-bgp-models` | BGP peering and routing model extensions |
| Firewall Models | `nautobot-firewall-models` | Firewall policy and rule modeling |
| Circuit Maintenance | `nautobot-circuit-maintenance` | Circuit maintenance notification parsing |

Additional apps (e.g., ChatOps) are available as commented entries in `requirements.txt`.

### Optional Apps

| Name | Package | Purpose |
|------|---------|---------|
| `secrets-aws` | `nautobot-secrets-providers[aws]` | Read Secrets from AWS Secrets Manager and Parameter Store ([AWS secrets](#aws-secrets)) |
| `design-builder` | `nautobot-design-builder` | Network design automation |

```bash
./setup.sh --with-apps=secrets-aws --build --start --wait
```

Give several names separated by commas. The list is kept in `.env` (`NAUTOBOT_APPS`), so later runs and upgrades keep it. Apps are installed when the image is built: without `--build`, the change waits for the next build. That build installs the other apps again too, at the newest release their version ranges allow.

**Removing an app.** `./setup.sh --without-apps=<name> --build --start --wait` takes it out of the image. Its data stays in the database:

- **`design-builder`:** Nautobot starts without it, but can't delete a job result that a design run refers to. To avoid that, drop its tables first, **while it is still installed**. This deletes Design Builder's record of its deployments, not the objects the designs created:

  ```bash
  docker compose exec nautobot nautobot-server migrate nautobot_design_builder zero
  ```

  Already removed it? Add it back with `--with-apps=design-builder --build --start --wait`, then do the two steps in order. A restored backup from an install that had it behaves the same way.
- **`secrets-aws`:** Secret records that use an AWS provider stop working. Point them at another provider first. On Nautobot 2.4 it needs Python 3.12 or older.

### NAPALM Drivers

NAPALM is the library behind a device's **Status**, **LLDP Neighbors** and **Configuration** tabs, and Golden Config uses it by default. It comes with drivers for Arista EOS (`eos`), Cisco IOS (`ios`), IOS-XR (`iosxr`, `iosxr_netconf`) and NX-OS (`nxos`, `nxos_ssh`), and Juniper Junos (`junos`). Add other vendors with the same switch as the optional apps:

```bash
./setup.sh -p 3.12 --with-apps=napalm-panos --build --start --wait
```

This adds to the apps and drivers you already have. To take one out: `./setup.sh --without-apps=napalm-panos --build --start --wait`.

> **We recommend Python 3.12 for NAPALM drivers** (`-p 3.12`). All drivers below load on it, and several don't on newer versions. `setup.sh` doesn't check this: see [Python versions](#napalm-drivers-and-python-versions).

| Name for `--with-apps` | Devices | NAPALM driver | Network driver |
|------|---------|---------------|----------------|
| `napalm-panos` | Palo Alto PAN-OS (XML API) | `panos` | `paloalto_panos` |
| `napalm-ros` | MikroTik RouterOS (API service) | `ros` | `mikrotik_routeros` |
| `napalm-aruba-cx` | Aruba CX (REST API) | `aoscx` | `aruba_aoscx` |
| `napalm-arubaos-switch` | ArubaOS-Switch (REST API) | `arubaoss` | `aruba_os` |
| `napalm-procurve` | HP ProCurve | `procurve` | `hp_procurve` |
| `napalm-huawei-vrp` | Huawei VRP | `huawei_vrp` | `huawei` |
| `napalm-srlinux` | Nokia SR Linux | `srlinux` | `nokia_srl` |
| `napalm-sros` | Nokia SR OS | `sros` | `nokia_sros` |
| `napalm-vyos` | VyOS | `vyos` | `vyos` |
| `napalm-asa` | Cisco ASA (needs the ASA REST API) | `asa` | `cisco_asa` |
| `napalm-s350` | Cisco Small Business 300/350 | `s350` | `cisco_s300` |

Then, in Nautobot:

1. Open the device's **Platform**. Set **NAPALM driver** and **Network driver** to the values from the table. The device tabs use the first, Golden Config the second.
2. Give the device that platform, a primary IP address and a login ([Device credentials](#device-credentials)).
3. Only for Golden Config with `napalm-srlinux`, `napalm-procurve` or `napalm-s350`: Nautobot doesn't know which driver belongs to their network driver. In the admin page's configuration, set `NETWORK_DRIVERS` to:

   ```json
   {"napalm": {"nokia_srl": "srlinux", "hp_procurve": "procurve", "cisco_s300": "s350"}}
   ```

To check that a driver loads: `docker compose exec nautobot python -c "import napalm; print(napalm.get_network_driver('panos'))"`

These are community projects. We checked that they install and load, not how they work with real devices. Some have had no release for years, and most don't support every call, so a tab can stay empty or show an error. For example, `panos` has no environment readings for **Status** and doesn't support the call that **LLDP Neighbors** uses.

#### NAPALM drivers and Python versions

This was checked in December 2026 and changes with new releases:

| Driver | Problem |
|--------|---------|
| `napalm-panos` | Doesn't build on Python 3.14: it needs `lxml` 5, which has no ready-made package for 3.14 |
| `napalm-aruba-cx`, `napalm-huawei-vrp`, `napalm-procurve` | Install but don't load on Python 3.13 and later: they use `telnetlib`, which Python removed |

Not offered, because they don't install, don't load, or replace packages that Nautobot needs: Fortinet FortiOS, Extreme EXOS, Dell FTOS, Huawei CloudEngine (`napalm-ce`), Check Point Gaia, and the older Nokia package `napalm-srl`.

## Installing Nautobot Apps

For the apps under [Optional Apps](#optional-apps) and the [NAPALM drivers](#napalm-drivers), use `--with-apps`. Add any other app by hand:

1. Add the pip package name to `requirements.txt`:
   ```
   nautobot-ssot
   nautobot-device-lifecycle-mgmt
   ```

2. Enable the app in `nautobot_config.py` under `PLUGINS` and optionally configure it under `PLUGINS_CONFIG`.

3. Rebuild and restart:
   ```bash
   docker compose build --no-cache
   docker compose up -d
   ```

Nautobot's entrypoint automatically runs database migrations on startup, so newly installed Apps will have their schemas applied.

## Configuration

### Environment Variables (.env)

All sensitive and deployment-specific values live in `.env`. See `env.example` for the full list with descriptions. Key variables:

| Variable | Purpose |
|----------|---------|
| `NAUTOBOT_ENV` | Deployment tier — `lab` (default), `staging`, or `production`. Gates destructive operations (`reset.sh`, `load-test-data.sh`, `restore.sh`). See [Environment tier guard](#environment-tier-guard). |
| `COMPOSE_PROFILES` | Comma-separated opt-in add-ons (`gitlab`, `firmware`, `answer-service`, `tacacs`) activated for every `docker compose` command in this directory — the persistent switch that makes add-ons start on `up -d`, after reboots, and via the systemd unit. Manage with `setup.sh --with-<profile>` / `--without-<profile>`. |
| `NAUTOBOT_VERSION` | Image tag for `networktocode/nautobot` (e.g. `3.3-py3.14`). Read at build time as a docker compose build-arg; set or changed via `setup.sh -v <version>` and `-p <python>`. |
| `NAUTOBOT_APPS` | [Optional apps](#optional-apps) and [NAPALM drivers](#napalm-drivers) in the image, e.g. `secrets-aws`. Set with `setup.sh --with-apps=` / `--without-apps=` |
| `NAUTOBOT_SECRET_KEY` | Django secret key (required, generate unique per deployment) |
| `NAUTOBOT_ALLOWED_HOSTS` | Hostnames/IPs allowed to reach Nautobot, comma- or space-separated. Unless `*`, the stack's own names (`localhost`, `127.0.0.1`, `nautobot`) are added automatically, so the healthcheck and add-ons keep working |
| `POSTGRES_PASSWORD` | PostgreSQL password |
| `NAUTOBOT_SUPERUSER_*` | Initial admin account credentials |
| `NAPALM_USERNAME` / `NAPALM_PASSWORD` / `NAPALM_TIMEOUT` | Device login for devices without a Secrets Group ([Device credentials](#device-credentials)) |
| `NAUTOBOT_REDIS_PASSWORD` | Valkey password, required by the server when set. `setup.sh` generates one (and adds it to an older `.env` on a re-run) |
| `REDIS_MAXMEMORY` | Valkey/Redis memory cap (default: `512mb`). At the cap only cache entries are evicted, never Celery's job queues |
| `NAUTOBOT_METRICS_AUTHENTICATED` | `/metrics` needs a login or API token (`setup.sh` writes `True`; unset means open); set `False` for an unauthenticated Prometheus scraper |
| `NAUTOBOT_HSTS_SECONDS` | HTTP Strict Transport Security max-age (default `0` = off). Enable only with a certificate browsers trust |

### Environment tier guard

`NAUTOBOT_ENV` flags how seriously the destructive scripts treat your data. Three values:

| Value | What it means | Behavior of destructive scripts |
|-------|---------------|---------------------------------|
| `lab` (default) | Throwaway data — synthetic devices, demo content, exploration. | Scripts run with their normal "type 'reset' / 'load' / y" prompts. `--force` skips the prompt. |
| `staging` | Pre-production with data you'd be unhappy to lose. | `reset.sh` and `load-test-data.sh` **refuse** without `--allow-production-destroy`. Even with that flag, you must type `staging` to confirm. `restore.sh` requires you to type `staging` (no override flag — you already specified the backup file). |
| `production` | Real data. Same gating as `staging`, but the env name to type is `production`. | Same as staging. |

If `.env` exists but can't be read, `reset.sh` and `restore.sh` refuse to run rather than assume `lab`.

Set this in `.env` once your deployment moves beyond lab use:

```bash
# In .env
NAUTOBOT_ENV=production
```

Setup.sh writes `NAUTOBOT_ENV=lab` into freshly-generated `.env` files. Existing `.env` files that pre-date this feature get `NAUTOBOT_ENV=lab` appended automatically (with a warning); change it to `staging` or `production` if appropriate.

The `--allow-production-destroy` flag on `reset.sh` and `load-test-data.sh` is deliberately verbose. `--force` does **not** unlock production-tier destruction — it only skips the standard confirmation prompt for lab. The two flags compose orthogonally:

- `--force` answers "skip confirmation?" (lab tier only)
- `--allow-production-destroy` answers "permitted at all?" (staging/production tier)

Even with both flags, production destruction is never fully non-interactive — you always have to type the env name.

### Device credentials

Golden Config, Device Onboarding's **Sync Network Data** job and a device's own **Status** and **Configuration** tabs all find a device's login the same way:

1. The device's **Secrets Group**, if it has one: the username, password and (optional) secret with access type **Generic**. Any provider works; see [Secrets Management](#secrets-management).
2. Anything the group doesn't have, and every device without a group, comes from `.env` (below).

Entries with another access type, such as HTTP(S) or SSH, are ignored.

If a secret can't be read (a missing file, for example), the job doesn't try the `.env` login instead. It stops for every device in that run, and the job result names the device and the secret. This includes Golden Config's **Intended** and **Compliance** jobs, which never log in but look up the logins too. The job itself is marked failed only if you tick **Fail job on task failure**. Without that tick, **Sync Network Data** logs the problem as *info*, not as an error.

Device Onboarding's **Sync Devices** job doesn't look at the device's group or `.env`: it needs a Secrets Group picked in its form, or named in its CSV file.

To set the fallback login in `.env`:

```env
NAPALM_USERNAME=netadmin
NAPALM_PASSWORD=<device-password>
NAPALM_TIMEOUT=30
```

```bash
docker compose up -d   # recreates containers with the new env
```

They are blank by default: a device with no Secrets Group then gets a blank login, which it refuses.

### nautobot_config.py

This file is **bind-mounted** into the Nautobot, Celery worker, and Celery beat containers at `/opt/nautobot/nautobot_config.py`, so edits only require a service restart — not a full rebuild:

```bash
# After editing nautobot_config.py
docker compose restart nautobot celery_worker celery_beat
```

It imports all defaults from `nautobot.core.settings` and overrides only what's needed. Most runtime settings are pulled from environment variables, keeping the config file portable across environments.

The file is also `COPY`ed into the image by the Dockerfile as a fallback, so removing the bind mount (e.g. for a self-contained production image) still leaves a working config in place.

**What triggers a rebuild vs. a restart:**

| Change | Action |
|--------|--------|
| `nautobot_config.py` | `docker compose restart` |
| Files in `./jobs/` | `docker compose restart` |
| `templates/sso/login.html` | `docker compose restart nautobot` |
| Web TLS certificate | `./setup.sh --cert CERT KEY` (no rebuild) |
| Your organization's root CA | `./setup.sh --ca FILE` (restarts only `tacacs`) |
| `.env` | `docker compose up -d` (recreates containers with new env) |
| `requirements.txt` / `Dockerfile` / `NAUTOBOT_VERSION` / `NAUTOBOT_APPS` | `docker compose build && docker compose up -d` |

### Integrating with the API

Nautobot exposes a REST API under `/api/`, a GraphQL endpoint at `/graphql/`, and an interactive API browser at `/api/docs/`. The API token written into `.env` as `NAUTOBOT_SUPERUSER_API_TOKEN` can be used as a `Token` header right away. Rotate or replace it from **Admin → Users → API Tokens** in the UI, or generate a new one with `docker compose exec nautobot nautobot-server drf_create_token <username>`.

```bash
# Pull the auto-generated token out of .env
TOKEN="$(grep '^NAUTOBOT_SUPERUSER_API_TOKEN=' .env | cut -d= -f2)"

# REST: list devices
curl -fsS -H "Authorization: Token ${TOKEN}" \
     -H "Accept: application/json" \
     -k https://localhost/api/dcim/devices/

# GraphQL: same query, more flexible response shape
curl -fsS -H "Authorization: Token ${TOKEN}" \
     -H "Content-Type: application/json" \
     -X POST -k https://localhost/graphql/ \
     -d '{"query": "{ devices { id name status { name } } }"}'
```

**Cross-origin consumers** (e.g. an O11y dashboard or sister project running on a different host or port) need explicit allowlisting. Session and CSRF cookies are always marked secure (the stack is HTTPS-only). Trusted CSRF origins go in `.env` as `NAUTOBOT_CSRF_TRUSTED_ORIGINS=https://nautobot.example.com`; CORS goes in `nautobot_config.py`:

```python
# CORS allowlist for browser-based API consumers on a different origin
# (requires django-cors-headers, which Nautobot ships).  Production:
# enumerate origins explicitly rather than using CORS_ORIGIN_ALLOW_ALL.
CORS_ALLOWED_ORIGINS = ["https://o11y.example.com"]
```

Then `docker compose restart nautobot celery_worker celery_beat` (config is bind-mounted; no rebuild needed).

**Webhooks** are how you drive change-based integrations — e.g. "when a Device is created in Nautobot, push the matching config into the O11y stack." Configure receivers under **Extensibility → Webhooks** in the UI; payloads include the model, action, pre/post snapshots, and a signed signature. See the [Nautobot Webhooks docs](https://docs.nautobot.com/projects/core/en/stable/user-guide/platform-functionality/webhooks/) for the full format and signature verification.

## Operations

### Backup & Restore

Use `backup.sh` and `restore.sh` to back up and restore the database, the media files and, encrypted, the [secrets and certificates](#secrets-and-certificates). Files are saved to `./backups/` by default. A database restore briefly stops the *running* Nautobot app containers (Postgres refuses to drop a database with live sessions — celery beat holds one even at idle) and restarts exactly the ones it stopped afterward.

```bash
# Back up everything (database + media, and the secrets once a passphrase is set)
./backup.sh

# Back up database only
./backup.sh -t db

# Back up to a custom directory
./backup.sh -d /mnt/backups

# Restore the most recent backup (prompts for confirmation)
./restore.sh

# Restore a specific database backup
./restore.sh -t db --db-file backups/nautobot_db_v2.4.30_2026-04-02_143000.sql.gz
```

Run `./backup.sh --help` or `./restore.sh --help` for all options.

What the scripts check and guarantee:

- **Backups are private.** Files are mode `600` and the default `./backups/` directory `700` (a directory you name with `-d` keeps its own mode). Each file is written as `<name>.partial` and renamed only when complete, so an interrupted backup never leaves a file that looks good.
- **A restore checks the backup before it asks you anything.** The database dump must pass `gzip -t` and end with pg_dump's completion line; the media archive must list cleanly. A truncated file is refused with nothing touched.
- **Versions.** A backup from a *newer* Nautobot than the one running is refused (its migrations don't exist here); override with `--force-version`. A different train, or a newer PostgreSQL major in the dump, warns.
- **Pairing.** `-t all` restores the media archive with the same timestamp as the database dump; if there is none it warns and uses the newest media archive.
- **The database is loaded beside the live one, then swapped in.** The dump goes into `<db>_restore` and stops at the first error; a failed load drops that copy and restarts Nautobot on the untouched original. On success the original is renamed `<db>_pre_restore_<timestamp>` and **kept** — the script prints the `DROP DATABASE` command to run once you've checked the restore. So a restore needs free disk for two copies of the database.
- **Media** is extracted to a temporary folder in the volume and swapped in only after a complete extract.

#### Secrets and certificates

Without `.env` and `secrets/`, a database backup alone does not bring a lost server back. Set a passphrase once, and every `./backup.sh` includes them, encrypted (also in the backup that `setup.sh --upgrade` makes, unless you use `--skip-backup`):

```bash
./backup.sh --set-passphrase
```

> **Keep the passphrase in a password manager too.** The script saves it in `./.backup-passphrase` (mode `600`, not in git, not mounted into any Nautobot container). If the server is lost, so is that file, and nobody can open the backup without the passphrase.

- The file is `nautobot_secrets_<timestamp>.tar.gz.enc`. It holds `.env`, `secrets/`, `certs/` (with the organization CA), `firmware/certs/`, `answer-service/certs/`, `docker-compose.override.yml` and `Caddyfile`, as far as they exist.
- **The database and media files are not encrypted.** Keep the backup folder private.
- Without a passphrase, `./backup.sh` works as before and says that the secrets are missing. `./backup.sh -t secrets` then asks for one and does not save it.
- To look inside without `restore.sh`: `openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -in FILE | tar tzf -`

**To rebuild a lost server,** clone this repository on the new one, copy the backup files to `./backups/`, and run:

```bash
./restore.sh -t secrets                  # asks for the passphrase
./setup.sh --build --start --wait        # keeps the restored .env
./restore.sh                             # database and media
./backup.sh --set-passphrase             # the passphrase itself is not in the backup
```

`./restore.sh` restores the secrets only with `-t secrets`. It refuses while the stack is running, or when an existing database uses another password than the backup's `.env`. The files it replaces are kept, unencrypted, in `./.secrets-replaced_<timestamp>/`: delete that folder when all works.

#### Unused image files

When you delete a location, rack or device, Nautobot deletes its images from the database but leaves the files. To find and delete them:

```bash
./clean-media.sh            # lists the files and their total size; changes nothing
./clean-media.sh --delete   # lists them, asks, then deletes them
```

It looks in `image-attachments/`, `devicetype-images/` and `moduletype-images/` for files that no record uses, or whose object no longer exists. Files from the last 24 hours and all other folders, such as branding, are left alone. Deleting can't be undone; `./backup.sh -t media` makes a copy first.

### Reset

`./reset.sh` deletes the stack's containers, volumes, images and `.env` (it prompts first; `--dry-run` previews, `--keep-<add-on>` and `--keep-env` spare parts, `--rebuild` runs `setup.sh` again afterwards with the same version, add-ons and optional apps). Host files — `./secrets`, `./certs`, `./jobs`, `./backups` — are never touched. It finds the stack the way Compose does: `COMPOSE_PROJECT_NAME` from the shell, then `.env`, then the directory name, and it includes `docker-compose.override.yml` when present (with the Caddy overlay, that also removes Caddy's certificate volumes, so the next start requests new certificates — mind Let's Encrypt's rate limits). It never deletes another checkout's data. The core volumes (`nautobot_postgres_data`, ...) and GitLab's have fixed names that every checkout on the host shares, so before stopping anything `reset.sh` checks each volume. A volume is another checkout's if:

- its label names another project (`setup.sh` labels the volumes it creates);
- a container that uses it belongs to another checkout folder that still exists (Compose records each container's folder); or
- for a core volume without a label (created before labels): this checkout has no `.env` and no container using it, i.e. there is no sign it was ever installed here.

Any such core volume, or another live checkout with the same project name, makes `reset.sh` **refuse with nothing changed**: it lists each volume and the reason, and `--force` does not get past it. Add-on and GitLab volumes are skipped instead, with the reason shown; the three GitLab volumes are removed or kept together, and `--rebuild` then leaves GitLab off. Containers left over from a deleted clone (their folder is gone) are still removed, after asking. One case has no signal: if the owning stack has been taken down (`docker compose down`), its volumes predate labels, and this checkout has a `.env`, they look like this checkout's. Run `./reset.sh --dry-run` first when another checkout shares the host.

- **GitLab volumes** without a label are removed only when `gitlab` is in this checkout's `COMPOSE_PROFILES`.
- **Kept add-ons keep what they mount**: under `--keep-answer-service` the firmware volume stays too, because the answer service mounts it.

### Load Test Data

`load-test-data.sh` wraps Nautobot's built-in `nautobot-server generate_test_data` command to populate the database with synthetic devices, sites, IPs, etc. — useful for lab work, demos, and developing against a non-empty dataset. **Not for production databases.**

> ⚠️ **Single-use, fresh install only.** Run this once, right after `./setup.sh && docker compose up -d`. The seed produces deterministic IDs, so a second run on the same database fails immediately with unique-constraint errors and leaves the DB in a partially-populated state. Recovery means starting over with `./reset.sh && ./setup.sh`.

```bash
# Default seed (nautobot-lab)
./load-test-data.sh

# Custom seed
./load-test-data.sh --seed my-lab
```

The script prompts for explicit confirmation (`Type 'load' to confirm:`) before populating data. The stack must already be running. Run `./load-test-data.sh --help` for all options.

> Both `requirements-2.x.txt` and `requirements-3.x.txt` include `factory-boy`, which `generate_test_data` depends on (it's a dev-only dependency in upstream Nautobot). Remove it from the requirements file and rebuild if you don't load synthetic test data and want a leaner image.

### Run Nautobot Management Commands

```bash
docker compose exec nautobot nautobot-server <command>

# Examples:
docker compose exec nautobot nautobot-server createsuperuser
docker compose exec nautobot nautobot-server nbshell
docker compose exec nautobot nautobot-server post_upgrade
```

### View Logs

```bash
docker compose logs -f nautobot          # Web app (uWSGI, migrations, request logs)
docker compose logs -f celery_worker     # Background job execution
docker compose logs -f celery_beat       # Scheduled job dispatcher
docker compose logs -f db redis          # Datastores

# Tail all services at once
docker compose logs -f
```

Logs are rotated automatically at 10 MB × 5 files per service (see `x-default-logging` in `docker-compose.yml`).

### Updating this repository on an existing install

Pulling a newer version and running `docker compose up -d` (or rebooting, with the systemd unit) does not move GitLab to a new version or lock `/metrics`: an `.env` from before those settings existed keeps the old behaviour. The first `up -d` after the pull recreates the Nautobot (web, worker and beat), database and Valkey containers once, plus the firmware and answer service ones if you use them (a short outage; data volumes are kept). The changes listed under "Also new" below apply either way.

To get the new, safer settings, run `./setup.sh --build --start --wait`. No other flags are needed: the choices earlier runs made (version, add-ons, SSO and so on) are stored in `.env` and read from there. Or run a plain `./setup.sh` to review `.env` first, then a full `docker compose up -d` (even the plain run [removes File Browser](#file-browser-was-removed) if you had it). Before changing `.env`, `setup.sh` saves a copy as `.env.bak.<date>-<time>`; it removes the copy when the run finishes without changing anything, and keeps it after a run that changed `.env` or stopped part way. At the end it lists what changed for this install, with any warnings.

What `setup.sh` changes on an existing install:

- **Valkey password.** `NAUTOBOT_REDIS_PASSWORD` is generated if empty (bundled Valkey only). Apply it with a full `docker compose up -d`: `up -d <service>` restarts Valkey with the password while the other containers keep the old, empty one.
- **Design Builder is an optional app.** An install that has it keeps it: `setup.sh` adds `NAUTOBOT_APPS=design-builder` to `.env`. To drop it, see [Optional Apps](#optional-apps).
- **GitLab is pinned.** Without `GITLAB_VERSION`, Compose runs `gitlab/gitlab-ce:latest` as before. `setup.sh` pins the version you run now, so a pull never moves your GitLab data; raise it one step at a time along GitLab's upgrade path. If it can't read the version it warns and leaves `latest`.
- **`/metrics` needs authentication** (`NAUTOBOT_METRICS_AUTHENTICATED=True`). Give Prometheus an API token (`Authorization: Token <key>`), or set it to `False`.
- **Firmware uploads by link** (only with the firmware profile on). `FIRMWARE_UPLOAD_TOKEN` is generated, which adds the **Firmware: Upload Link** job to Nautobot. It needs a rebuilt `firmware-download` image (`./setup.sh --build --start`); until then the links return `404` and device downloads work as before. See [Upload by link](#upload-by-link).

Also new in this version, whether or not you re-run `setup.sh`:

- **File Browser is removed.** Firmware files are kept, but its container keeps running until you re-run `setup.sh`, and uploads now need the upload link. See [File Browser was removed](#file-browser-was-removed).
- **Firmware: Report and Firmware: Remove Files** are two new jobs, there when the firmware profile is in `.env` (see [Report and remove files](#report-and-remove-files)). They work on the firmware volume, so `docker compose up -d` recreates the web and worker containers with it. If upload links already work here, nothing needs a rebuild. With `FIRMWARE_UPLOAD_TOKEN=off` or an older `firmware-download` image, rebuild that image (`./setup.sh --build --start`), or Remove Files can't delete. Installs without the firmware server get the volume too (`<project>_nautobot_firmware`), empty and unused.
- **Golden Config uses Secrets Groups.** Its jobs, and Device Onboarding's **Sync Network Data**, used only `NAPALM_USERNAME` and `NAPALM_PASSWORD` from `.env`. They now use the device's Secrets Group first (access type Generic), so check that the login in it works. One secret that can't be read stops the whole run, for the Intended and Compliance jobs too. Devices without a group still use `.env`. See [Device credentials](#device-credentials).
- **Answer service:** only `secrets/nodes`, `secrets/root_password_hash` and `secrets/root_ssh_keys` are mounted. If `ANSWER_ROOT_SSH_KEYS_FILE` points anywhere else, move the file to `secrets/root_ssh_keys` and set `ANSWER_ROOT_SSH_KEYS_FILE=/secrets/root_ssh_keys` (`setup.sh` warns).
- **TACACS+ after a rebuild:** with `TACACS_AD_TLS_VERIFY=false`, `ldap://` URLs now use StartTLS, so the domain controller needs TLS (`setup.sh` warns). With validation on they are ignored, as before. The service won't start with an empty `TACACS_DEFAULT_KEY`, and serves the catch-all client only when `TACACS_OPEN_DEFAULT=true` (only Docker Desktop needs it).
- **TACACS+ from Nautobot, `--ca` and the short key setting** need the rebuilt TACACS+ image, and the Jobs also new Nautobot containers: `./setup.sh --build --start` does both. A CA in `secrets/tacacs/ad-ca.pem` keeps working.
- **Login cookies are HTTPS-only.** The stack serves HTTPS; a custom setup that reaches Nautobot over plain HTTP can no longer log in.
- **Valkey evicts only cached data** when it reaches `REDIS_MAXMEMORY` (`volatile-lru`, was `allkeys-lru`), never queued jobs.
- **uWSGI header buffer is 32768 bytes** (`NAUTOBOT_UWSGI_BUFFER_SIZE`, was 4096), so the Entra ID SSO return trip fits.
- **REST API pages.** `NAUTOBOT_MAX_PAGE_SIZE=0` (no limit) stays as written in `.env`; without the line, Nautobot's default of 1000 applies.
- **Helper images** are now `alpine:3.24`, used by the scripts (`HELPER_IMAGE` overrides it) and by the answer service's preflight container. On a host without registry access, load `alpine:3.24` first.
- **Local edits** to tracked files (`nautobot_config.py`, the requirements files) can conflict on `git pull`. Keep such changes in `.env` or `docker-compose.override.yml` where possible.

### Upgrade Nautobot (patch release)

`./setup.sh --upgrade` moves a running stack to the latest patch release of its train (e.g. 3.3.0 → 3.3.1) in place, keeping all data. Review the [release notes](https://docs.nautobot.com/projects/core/en/stable/release-notes/) first.

```bash
./setup.sh --upgrade --dry-run    # show the plan; changes nothing
./setup.sh --upgrade              # latest patch of the train in .env
./setup.sh --upgrade=3.3.1        # a specific patch release
./setup.sh --upgrade --skip-backup=media    # back up only the database
```

What it does, in order:

1. Checks that Nautobot, both Celery workers and the database are running, reads the running version, and looks up the target on Docker Hub. It refuses a different minor or major version (use `-v`, see the next section), a downgrade, an SSO setup the target can't run, and a pending PostgreSQL major-version change. Every refusal leaves the stack and `.env` untouched.
2. Tags the running Nautobot images `pre-upgrade-<old version>`, for rollback.
3. Pulls the PostgreSQL 17.x and Valkey 8.x patch images and rebuilds Nautobot and the other locally built images (TACACS+, firmware download) on fresh base images, then checks that the new image carries the target release. The stack keeps serving meanwhile. Apps in `requirements-*.x.txt` are reinstalled, at the newest release their pins allow, when the Nautobot base image changed.
4. Stops Nautobot and the Celery workers (a job still running after 10 seconds is stopped), then runs `./backup.sh` (database and media, and the secrets if you set a passphrase). Backing up the quiet database means nothing written before the cutover is missing from the backup.
5. Starts Nautobot alone, so the database migrations run once with no old worker running, and waits until it is healthy.
6. Starts the rest of the stack, checks that the new version is running, and prints the backup files and the rollback commands.

If anything fails before step 5 (a build error, a failed backup, Ctrl-C), the run is undone: the image tags and `.env` go back to the old version and the old containers are started again. The PostgreSQL and Valkey patch images already pulled are used the next time those containers are recreated; that is safe within a major version. If it fails during or after step 5, it prints how to finish (`docker compose logs -f nautobot`; once healthy, `docker compose up -d`) and how to roll back.

It does not touch GitLab (it has its own required upgrade path and isn't in `backup.sh`) or the answer service (pinned by `ANSWER_SERVICE_VERSION`). The TACACS+ and firmware download images are rebuilt on their pinned base images but get no rollback tag. `.env` keeps its pin style: a train such as `3.3-py3.12` stays a train, an exact tag such as `3.3.0-py3.12` becomes the new exact tag.

**Skipping the backup.** With `--skip-backup=media` only the database is backed up, for example when there are too many media files. The upgrade changes the database and not the media files, so that is enough to roll back. `--skip-backup` makes no backup at all: once the migrations have started, only a backup of your own can bring back the old version.

**Rollback.** Use the commands the upgrade printed. They are, in this order: stop `nautobot`, `celery_worker` and `celery_beat`; `docker tag` each `…:pre-upgrade-<old version>` image back; set `NAUTOBOT_VERSION` in `.env` to the old exact version; `./restore.sh` with the pre-upgrade backup; `docker compose up -d`. Restore while the Nautobot containers are stopped: started, they would migrate the restored database forward again. Once you are happy with the new version, `docker image rm` the `pre-upgrade-*` tags; old backups in `./backups/` are not pruned automatically.

Without `--upgrade`, an existing install keeps the version in `.env` (only `-v` changes it), and a build reuses the cached base image unless `-v` names a different train, or SSO is on and the cached image is older than SSO needs. So a floating train such as `3.3` stays on whatever patch was first pulled until you run `--upgrade`.

`setup.sh` runs Compose with the same files a plain `docker compose` here uses, so a `docker-compose.override.yml` (such as the production Caddy overlay) applies to `--start` and `--upgrade` too.

### Change the Python version

A new install gets Python 3.14 on Nautobot 3.1 or later, the version the official Nautobot image uses by default, and Python 3.12 on older ones. An existing install keeps the version in `.env`, also with `-v` and `--upgrade`. To move it:

```bash
./backup.sh
./setup.sh -p 3.14 --build --start --wait
```

This rebuilds the image and restarts Nautobot. Your own Jobs and the ones from Git repositories then run on the new Python too, so try them. To go back, run the same command with `-p 3.12`. If you use [NAPALM drivers](#napalm-drivers), stay on 3.12. Not every Nautobot version has an image for every Python version (2.4 has none newer than 3.12); `setup.sh` stops if there is none.

### Upgrade Nautobot (major version, e.g. 2.x → 3.x)

Major version upgrades require new App versions. Each upgrade is unique and should be reviewed carefully — but the mechanics are the same one-liner.

1. **Back up everything first:**
   ```bash
   ./backup.sh
   ```
2. **Review the Nautobot [migration guide](https://docs.nautobot.com/projects/core/en/stable/user-guide/administration/upgrading/) and release notes** for breaking changes, required data migrations, and App compatibility.
3. **Review `nautobot_config.py`** — update the `PLUGINS` and `PLUGINS_CONFIG` entries for any Apps that changed their module names or configuration format between major versions. (`requirements-2.x.txt` and `requirements-3.x.txt` already pin the right App versions for each line; setup.sh switches the symlink automatically.)
4. **Run setup with the new version, build, start, wait:**
   ```bash
   ./setup.sh -v 3.3 --build --start --wait
   ```
   The `--wait` step blocks until the migration sequence finishes — useful here because major-version migrations are the slowest.

### Upgrade PostgreSQL (major version)

> ⚠️ **This only applies when pulling a commit that bumps the Postgres major version** (e.g. 16 → 17) into a stack that was *originally deployed from this project*. PostgreSQL data volumes are **not** compatible across major versions — starting a newer Postgres container against an older data directory will fail to start.
>
> This project is not intended as an upgrade path for arbitrary existing Nautobot deployments; it's a seed for new deployments or for stacks that were built from this project in the first place.

If you're pulling a Postgres major-version bump and have existing data:

1. **Dump the database while the old Postgres is still running:**
   ```bash
   ./backup.sh -t db
   ```
2. **Stop the stack and wipe the Postgres volume:**
   ```bash
   docker compose down
   docker volume rm nautobot_postgres_data
   docker volume create nautobot_postgres_data
   ```
3. **Start only the new Postgres container** so it can initialize the data directory with the new version:
   ```bash
   docker compose up -d db
   ```
4. **Restore the dump:**
   ```bash
   ./restore.sh -t db
   ```
5. **Start the rest of the stack:**
   ```bash
   docker compose up -d
   ```

Fresh installations via `./setup.sh` on a new host are unaffected — they just get the current Postgres version from the start.

## Volumes

| Volume | Mount | Purpose |
|--------|-------|---------|
| `nautobot_postgres_data` | `/var/lib/postgresql/data` | Persistent database storage |
| `nautobot_redis_data` | `/data` | Valkey persistence (optional, for cache durability) |
| `nautobot_media` | `/opt/nautobot/media` | Uploaded files (images, attachments) |
| `nautobot_git` | `/opt/nautobot/git` | Git repository clones |
| `./jobs` (bind mount) | `/opt/nautobot/jobs` | Custom Nautobot Jobs — see [Custom Jobs](#custom-jobs) |
| `gitlab_config` | `/etc/gitlab` | GitLab configuration (opt-in) |
| `gitlab_logs` | `/var/log/gitlab` | GitLab logs (opt-in) |
| `gitlab_data` | `/var/opt/gitlab` | GitLab repositories and data (opt-in) |
| `nautobot_firmware` | `/srv`, and `/firmware` in the web (read-only) and worker containers | Firmware images — shared by the nginx endpoint (downloads, and uploads by signed link) and the firmware jobs. Created on every install; empty without the firmware server |
| `nautobot_tacacs` | `/var/lib/tac_plus-ng` | TACACS+ rendered last-good config and device list, with the keys. Opt-in |
| `nautobot_tacacs_log` | `/var/lib/tac_plus-ng/log`, and `/tacacs` in the worker container | TACACS+ logs, and the exchange with the TACACS+ jobs. Created on every install; empty without the TACACS+ server |

## Networking

By default Docker auto-carves a `/16` for each Compose project's network from its built-in pool (`172.17.0.0/16`, `172.18.0.0/16`, …). Those ranges frequently overlap with corporate address space, which breaks routing to anything the containers need to reach. This project therefore **pins its network to a fixed subnet** via `NAUTOBOT_NETWORK_SUBNET` in `.env`:

```bash
# .env — default
NAUTOBOT_NETWORK_SUBNET=192.0.2.0/24
```

`192.0.2.0/24` is **RFC 5737 TEST-NET-1**, reserved for documentation and never routed on real networks, so it won't collide with production address space. Docker assigns the gateway (`.1`) automatically and containers get `.2` onward — ~254 addresses, far more than this stack needs. Set any range your environment leaves free (e.g. `NAUTOBOT_NETWORK_SUBNET=10.123.45.0/24`).

**Applying a change:** a network's subnet can't be edited in place, so on an already-running stack you must recreate the network. Data volumes are untouched:

```bash
docker compose down && docker compose up -d
```

**Scope:** this controls only *this project's* network. It does **not** change Docker's own `docker0` bridge (`172.17.0.0/16`) or the networks of other Compose projects on the host. To move **everything** the daemon creates off the `172.x` defaults, set a pool in `/etc/docker/daemon.json` and restart Docker:

```json
{
  "default-address-pools": [
    { "base": "192.0.2.0/24", "size": 24 }
  ]
}
```

That's a host-wide, non-repo change affecting every project and the default bridge; the per-project `NAUTOBOT_NETWORK_SUBNET` above is usually what you want, and the two can coexist (the explicit per-project subnet always wins for this stack).

## Custom Jobs

The `./jobs/` directory is bind-mounted into the Nautobot, Celery worker, and Celery beat containers at `/opt/nautobot/jobs` (the default `JOBS_ROOT`). Drop Python files there to add custom [Nautobot Jobs](https://docs.nautobot.com/projects/core/en/stable/user-guide/platform-functionality/jobs/).

```bash
# Add a job
vim jobs/my_job.py

# Restart the Nautobot services to pick it up
docker compose restart nautobot celery_worker celery_beat
```

Then, in the Nautobot UI, go to **Jobs → Jobs**, click **Refresh** if needed, and enable the job. See [`jobs/README.md`](jobs/README.md) for a minimal example.

`jobs/composer_firmware/` and `jobs/composer_tacacs/` are empty directories Docker creates as the mount points for the composer's own jobs (`firmware/jobs/`, `tacacs/jobs/`). Leave them there; git does not track them.

## Secrets Management

Operational secrets — device credentials for jobs, Git tokens for repo sync, API keys — flow through [Nautobot's core Secrets framework](https://docs.nautobot.com/projects/core/en/stable/user-guide/platform-functionality/secret/): a **Secret** record names a *provider* + *parameters* (never the value), Secrets are grouped into **Secrets Groups**, and consumers (the *nautobot-upgrades* IOS-XE job, Golden Config, device onboarding) resolve values through the group at use time. The question is which provider backs the records. This stack supports two of Nautobot's built-in providers out of the box:

| Provider | Value lives in | Add / rotate a secret | Best for |
|----------|---------------|----------------------|----------|
| **Text File** (recommended) | A file in `./secrets/`, bind-mounted read-only to `/opt/nautobot/secrets` | Write the file — read at *access* time, *no restart* | Operational secrets that come and go: device credentials, tokens |
| **Environment Variable** | `.env` (the `env_file` for every Nautobot container) | Edit `.env`, then `docker compose up -d` (env is frozen at container creation) | Bootstrap secrets consumed at process start: `NAUTOBOT_SECRET_KEY`, DB password |

### Adding a secret (text-file provider)

```bash
# 1. Write the value — hidden prompt (or pipe it: pass show lab/iosxe | ./add-secret.sh iosxe-password)
./add-secret.sh iosxe-password

# 2. In Nautobot (once per secret, not per rotation):
#    Secrets > Add:  Provider = "Text File",  Path = /opt/nautobot/secrets/iosxe-password
#    Verify with the "Check Secret" button.
# 3. Attach to a Secrets Group (as Generic/username + password, the access type
#    Golden Config and the device tabs read) and assign the group to devices —
#    jobs resolve credentials through it automatically.
```

Rotation is step 1 alone: the provider re-reads the file on every access, so the next job run uses the new value with zero restarts. The helper writes atomically (temp file + rename), strips trailing newlines, and sets ownership/permissions (mode `640`, group `999` = the container user; the directory is `750`). The provider's path field supports Jinja — `/opt/nautobot/secrets/{{ obj.location.name }}-password` fans one Secret record out to per-site files.

### Security model

- Secret values sit on the host in plaintext at mode `640` — the **same trust level as `.env`**, which already holds the database and admin credentials. Nautobot's mount is read-only; one deliberate, scoped exception exists to "nothing in the stack writes secrets": the directory `./secrets/nodes/` — per-node Proxmox API tokens no human ever handles. Two writers, nothing else: the opt-in [Answer Service](#answer-service-optional) (the token it captures at a freshly installed machine's first boot) and the **Celery worker**, the only Nautobot container with a read-write mount of that one directory (the service-account tokens nautobot-proxmox's *Host Baseline* job creates — Datadog, PDM). `setup.sh` makes it group-writable (`770`) for the stack GID; the web and beat containers keep the read-only view.
- The text-file provider reads any path the *container* user can read, not just `./secrets/` — a Nautobot user permitted to create Secrets and view their values could point one at `nautobot_config.py`. That is inherent to the provider; the control is Nautobot RBAC on `extras | secret` permissions.
- `backup.sh` includes `./secrets/` only [encrypted, once you set a passphrase](#secrets-and-certificates). Without that, keep the source of truth in a password manager or vault and treat the files as a repopulatable cache. `reset.sh` leaves them untouched (host files, like `./jobs`). Exception: `./secrets/nodes/` is *not* repopulatable — see the [Answer Service](#answer-service-optional) backup notes.
- Everything in `secrets/` except its README is gitignored.

### AWS secrets

To keep values in AWS Secrets Manager or Systems Manager Parameter Store, add the [`nautobot-secrets-providers`](https://docs.nautobot.com/projects/secrets-providers/en/latest/) App: `./setup.sh --with-apps=secrets-aws --build --start --wait`. Jobs refer to **Secrets Groups**, not providers, so moving a secret there means editing its Secret record; no job or group changes.

1. **Store the value as JSON.** Both providers read one key of a JSON object, e.g. `{"username": "netops", "password": "..."}`. A plain-text value fails.
2. **Let Nautobot sign in to AWS**, either way:
   - **EC2 instance role (recommended, nothing stored here).** Containers are one network hop further away, so [allow two](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-IMDS-existing-instances.html): `aws ec2 modify-instance-metadata-options --instance-id <id> --http-put-response-hop-limit 2 --http-endpoint enabled`. Every container on that host can then use the role.
   - **Access key.** Add `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` to `.env`, then `docker compose up -d`. They sit there in plaintext, like the other values in `.env`.
3. **Allow only what it needs.** This example covers secrets named `nautobot/...` and parameters named `/nautobot/...`; use your own account and region:

   ```json
   {"Version": "2012-10-17", "Statement": [
     {"Effect": "Allow", "Action": "secretsmanager:GetSecretValue",
      "Resource": "arn:aws:secretsmanager:us-east-1:111122223333:secret:nautobot/*"},
     {"Effect": "Allow", "Action": "ssm:GetParameter",
      "Resource": "arn:aws:ssm:us-east-1:111122223333:parameter/nautobot/*"}]}
   ```

   Add `kms:Decrypt` on the key if you encrypt with your own KMS key.
4. **In Nautobot**, under **Secrets > Add**, pick **AWS Secrets Manager** or **AWS Systems Manager Parameter Store**, then give the name, region and key. Verify with **Check Secret**.

### Other external secret stores

The same App supports HashiCorp Vault, Azure Key Vault and 1Password: add e.g. `nautobot-secrets-providers[hashicorp]` to `requirements-{major}.x.txt`, configure it in `nautobot_config.py`, rebuild, and supply its credentials. It turns on by itself once installed.

## Web TLS Certificate

Nautobot's web UI is HTTPS-only (host `443` → container `8443`), served directly by uWSGI. Out of the box that's a **self-signed** certificate, so browsers show a warning. To use a certificate from your CA, give `setup.sh` the two files you received:

```bash
./setup.sh --cert nautobot.example.com.crt nautobot.example.com.key
```

That one command checks the pair, installs it in `certs/`, recreates only the `nautobot` container, and waits until port 443 serves it. No rebuild is ever needed: nothing about the certificate is in the image. (Recreating also applies any `.env` change you made since the last start; if a rebuilt Nautobot image is waiting to be deployed, `--cert` refuses and asks you to deploy it first.)

**What the two files are.** The `.crt` is your certificate: public, it names your server (`nautobot.example.com`) and carries the CA's signature. The `.key` is its private key: secret, created on your side together with the certificate request (CSR), and never sent to the CA. They only work as a pair; a key from a different request doesn't match. uWSGI needs the certificate as PEM text, followed by the CA's *intermediate* certificate(s), and the key as PEM without a passphrase. `--cert` takes care of that: it accepts PEM or DER, PKCS#7 bundles (`.p7b`), Windows line endings, RSA or EC keys in either PEM layout, and writes them out the way uWSGI wants.

**What `--cert` checks**, before anything is replaced (a failed check changes nothing):

| Check | If it fails |
|---|---|
| Both files readable; the `.crt` holds a certificate and the `.key` a private key | Stops, and says if the files look swapped, or if the "key" is a CSR |
| Key not passphrase-protected | Stops, and prints the `openssl pkey` command that writes an unprotected copy |
| Key matches the certificate | Stops (a key from another request) |
| Certificate not expired | Stops; warns if it expires within 30 days |
| Nautobot's own TLS library loads the pair (run in the Nautobot image) | Stops. Catches what the host's `openssl` allows but uWSGI refuses, such as an RSA key under 2048 bits, or a SHA-1 signature on the 2.4 image |
| Chain complete | Warns, and names the missing CA certificate and where to get it. Add it with `--cert-chain intermediate.crt` |
| Names | Lists the names in the certificate, and warns for each `NAUTOBOT_ALLOWED_HOSTS` entry it doesn't cover |

**The chain, in practice.** Many CAs deliver your certificate alone, plus a separate "intermediate" or "CA bundle" file. Browsers trust the CA's root, but need the intermediate from your server to connect the two, so a server that sends only its own certificate looks broken to some clients even if your own browser copes (browsers cache intermediates). If `--cert` warns about the chain, download the intermediate from your CA (the warning prints the URL the certificate itself points to, when it has one) and run:

```bash
./setup.sh --cert nautobot.example.com.crt nautobot.example.com.key --cert-chain intermediate.crt
```

With an internal (enterprise) CA, clients trust your organization's root; the intermediate (often called the issuing CA) is still needed.

**Other cases:**

- `./setup.sh --cert` with no files re-checks and re-applies the pair already in `certs/`, e.g. after copying files there by hand.
- The pair it replaces is kept as `certs/nautobot.crt.previous` / `.key.previous` (one generation; re-running with the same certificate, e.g. to add `--cert-chain`, keeps the older pair). To go back: `./setup.sh --cert certs/nautobot.crt.previous certs/nautobot.key.previous` (allowed even if that one has expired).
- A `.pfx` / `.p12` bundle holds the certificate, the CA certificates and the key behind a password. Unpack it into one file (it asks for the password), then give that file as both arguments: `openssl pkcs12 -in bundle.pfx -nodes -out bundle.pem` and `./setup.sh --cert bundle.pem bundle.pem`. Delete `bundle.pem` afterwards: it holds the unprotected key. If OpenSSL 3 or later refuses an older bundle ("unsupported" algorithm, e.g. RC2 or 3DES), add `-legacy`.
- Every `./setup.sh` run re-checks the pair in `certs/` (read-only, as the files are on disk; all but the generated self-signed one) and warns if uWSGI couldn't serve it. An expired certificate is a warning there: uWSGI still starts, browsers reject it.

**How the files are used:** `docker-compose.yml` bind-mounts `certs/nautobot.crt` and `certs/nautobot.key` read-only over uWSGI's certificate paths. uWSGI reads them once at startup, and exits if it can't use them (which takes the web UI down too). That's why `--cert` checks first and then recreates the container. The container runs as UID/GID 999, so `setup.sh` sets the key to mode `640`, group 999. That's what a file copied in with `mv`, `scp` or `rsync` usually lacks, and why copying files by hand used to need a `./setup.sh` run *and* a restart. `setup.sh` generates a self-signed pair on first run (never over half a pair you supplied), so the mount source always exists. The files are gitignored; only the READMEs in `certs/` are tracked. `reset.sh` leaves `certs/` untouched.

For fully automated CA issuance (Let's Encrypt) instead of dropping files in by hand, the [production overlay](#production-considerations) runs Caddy in front of Nautobot — see `docker-compose.override.prod.yml.example`.

### Get certificate files onto the server

Certificates are public, so copy them any way you like. The private key (`.key`) is secret. Best is that it never travels: make the key and the certificate request (CSR) on the server, in the project folder.

```bash
openssl req -new -newkey rsa:2048 -nodes -keyout certs/request.key -out certs/request.csr -subj "/CN=nautobot.example.com" -addext "subjectAltName=DNS:nautobot.example.com"
```

Give `certs/request.csr` to your CA, copy the certificate it issues to the server, and install the two:

```bash
./setup.sh --cert nautobot.example.com.crt certs/request.key
```

Then delete `certs/request.key`: `certs/nautobot.key` is the same key. To renew with the same key, give `certs/nautobot.key` as the key. Everything in `certs/` but the READMEs is git-ignored.

If you already have the key on your computer, copy it with `scp` only, never by mail or chat (the commands here assume that the project is `nautobot-composer` in your home folder on the server):

```bash
scp nautobot.example.com.crt nautobot.example.com.key server.example.com:nautobot-composer/certs/
```

Install them on the server, then delete these two copies there and the key on your computer:

```bash
./setup.sh --cert certs/nautobot.example.com.crt certs/nautobot.example.com.key
```

A CA certificate can be sent and installed in one command from your computer (macOS or Linux):

```bash
ssh server.example.com 'cd nautobot-composer && cat > ca.tmp && ./setup.sh --ca ca.tmp; rm -f ca.tmp' < example-root-ca.pem
```

There is no Nautobot Job for this on purpose. An uploaded key would pass through Nautobot's database, and through the worker, where any other Job can read it. And any other Job could replace an uploaded CA before you install it: with a false CA, someone could pose as your domain controller and collect passwords.

## Organization CA

Servers inside your organization, such as the Active Directory domain controllers, usually have certificates from your own CA, which containers don't trust. Install its root certificate once:

```bash
./setup.sh --ca example-root-ca.cer
```

It accepts PEM, DER (`.cer` from Windows) and `.p7b` files, with one or more certificates, and writes the CAs to `certs/ca/org-ca.pem`. Expired CAs and server certificates in the file are left out. At least one valid **root** must be in it (a certificate whose subject and issuer are the same); otherwise nothing is changed. The certificate is public, not a secret. To install it straight from your computer, see [Get certificate files onto the server](#get-certificate-files-onto-the-server).

- **Where to get it:** on a domain-joined Windows PC, run `certlm.msc` and export it from *Trusted Root Certification Authorities*. On a company Mac: `security find-certificate -a -c "Example Root CA" -p > example-root-ca.pem`.
- **What uses it:** the TACACS+ server, to check the domain controllers. `--ca` restarts that container if it runs. Nautobot itself doesn't use it yet.
- **Go back:** `./setup.sh --ca certs/ca/org-ca.pem.previous`. To remove it, delete `certs/ca/org-ca.pem` and run `docker compose restart tacacs`.
- **Updating an existing install:** rebuild the TACACS+ image once: `docker compose up -d --build --no-deps tacacs`. A CA file in `./secrets/tacacs/ad-ca.pem` keeps working, and is used instead of this one until you delete it.
- **Backups:** `backup.sh` includes it [once you set a passphrase](#secrets-and-certificates). Without one, keep the original file.

## GitLab (Optional)

A GitLab CE instance is included for storing configuration backups (e.g., Golden Config backup repos). It uses a [Compose profile](https://docs.docker.com/compose/how-tos/profiles/) and does not start by default.

**Persistent (recommended):** enable the profile in `.env` so GitLab becomes a first-class part of the stack — it starts with a plain `docker compose up -d`, comes back after a reboot, and is covered by the optional [systemd unit](#running-as-a-systemd-service-linux):

```bash
# Writes COMPOSE_PROFILES=gitlab into .env (equivalently, edit that line by hand)
./setup.sh --with-gitlab

# From now on, no --profile flag needed anywhere:
docker compose up -d

# Disable again later (does not stop a running container):
./setup.sh --without-gitlab
```

**One-off (does not persist, does not survive `docker compose down`/reboot via the unit):**

```bash
# Start the full stack including GitLab
docker compose --profile gitlab up

# Or start GitLab alongside an already-running stack
docker compose --profile gitlab up -d gitlab
```

> Once started, GitLab's container has `restart: unless-stopped` like everything else, so even a one-off start survives a host reboot on its own — until something runs `docker compose down` without the profile active. Enabling it in `.env` removes that trap.

GitLab is available at:
- **HTTP:** `http://localhost:8080`
- **HTTPS:** `https://localhost:8443`
- **SSH:** `ssh://git@localhost:2222`

The first boot takes several minutes while GitLab runs its internal configuration and database migrations. The root password is auto-generated — retrieve it with:

```bash
docker exec nautobot-gitlab grep 'Password:' /etc/gitlab/initial_root_password
```

## Firmware Server (Optional)

A self-hosted file host for **network-device firmware images**, living alongside Nautobot. It exists because Nautobot core only stores firmware *metadata* (`dcim.SoftwareImageFile`: filename, checksum, size, `download_url`) — it does not host the binaries. The device pulls its own image from a URL during an upgrade (e.g. the Cisco IOS-XE `copy` RPC over `https`/`http`/`scp`/`ftp`/`tftp`), so something has to actually serve the file. That's this.

It is one small service and three Nautobot Jobs around **one persistent volume**, gated behind the `firmware` [Compose profile](https://docs.docker.com/compose/how-tos/profiles/) (it does not start by default — exactly like the [GitLab](#gitlab-optional) profile, and the default `docker compose up` is unchanged):

| Service | Container | Role | Auth |
|---------|-----------|------|------|
| `firmware-download` | `nautobot-firmware-download` | nginx that serves the files to devices at stable URLs (`/images/`, read-only), and takes [uploads by link](#upload-by-link) (`/upload/`) | Downloads: **unauthenticated**, restricted by network/ACL. Uploads: signed link |

The jobs [upload files by link](#upload-by-link), and [report on and remove them](#report-and-remove-files). They are part of this repo, so *nautobot-upgrades* is not needed. A file you upload is **immediately** downloadable by a device. The download endpoint has directory listing **off**, serves everything as `application/octet-stream`, supports `HEAD` with a correct `Content-Length`, and streams large (~2 GB) images. Cisco's canonical filenames are preserved, so the URL matches the filename.

### Start it

**Persistent (recommended):** enable the profile in `.env` — the firmware service starts with a plain `docker compose up -d`, comes back after a reboot, and is covered by the optional [systemd unit](#running-as-a-systemd-service-linux). Every `docker compose` command (`ps`, `logs`, …) includes it automatically, no `--profile` retyping:

```bash
# Adds "firmware" to COMPOSE_PROFILES in .env, generates the upload token,
# builds the image and starts it with the rest of the stack.
./setup.sh --with-firmware --build --start --wait
```

**One-off (does not persist):**

```bash
# Enable the "firmware" profile for this command only.  The first start
# builds a small nginx image (nginx:1.30-alpine + openssl + the first-run helper
# scripts baked in — see firmware/nginx/Dockerfile); add --build to rebuild it
# after editing a helper script.  The core services are unprofiled, so this also
# leaves your already-running Nautobot stack as-is.
docker compose --profile firmware up -d
```

The service joins the same Compose network as Nautobot, so the Celery worker can reach the download endpoint when it validates registered images (see [Register in Nautobot](#register-an-image-in-nautobot)).

> **`reset.sh` interaction:** a reset destroys the opt-in add-ons too — by default `./reset.sh` stops the firmware container, removes the `nautobot_firmware*` volumes (**your uploaded images are deleted**), and removes the built `firmware-download` image, exactly as it does for the core stack and GitLab. To reset everything *except* the firmware server, pass `--keep-firmware` (its container keeps running through the reset); see also `--keep-gitlab`, `--keep-answer-service`, and `--keep-env`, and use `--dry-run` to preview. To remove just the firmware service yourself while leaving the rest of the stack running, use `docker compose --profile firmware rm -sf firmware-download`; to also wipe the stored firmware, remove the two containers that mount it first (`docker compose rm -sf nautobot celery_worker`), then `docker volume rm <project>_nautobot_firmware` (the project prefix defaults to the directory name, e.g. `nautobot-composer`) and `docker compose up -d`.

### File Browser was removed

Version 1.0 also ran [File Browser](https://filebrowser.org/), a separate web page for managing the files on port 8088. `main` no longer has it: the Nautobot jobs below do the everyday work with Nautobot's own sign-in and permissions, so there is no second admin account and no extra plain-HTTP port.

**Choose what suits you:**

| | `main` | Version 1.0 (tag `v1.0.0`) |
|---|---|---|
| Upload | One file per link, up to 8 GB, by [link from a job](#upload-by-link) | In File Browser |
| List and delete | [Two jobs](#report-and-remove-files), top-level files only | In File Browser |
| Rename, use folders, upload over 8 GB | [On the command line](#folders-renaming-and-large-files) | In File Browser |
| Upload several files at once | No | In File Browser |

**To keep File Browser, stay on 1.0:** `git fetch --tags && git checkout v1.0.0`. You then also go without everything else added since. In 1.0 File Browser listens on every network interface over plain HTTP; `FIRMWARE_BIND_ADDRESS` in `.env` limits it to one address, together with the device downloads. This is for installs first set up with 1.0: one first set up with `main` has no File Browser password in `.env`, and File Browser can't write to its firmware volume.

**To move an existing install to `main`:**

1. In the folder the stack runs from, pull, then run `./setup.sh --with-firmware --build --start --wait`. It turns on the upload link and removes the old File Browser container. Without it, `docker compose up -d` leaves that container running, also after a reboot; to remove it by hand, run `docker rm -f nautobot-firmware-filebrowser`.
2. In Nautobot, go to **Jobs → Jobs** and enable **Firmware: Upload Link**, **Firmware: Report** and **Firmware: Remove Files**.
3. Your firmware files stay where they are. When you are sure you won't go back to 1.0, delete File Browser's login database with `docker volume rm <project>_nautobot_firmware_db`, and the `FIRMWARE_ADMIN_*` and `FIRMWARE_FILEBROWSER_PORT` lines in `.env`, which no longer do anything.

If you had turned uploads off with `FIRMWARE_UPLOAD_TOKEN=off`, empty that line before step 1, or there is no way to upload from a browser.

### Upload by link

A Nautobot Job can make a link for uploading one file from your browser. You can use the file for a manual upgrade too. Files are stored in the `nautobot_firmware` Docker volume and persist across restarts.

1. Once: run `./setup.sh --with-firmware --build --start` (it generates `FIRMWARE_UPLOAD_TOKEN`), then enable **Firmware: Upload Link** under **Jobs → Jobs**.
2. Run the job with the exact file name, e.g. `cat9k_iosxe.17.09.04.SPA.bin`. Names can have letters, digits, dot, dash and underscore; no folders.
3. Open the link in the job log, choose the file and upload it. The page then shows the file's size and its download URL.

What to know:

- **Who can use a link:** anyone who has it and can reach the HTTPS port, including anyone who can view the job result or the `nautobot-celery-worker` container log. It is not tied to a user, and `FIRMWARE_ALLOWED_CIDRS` does not apply to it. Allow only people you trust to run the job.
- **What a link can do:** create that one file. It can't replace, delete or list anything. The upload must start within 10 minutes; one that has started may take longer.
- **Existing names are refused** (`409`). To replace a file, delete it with [Remove Files](#report-and-remove-files) first. One gap: if two uploads of the same new name run at the same time, the one that finishes last wins.
- **The `.incoming` folder** on the volume holds uploads in progress; leave it alone (if it gets deleted, uploads fail with `500` until `docker restart nautobot-firmware-download`).
- **Limit:** 8 GB per file. There is no checksum check: compare the file with the vendor's checksum, for example with `verify /md5` on the device.
- **Certificate:** with the default self-signed certificate the browser shows a warning first. Someone who can intercept that connection could change the upload, so install a certificate your browsers trust (see [TLS](#tls)) outside a lab.
- **Address:** the link uses the host and port of `FIRMWARE_BASE_URL_HTTPS`. If browsers need another name, set `FIRMWARE_UPLOAD_URL`. If `FIRMWARE_BIND_ADDRESS` is a device-only interface, browsers can't reach the page.
- **Replace the token:** empty `FIRMWARE_UPLOAD_TOKEN` in `.env`, run `./setup.sh`, then `docker compose up -d`. Links already given out stop working.
- **Turn it off:** `setup.sh` generates the token again while the firmware profile is on, so to keep uploads off set `FIRMWARE_UPLOAD_TOKEN=off` and run `docker compose up -d`. The job goes away too. If you turn off the firmware server with `--without-firmware`, empty the token as well, or the job stays without a server behind it.

If the page or the job is missing, `docker logs nautobot-firmware-download` says whether uploads are on, and why not.

### Report and remove files

Two more Nautobot Jobs look after the stored files. They are there whenever `firmware` is in `COMPOSE_PROFILES` in `.env`, also with `FIRMWARE_UPLOAD_TOKEN=off`. Enable them once under **Jobs → Jobs**.

- **Firmware: Report** changes nothing. It logs every file with its size, date, URL and whether a Software Image File in Nautobot points at it. Warnings are for a wrong size, a record whose file is missing and, with **Check checksums** ticked, a wrong checksum. The result shows the free disk space.
- **Firmware: Remove Files** lists the files you may delete, with a box for each. Tick files and run it to see what would go; tick **Delete the selected files** as well to delete them. There is no undo. If one ticked file can't be deleted any more, none is.

What to know:

- **"Not in Nautobot" does not mean unused.** Files for manual upgrades are never registered. The jobs don't guess; you decide.
- **Never listed for deletion:**
  - files that a Software Image File points at, by name or URL, whatever server the URL names. Change or delete the record first; the job never changes records.
  - files that no upload link put there (nor File Browser, if you had it), such as the answer service's ISOs or files copied in as root. The answer service's own files are not handled here.
  - files in folders, hidden files, links, and names with control characters or broken encoding.
- **A download that is running** when its file is deleted still finishes. An upload that is still running is not listed.
- **Who can run them:** anyone allowed to run the job can delete any listed file, and anyone allowed to view it can get the list through the REST API. You can require approval for the job in Nautobot. A run that waits for approval or a schedule goes by file name, so it also deletes a newer file with that name.
- **Any Job on the worker can now change firmware files,** not only these two, because the worker has the volume mounted. Only sync Job repositories you trust, and put a checksum on your Software Image Files.
- **"The worker may not write to the firmware volume"**: rebuild and restart the download service with `docker compose up -d --build --force-recreate firmware-download`. It gives the worker access when it starts.

### Folders, renaming and large files

The jobs work on top-level files of up to 8 GB. For anything else, use the download container, which has the volume at `/srv`:

```bash
# List everything, folders included
docker exec nautobot-firmware-download ls -lR /srv

# Rename a file, or move it out of a folder (-n: never overwrite)
docker exec nautobot-firmware-download mv -n /srv/<folder>/<file> /srv/<file>

# Copy in a file from this host, e.g. one over 8 GB
docker cp <file> nautobot-firmware-download:/srv/<file>
docker exec nautobot-firmware-download chown nginx:nginx /srv/<file>
docker exec nautobot-firmware-download chmod 644 /srv/<file>
```

The `chown` lets **Firmware: Remove Files** offer the file for deletion. A renamed or moved file has a new URL, so update the Software Image File that points at it.

### Device download URL

Uploaded files are served at a stable, predictable, credential-free path:

```
http://<host>/images/<filename>                            # DEFAULT (port 80) — e.g. http://192.0.2.10/images/cat9k_iosxe.17.09.04.SPA.bin
https://<host>:<FIRMWARE_HTTPS_PORT>/images/<filename>     # opt-in — needs a CA-issued cert the devices trust (see TLS below)
```

HTTP is the default device transfer path because device HTTPS clients (e.g. IOS-XE `copy https:`) validate the server certificate against their trustpoints and reject the self-signed cert this stack generates; both listeners are always on. A file in a subfolder is served at `/images/<subfolder>/<filename>`. Requesting a folder returns `403` (listing is off), and only `GET`/`HEAD` are allowed.

Verify a file is downloadable (the `-k` skips the self-signed cert check):

```bash
curl -kI https://localhost:9443/images/cat9k_iosxe.17.09.04.SPA.bin
# HTTP/2 200
# content-type: application/octet-stream
# content-length: 26214400
# accept-ranges: bytes
```

### Configuration

All tunables live in `.env` (documented in `env.example`). Defaults are chosen to not collide with the rest of the stack:

| Variable | Default | Purpose |
|----------|---------|---------|
| `FIRMWARE_BIND_ADDRESS` | `0.0.0.0` | Host interface the device download ports bind to. Set to a management-interface IP to expose only there. |
| `FIRMWARE_HTTPS_PORT` | `9443` | Host port for the device HTTPS download endpoint (opt-in — needs a device-trusted cert). |
| `FIRMWARE_HTTP_PORT` | `80` | Host port for the device HTTP download endpoint (the default transfer path). Protocol-default 80 because some URL consumers cannot specify a port; freed by making the Nautobot UI HTTPS-only. Conflicts with the prod Caddy overlay — move it or pin `FIRMWARE_BIND_ADDRESS` when combining the two. |
| `FIRMWARE_HTTP_LEGACY_PORT` | `9080` in `.env` (compose default `80`) | Extra host port publishing the **same** HTTP listener, so `download_url`s registered before the port-80 move (which embed `:9080`) keep working. `setup.sh` writes `9080` into `.env`; retire it by setting it equal to `FIRMWARE_HTTP_PORT` (the duplicate publish collapses into one). The *compose* default is `80` on purpose — an unset legacy port must never be able to duplicate, and thereby erase, the primary port-80 publish. Keep the line set when moving `FIRMWARE_HTTP_PORT` off 80, or port 80 gets published anyway. |
| `FIRMWARE_SERVER_NAME` | *(host primary IP)* | Hostname/IP in device URLs and the self-signed cert's CN/SAN. Must resolve from devices **and** the Nautobot worker. `setup.sh` sets it to the host's primary IP, matching `FIRMWARE_BASE_URL`; falls back to `localhost` if detection fails. |
| `FIRMWARE_ALLOWED_CIDRS` | `0.0.0.0/0` | Comma/space-separated CIDRs allowed to pull from the device endpoint (nginx `allow`/`deny`). |
| `FIRMWARE_BASE_URL` | *(derived, HTTP)* | Device-facing **default** base URL for firmware downloads, e.g. `http://192.0.2.10/images/` (the port is omitted when `FIRMWARE_HTTP_PORT` is 80). Plain HTTP because device TLS clients reject the self-signed cert. Not used by the firmware container — `.env` is the `env_file` for every Nautobot container, so it reaches the **Celery worker**, where the *nautobot-upgrades* "Register IOS-XE Image" job builds `download_url` as `<base>/<filename>`. `setup.sh` derives it from the host's **primary IP** (routing table — never DNS or `hostname`, since lab devices dial back by IP); pin it explicitly with `./setup.sh --firmware-url <url>`. Empty ⇒ the job requires a per-run URL instead of guessing. |
| `FIRMWARE_BASE_URL_HTTPS` | *(derived)* | HTTPS variant of the base URL, e.g. `https://192.0.2.10:9443/images/`. Stored per image only when the Register job's **use HTTPS URL** option is selected — sensible once a CA-issued cert the devices trust is installed. |
| `FIRMWARE_UPLOAD_TOKEN` | *(generated)* | Signs [upload links](#upload-by-link): 32 to 128 letters and digits. `setup.sh` generates it when the firmware profile is on. Anything else means no upload endpoint and no job. |
| `FIRMWARE_UPLOAD_URL` | *(unset)* | Address of the upload page, if browsers reach this host by another name than devices do, e.g. `https://firmware.example.com:9443/upload/`. |
| `FIRMWARE_INTERNAL_URL` | *(unset)* | Optional override for the URL the worker uses to *validate* images. The job's built-in default, `http://firmware-download/images/`, resolves on the Compose network — normally leave unset. |

After changing any of these, re-create the affected service:

```bash
docker compose --profile firmware up -d firmware-download
```

`FIRMWARE_BASE_URL`, `FIRMWARE_BASE_URL_HTTPS` and the two `FIRMWARE_UPLOAD_*` variables are the exception — the Nautobot containers read them, so after changing them run a full `docker compose up -d` instead (it re-creates containers whose environment changed).

### Restricting source networks

The device endpoint is unauthenticated, so **network restriction is the access control**. There are two layers, and you should use both:

1. **nginx `allow`/`deny`** — set `FIRMWARE_ALLOWED_CIDRS` to your device-management subnet(s):
   ```bash
   # In .env
   FIRMWARE_ALLOWED_CIDRS=10.20.30.0/24,10.20.40.0/24
   ```
   This is rendered into the nginx config at container start (one `allow` per CIDR, then `deny all`).

   > **Worker validation caveat:** the *nautobot-upgrades* Register Image job validates images from the Celery worker over the internal Compose network (`http://firmware-download/images/`), and that traffic goes through the same `allow`/`deny` list — its source IP is the Docker bridge subnet, not a device CIDR. If you tighten `FIRMWARE_ALLOWED_CIDRS` and in-job validation starts returning `403`, add the Compose network's subnet (typically within `172.16.0.0/12`; check with `docker network inspect <project>_default`).

2. **Bind address / host firewall** — because Docker's published-port NAT can rewrite the client source IP (notably with `userland-proxy` enabled, and **always** on Docker Desktop), nginx may see every external client as the Docker gateway, which defeats `allow`/`deny`. The authoritative controls are therefore:
   - Set `FIRMWARE_BIND_ADDRESS` to a specific management-interface IP so the host only accepts the connection on that interface, and/or
   - Restrict the ports at your host firewall / VLAN ACL / security group (note: on Linux, ports Docker publishes bypass ufw and firewalld's normal input rules — filter them in the `DOCKER-USER` iptables chain, or use the `*_BIND_ADDRESS` settings), and/or
   - On Linux, set `"userland-proxy": false` in `/etc/docker/daemon.json` so nginx sees real client IPs and `allow`/`deny` works as written.

### TLS

IOS-XE `copy https:` **validates the server certificate against the device's trustpoints** — which is exactly why the stack's *default* stored download URLs use the **HTTP** endpoint (`FIRMWARE_BASE_URL`), keeping the transfer on a locked-down management VLAN instead of fighting cert trust. To move device pulls to HTTPS:

- **Out of the box**, the `firmware-download` container auto-generates a **self-signed** cert for `FIRMWARE_SERVER_NAME` on first start (written to `./firmware/certs/`, gitignored). This is fine for testing with `curl -k`, but devices will reject it.
- **For real HTTPS device pulls**, drop a certificate your devices trust into `./firmware/certs/` as `server.crt` (leaf + intermediates) and `server.key` (unencrypted), then restart `firmware-download`. The auto-generator leaves existing files untouched. Then select **use HTTPS URL** in the Register job so new images store the `FIRMWARE_BASE_URL_HTTPS` link.
- **If `FIRMWARE_SERVER_NAME` changes later** (e.g. `setup.sh` replaced the `localhost` default with the host IP), the existing self-signed cert keeps its old SAN. Regenerate it: `rm firmware/certs/server.crt firmware/certs/server.key && docker compose --profile firmware up -d firmware-download`.

### Register an image in Nautobot

This server only hosts the file. Registering it is optional: a manual upgrade can use the download URL directly. To let Nautobot track the image or hand its URL to a device, tell Nautobot about it in one of two ways:

- **Manually:** in Nautobot, create/edit a **Device Software Image File** (`dcim.SoftwareImageFile`) and set **`download_url`** to the file's URL, e.g. `http://192.0.2.10/images/cat9k_iosxe.17.09.04.SPA.bin` (plus its checksum and size). Use the `https://<host>:9443/images/...` form only once devices trust the server certificate (see [TLS](#tls)).
- **Via the job (only if you use *nautobot-upgrades*):** run the **"Register IOS-XE Image"** job (from the companion *nautobot-upgrades* repo) with just the uploaded **filename** — the job builds the URL as `<FIRMWARE_BASE_URL>/<filename>` from the worker's environment.

**How the job finds the base URL:** `.env` is the `env_file` for every Nautobot container, so the `FIRMWARE_BASE_URL` value that `setup.sh` writes there (host primary IP + `FIRMWARE_HTTP_PORT`, e.g. `http://192.0.2.10/images/`) lands in the Celery worker's environment, where the job reads it. Selecting the job's **use HTTPS URL** option makes it read `FIRMWARE_BASE_URL_HTTPS` instead (host + `FIRMWARE_HTTPS_PORT`) — use that once devices trust the server certificate. The job's per-run *Firmware base URL* field can normally stay blank; fill it (or the full *Download URL override*) only to deviate for a single run. If either variable changes, run `docker compose up -d` so the worker container picks up the new value.

The Register job validates the image **from the Celery worker**, so the URL must be reachable from the worker as well as from the device. The worker can always reach the download service directly on the Compose network (`http://firmware-download/images/<filename>`, its preferred validation route); if it must validate the host-based URL instead, make sure the worker container can route to that host/port (on Docker Desktop, that's `host.docker.internal`).

## Answer Service (Optional)

The SoT-backed engine of the [nautobot-proxmox](https://github.com/bforejt/nautobot-proxmox) bare-metal install loop, gated behind the `answer-service` Compose profile (off by default, like GitLab and Firmware). An installing machine's Proxmox auto-installer POSTs its identity (DMI serial, NIC MACs) here; the service matches it against Nautobot's **serial allowlist** and returns a per-node answer file, then captures the node's firstboot credential phone-home (its per-node Proxmox API token → text-file Secrets under `./secrets/nodes/` + a Secrets Group) and the post-install webhook (provisioning state). Machines Nautobot doesn't expect get a `403` and install nothing — which is what makes a standing install service safe to run.

You need it only if you use the nautobot-proxmox bare-metal install track; the full architecture, security model, and runbook live in that repo's `docs/baremetal-install.md`. One-time setup (TLS keypair, `.env` values, root password hash) is in [`answer-service/README.md`](answer-service/README.md). The service runs the **published image** `ghcr.io/bforejt/nautobot-proxmox-answer-service` at the tag `ANSWER_SERVICE_VERSION` pins in `.env` (default `v0.1.0`; the Proxmox repo's tag workflow publishes one tag for the jobs and the service together). Change the pin with `./setup.sh --answer-service-version vX.Y.Z` or by editing `.env`, then pull — the jobs refuse a service older than they require (see [NFV convenience flags](#nfv-convenience-flags-nautobot-proxmox-integration)). Without a local `ANSWER_SERVICE_BUILD_CONTEXT`, `docker compose build answer-service` rebuilds that same tag from the repo over git (the fallback when the registry is unreachable — no checkout; the Docker daemon needs network). For developing the service, set `ANSWER_SERVICE_BUILD_CONTEXT=../nautobot-proxmox/bmc` in `.env`: `docker compose up -d --build answer-service` then builds unversioned local source under the pinned image name. A plain `docker compose pull` fetches only a tag not yet present locally, so `docker compose pull --policy always answer-service && docker compose up -d` puts the published image back. `./setup.sh --build` leaves the service out of the build (and `up -d` pulls it); a bare `docker compose build` or `up --build` with the profile active builds it from the tag instead — undo that the same way.

**Start it** — persistent, same pattern as the firmware profile (comes back after reboot, covered by the systemd unit):

```bash
./setup.sh --with-answer-service   # enables the profile + generates TLS keypair,
                                   # fingerprint, URLs, and the node root hash
docker compose pull answer-service && docker compose up -d
```

Ad-hoc instead: `docker compose --profile answer-service pull answer-service && docker compose --profile answer-service up -d`.

**Tuning knobs.** The container deliberately has no `env_file` (the stack
`.env` holds DB credentials it must not see), so every service setting is an
explicit `ANSWER_*` passthrough in `docker-compose.yml`; unset ones keep the
service default. Beyond the required three and `ANSWER_DOMAIN` /
`ANSWER_TIMEZONE`, `env.example` documents `ANSWER_COUNTRY`,
`ANSWER_KEYBOARD`, `ANSWER_MAILTO`, `ANSWER_DNS_SERVER`, `ANSWER_AUTH_TOKEN`
(optional bearer on `/answer` — prepare media with the same value),
`ANSWER_NFV_ROLE` (→ `NFV_ROLE`), `ANSWER_ROOT_SSH_KEYS_FILE` (empty, or
`/secrets/root_ssh_keys` for `./secrets/root_ssh_keys` — the container sees
only that file, `root_password_hash` and `nodes/` of `./secrets`; after changing either file, run `docker compose restart answer-service`), `ANSWER_VERIFY_PHONE_HOME_SOURCE`,
`ANSWER_KEY_TTL_SECONDS`, `ANSWER_CREDENTIALS_KEY_TTL_SECONDS`,
`ANSWER_MAX_WEBHOOK_BYTES` and `ANSWER_PVE_ISO_BASE_URL`. **On Docker
Desktop** published-port NAT always rewrites the node's source IP, so
static-IP phone-homes fail `403 source does not match` until you set
`ANSWER_VERIFY_PHONE_HOME_SOURCE=false` and recreate the container
(`docker compose --profile answer-service up -d`).

**Media forge (optional, off by default).** The service can also *prepare*
installer media against its own URL/cert identity — download the stock PVE
ISO, run `proxmox-auto-install-assistant`, publish per-version artifacts into
the firmware volume, and register a Staged SoftwareVersion — triggered by the
`Prepare Installer Media (Media Forge)` Nautobot job. Publishing requires
the **firmware profile** (its volume is where artifacts land — pair
`--enable-forge` with `--with-firmware`). It ships **disabled**
(`ANSWER_ADMIN_ENABLED=false`; the `/admin/*` surface answers 404) and should
be enabled only on the lab/build instance — one command does it all:
`./setup.sh --enable-forge` (implies the answer-service profile, generates
`ANSWER_ADMIN_TOKEN` once, mirrors it into
`secrets/answer_service_admin_token` for the Nautobot job, and defaults
`ANSWER_FIRMWARE_PUBLISH_DIR` + `ANSWER_FIRMWARE_BASE_URL`), then
`docker compose --profile answer-service up -d` (recreates the container
with the new values). `--disable-forge`
flips it back off (token and secret kept). The variables can also be set by
hand (see `env.example`). Full variable
reference: the nautobot-proxmox repo's `bmc/answer_service/README.md`;
workflow: its `docs/baremetal-install.md` "media forge" section.

**What to back up** (`backup.sh` covers the files [once you set a passphrase](#secrets-and-certificates), but not the volume):

- `answer-service/certs/` — the TLS keypair. Its SHA256 fingerprint is **baked into prepared installer ISOs/PXE artifacts**; losing the key means regenerating it *and* re-preparing all installer media.
- `./secrets/nodes/` — per-node Proxmox API tokens captured at firstboot. Unlike the rest of `./secrets/` these are **not** a repopulatable cache: a lost deploy token is recoverable only by reinstalling that node. (The service-account tokens the Host Baseline job stores beside them are recoverable by re-running that job: a token whose Secret is missing is rotated.)
- The `nautobot_answer_data` volume — one-time install keys and archived install reports (losing it mid-install strands that install; otherwise low-value).

## TACACS+ Server (Optional)

Device AAA (authentication, authorization, accounting) for Cisco and other network gear, gated behind the `tacacs` Compose profile (off by default, like the other add-ons). It runs [**tac_plus-ng**](https://github.com/tacplus-ng/event-driven-servers) (RFC 8907, TCP/49) with two data sources wired to systems you already run:

- **Users → Active Directory.** The daemon uses tac_plus-ng's own Python MAVIS/LDAP backend, which **binds to your DC as the logging-in user** — so AD password policy, lockout, and expiry are enforced by AD, not copied anywhere — and maps the user's (nested) `memberOf` groups to privilege profiles.
- **Devices → Nautobot.** You turn TACACS+ on for a device, and pick its key, on the device's page in Nautobot; a Job then gives the server the list (see [Manage devices from Nautobot](#manage-devices-from-nautobot)). The server recognizes a device by its primary IPv4. A renderer in the container turns the list into the daemon's config, validates it with `tac_plus-ng -P`, and reloads on change via `SIGHUP`.

> _This product includes software developed by Marc Huber (Marc.Huber@web.de)._ tac_plus-ng is built from a pinned commit in [`tacacs/Dockerfile`](tacacs/Dockerfile) under a BSD-style license with an acknowledgment clause; this notice satisfies it.

### Design: Nautobot authors, the daemon consumes

Nautobot is the single **authoring surface** for the slow-moving data (which devices exist, what key each uses); the rendered `tac_plus-ng` config is a **derived cache**, never hand-edited. This keeps normalization intact procedurally — the same way Golden Config's rendered device configs do — while decoupling availability:

| Failure | Behavior |
|---|---|
| **Nautobot unreachable** | The server keeps the last device list and its keys. Device logins are unaffected — your source of truth is never in the login path. It never asks Nautobot for anything: the Job brings the list. |
| **Active Directory unreachable** | MAVIS answers within about a second, and the rendered `authentication fallback = deny` turns that into a TACACS **ERROR** for interactive (ASCII) logins, so IOS-style method lists fall through to `local` (ship the lockout-safe config below). PAP requests get **FAIL** instead (hardcoded upstream), so PAP-only clients can't fall back; the server-side break-glass user still works for them. |
| **AD *and* Nautobot both down** | The server-side **break-glass** local admin (below) still authenticates against a local crypt hash — AD is never consulted for it — so you keep a priv-15 login even in a total-outage without relying on each device's own `local` fallback. |
| **Bad/invalid render** | `tac_plus-ng -P` rejects the candidate; the daemon never loads a broken config. |
| **First boot, nothing configured** | A safe **seed** config (no devices, no AD) starts healthy and accepts nobody until you configure it. |

Authorization is **login + privilege level only** for now (priv-15 admin / priv-1 read-only). Per-command authorization is intentionally out of scope; it's a future ruleset change, not a redesign.

### Start it

```bash
./setup.sh --with-tacacs        # enables the profile; generates TACACS_DEFAULT_KEY (32 chars)
                                # and a break-glass local admin (password printed once — save it)
docker compose up -d --build
```

Out of the box the container is **healthy but inert** — it serves the seed config until you fill in the field values below. That's deliberate: it's safe to stand up before it's configured.

### Manage devices from Nautobot

Set up once:

1. **Custom field** (Extensibility → Custom Fields): label *TACACS+ enabled*, key `tacacs_enabled`, type *Boolean*, content type `dcim | device`. Here and in the next step the **key** must be exactly this; check it before you save.
2. **Relationship** (Extensibility → Relationships):

   | Field | Value |
   |---|---|
   | Label | `tacacs_secret` (any label works) |
   | Key | `tacacs_secret` |
   | Type | One to Many |
   | Source type | `extras \| secret` |
   | Source label | *TACACS+ devices* (shown on the Secret) |
   | Destination type | `dcim \| device` |
   | Destination label | *TACACS+ secret* (shown on the device) |

   This way round, a device has one Secret, and several devices can share it. The other way round (source `dcim | device`) works too, but then each Secret can belong to only one device, a device with several isn't served, and the bulk edit can't set it. Nautobot can't turn a relationship around: delete it and create it again.
3. **Keys.** Make one, and a Secret for it: provider *Text File*, path `/opt/nautobot/secrets/tacacs-key-1` (any other provider works too).

   ```bash
   openssl rand -hex 16 | ./add-secret.sh tacacs-key-1
   ```

4. **Jobs.** Enable **TACACS+: Apply and Report** and **TACACS+: Show Logs** under Jobs.

For each device: give it a primary IPv4 (the address its TACACS+ traffic comes from), set *TACACS+ enabled* to Yes, choose its *TACACS+ secret* under Relationships, and run **TACACS+: Apply and Report**. It reports for every device whether the server accepts it and, if not, why. The bulk edit of the device list has both.

- **Nothing changes on the server until the Job runs**, also when you disable, re-address or delete a device or change a Secret's value. Run it after your changes, or schedule it.
- **Changing a key:** choose another Secret, or change the Secret's value, then run the Job and change the key on the device. In between, the device can't use TACACS+ and falls back to its local login.
- **If a Secret can't be read**, the Job reports it and the server keeps the last key it had for that device. Without one, the device isn't served.
- **Permissions:** whoever may edit devices decides which ones can use the server. Whoever may edit a Secret can also choose its devices. Show Logs writes user names and commands into its Job Result, which stays in Nautobot until you delete it, readable by everyone who may view job results. Commands can include keys and passwords that someone typed in configuration mode.
- **Docker Desktop** hides the devices' addresses from the server. There every device needs `TACACS_DEFAULT_KEY`, and the Secrets chosen above have no effect.

### A device can't log in, or the log is empty

Run **TACACS+: Show Logs**:

| You see | Cause |
|---|---|
| **Refused connections**: no device with this address | The device isn't enabled, the Job hasn't run since, or its TACACS+ traffic comes from another address than its primary IPv4. Set `ip tacacs source-interface` on the device, or correct the primary IPv4. |
| **Refused connections**: the key is not the one the server has | The key on the device differs from its Secret. |
| Nothing there, and nothing under **Logins** | The device doesn't reach the server: check routing, TCP port 49, and the server address on the device. |
| The login works, but isn't under **Logins** | The device let you in with a *local* user. Give that user another name than the server's break-glass user, as in the example below, so that you can tell them apart. |

The files themselves are in the container under `/var/lib/tac_plus-ng/log/` (`access`, `acct`, `conn`), one per day, in UTC.

`docker compose logs tacacs` shows the server's own messages, also why an AD lookup failed. They include user names as typed, so also a password that someone typed at the user name prompt.

### Configure (field)

All values live in `.env` (see `env.example` for the full list). None are needed to *start* the service; add them when you wire it to your environment:

| Variable | What it does |
|---|---|
| `TACACS_AD_URLS` | Space-separated LDAP URL(s) of your DCs (use `ldaps://` — the user's password transits this). Empty ⇒ AD disabled, only the break-glass user can log in. |
| `TACACS_AD_BASE_DN` / `TACACS_AD_BIND_DN` / `TACACS_AD_BIND_PASSWORD` | Search base and (optional) service-account bind for user/group lookups. |
| `TACACS_AD_TLS_VERIFY` | LDAPS certificate validation, **on** by default (`false` turns it off; lab only, because the users' passwords cross this connection). |
| `TACACS_AD_CA_FILE` | CA certificate the DC cert must chain to, only for AD. Rarely needed: by default it is `./secrets/tacacs/ad-ca.pem` if that exists, else [your organization's CA](#organization-ca), else the system CA store. A file named here that doesn't exist makes every AD login fail (fail closed). |
| `TACACS_AD_GROUP_BASE_DN` | DN of the container holding the two groups (e.g. `CN=Users,DC=ad,DC=example,DC=com`). Pins the mapping to exactly `CN=<group>,<this DN>`. Unset, a group with the same CN in **any** OU grants the privilege (the entrypoint logs a WARNING). |
| `TACACS_AD_TLS_NAME` | Name(s) the DC certificate carries (CN/SAN), space-separated. Needed when `TACACS_AD_URLS` uses IP addresses, since the certificate is matched against the URL host *or* one of these names. |
| `TACACS_AD_TLS_ALLOW_SHORT_KEY` | `true` accepts 1024-bit RSA keys, in the DC certificate and in its CAs, and 1024-bit keys in the key exchange (default `false`: 2048 bits or more). The CA and the name are still checked, and SHA-1 signatures refused. Only until the certificate is reissued. |
| `TACACS_ADMIN_GROUP` / `TACACS_READONLY_GROUP` | AD group names mapped to priv-15 / priv-1. |
| `TACACS_BREAKGLASS_USER` | Username of the server-side break-glass local admin (default `breakglass`; see below). Its password hash lives in `./secrets/tacacs/breakglass.hash`, **not** `.env`. |
| `TACACS_DEFAULT_KEY` | Key of the catch-all client below (32 chars, generated by setup.sh). A device gets it only if you choose a Secret that has it. |
| `TACACS_OPEN_DEFAULT` | Unset means `false`. `true` adds a catch-all client: **any** source IP holding the shared default key may authenticate (and try AD passwords). Needed only on **Docker Desktop**, whose port publishing hides device IPs. A native Linux engine preserves client IPs, so keep it `false` there: only the devices from Nautobot (RFC 8907 §10.5.2 allow-listing) are served. `setup.sh` writes the right value for your engine, and the entrypoint logs a WARNING while it's `true`. |

See the configuration the server makes from its device list and `.env`: `docker compose exec tacacs python3 /usr/local/lib/tacacs/render.py --dry-run`. The output contains the devices' keys.

### Break-glass local admin

A single **local** priv-15 account that authenticates on the server against a crypt hash — AD/MAVIS is **never consulted** for this username (per-username routing, not a fall-back), so it works even when Active Directory *and* Nautobot are both down. `setup.sh --with-tacacs` generates it automatically: a random password (printed once), hashed with `openssl passwd -6`, stored as `./secrets/tacacs/breakglass.hash`. The renderer emits it into every config — the seed included — so it's live from first boot.

- **Why a file, not `.env`:** a SHA-512 crypt hash (`$6$…`) is full of `$`, which Docker Compose treats as `${variable}` interpolation and would silently mangle. Only the (dollar-free) `TACACS_BREAKGLASS_USER` lives in `.env`; the hash lives in `./secrets/tacacs/`.
- **Change or replace a lost password:** the current one can't be read back, because only its hash is stored. Set a new one, with the TACACS+ container running:

  ```bash
  ./add-secret.sh --tacacs-breakglass    # hidden prompt; or pipe the password in
  ```

  The new password replaces the old one within about 10 seconds, without a restart. If the server can't take it over, the script says so and the **old** password stays valid.

- **Disable it:** delete `./secrets/tacacs/breakglass.hash`, then `docker compose restart tacacs`. No hash file, no break-glass user.
- **Security trade-off:** this is a *standing* credential, always accepted, not one that only unlocks when AD is down. That's the point (total-outage access), but treat the printed password like a root password: store it in your password manager, and it never leaves the server as anything but a one-way hash. It complements — doesn't replace — each device's own `local` fallback (below): this one lives on the TACACS+ server, so it's shared across every device instead of a separate secret per box.

### Cisco IOS-XE — lockout-safe config

Because a homelab AAA container *will* be down sometimes, method lists must fall back to `local`, and the console must stay usable. Minimal Cat 9300 example:

```
aaa new-model
! Not the name of the server's break-glass user, so you can tell which one let you in:
username local-fallback privilege 15 secret <strong-local-password>
tacacs server LAB
 address ipv4 <docker-host-ip>
 key <the value of the device's Secret>
aaa group server tacacs+ TACGRP
 server name LAB
 ! The interface with the device's primary IPv4 in Nautobot:
 ip tacacs source-interface <interface>
 ! Only with a management VRF:
 ! ip vrf forwarding <vrf>
! 'local' engages only when the server ERRORs (unreachable), not on a reject:
aaa authentication login default group TACGRP local
aaa authentication login CONSOLE local
aaa authorization exec default group TACGRP local
! Sessions and commands, for 'TACACS+: Show Logs':
aaa accounting exec default start-stop group TACGRP
aaa accounting commands 1 default stop-only group TACGRP
aaa accounting commands 15 default stop-only group TACGRP
line con 0
 login authentication CONSOLE
```

Validate from the device with `test aaa group TACGRP <user> <pass> legacy`, which never uses the local user, and then look for the login in **TACACS+: Show Logs**. `show tacacs` counts the connections.

### Notes & caveats

- **TLS:** classic TACACS+ obfuscation is *not* encryption (RFC 8907 §10.1) — deploy on an isolated management network. TACACS+-over-TLS-1.3 (RFC 9887) exists and IOS-XE supports it from 17.18.1, but with early-field interop caveats; it's a later opt-in, not the default here.
- **What to back up:** the `nautobot_tacacs_log` volume (the logs), `./secrets/tacacs/` (break-glass hash, AD CA) and the Secrets' own files in `./secrets/`. `backup.sh` covers the files [once you set a passphrase](#secrets-and-certificates), but not the volume. The `nautobot_tacacs` volume (rendered config and device list, with the keys) can be made again: run **TACACS+: Apply and Report** after losing it.
- **Updating from the custom field `tacacs_secret`:** older versions read the Secret's name from a custom field. Create the relationship, choose each device's Secret there, delete the custom field, and run **TACACS+: Apply and Report**. Until then the server keeps the keys it has.
- **Updating from before the Jobs:** older log files stay in the `nautobot_tacacs` volume, where Show Logs doesn't see them.
- **Reset:** `./reset.sh` removes the container, both volumes, and the built image along with the rest of the stack; `--keep-tacacs` spares them.

## Entra ID SSO (Optional)

Users sign in to Nautobot with Microsoft Entra ID. Their Entra **app roles** become Nautobot groups and set the superuser/staff flags on every login. Users already signed in to Entra on their laptop (Entra-joined or registered devices, or an existing browser session) click **Continue with SSO** and are normally logged straight in.

This uses Nautobot's built-in group sync (`nautobot.extras.group_sync`) and python-social-auth. Both are already in the image, so no Apps or extra packages are needed. OIDC (`social_core.backends.azuread_tenant.AzureADTenantOAuth2`, single tenant) is the recommended protocol; SAML 2.0 is supported as an alternative.

**Supported versions: Nautobot 2.4.49+ (the 2.4 LTM train) and 3.3.1+.** These releases fix [GHSA-37vj-hj5p-776g](https://github.com/nautobot/nautobot/security/advisories/GHSA-37vj-hj5p-776g), where user-written templates could read other users' stored SSO tokens. The 3.0, 3.1 and 3.2 trains are not supported: none of them received that fix, and group sync on 3.0.x and 3.1.x never revokes access when the claim is empty and can log the whole SSO response, tokens included. With SSO on, `setup.sh` refuses unsupported versions and Nautobot refuses to start on them.

### Entra setup: OIDC (recommended)

All placeholders below (`nautobot.example.com`, `nautobot-admins`, …) are examples; use your own values.

1. **App registrations → New registration.** Supported account types: *this organizational directory only* (single tenant). Redirect URI: platform **Web**, `https://nautobot.example.com/complete/azuread-tenant-oauth2/`. The URI must match the address users browse to exactly, including the trailing slash and any non-443 port.
2. **Certificates & secrets → New client secret.** Copy the secret's **Value** (not its ID) and note its expiry date: logins fail once it expires.
3. **App roles → Create app role**, one per access level, with *Allowed member types* including Users/Groups. The role's **Value** is what appears in the token, for example `nautobot-admins` and `nautobot-operators`.
4. **Enterprise applications → your app → Properties → Assignment required? = Yes.** Users without an assignment then can't sign in at all. This is what closes the "missing claim" gap described in [How access is decided](#how-access-is-decided).
5. **Enterprise applications → your app → Users and groups → Add user/group.** Choose a role for each assignment. Assigning groups needs Entra ID P1/P2.
6. From the app registration's **Overview**, copy the **Directory (tenant) ID** and the **Application (client) ID**.

### Entra setup: SAML (alternative)

1. **Enterprise applications → New application → Create your own application** (non-gallery) → **Single sign-on → SAML**.
2. **Basic SAML Configuration:** Identifier (Entity ID) `https://nautobot.example.com/`; Reply URL (ACS) `https://nautobot.example.com/complete/saml/`; Sign on URL `https://nautobot.example.com/login/`. The Sign on URL makes the My Apps tile start the login at Nautobot. Nautobot 3.2.11+ refuses logins that start at Entra (IdP-initiated) by default.
3. **SAML Certificates:** download **Certificate (Base64)**. Remove the `BEGIN`/`END` lines and the line breaks, so the certificate body is a single line.
4. From the **Set up** section, copy **Login URL** and **Microsoft Entra Identifier**.
5. Create the app roles in the matching **App registration** (step 3 of the OIDC setup), then set **Assignment required? = Yes** and assign users/groups with roles (steps 4–5 above).
6. **Attributes & Claims:** the user's roles must reach Nautobot as a claim. Entra's role claim type is `http://schemas.microsoft.com/ws/2008/06/identity/claims/role`, which is the default for `AAD_ROLES_GROUP_NAME` in SAML mode. If you name the claim differently, set `AAD_ROLES_GROUP_NAME` to that name. Nautobot requires `http://schemas.xmlsoap.org/ws/2005/05/identity/claims/name` (the UPN, used as the username) and `http://schemas.microsoft.com/identity/claims/objectidentifier` (the permanent user ID: unlike the UPN, it is never renamed or reassigned). It also picks up `.../claims/emailaddress`, `.../claims/givenname` and `.../claims/surname` when present; a user without them can still log in.

Nautobot supports one SAML identity provider at a time.

### Configure and start

```bash
./setup.sh -v 3.3 --with-sso          # OIDC; --with-sso=saml for SAML
# edit .env: fill in the AAD_* values (table below)
./setup.sh -v 3.3 --build --start --wait
```

`--with-sso` only writes `NAUTOBOT_SSO_BACKEND` to `.env`; the setting then stays on for later runs. `--start` refuses to run while a required value is empty. Later runs keep the version in `.env` unless you pass `-v`; `-v` to an unsupported train is refused while SSO is on. `--without-sso` switches SSO off and keeps the `AAD_*` values. The local login form stays available either way, so the `admin` account `setup.sh` created remains a break-glass login.

To apply a change to an `AAD_*` value on a running stack, run `docker compose up -d`. After changing the version, rebuild as well (`--build`, which pulls a fresh base image while SSO is on).

| Variable | Protocol | Maps to | Example |
|---|---|---|---|
| `NAUTOBOT_SSO_BACKEND` | both | which backend is enabled | `oidc`, `saml`, or empty (off) |
| `AAD_ROLES_GROUP_NAME` | both | `SSO_CLAIMS_GROUP`: the **name of the claim** that carries the roles, not a group name. Empty = `roles` (OIDC) or `http://schemas.microsoft.com/ws/2008/06/identity/claims/role` (SAML). | `roles` |
| `AAD_SUPERUSER_GROUPS` | both | `SSO_SUPERUSER_GROUPS` (comma-separated; spaces trimmed, empty entries dropped) | `nautobot-admins` |
| `AAD_STAFF_GROUPS` | both | `SSO_STAFF_GROUPS` (same format) | `group-x,group-y` |
| `AAD_OAUTH2_TENANT_ID` | oidc, required | `SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_TENANT_ID` | `00000000-0000-0000-0000-000000000000` |
| `AAD_OAUTH2_KEY` | oidc, required | `SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_KEY` | `<application-client-id>` |
| `AAD_OAUTH2_SECRET` | oidc, required | `SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_SECRET` | `<client-secret>` |
| `AAD_SAML_SP_ENTITY_ID` | saml, required | `SOCIAL_AUTH_SAML_SP_ENTITY_ID` (the Identifier you entered in Entra) | `https://nautobot.example.com/` |
| `AAD_SAML_IDP_ENTITY_ID` | saml, required | IdP `entity_id` ("Microsoft Entra Identifier") | `https://sts.windows.net/00000000-…/` |
| `AAD_SAML_IDP_SSO_URL` | saml, required | IdP `url` ("Login URL") | `https://login.microsoftonline.com/00000000-…/saml2` |
| `AAD_SAML_IDP_CERT` | saml, required | IdP `x509cert` (one-line Base64 body) | `MIIC8D…` |

A required value that is missing stops Nautobot at startup with an `ImproperlyConfigured` error naming the variable; the error never contains the value. To sync only some roles into Nautobot groups, set Nautobot's own `NAUTOBOT_SSO_SYNC_GROUPS` (superuser/staff still come from the whole claim).

Every role in the claim becomes a Nautobot **group** of the same name, created on first sight with no permissions. Grant permissions to those groups in **Admin → Permissions**. Superusers need none.

### Login page

With SSO on, the login page shows **Continue with SSO** first, with a **Sign in with a local account** button below it. Clicking that shows the username/password form, with the cursor in the username field; after a failed local login the form is shown straight away. The form stays for local accounts, such as the superuser `setup.sh` created, so you can still get in if Entra is unavailable. Turning SSO off restores Nautobot's stock login page.

This is a small override, `templates/sso/login.html`, that builds on Nautobot's own login page: CSS moves the SSO button up, and a short script collapses the local form behind the button. Only that script hides the form, and only after it has found the parts of the page it needs, so with JavaScript off, or if a Nautobot upgrade changes the page, the form is simply shown (and if the CSS stops matching, the stock layout shows, with the SSO button below the form); `tests/test_sso_config.py` flags this. The stock page also shows if the containers can't read `templates/` (e.g. a checkout made with a restrictive umask). `setup.sh` checks this in step [7/7] and repairs it; by hand it is `chmod -R o+rX templates`, then `docker compose restart nautobot`. To add a note for your users as well, set `NAUTOBOT_BANNER_LOGIN` in `.env` (Markdown, shown above the login form) or use **Admin → Configuration → Banners**.

### Verify a login

1. In a private browser window, open `https://nautobot.example.com/login/` and click **Continue with SSO**. Entra should send you back logged in.
2. As an admin, open **Admin → Users → the new user** and check that **Superuser status / Staff status** and **Groups** match the user's Entra roles.
3. Check the claim Nautobot received. For OIDC, the ID token is stored with the user's social-auth record, and this prints only its `roles` claim:

   ```bash
   docker compose exec nautobot nautobot-server nbshell --command '
   import base64, json
   from social_django.models import UserSocialAuth
   token = UserSocialAuth.objects.filter(user__username="<username>").latest("modified").extra_data["id_token"]
   payload = token.split(".")[1]
   print(json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))).get("roles"))'
   ```

   Do this once for a user assigned a **non-admin** role. A list such as `['nautobot-operators']` confirms Entra sends the claim to every assigned user, which is what the access model below relies on. `None` means the claim is absent: see [troubleshooting](#sso-login-works-but-groupsflags-dont-change).
4. Change that user's role in Entra and log in again. The groups and flags should follow.

### How access is decided

> **Warning — sync replaces access at every SSO login.** Groups and the superuser/staff flags of an SSO user are overwritten from the token each time they log in. Groups added by hand in Nautobot to an SSO user are removed at their next login. Manage access in Entra.

- **Role changed or removed in Entra:** takes effect at the user's **next SSO login**, not before.
- **User unassigned or disabled in Entra:** they can no longer sign in, but **Nautobot is not told.** Their superuser/staff flags stay set in the database, existing browser sessions run until they expire, and **their API tokens keep working.** When offboarding, also deactivate the user in **Admin → Users** (untick *Active*) and delete their API tokens.
- **Missing claim:** Nautobot treats a token *without* the roles claim as "say nothing": access stays as it was and a warning is logged. An *empty* claim revokes all groups and flags. Microsoft's documentation does not state whether Entra omits `roles` or sends it empty for a user with no role; its general rule is that claims are only present when they have a value. With **Assignment required? = Yes**, a user must be assigned to the app to sign in, and assigning a user to an app that defines app roles normally means picking a role, so a user losing all roles can't log in at all. That's why step 4 of the setup is not optional. One exception: an assignment made before the app had roles (or through the API without a role) is *Default Access*, which carries no role. Check **Users and groups** for assignments whose role reads *Default Access* and replace them. Step 3 of *Verify a login* confirms the claim is present for an assigned user.
- **Usernames:** OIDC users are named from the token's display name (python-social-auth's Azure AD behavior); SAML users from their UPN. Switching protocols later creates new accounts.

## Troubleshooting

Issues that have come up enough to be worth documenting. Each entry says what you'll see, why it happens, and how to recover.

### `docker compose build` fails with "NAUTOBOT_VERSION is not set"

You ran `docker compose build` (or `up`) without first running `setup.sh`. Compose's `:?` guard refuses to interpolate an empty version tag.

**Fix:** `./setup.sh` (or `./setup.sh -v <version>` if you want a specific Nautobot release) generates `.env` with the right variable. Then `docker compose build` works.

### `docker compose ps` shows nautobot stuck in "health: starting" for several minutes

Expected on first boot. Nautobot runs migrations for every installed App on startup, which can take 5-15 minutes the first time depending on App count and host performance. The `start_period: 900s` in the compose healthcheck is sized for this. Watch progress with `docker compose logs -f nautobot`.

If it's been more than 20 minutes, see the next item.

### `nautobot reported unhealthy` after a long start

Migration crashed. Look at the recent log lines:

```bash
docker compose logs --tail 200 nautobot
```

Common causes:

- **App migration error** (a particular App's schema change failed against your existing DB). Roll the App back in `requirements-{major}.x.txt`, rebuild, restart. If you can't recover, `./reset.sh` is the nuclear option.
- **DB connection failure** mid-migration (the db container went unhealthy). Check `docker compose logs db` for OOM or disk-full conditions.

### `celery_worker` or `celery_beat` reports unhealthy

Both healthchecks read files the Nautobot processes touch themselves, so no Django boot happens per check:

- **Worker** — `/tmp/nautobot_celery_worker_ready` must exist and `/tmp/nautobot_celery_worker_heartbeat` must have been touched within 30 s (the worker touches it every second). These files exist only when `NAUTOBOT_CELERY_HEALTH_PROBES_AS_FILES=true`, which `docker-compose.yml` sets on the worker, and only on **Nautobot ≥ 2.4.24 / ≥ 3.0.1**. Every `setup.sh -v` train (2.4, 3.0, 3.1, 3.2, 3.3) resolves to a release above that floor; a hand-pinned patch tag below it fails the check permanently.
- **Beat** — `/tmp/nautobot_celery_beat_heartbeat` must have been touched within 60 s (beat touches it every scheduler tick, ≤ 5 s apart; Nautobot ≥ 2.2.0, no opt-in).

The check prints why it failed. Read the last few results:

```bash
docker inspect --format '{{range .State.Health.Log}}{{.Start}} exit={{.ExitCode}} {{.Output}}{{"\n"}}{{end}}' nautobot-celery-worker | tail -3
```

If the files are missing on a supported version, the process is genuinely stuck or never reached ready — `docker compose logs --tail 100 celery_worker` (or `celery_beat`) shows why. If the heartbeat is stale but the process is alive, the worker has lost its broker connection (Nautobot 3.2+ stops the heartbeat when Redis is unreachable); check `docker compose logs redis`.

### `--with-nfv-jobs` stops with "REFUSED (no Celery worker)"

The repo sync and the bootstrap run are Celery tasks, and Nautobot answers `503 Service Unavailable` ("No celery workers running") to every request that would queue one while no worker is registered. `--wait` only waits for the web container, and a `--build --start` run usually recreates the worker too, which then needs another 30-60 s to register. The bring-up therefore retries the 503 for up to 5 minutes; this refusal means no worker registered in that time.

**Fix:** `docker compose ps celery_worker` should show `healthy`. If it doesn't, `docker compose logs --tail 100 celery_worker` shows why (see [`celery_worker` or `celery_beat` reports unhealthy](#celery_worker-or-celery_beat-reports-unhealthy)). Once it is healthy, re-run only the bring-up, without `--build`/`--start` so nothing is recreated: `./setup.sh --with-nfv-jobs`.

### `--with-nfv-jobs` stops with "REFUSED (Nautobot API error)" or "REFUSED (Nautobot API unreachable)"

A Nautobot API call in the bring-up failed. The message names the call, the HTTP status and Nautobot's reason. Common causes: `401`/`403` means `NAUTOBOT_SUPERUSER_API_TOKEN` in `.env` doesn't match a token in Nautobot (see ["I lost the admin password / API token"](#i-lost-the-admin-password--api-token)); `400` on `POST /extras/git-repositories/` means a repository with that name already exists under a different URL (rename it, or set `NFV_JOBS_REPO_URL` to match it); "unreachable" means nothing answered on `https://localhost` — check `docker compose ps nautobot`.

**Fix:** correct the cause, then re-run `./setup.sh --with-nfv-jobs` (it is idempotent).

### `./load-test-data.sh` fails with unique-constraint errors

The script is **fresh-install only** by design — the seed produces deterministic IDs, so a second run on the same DB collides on the first table. Recovery from a partial run requires a clean DB:

```bash
./reset.sh
./setup.sh --build --start --wait
./load-test-data.sh
```

`load-test-data.sh` already prunes the known-orphan content-types from the nautobot-ssot 4.2.2 upstream bug before invoking `generate_test_data`. If you hit a *new* orphan-content-type pattern (different table name in a `ProgrammingError` or `AttributeError`), the workaround scaffold is in [`load-test-data.sh`](load-test-data.sh)'s phase `[2/4]` — extend it there.

### "I edited `nautobot_config.py` and nothing changed"

The config is bind-mounted, so Nautobot doesn't auto-reload it. After any edit:

```bash
docker compose restart nautobot celery_worker celery_beat
```

No rebuild needed.

### "I edited `requirements.txt` and rebuilt but my changes were ignored"

`requirements.txt` is a symlink to `requirements-{major}.x.txt` (set by `setup.sh`). Edit the *target* file (e.g. `requirements-3.x.txt`) and then rebuild:

```bash
vim requirements-3.x.txt
docker compose build
docker compose up -d
```

### "Job code for this job is not currently installed or loadable"

Nautobot knows the Job, but the web container can't load its code. For the project's own Jobs (**TACACS+** and **Firmware**), this repairs the file permissions, and recreates the containers if a setting or folder was missing:

```bash
./setup.sh --build --start
```

Usual causes:

- **The file isn't readable.** On a server with a strict `umask`, `git pull` writes files that only your user can read, but Nautobot runs as another user. Run `setup.sh` after a pull. This must print the file's text, not "Permission denied": `docker compose exec nautobot head -3 /opt/nautobot/jobs/composer_tacacs/__init__.py`
- **The container is older than the setting.** The TACACS+ Jobs need `tacacs` in the output of `docker compose exec nautobot printenv COMPOSE_PROFILES` (the firmware Jobs need `firmware`).

If neither is it, `docker compose logs nautobot | grep "Unable to load module"` shows the error.

### TACACS+: every AD login fails with "No answer from LDAP backend."

This checks the settings, the connection, the certificate, the bind account, the user and its groups, one after the other, and says what is wrong:

```bash
./tacacs/troubleshoot.sh USERNAME
```

If AD refuses the bind account, `./tacacs/troubleshoot.sh --manual` goes through it step by step: it asks for the name and password, tries them instead of those in `.env`, and says what to change there.

If AD still answers `52e` to a name and password that you are sure of, take this project out of the test. [`tacacs/ad_login_test.py`](tacacs/ad_login_test.py) needs only Python 3.8 or newer, so copy it to any computer that reaches the domain controller (Windows and macOS too):

```bash
python3 ad_login_test.py dc1.ad.example.com
```

It sends one login straight to AD. If AD refuses that too, the cause is the name, the password, the account or AD: the script lists what to check, and what to ask the AD admin.

It changes nothing and needs no rebuild. It never prints passwords, but does print names of servers, users and groups. AD counts a refused password toward its lockout limit.

Or try to log in, then look for the cause just above that message:

```bash
docker compose logs --tail 50 tacacs
```

| Log says | Fix |
|---|---|
| `TACACS_AD_URLS entry '…' can't be read` | Write `ldaps://dc1.example.com:636`, with a space between two servers. |
| `no active server available` | The container can't reach the domain controller: check the name, DNS and port 636. |
| `invalidCredentials` after the DN of the bind account | Correct `TACACS_AD_BIND_DN` or `TACACS_AD_BIND_PASSWORD`. |
| `CERTIFICATE_VERIFY_FAILED` | See the next section. |

`result for user … is NFD` means that AD has no such user under `TACACS_AD_BASE_DN`; `denied by ACL`, that the user is in neither group.

**On an image from before 2026-12-30** the cause isn't logged; rebuild it. An older one can also have the following bug.

In the TACACS access log (`/var/lib/tac_plus-ng/log/access/<date>.log` inside the `tacacs` container), every user, valid or not, shows `login failed (backend error) [No answer from LDAP backend.]`, even though the directory is reachable over LDAPS.

Cause: an upstream bug in `mavis_tacplus_ldap.py`, added in commit `cee4709` ("enable TCP keepalives", 2026-08-01) and still on master. The module calls `setsockopt()` on `conn.strategy.connection`. Under ldap3's sync strategy that's the ldap3 `Connection` object, not a socket. The resulting `AttributeError` is swallowed by a bare `except:` and reported as "No answer from LDAP backend."

`tacacs/Dockerfile` patches the line to use `conn.socket`, with a `grep` guard that fails the build if upstream changes it, so a commit bump forces a re-check. If you see this symptom, rebuild the image: `docker compose build tacacs && docker compose up -d --no-deps tacacs`.

### TACACS+: AD logins fail after enabling LDAPS validation

A certificate problem shows up in the access log only as `No answer from LDAP backend.`, so the entrypoint checks each `ldaps://` URL at container start and names the problem:

```bash
docker compose logs tacacs | grep 'AD TLS check'
```

| Log says | Fix |
|---|---|
| `certificate verify failed: unable to get local issuer certificate` | The DC cert isn't signed by a trusted CA. Install [your organization's root CA](#organization-ca): `./setup.sh --ca FILE`. |
| `doesn't match any name in ['<ip>']` | `TACACS_AD_URLS` uses an IP the certificate doesn't carry. Set `TACACS_AD_TLS_NAME` to the certificate's DNS name, or use that name in the URL. |
| `EE certificate key too weak` | The DC's own certificate has an RSA key under 2048 bits. Have it reissued with 2048 bits or more, or use another DC. Until then, set `TACACS_AD_TLS_ALLOW_SHORT_KEY=true` in `.env` and run `docker compose up -d --no-deps tacacs`. |
| `TACACS_AD_CA_FILE=… does not exist` | Fix the path; it's the path *inside* the container (`/secrets/tacacs/...` or `/certs/ca/...`). |
| `certificate has expired` | Renew the DC certificate, then re-export its CA if the CA changed. |

`TACACS_AD_TLS_VERIFY=false` is the (lab-only) escape hatch; the entrypoint logs a WARNING while it's set. It turns off the certificate check, not encryption: an `ldap://` URL then uses StartTLS, so a DC without TLS refuses every login (there is no cleartext LDAP).

### TACACS+: AD login behavior from the MAVIS hardening

`tacacs/patch_mavis.py` adjusts upstream's LDAP module at build time: it applies one patch (skip disabled accounts) and checks that upstream's own fixes for the rest are still there. Each patch anchor and each check must match exactly once, or the build fails, so a version bump that drops a fix can't slip through. The visible effects:

| You see | Why | What to do |
|---|---|---|
| A **disabled** AD account is refused even for authorization-only lookups | The AD user filter excludes `userAccountControl` bit 2. Upstream returned group membership (e.g. priv 15) for disabled users on INFO lookups. | Expected. |
| A user who is in a group called `NetAdmins` gets no privilege | With `TACACS_AD_GROUP_BASE_DN` set, only `CN=<group>,<that DN>` counts. | Put the user in the real group, or fix `TACACS_AD_GROUP_BASE_DN`. |
| `ERROR: TACACS_AD_URLS entry 'ldap://…' is not ldaps:// and is IGNORED` | Only `ldaps://` is supported here (upstream now forces StartTLS on `ldap://`, which this stack doesn't configure or test). | Use `ldaps://`. |
| `ERROR: TACACS_AD_TLS_NAME entry '…' contains '*', ignored` | ldap3 treats `*` as "accept any certificate name". | List the real name(s). |
| Each failed login counts **once** toward AD lockout | Older upstream re-bound as the *previous* user on the next request, so failures counted twice. Upstream now binds users on a separate connection; the build checks that this is still so. | Expected. |

### SSO: Nautobot won't start after enabling SSO

`docker compose logs nautobot` ends in `ImproperlyConfigured`:

- **`AAD_… must be set when NAUTOBOT_SSO_BACKEND=…`** — fill in the named value in `.env`, then `docker compose up -d`.
- **`Entra ID SSO needs Nautobot 2.4.49+ or 3.3.1+ (running X)`** — the running image is too old, or on an unsupported train (3.0–3.2): switch with `./setup.sh -v 3.3`. A floating train such as `-v 2.4` can still be an old locally cached base image: rebuild with `docker compose build --pull`, then `docker compose up -d`. Or switch SSO off with `./setup.sh --without-sso`.

### SSO: Entra shows an error instead of returning to Nautobot

- **Redirect URI mismatch** — the URI registered in Entra must equal `https://<the address in the browser>/complete/azuread-tenant-oauth2/` (OIDC) or `/complete/saml/` (SAML) exactly, trailing slash and port included.
- **User not assigned to the application** — expected with *Assignment required? = Yes* for users without a role assignment. Assign them a role.
- **Invalid client secret** — the secret expired, or the secret's ID was pasted instead of its Value.

### SSO: the browser shows an empty response on the way back from Entra

The browser reports `ERR_EMPTY_RESPONSE` (or "connection reset") on `/complete/…`, and `docker compose logs nautobot` shows `invalid request block size: … (max 4096)`. The callback URL carries a long authorization code, and with cookies it no longer fits in uWSGI's request-header buffer. `docker-compose.yml` sets the buffer to 32768 bytes (`NAUTOBOT_UWSGI_BUFFER_SIZE`); an install from before that change still has the image's 4096. Update the repository and run `docker compose up -d`. If the log reports a block size above 32768, set `NAUTOBOT_UWSGI_BUFFER_SIZE=65535` (uWSGI's maximum) in `.env` and run `docker compose up -d` again.

### SSO: login works but groups/flags don't change

Group sync logs a warning when the claim is missing: `docker compose logs nautobot | grep -i "claim from SSO"`. The warning lists the names of the claims the token *did* contain; it never logs their values. Common causes:

- **The user has no app role.** The assignment has no role, or *Assignment required?* is off and the user isn't assigned. Fix the assignment in Entra.
- **The claim name doesn't match.** `AAD_ROLES_GROUP_NAME` must be the claim's exact name: `roles` for OIDC, or the role claim type for SAML (`http://schemas.microsoft.com/ws/2008/06/identity/claims/role` unless you renamed it). Empty uses the right default.
- **The roles are on a different app.** App roles must be defined on the same app registration whose client ID (OIDC) or enterprise application (SAML) Nautobot uses.
- **SAML only:** the role claim is not issued. Check *Attributes & Claims*.

When a claim *is* present, roles that are not in `AAD_SUPERUSER_GROUPS` / `AAD_STAFF_GROUPS` still become groups but grant no flags. Compare spellings exactly; matching is case-sensitive.

### GitLab won't start — port 8080 / 8443 / 2222 already in use

The GitLab opt-in profile binds 8080 (HTTP), 8443 (HTTPS), and 2222 (SSH) on the host. If something else on the host is using one of those, GitLab fails to start.

**Fix:** stop the other service, or edit the `gitlab.ports` in `docker-compose.yml` to bind to different host ports (e.g. `"18080:80"`).

### Firmware download returns `403 Forbidden`

Two common causes:

- **Network ACL** — the client's source IP isn't in `FIRMWARE_ALLOWED_CIDRS`, or Docker's NAT is masking the real source IP (see [Restricting source networks](#restricting-source-networks)). Confirm what nginx rendered: `docker exec nautobot-firmware-download cat /etc/nginx/firmware/allow.conf`.
- **Listing a folder** — requesting `/images/` or any directory returns `403` by design (directory listing is off). Request the full file path instead.

If one file 403s and others don't, it may not be world-readable (nginx runs as its own user), for example after copying it in by hand. Fix it with `docker exec nautobot-firmware-download chmod 644 "/srv/<file>"`.

### Old `:9080` download URLs after the move to port 80

Images registered **before** the firmware HTTP endpoint moved from `:9080` to port 80 keep their stored `download_url` — Nautobot hands the recorded URL to the device verbatim. Those URLs **continue to work**: the same nginx listener is also published on `FIRMWARE_HTTP_LEGACY_PORT` (default `9080`) precisely for this. Converge at your leisure by re-running the **Register IOS-XE Image** job (or editing `SoftwareImageFile.download_url`) so records use the port-less form, then retire the legacy mapping with a `ports: !override` block in `docker-compose.override.yml`. If a device *does* fail with an opaque copy error (`%Error opening ... (I/O error)`) on a `:9080` URL, check that the legacy port is still published (`docker port nautobot-firmware-download`) and not blocked by a firewall rule written for port 80 only.

### Firmware server ports already in use (`9443` / `80`)

Another process holds one of the firmware host ports. Port `80` in particular is contested: the prod Caddy overlay binds it for ACME/redirect, and anything else on the host serving plain HTTP will too. Change the offending `FIRMWARE_*_PORT` in `.env` and re-run the `up` command, or set `FIRMWARE_BIND_ADDRESS` to a specific interface IP so the bind is narrower.

### Linux only: jobs in `./jobs/` aren't visible to Nautobot, or "Permission denied"

Bind-mounted files take the host UID/GID on Linux. The container's nautobot user is UID/GID 999. If your host UID is different, the container can't read your job files.

**Fix:** `sudo chown -R 999:999 ./jobs` (this is what `setup.sh` does on the directory itself, but new files you `git pull` or `cp` in keep their host ownership until you re-chown).

### Postgres won't start after pulling project updates

The image tag bumped a major version (e.g. 16 → 17). Postgres data volumes aren't compatible across major versions. See the [Upgrade PostgreSQL (major version)](#upgrade-postgresql-major-version) section above for the dump-and-restore procedure.

### "How do I see what version of Nautobot is running?"

```bash
docker compose exec nautobot nautobot-server version
```

Or check `.env`'s `NAUTOBOT_VERSION` line for the image tag in use.

### "I lost the admin password / API token"

Both are in `.env` (file mode 0600). If `.env` is also gone:

```bash
docker compose exec nautobot nautobot-server changepassword admin
docker compose exec nautobot nautobot-server drf_create_token admin
```

## Production Considerations

The repository ships [`docker-compose.override.prod.yml.example`](docker-compose.override.prod.yml.example) — copy it to `docker-compose.override.yml` (already gitignored), edit for your environment, and Compose will merge it on top of `docker-compose.yml` automatically. The example layers in:

- **A Caddy reverse proxy** with automatic Let's Encrypt TLS — public 80/443 land on Caddy, Nautobot's own port binds only to localhost.
- **Memory limits** on every service so a runaway job can't OOM the host.
- **Notes** on what's deliberately left for you to wire up: external backup destination, managed Postgres/Valkey, SSO/LDAP/SAML auth.

```bash
cp docker-compose.override.prod.yml.example docker-compose.override.yml
# Edit docker-compose.override.yml + create a Caddyfile alongside it (both gitignored).
# Then update .env for production and bring the stack up:
./setup.sh -v 3.3 --build --start --wait
```

Other items the override doesn't (and shouldn't) handle for you:

- **Set `NAUTOBOT_ENV=production`** in `.env` once you've pivoted beyond lab use. This locks `reset.sh` and `load-test-data.sh` behind the deliberately-verbose `--allow-production-destroy` flag and forces typed env-name confirmation for `restore.sh`. See [Environment tier guard](#environment-tier-guard).
- **Set `NAUTOBOT_ALLOWED_HOSTS`** to your actual FQDN(s). `*` is fine for lab; not for production. The stack's internal names are added for you.
- **Set `NAUTOBOT_CSRF_TRUSTED_ORIGINS`** in `.env` to the proxy's origin (e.g. `https://nautobot.example.com`). Secure cookies are already on.
- **Firewall the published ports.** On Linux, ports Docker publishes (443, and the add-ons' 49, 80, 8800, 9443) bypass ufw and firewalld's normal input rules: filter them in the `DOCKER-USER` iptables chain, or bind add-ons to a management IP with their `*_BIND_ADDRESS` settings.
- **Use strong, unique passwords** for Postgres and the superuser account. `setup.sh` generates 24-char random ones, but if you've reused or weakened them, regenerate.
- **Back up Postgres, media and secrets regularly** — run `./backup.sh --set-passphrase` once to include the secrets. `./backup.sh` writes to `./backups/` by default; point `--dir` at a path your existing backup tooling replicates/snapshots/uploads.
- **Consider managed Postgres and Valkey** (RDS/Cloud SQL, ElastiCache/Memorystore) for HA deployments — drop the matching service from compose and point `NAUTOBOT_DB_HOST` / `NAUTOBOT_REDIS_HOST` externally.

- **Container log rotation is already configured** (`max-size: 10m`, `max-file: 5` per service). Increase the retention in `docker-compose.yml`'s `x-default-logging` anchor if you don't have an external log aggregator.

### Running as a systemd service (Linux)

The compose file already uses `restart: unless-stopped` on every service, so as long as the Docker daemon is enabled (`systemctl enable docker`) the stack comes back after a reboot on its own. **You don't need a systemd unit for that.**

Add one if you want `systemctl` ergonomics: a unified start/stop interface, journald integration for the wrapper-level events, and ordering against other system units. The repo includes [`install-systemd.sh`](install-systemd.sh) — a small wrapper around the unit template at [`systemd/nautobot-composer.service`](systemd/nautobot-composer.service):

```bash
# Install pointing at the current project directory
sudo ./install-systemd.sh

# Or copy to /opt/nautobot-composer first for a stable system location
sudo cp -r . /opt/nautobot-composer
cd /opt/nautobot-composer
sudo ./install-systemd.sh

# Inspect before activating
sudo ./install-systemd.sh --no-enable
sudo systemctl cat nautobot-composer
sudo systemctl enable --now nautobot-composer

# Uninstall (stops, disables, removes the unit)
sudo ./install-systemd.sh --uninstall
```

The installer renders the template with the correct `WorkingDirectory` (the script's own location by default, overridable with `--path`), writes it to `/etc/systemd/system/`, runs `daemon-reload`, and enables the unit. It refuses to run anywhere other than Linux + systemd, and refuses to run as a non-root user.

If you'd rather do the install by hand, the template at [`systemd/nautobot-composer.service`](systemd/nautobot-composer.service) ships with `WorkingDirectory=/opt/nautobot-composer`; copy it to `/etc/systemd/system/`, edit that line if needed, then `daemon-reload && enable --now`.

`ExecStart` runs `docker compose up -d`; `ExecStop` runs `docker compose down --remove-orphans` (the flag makes `systemctl stop` take down the *whole* stack, including profile containers started ad hoc with `--profile X up` or left over after a profile was disabled). The unit `Requires=docker.service`, so if Docker is offline it won't start. `Type=oneshot` + `RemainAfterExit=yes` keep the unit reported as `active (exited)` while the containers run independently of systemd.

**Opt-in add-ons and the unit:** no unit edits are needed for [GitLab](#gitlab-optional) or the [firmware server](#firmware-server-optional). Compose reads `COMPOSE_PROFILES` from the `.env` file in `WorkingDirectory`, so profiles enabled there (via `./setup.sh --with-gitlab --with-firmware`) are started and stopped by the unit like any core service.

**macOS / Windows:** the equivalent is Docker Desktop's "Start when you sign in" setting (default on). The compose `restart` policy then handles reboot survival. macOS launchd / Windows service-manager configurations aren't shipped here because Docker Desktop on those platforms is intended for interactive sessions, not unattended servers.

## License

This deployment configuration is provided under the [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0) license, consistent with Nautobot itself.
