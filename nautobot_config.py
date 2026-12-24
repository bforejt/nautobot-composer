"""Nautobot Configuration — Docker Compose Deployment.

This file overrides settings from nautobot.core.settings.  Most values are
pulled from environment variables so the same image can be deployed across
dev / staging / production without modification.

Reference: https://docs.nautobot.com/projects/core/en/stable/user-guide/administration/configuration/
"""

import importlib.util
import os
import re

import nautobot
from django.core.exceptions import ObjectDoesNotExist
from nautobot.core.settings import *  # noqa: F403  pylint: disable=wildcard-import,unused-wildcard-import
from nautobot.core.settings_funcs import is_truthy, parse_redis_connection

# ---------------------------------------------------------------------------
# Debug & Testing
# ---------------------------------------------------------------------------
DEBUG = is_truthy(os.getenv("NAUTOBOT_DEBUG", "False"))


def _env_int(name, default):
    """Integer environment variable; unset or blank means the default."""
    value = os.getenv(name, "").strip()
    return int(value) if value else default


# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
# Core builds LOGGING before this file runs, so the level is applied to it
# here (assigning LOG_LEVEL alone changes nothing).  NAUTOBOT_DEBUG=True
# always logs at DEBUG (generated .env files carry NAUTOBOT_LOG_LEVEL=INFO);
# an unknown level falls back to INFO rather than stopping Nautobot.
LOG_LEVEL = os.getenv("NAUTOBOT_LOG_LEVEL", "").strip().upper()
if DEBUG:
    LOG_LEVEL = "DEBUG"
elif LOG_LEVEL not in ("DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"):
    LOG_LEVEL = "INFO"
if "nautobot" in LOGGING.get("loggers", {}):  # noqa: F405
    LOGGING["loggers"]["nautobot"]["level"] = LOG_LEVEL  # noqa: F405
    for _handler in LOGGING.get("handlers", {}).values():  # noqa: F405
        _handler["level"] = LOG_LEVEL

# ---------------------------------------------------------------------------
# Security
# ---------------------------------------------------------------------------
# Comma- or space-separated.  Unless it is '*', the names the stack itself
# uses are always added: the healthcheck calls http://localhost:8080, and
# tacacs / answer-service call http://nautobot:8080.  Without them, setting
# only the public name keeps Nautobot unhealthy and the stack from starting.
ALLOWED_HOSTS = re.split(r"[,\s]+", os.getenv("NAUTOBOT_ALLOWED_HOSTS", "*").strip())
ALLOWED_HOSTS = [host for host in ALLOWED_HOSTS if host] or ["*"]
if "*" not in ALLOWED_HOSTS:
    ALLOWED_HOSTS += [host for host in ("localhost", "127.0.0.1", "[::1]", "nautobot") if host not in ALLOWED_HOSTS]
SECRET_KEY = os.getenv("NAUTOBOT_SECRET_KEY")

# Browsers only reach Nautobot over HTTPS (443 here, or the Caddy overlay),
# so the session and CSRF cookies are never sent over plain HTTP — e.g. to
# the firmware server's port 80 on the same host.  The internal HTTP port
# (8080) is used by containers with API tokens, not cookies.
SESSION_COOKIE_SECURE = True
CSRF_COOKIE_SECURE = True
# Tell browsers to use HTTPS only for this host (seconds; 0 = off).  Leave
# it off until the certificate is the one you keep: browsers then refuse
# a certificate warning for that long.
SECURE_HSTS_SECONDS = _env_int("NAUTOBOT_HSTS_SECONDS", 0)
# Behind a proxy on another name (e.g. the Caddy overlay), list its origin
# in NAUTOBOT_CSRF_TRUSTED_ORIGINS (read by Nautobot core).

# ---------------------------------------------------------------------------
# Database — PostgreSQL
# ---------------------------------------------------------------------------
DATABASES = {
    "default": {
        "NAME": os.getenv("NAUTOBOT_DB_NAME", "nautobot"),
        "USER": os.getenv("NAUTOBOT_DB_USER", "nautobot"),
        "PASSWORD": os.getenv("NAUTOBOT_DB_PASSWORD", ""),
        "HOST": os.getenv("NAUTOBOT_DB_HOST", "db"),
        "PORT": os.getenv("NAUTOBOT_DB_PORT", "5432"),
        "CONN_MAX_AGE": _env_int("NAUTOBOT_DB_CONN_MAX_AGE", 300),
        "ENGINE": os.getenv("NAUTOBOT_DB_ENGINE", "django.db.backends.postgresql"),
    }
}

