"""Unit tests for the Entra ID SSO block in nautobot_config.py.

They need nautobot and social-core, so run them inside the Nautobot image,
e.g. from the repository root:

    docker run --rm -v "$PWD:/src:ro" -w /src --entrypoint python \
        networktocode/nautobot:3.3-py3.12 -m unittest discover -s tests -v

No database or running stack is needed: each test executes nautobot_config.py
afresh with a controlled environment and Nautobot version.
"""

import datetime
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import unittest
from unittest import mock

import nautobot
import nautobot.core.settings  # noqa: F401  (import before tests patch nautobot.__version__)
from django.core.exceptions import ImproperlyConfigured

CONFIG = pathlib.Path(__file__).resolve().parent.parent / "nautobot_config.py"
GROUP_SYNC = "nautobot.extras.group_sync.group_sync"
SAML_ROLE_CLAIM = "http://schemas.microsoft.com/ws/2008/06/identity/claims/role"
SECRET = "sentinel-client-secret-must-not-leak"
TENANT = "00000000-0000-0000-0000-000000000000"

SSO_KEYS = (
    "NAUTOBOT_SSO_BACKEND",
    "AAD_ROLES_GROUP_NAME",
    "AAD_SUPERUSER_GROUPS",
    "AAD_STAFF_GROUPS",
    "AAD_OAUTH2_TENANT_ID",
    "AAD_OAUTH2_KEY",
    "AAD_OAUTH2_SECRET",
    "AAD_SAML_SP_ENTITY_ID",
    "AAD_SAML_IDP_ENTITY_ID",
    "AAD_SAML_IDP_SSO_URL",
    "AAD_SAML_IDP_CERT",
)
OIDC_ENV = {
    "NAUTOBOT_SSO_BACKEND": "oidc",
    "AAD_OAUTH2_TENANT_ID": TENANT,
    "AAD_OAUTH2_KEY": "11111111-1111-1111-1111-111111111111",
    "AAD_OAUTH2_SECRET": SECRET,
}
SAML_ENV = {
    "NAUTOBOT_SSO_BACKEND": "saml",
    "AAD_SAML_SP_ENTITY_ID": "https://nautobot.example.com/",
    "AAD_SAML_IDP_ENTITY_ID": f"https://sts.windows.net/{TENANT}/",
    "AAD_SAML_IDP_SSO_URL": f"https://login.microsoftonline.com/{TENANT}/saml2",
    "AAD_SAML_IDP_CERT": "MIIBplaceholder",
}


def load_config(env=None, version="3.3.1"):
    """Execute nautobot_config.py as a fresh module with only `env` set among the SSO variables."""
    with mock.patch.dict(os.environ), mock.patch.object(nautobot, "__version__", version):
        for key in SSO_KEYS:
            os.environ.pop(key, None)
        os.environ.update(env or {})
        spec = importlib.util.spec_from_file_location("nautobot_config_under_test", CONFIG)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module


class SsoOffTest(unittest.TestCase):
    def test_off_by_default(self):
        config = load_config()
        self.assertEqual(config.AUTHENTICATION_BACKENDS, ["nautobot.core.authentication.ObjectPermissionBackend"])
        self.assertFalse(hasattr(config, "SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_KEY"))
        self.assertFalse(hasattr(config, "SOCIAL_AUTH_SAML_ENABLED_IDPS"))

    def test_off_ignores_version(self):
        # SSO off must not stop an unsupported release from starting.
        load_config(version="3.1.8")

    def test_unknown_backend_rejected(self):
        with self.assertRaisesRegex(ImproperlyConfigured, "NAUTOBOT_SSO_BACKEND"):
            load_config({"NAUTOBOT_SSO_BACKEND": "ldap"})


