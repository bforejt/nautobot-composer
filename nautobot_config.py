"""Nautobot Configuration — Docker Compose Deployment.

This file overrides settings from nautobot.core.settings.  Most values are
pulled from environment variables so the same image can be deployed across
dev / staging / production without modification.

Reference: https://docs.nautobot.com/projects/core/en/stable/user-guide/administration/configuration/
"""

import os
import re
import sys

import nautobot
from nautobot.core.settings import *  # noqa: F403  pylint: disable=wildcard-import,unused-wildcard-import
from nautobot.core.settings_funcs import is_truthy, parse_redis_connection

# ---------------------------------------------------------------------------
# Debug & Testing
# ---------------------------------------------------------------------------
DEBUG = is_truthy(os.getenv("NAUTOBOT_DEBUG", "False"))
TESTING = len(sys.argv) > 1 and sys.argv[1] == "test"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
LOG_LEVEL = os.getenv("NAUTOBOT_LOG_LEVEL", "INFO")

# ---------------------------------------------------------------------------
# Security
# ---------------------------------------------------------------------------
ALLOWED_HOSTS = os.getenv("NAUTOBOT_ALLOWED_HOSTS", "*").split(",")
SECRET_KEY = os.getenv("NAUTOBOT_SECRET_KEY")

# Session and CSRF security — uncomment when behind a TLS-terminating proxy:
# CSRF_TRUSTED_ORIGINS = ["https://nautobot.example.com"]
# SESSION_COOKIE_SECURE = True
# CSRF_COOKIE_SECURE = True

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
        "CONN_MAX_AGE": int(os.getenv("NAUTOBOT_DB_CONN_MAX_AGE", "300")),
        "ENGINE": os.getenv("NAUTOBOT_DB_ENGINE", "django.db.backends.postgresql"),
    }
}

# ---------------------------------------------------------------------------
# Redis — Caching & Celery Broker
# ---------------------------------------------------------------------------
CACHES = {
    "default": {
        "BACKEND": "django_redis.cache.RedisCache",
        "LOCATION": parse_redis_connection(redis_database=0),
        "TIMEOUT": 300,
        "OPTIONS": {
            "CLIENT_CLASS": "django_redis.client.DefaultClient",
        },
    }
}

CACHEOPS_REDIS = parse_redis_connection(redis_database=1)

# Celery settings are driven by environment variables by default.
# They use CACHES["default"]["LOCATION"] unless overridden.

# ---------------------------------------------------------------------------
# Nautobot Application Settings
# ---------------------------------------------------------------------------

# Metrics endpoint (/metrics) for Prometheus scraping.
METRICS_ENABLED = is_truthy(os.getenv("NAUTOBOT_METRICS_ENABLED", "True"))

# Maximum page size for REST API list endpoints (0 = unlimited).
MAX_PAGE_SIZE = int(os.getenv("NAUTOBOT_MAX_PAGE_SIZE", "0"))

# Hide restricted UI elements from users who lack permissions.
HIDE_RESTRICTED_UI = is_truthy(os.getenv("NAUTOBOT_HIDE_RESTRICTED_UI", "True"))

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

# Built-in group_sync as this config relies on it (an empty claim revokes
# access; the SSO response, which carries the tokens, is never logged) first
# shipped in these releases.  3.0.x and 3.1.x never received it.
SSO_MIN_VERSIONS = {(2, 4): (2, 4, 41), (3, 2): (3, 2, 4)}
SSO_MIN_VERSION_FROM_3_3 = (3, 3, 0)


def _sso_version_supported(version):
    """Return True if this Nautobot release ships the group_sync SSO relies on."""
    match = re.match(r"(\d+)\.(\d+)\.(\d+)", version)
    if not match:
        return False
    release = tuple(int(part) for part in match.groups())
    if release >= SSO_MIN_VERSION_FROM_3_3:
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
            f"Entra ID SSO needs Nautobot 2.4.41+, 3.2.4+ or 3.3.0+ (running {nautobot.__version__}); "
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

# ---------------------------------------------------------------------------
# NAPALM (optional) — used by some Apps for device interaction
# ---------------------------------------------------------------------------
NAPALM_USERNAME = os.getenv("NAPALM_USERNAME", "")
NAPALM_PASSWORD = os.getenv("NAPALM_PASSWORD", "")
NAPALM_TIMEOUT = int(os.getenv("NAPALM_TIMEOUT", "30"))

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
    "nautobot_design_builder",
    "nautobot_device_onboarding",
]

# Data Validation Engine is built into Nautobot 3.0 core.
# On 2.x it must be enabled as a separate app.
if nautobot.__version__.startswith("2."):
    PLUGINS.append("nautobot_data_validation_engine")

PLUGINS_CONFIG = {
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