# ---------------------------------------------------------------------------
# Redis — Caching & Celery Broker
# ---------------------------------------------------------------------------
# Nautobot core's defaults are used: the cache in Redis DB 1, the Celery
# broker in DB 0 (NAUTOBOT_REDIS_* variables).  Keep them apart: every
# container start clears the cache (post_upgrade), which empties its whole
# Redis database — in DB 0 that would delete queued jobs.

# ---------------------------------------------------------------------------
# Nautobot Application Settings
# ---------------------------------------------------------------------------

# Metrics endpoint (/metrics) for Prometheus scraping.  setup.sh writes
# NAUTOBOT_METRICS_AUTHENTICATED=True (a login or API token is needed);
# unset — an .env from before it existed — keeps Nautobot's default, open.
METRICS_ENABLED = is_truthy(os.getenv("NAUTOBOT_METRICS_ENABLED", "True"))
METRICS_AUTHENTICATED = is_truthy(os.getenv("NAUTOBOT_METRICS_AUTHENTICATED", "False"))

# Maximum page size for REST API list endpoints: Nautobot's default (1000)
# unless NAUTOBOT_MAX_PAGE_SIZE is set (read by core; 0 = unlimited).

# Opt out of anonymous installation metrics.
INSTALLATION_METRICS_ENABLED = is_truthy(
    os.getenv("NAUTOBOT_INSTALLATION_METRICS_ENABLED", "False")
)

# Branding — uncomment and customise to white-label the UI:
# BRANDING_TITLE = "My Network SoT"
# BRANDING_PREPENDED_FILENAME = "mysot"

# External authentication (REMOTE_AUTH / SSO / LDAP) — configure as needed.
# See: https://docs.nautobot.com/projects/core/en/stable/user-guide/administration/configuration/authentication/

# ---------------------------------------------------------------------------
# Single sign-on — Microsoft Entra ID (opt-in; README: "Entra ID SSO")
# ---------------------------------------------------------------------------
# NAUTOBOT_SSO_BACKEND selects the protocol ('./setup.sh --with-sso[=saml]'):
#   empty — SSO off, local logins only (default)
#   oidc  — OAuth2/OIDC, social_core AzureADTenantOAuth2 (single tenant)
#   saml  — SAML 2.0, social_core SAMLAuth with one Entra IdP
# Either way the local login form stays, so the setup.sh superuser remains a
# break-glass account.  Roles from the token are synced by Nautobot's built-in
# nautobot.extras.group_sync on every SSO login.  It replaces the user's
# groups and staff/superuser flags with what the claim says, so manual group
# assignments for SSO users are overwritten.
from django.core.exceptions import ImproperlyConfigured  # noqa: E402

# SSO is supported on the 2.4 LTM train and on 3.3 onwards.  These floors
# have the built-in group_sync this config relies on (an empty claim revokes
# access; the SSO response, which carries the tokens, is never logged) and
# the fix for GHSA-37vj-hj5p-776g (templates could read other users' stored
# SSO tokens).  3.0-3.2 are refused: none of them received that fix.
SSO_MIN_VERSIONS = {(2, 4): (2, 4, 49), (3, 3): (3, 3, 1)}
SSO_MIN_VERSION_FROM_3_4 = (3, 4, 0)


def _sso_version_supported(version):
    """Return True if SSO is supported on this Nautobot release."""
    match = re.match(r"(\d+)\.(\d+)\.(\d+)", version)
    if not match:
        return False
    release = tuple(int(part) for part in match.groups())
    if release >= SSO_MIN_VERSION_FROM_3_4:
        return True
    floor = SSO_MIN_VERSIONS.get(release[:2])
    return floor is not None and release >= floor


def _env_list(name):
    """Comma-separated environment variable -> list: entries trimmed, empties dropped."""
    return [item.strip() for item in os.getenv(name, "").split(",") if item.strip()]


def _env_required(name):
    """Value of a required SSO variable.  The error names the variable, never a value."""
    value = os.getenv(name, "").strip()
    if not value:
        raise ImproperlyConfigured(f"{name} must be set when NAUTOBOT_SSO_BACKEND={SSO_BACKEND}")
    return value