class OidcTest(unittest.TestCase):
    def test_settings_mapped(self):
        config = load_config(OIDC_ENV)
        self.assertEqual(
            config.AUTHENTICATION_BACKENDS,
            [
                "social_core.backends.azuread_tenant.AzureADTenantOAuth2",
                "nautobot.core.authentication.ObjectPermissionBackend",
            ],
        )
        self.assertEqual(config.SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_TENANT_ID, OIDC_ENV["AAD_OAUTH2_TENANT_ID"])
        self.assertEqual(config.SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_KEY, OIDC_ENV["AAD_OAUTH2_KEY"])
        self.assertEqual(config.SOCIAL_AUTH_AZUREAD_TENANT_OAUTH2_SECRET, SECRET)
        self.assertEqual(config.SSO_CLAIMS_GROUP, "roles")
        self.assertIs(config.SOCIAL_AUTH_REDIRECT_IS_HTTPS, True)

    def test_backend_value_is_case_insensitive(self):
        config = load_config({**OIDC_ENV, "NAUTOBOT_SSO_BACKEND": " OIDC "})
        self.assertEqual(config.SSO_BACKEND, "oidc")

    def test_backend_importable(self):
        from django.utils.module_loading import import_string

        config = load_config(OIDC_ENV)
        self.assertEqual(import_string(config.AUTHENTICATION_BACKENDS[0]).name, "azuread-tenant-oauth2")

    def test_missing_required_value_names_variable(self):
        for name in ("AAD_OAUTH2_TENANT_ID", "AAD_OAUTH2_KEY", "AAD_OAUTH2_SECRET"):
            for blank in ("", "   "):
                with self.subTest(name=name, blank=blank):
                    with self.assertRaises(ImproperlyConfigured) as raised:
                        load_config({**OIDC_ENV, name: blank})
                    self.assertIn(name, str(raised.exception))
                    self.assertNotIn(SECRET, str(raised.exception))

    def test_group_lists_trimmed_and_empties_dropped(self):
        config = load_config(
            {**OIDC_ENV, "AAD_SUPERUSER_GROUPS": "nautobot-admins", "AAD_STAFF_GROUPS": " group-x, ,group-y,, group-z ,"}
        )
        self.assertEqual(config.SSO_SUPERUSER_GROUPS, ["nautobot-admins"])
        self.assertEqual(config.SSO_STAFF_GROUPS, ["group-x", "group-y", "group-z"])

    def test_group_lists_default_empty(self):
        config = load_config(OIDC_ENV)
        self.assertEqual(config.SSO_SUPERUSER_GROUPS, [])
        self.assertEqual(config.SSO_STAFF_GROUPS, [])

    def test_claim_name_override(self):
        config = load_config({**OIDC_ENV, "AAD_ROLES_GROUP_NAME": "  app_roles  "})
        self.assertEqual(config.SSO_CLAIMS_GROUP, "app_roles")

    def test_pipeline_is_default_plus_group_sync_once_at_end(self):
        from social_core.pipeline import DEFAULT_AUTH_PIPELINE

        config = load_config(OIDC_ENV)
        self.assertEqual(config.SOCIAL_AUTH_PIPELINE, (*DEFAULT_AUTH_PIPELINE, GROUP_SYNC))
        self.assertEqual(config.SOCIAL_AUTH_PIPELINE.count(GROUP_SYNC), 1)

    def test_pipeline_matches_upstream_group_sync_pipeline(self):
        # What Nautobot itself builds with NAUTOBOT_SSO_ENABLE_GROUP_SYNC=true, in a clean interpreter.
        code = "import nautobot.core.settings as s; print(repr(s.SOCIAL_AUTH_PIPELINE))"
        env = {**os.environ, "NAUTOBOT_SSO_ENABLE_GROUP_SYNC": "true"}
        upstream = subprocess.run(
            [sys.executable, "-c", code], env=env, capture_output=True, text=True, check=True
        ).stdout.strip()
        self.assertEqual(repr(load_config(OIDC_ENV).SOCIAL_AUTH_PIPELINE), upstream)


