"""Unit tests for the non-SSO settings in nautobot_config.py.

Run inside the Nautobot image, like tests/test_sso_config.py:

    docker run --rm -v "$PWD:/src:ro" -w /src --entrypoint python \
        networktocode/nautobot:3.3-py3.12 -m unittest discover -s tests -v
"""

import importlib.util
import os
import pathlib
import unittest
from unittest import mock

import nautobot.core.settings  # noqa: F401

CONFIG = pathlib.Path(__file__).resolve().parent.parent / "nautobot_config.py"
KEYS = (
    "NAUTOBOT_ALLOWED_HOSTS",
    "NAUTOBOT_LOG_LEVEL",
    "NAUTOBOT_DEBUG",
    "NAUTOBOT_DB_CONN_MAX_AGE",
    "NAUTOBOT_METRICS_AUTHENTICATED",
    "NAUTOBOT_SESSION_COOKIE_AGE",
    "NAUTOBOT_SSO_BACKEND",
    "NAPALM_TIMEOUT",
)


def load_config(env=None):
    """Execute nautobot_config.py as a fresh module with only `env` set among KEYS."""
    with mock.patch.dict(os.environ):
        for key in KEYS:
            os.environ.pop(key, None)
        os.environ.update(env or {})
        spec = importlib.util.spec_from_file_location("nautobot_config_under_test", CONFIG)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module


class AllowedHostsTest(unittest.TestCase):
    def test_default_is_wildcard(self):
        self.assertEqual(load_config().ALLOWED_HOSTS, ["*"])

    def test_internal_names_added(self):
        # The healthcheck (localhost) and the containers (nautobot) must
        # still be served when only the public name is set.
        hosts = load_config({"NAUTOBOT_ALLOWED_HOSTS": "nautobot.example.com"}).ALLOWED_HOSTS
        for host in ("nautobot.example.com", "localhost", "127.0.0.1", "nautobot"):
            self.assertIn(host, hosts)

    def test_commas_and_spaces(self):
        hosts = load_config({"NAUTOBOT_ALLOWED_HOSTS": "a.example.com, b.example.com  c.example.com,"}).ALLOWED_HOSTS
        self.assertEqual(hosts[:3], ["a.example.com", "b.example.com", "c.example.com"])
        self.assertNotIn("", hosts)

    def test_blank_is_wildcard(self):
        self.assertEqual(load_config({"NAUTOBOT_ALLOWED_HOSTS": " "}).ALLOWED_HOSTS, ["*"])


class CacheTest(unittest.TestCase):
    def test_cache_not_in_broker_database(self):
        # Every container start clears the cache; in the broker's database
        # that would delete queued jobs.
        config = load_config()
        self.assertTrue(config.CACHES["default"]["LOCATION"].endswith("/1"))
        self.assertTrue(config.CELERY_BROKER_URL.endswith("/0"))


class LoggingTest(unittest.TestCase):
    def test_log_level_applied(self):
        config = load_config({"NAUTOBOT_LOG_LEVEL": "warning"})
        self.assertEqual(config.LOGGING["loggers"]["nautobot"]["level"], "WARNING")

    def test_default_info(self):
        config = load_config()
        self.assertEqual(config.LOGGING["loggers"]["nautobot"]["level"], "INFO")

    def test_debug_wins_over_generated_info(self):
        config = load_config({"NAUTOBOT_DEBUG": "True", "NAUTOBOT_LOG_LEVEL": "INFO"})
        self.assertEqual(config.LOGGING["loggers"]["nautobot"]["level"], "DEBUG")

    def test_unknown_level_falls_back(self):
        config = load_config({"NAUTOBOT_LOG_LEVEL": "verbose"})
        self.assertEqual(config.LOGGING["loggers"]["nautobot"]["level"], "INFO")


class SecurityDefaultsTest(unittest.TestCase):
    def test_secure_cookies(self):
        config = load_config()
        self.assertTrue(config.SESSION_COOKIE_SECURE)
        self.assertTrue(config.CSRF_COOKIE_SECURE)
        self.assertEqual(config.SECURE_HSTS_SECONDS, 0)

    def test_metrics_open_when_unset(self):
        # An .env from before NAUTOBOT_METRICS_AUTHENTICATED keeps working scrapers.
        self.assertFalse(load_config().METRICS_AUTHENTICATED)

    def test_metrics_authenticated_as_setup_writes_it(self):
        self.assertTrue(load_config({"NAUTOBOT_METRICS_AUTHENTICATED": "True"}).METRICS_AUTHENTICATED)

    def test_blank_integers_use_defaults(self):
        config = load_config({"NAUTOBOT_DB_CONN_MAX_AGE": "", "NAPALM_TIMEOUT": " "})
        self.assertEqual(config.DATABASES["default"]["CONN_MAX_AGE"], 300)
        self.assertEqual(config.NAPALM_TIMEOUT, 30)


if __name__ == "__main__":
    unittest.main()