SSO_BACKEND = os.getenv("NAUTOBOT_SSO_BACKEND", "").strip().lower()
if SSO_BACKEND:
    from social_core.pipeline import DEFAULT_AUTH_PIPELINE

    if SSO_BACKEND not in ("oidc", "saml"):
        raise ImproperlyConfigured("NAUTOBOT_SSO_BACKEND must be empty, 'oidc' or 'saml'")
    if not _sso_version_supported(nautobot.__version__):
        raise ImproperlyConfigured(
            f"Entra ID SSO needs Nautobot 2.4.49+ or 3.3.1+ (running {nautobot.__version__}); "
            "rebuild on a supported train ('./setup.sh -v 3.3' then 'docker compose build --pull'), "
            "or unset NAUTOBOT_SSO_BACKEND"
        )

    if SSO_BACKEND == "oidc":
        AUTHENTICATION_BACKENDS = [
            "social_core.backends.azuread_tenant.AzureADTenantOAuth2",
            "nautobot.core.authentication.ObjectPermissionBackend",
        ]
        SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_TENANT_ID = _env_required("AAD_OAUTH2_TENANT_ID")
        SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_KEY = _env_required("AAD_OAUTH2_KEY")
        SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_SECRET = _env_required("AAD_OAUTH2_SECRET")
        _default_claim = "roles"
    else:
        AUTHENTICATION_BACKENDS = [
            "social_core.backends.saml.SAMLAuth",
            "nautobot.core.authentication.ObjectPermissionBackend",
        ]
        # Nautobot's SP.  AuthnRequests are unsigned, so no SP key pair.
        SOCIAL_AUTH_SAML_SP_ENTITY_ID = _env_required("AAD_SAML_SP_ENTITY_ID")
        SOCIAL_AUTH_SAML_SP_PUBLIC_CERT = ""
        SOCIAL_AUTH_SAML_SP_PRIVATE_KEY = ""
        # python3-saml rejects a configuration without these.  They only
        # appear in the SP metadata.
        SOCIAL_AUTH_SAML_ORG_INFO = {
            "en-US": {"name": "nautobot", "displayname": "Nautobot", "url": SOCIAL_AUTH_SAML_SP_ENTITY_ID}
        }
        _saml_contact = {
            "givenName": "Nautobot administrator",
            "emailAddress": os.getenv("NAUTOBOT_SUPERUSER_EMAIL") or "admin@example.com",
        }
        SOCIAL_AUTH_SAML_TECHNICAL_CONTACT = _saml_contact
        SOCIAL_AUTH_SAML_SUPPORT_CONTACT = _saml_contact
        # Don't ask Entra for password authentication specifically
        # (python3-saml's default): users signed in by MFA, Windows Hello or a
        # certificate would be refused instead of logged straight in.
        SOCIAL_AUTH_SAML_SECURITY_CONFIG = {"requestedAuthnContext": False}
        # Nautobot supports a single SAML IdP; its key ("entra") becomes the
        # idp= parameter of the login button.  Only the two claims every
        # Entra token carries are named: social-core fails a login when a
        # NAMED attribute is missing, while email, given name and surname
        # are found under Entra's claim types by its optional defaults.  The
        # object ID is the permanent user ID because, unlike the UPN, it is
        # never renamed or reassigned.
        SOCIAL_AUTH_SAML_ENABLED_IDPS = {
            "entra": {
                "entity_id": _env_required("AAD_SAML_IDP_ENTITY_ID"),
                "url": _env_required("AAD_SAML_IDP_SSO_URL"),
                "x509cert": _env_required("AAD_SAML_IDP_CERT"),
                "attr_user_permanent_id": "http://schemas.microsoft.com/identity/claims/objectidentifier",
                "attr_username": "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/name",
            }
        }
        _default_claim = "http://schemas.microsoft.com/ws/2008/06/identity/claims/role"

    # Entra app roles drive group sync.  AAD_ROLES_GROUP_NAME is the NAME of
    # the token claim that carries them, not a group name.
    SSO_CLAIMS_GROUP = os.getenv("AAD_ROLES_GROUP_NAME", "").strip() or _default_claim
    SSO_SUPERUSER_GROUPS = _env_list("AAD_SUPERUSER_GROUPS")
    SSO_STAFF_GROUPS = _env_list("AAD_STAFF_GROUPS")
    SOCIAL_AUTH_PIPELINE = (*DEFAULT_AUTH_PIPELINE, "nautobot.extras.group_sync.group_sync")
    # The stack only serves HTTPS (443 here, or the Caddy overlay), so the
    # redirect URI registered in Entra is always https://.
    SOCIAL_AUTH_REDIRECT_IS_HTTPS = True
    # Roles are synced only at login: removing someone's Entra role takes
    # effect when their session ends.  Sessions last 12 hours with SSO
    # (Nautobot's default is 2 weeks) unless NAUTOBOT_SESSION_COOKIE_AGE is set.
    SESSION_COOKIE_AGE = _env_int("NAUTOBOT_SESSION_COOKIE_AGE", 43200)
    # SSO-first login page: templates/sso/login.html (bind-mounted by
    # docker-compose.yml) extends Nautobot's login.html, moves the SSO button
    # above the local form and collapses that form behind a "Sign in with a
    # local account" button.  Used only if this container can read
    # it: Django looks up every page's template in this directory first, so
    # an unreadable mount would break every page, not just the login.
    # Otherwise Nautobot's own login page is used.  A new list, so Nautobot's
    # TEMPLATES object isn't changed.
    if os.access("/opt/nautobot/templates/sso/login.html", os.R_OK):
        TEMPLATES = [  # noqa: F405
            {**TEMPLATES[0], "DIRS": [*TEMPLATES[0]["DIRS"], "/opt/nautobot/templates/sso"]},  # noqa: F405
            *TEMPLATES[1:],  # noqa: F405
        ]