class SamlTest(unittest.TestCase):
    def test_settings_mapped(self):
        config = load_config(SAML_ENV)
        self.assertEqual(config.AUTHENTICATION_BACKENDS[0], "social_core.backends.saml.SAMLAuth")
        self.assertEqual(config.SOCIAL_AUTH_SAML_SP_ENTITY_ID, SAML_ENV["AAD_SAML_SP_ENTITY_ID"])
        idp = config.SOCIAL_AUTH_SAML_ENABLED_IDPS["entra"]
        self.assertEqual(list(config.SOCIAL_AUTH_SAML_ENABLED_IDPS), ["entra"])
        self.assertEqual(idp["entity_id"], SAML_ENV["AAD_SAML_IDP_ENTITY_ID"])
        self.assertEqual(idp["url"], SAML_ENV["AAD_SAML_IDP_SSO_URL"])
        self.assertEqual(idp["x509cert"], SAML_ENV["AAD_SAML_IDP_CERT"])
        self.assertEqual(idp["attr_user_permanent_id"], "http://schemas.microsoft.com/identity/claims/objectidentifier")
        self.assertEqual(config.SSO_CLAIMS_GROUP, SAML_ROLE_CLAIM)
        self.assertEqual(config.SOCIAL_AUTH_PIPELINE[-1], GROUP_SYNC)

    def test_missing_required_value_names_variable(self):
        for name in ("AAD_SAML_SP_ENTITY_ID", "AAD_SAML_IDP_ENTITY_ID", "AAD_SAML_IDP_SSO_URL", "AAD_SAML_IDP_CERT"):
            with self.subTest(name=name):
                with self.assertRaisesRegex(ImproperlyConfigured, name):
                    load_config({**SAML_ENV, name: ""})

    def test_oidc_values_not_required(self):
        load_config(SAML_ENV)  # no AAD_OAUTH2_* set

    def test_social_core_accepts_generated_saml_settings(self):
        """Feed the settings through social-core's SAMLAuth into python3-saml's validation."""
        try:
            from cryptography import x509
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric import rsa
            from cryptography.x509.oid import NameOID
        except ImportError:
            self.skipTest("cryptography not installed")
        from onelogin.saml2.settings import OneLogin_Saml2_Settings
        from social_core.backends.saml import SAMLAuth

        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "test-idp.example.com")])
        now = datetime.datetime.now(datetime.timezone.utc)
        cert = (
            x509.CertificateBuilder()
            .subject_name(name)
            .issuer_name(name)
            .public_key(key.public_key())
            .serial_number(1)
            .not_valid_before(now)
            .not_valid_after(now + datetime.timedelta(days=1))
            .sign(key, hashes.SHA256())
        )
        pem = cert.public_bytes(serialization.Encoding.PEM).decode()
        one_line = "".join(line for line in pem.splitlines() if "CERTIFICATE" not in line)

        config = load_config({**SAML_ENV, "AAD_SAML_IDP_CERT": one_line})
        strategy = mock.Mock()
        strategy.setting.side_effect = lambda name, default=None, backend=None: getattr(
            config, f"SOCIAL_AUTH_SAML_{name}", default
        )
        strategy.absolute_uri.side_effect = lambda path=None: path
        backend = SAMLAuth(strategy, redirect_uri="https://nautobot.example.com/complete/saml/")
        idp = backend.get_idp("entra")
        saml_settings = backend.generate_saml_config(idp)
        OneLogin_Saml2_Settings(saml_settings)  # raises if python3-saml rejects them
        # No RequestedAuthnContext: Entra refuses a password-only request for MFA / Windows Hello sign-ins.
        self.assertIs(saml_settings["security"]["requestedAuthnContext"], False)

        # Email and names are optional: a user without them still gets a user ID and details.
        attributes = {
            "http://schemas.microsoft.com/identity/claims/objectidentifier": ["aaaaaaaa-0000-0000-0000-000000000000"],
            "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/name": ["user@example.com"],
        }
        self.assertEqual(idp.get_user_permanent_id(attributes), "aaaaaaaa-0000-0000-0000-000000000000")
        self.assertEqual(idp.get_user_details(attributes)["username"], "user@example.com")
        attributes["http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress"] = ["user@example.com"]
        self.assertEqual(idp.get_user_details(attributes)["email"], "user@example.com")


class VersionGateTest(unittest.TestCase):
    SUPPORTED = ("2.4.49", "2.4.50", "3.3.1", "3.3.2", "3.4.0", "4.0.0")
    UNSUPPORTED = (
        "2.3.9", "2.4.41", "2.4.48", "3.0.11", "3.1.8", "3.2.4", "3.2.11", "3.3.0", "3.3.0b1", "garbage",
    )

    def test_helper(self):
        config = load_config()
        for version in self.SUPPORTED:
            with self.subTest(version=version):
                self.assertTrue(config._sso_version_supported(version))
        for version in self.UNSUPPORTED:
            with self.subTest(version=version):
                self.assertFalse(config._sso_version_supported(version))

    def test_startup_refused_below_floor(self):
        for version in ("3.1.8", "2.4.48", "3.2.11", "3.3.0"):
            with self.subTest(version=version):
                with self.assertRaisesRegex(ImproperlyConfigured, version):
                    load_config(OIDC_ENV, version=version)

    def test_startup_allowed_at_floor(self):
        for version in ("2.4.49", "3.3.1"):
            with self.subTest(version=version):
                load_config(OIDC_ENV, version=version)


REPO = CONFIG.parent
SSO_TEMPLATES = REPO / "templates" / "sso"
STOCK_LOGIN = pathlib.Path(nautobot.__file__).parent / "core" / "templates" / "login.html"

# Renders login.html and admin/login.html in a clean interpreter, with the
# override directory on the template path the way nautobot_config.py adds it
# and an SSO backend set (or none).  Prints one JSON line per template.
RENDER = r"""
import json, os, sys, tempfile
backend, template_dir, errors = sys.argv[1], sys.argv[2], sys.argv[3:] == ["errors"]
config = tempfile.NamedTemporaryFile("w", suffix=".py", delete=False)
config.write(f'''
from nautobot.core.settings import *
SECRET_KEY = "test-not-a-secret"
CACHES = {{"default": {{"BACKEND": "django.core.cache.backends.locmem.LocMemCache"}}}}
CONSTANCE_BACKEND = "constance.backends.memory.MemoryBackend"
CONSTANCE_DATABASE_CACHE_BACKEND = None
TEMPLATES = [{{**TEMPLATES[0], "DIRS": [{template_dir!r}]}}, *TEMPLATES[1:]]
if {backend!r}:
    AUTHENTICATION_BACKENDS = [{backend!r}, "nautobot.core.authentication.ObjectPermissionBackend"]
    SOCIAL_AUTH_SAML_ENABLED_IDPS = {{"entra": {{}}}}
''')
config.close()
import nautobot
nautobot.setup(config.name)
from django.contrib.auth.forms import AuthenticationForm
from django.contrib.auth.models import AnonymousUser
from django.template.loader import get_template
from django.test import RequestFactory
for name in ("login.html", "admin/login.html"):
    request = RequestFactory().get("/login/?next=/dcim/devices/")
    request.user, request.session = AnonymousUser(), {}
    template = get_template(name)
    # data={} gives a bound form with required-field errors (a failed login).
    form = AuthenticationForm(data={}) if errors else AuthenticationForm()
    html = template.render({"form": form}, request)
    print(json.dumps({"name": name, "html": html}))
"""


def render_login(backend, errors=False):
    """{template name: rendered HTML} for the login pages with this SSO backend ("" = off)."""
    result = subprocess.run(
        [sys.executable, "-c", RENDER, backend, str(SSO_TEMPLATES), *(["errors"] if errors else [])],
        capture_output=True,
        text=True,
    )
    if result.returncode:
        raise AssertionError(f"login page failed to render:\n{result.stderr[-3000:]}")
    pages = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    return {page["name"]: page["html"] for page in pages}