# ---------------------------------------------------------------------------
# NAPALM (optional) — used by some Apps for device interaction
# ---------------------------------------------------------------------------
NAPALM_USERNAME = os.getenv("NAPALM_USERNAME", "")
NAPALM_PASSWORD = os.getenv("NAPALM_PASSWORD", "")
NAPALM_TIMEOUT = _env_int("NAPALM_TIMEOUT", 30)


class DeviceCredentials:
    """Device logins for the Golden Config jobs and Device Onboarding's Sync Network Data.

    From the device's Secrets Group (access type Generic); what the group
    doesn't have, or a device without one, uses NAPALM_* from .env.  That is
    how Nautobot's own device tabs do it.  nautobot-plugin-nornir's classes do
    only one or the other: its default reads .env and ignores Secrets Groups.
    A secret that can't be read is an error, not a reason to try another login.
    """

    def __init__(self, params=None):
        pass

    def get_device_creds(self, device):
        # Imported here, not at the top: this file loads before Nautobot is ready.
        from nautobot.extras.secrets.exceptions import SecretError

        def value(secret_type, default):
            if device.secrets_group is None:
                return default
            try:
                return device.secrets_group.get_secret_value("Generic", secret_type, obj=device)
            except ObjectDoesNotExist:
                return default
            except SecretError as err:
                from nornir_nautobot.exceptions import NornirNautobotException

                # Golden Config logs only this type, and passes it on only if
                # it starts with `E1 or `E2.  Anything else can end the job
                # without an error.
                raise NornirNautobotException(f"`E2000:` {device}: {err}") from err

        password = value("password", NAPALM_PASSWORD)
        return value("username", NAPALM_USERNAME), password, value("secret", os.getenv("DEVICE_SECRET")) or password


# ---------------------------------------------------------------------------
# Apps (Plugins)
# ---------------------------------------------------------------------------
# Each App listed in PLUGINS must also be pip-installed (see requirements.txt).
# App-specific configuration goes into PLUGINS_CONFIG.

PLUGINS = [
    "nautobot_plugin_nornir",
    "nautobot_device_lifecycle_mgmt",
    "nautobot_ssot",
    "nautobot_golden_config",
    # "nautobot_chatops",
    "nautobot_circuit_maintenance",
    "nautobot_firewall_models",
    "nautobot_bgp_models",
    "nautobot_device_onboarding",
]

# Data Validation Engine is built into Nautobot 3.0 core.
# On 2.x it must be enabled as a separate app.
if nautobot.__version__.startswith("2."):
    PLUGINS.append("nautobot_data_validation_engine")

# Optional apps (./setup.sh --with-apps; README: Optional Apps).  Each one is
# on when it is installed in the image, so .env and the image cannot disagree,
# and an image built before an app became optional keeps it.
OPTIONAL_APPS = ("nautobot_design_builder", "nautobot_secrets_providers")
PLUGINS += [app for app in OPTIONAL_APPS if app not in PLUGINS and importlib.util.find_spec(app)]

PLUGINS_CONFIG = {
    "nautobot_plugin_nornir": {
        # Only "credentials" differs from the plugin's defaults; older releases need all three.
        "nornir_settings": {
            "inventory": "nautobot_plugin_nornir.plugins.inventory.nautobot_orm.NautobotORMInventory",
            "credentials": "nautobot_config.DeviceCredentials",
            "runner": {"options": {"num_workers": 20}},
        },
    },
    "nautobot_ssot": {
        "hide_example_jobs": True,
    },
    "nautobot_golden_config": {
        "per_feature_bar_width": 0.3,
        "per_feature_width": 13,
        "per_feature_height": 4,
        "enable_backup": True,
        "enable_compliance": True,
        "enable_intended": True,
        "enable_sotagg": True,
        "sot_agg_transposer": None,
        "platform_slug_map": {},
    },
}