class LoginPageTest(unittest.TestCase):
    """templates/sso/login.html: SSO button first, only with SSO on, never breaking the page."""

    def test_template_dir_added_only_with_sso(self):
        directory = "/opt/nautobot/templates/sso"
        with mock.patch("os.access", return_value=True):
            self.assertIn(directory, load_config(OIDC_ENV).TEMPLATES[0]["DIRS"])
            self.assertIn(directory, load_config(SAML_ENV).TEMPLATES[0]["DIRS"])
            self.assertNotIn(directory, load_config().TEMPLATES[0]["DIRS"])
        # Unreadable or missing mount: not on the search path, so it can't
        # break other pages (Django would hit PermissionError looking there).
        with mock.patch("os.access", return_value=False):
            self.assertNotIn(directory, load_config(OIDC_ENV).TEMPLATES[0]["DIRS"])
        # Nautobot's own TEMPLATES is left as it was.
        self.assertNotIn(directory, nautobot.core.settings.TEMPLATES[0]["DIRS"])

    def test_compose_mounts_the_directory(self):
        # In the shared volume anchor and in the web and worker containers' restated lists.
        compose = (REPO / "docker-compose.yml").read_text()
        self.assertEqual(compose.count("- ./templates:/opt/nautobot/templates:ro"), 3)

    def test_sso_pages_get_sso_first_style(self):
        backends = ("social_core.backends.azuread_tenant.AzureADTenantOAuth2", "social_core.backends.saml.SAMLAuth")
        for backend in backends:
            for name, html in render_login(backend).items():
                with self.subTest(backend=backend, template=name):
                    self.assertIn('id="composer-sso-first"', html)
                    # Nautobot's own login-page styles are kept (2.4 / 3.x).
                    self.assertTrue(".style-line {" in html or "#header > .container-fluid" in html)
                    self.assertIn("Continue with SSO", html)
                    self.assertIn('name="password"', html)
                    self.assertIn("/dcim/devices/", html)  # the next= target survives
                    self.assertIn('id="composer-local-login"', html)
                    # Hooks the script needs that only exist once rendered.
                    self.assertIn('name="username"', html)

    def test_no_style_with_sso_off(self):
        for name, html in render_login("").items():
            with self.subTest(template=name):
                self.assertNotIn("composer-sso-first", html)
                self.assertNotIn("Continue with SSO", html)
                self.assertNotIn("composer-local-login", html)
                self.assertIn('name="password"', html)

    def test_failed_login_keeps_the_form_visible(self):
        # The script is the only thing that hides the local form; with form
        # errors it is not rendered, so the form and its errors show.
        backend = "social_core.backends.azuread_tenant.AzureADTenantOAuth2"
        for name, html in render_login(backend, errors=True).items():
            with self.subTest(template=name):
                self.assertNotIn("composer-local-login", html)
                self.assertIn('id="composer-sso-first"', html)
                self.assertIn('name="password"', html)

    def test_nothing_but_the_script_hides_the_form(self):
        # Fail-open: the CSS never hides the form, so no JS means form visible.
        source = (SSO_TEMPLATES / "login.html").read_text()
        style = source.split("<style", 1)[1].split("</style>", 1)[0]
        self.assertEqual(style.count("display: none"), 1)  # only the 3.3 hr/"Or" span
        self.assertEqual(source.count('form.style.display = "none"'), 1)

    def test_stock_markup_still_matches_the_css(self):
        # Upgrade canary: the override hooks into these.  If one goes, the page
        # still works (stock layout) but the SSO button is no longer moved:
        # update templates/sso/login.html for the new markup.
        stock = STOCK_LOGIN.read_text()
        self.assertIn("{% block extra_styles %}", stock)
        base = (STOCK_LOGIN.parent / "base_django.html").read_text()
        self.assertIn("{% block javascript %}", base)
        if nautobot.__version__.startswith("2."):
            hooks = ('class="col-sm-4 col-sm-offset-4"', '<div class="style-line">', 'class="btn btn-primary btn-block"')
        else:
            hooks = ('class="card-body', '<div class="position-relative', 'id="nb-sso-login"')
        for hook in hooks:
            with self.subTest(hook=hook):
                self.assertIn(hook, stock)


if __name__ == "__main__":
    unittest.main()
