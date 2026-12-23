"""Unit tests for the firmware upload link: the Job, and that it agrees with nginx and compose.

Run inside the Nautobot image, like tests/test_sso_config.py:

    docker run --rm -v "$PWD:/src:ro" -w /src --entrypoint python \
        networktocode/nautobot:3.3-py3.12 -m unittest discover -s tests -v

The nginx side (what a link can and can't do) is tests/firmware-upload.sh.
"""

import importlib.util
import os
import pathlib
import unittest
from unittest import mock

import nautobot
import yaml

nautobot.setup()

ROOT = pathlib.Path(__file__).resolve().parent.parent
RENDER = (ROOT / "firmware/nginx/30-render-upload.sh").read_text()
TOKEN = "Ab3" * 16
NAME = "cat9k_iosxe.17.09.04e.SPA.bin"
ENV = {
    "FIRMWARE_UPLOAD_TOKEN": TOKEN,
    "FIRMWARE_BASE_URL": "http://192.0.2.10/images/",
    "FIRMWARE_BASE_URL_HTTPS": "https://192.0.2.10:9443/images/",
}


def environ(env):
    """Only `env` set among the FIRMWARE_* variables."""
    clean = {key: value for key, value in os.environ.items() if not key.startswith("FIRMWARE_")}
    return mock.patch.dict(os.environ, {**clean, **env}, clear=True)


def load_job(env=ENV):
    """Import firmware/jobs afresh; return the module and the Jobs it registered."""
    with environ(env), mock.patch("nautobot.apps.jobs.register_jobs") as register:
        spec = importlib.util.spec_from_file_location("composer_firmware", ROOT / "firmware/jobs/__init__.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    return module, [job for call in register.call_args_list for job in call.args]


class RegistrationTest(unittest.TestCase):
    def test_registered_with_token(self):
        module, registered = load_job()
        self.assertEqual(registered, [module.FirmwareUploadLink])

    def test_not_registered_without_usable_token(self):
        bad = ("", "a" * 31, "a" * 129, "a" * 40 + "-", "a" * 40 + "\n", "a b" * 16, "é" * 40, "٣" * 40)
        for env in ({}, *({"FIRMWARE_UPLOAD_TOKEN": token} for token in bad)):
            with self.subTest(env=env):
                self.assertEqual(load_job(env)[1], [])


class LinkTest(unittest.TestCase):
    def run_job(self, file_name=NAME, env=ENV):
        """Run the Job's run(); return its result and everything it logged."""
        module, _ = load_job(env)
        job = module.FirmwareUploadLink()
        job.logger = mock.Mock()
        with environ(env), mock.patch.object(module.time, "time", return_value=1800000000 - module.LINK_LIFETIME):
            try:
                result = job.run(file_name=file_name)
            except ValueError as exc:
                result = exc
        logged = [call.args[0] % call.args[1:] for call in job.logger.method_calls]
        self.assertNotIn(TOKEN, " ".join([str(result), *logged]))
        return result, logged

    def test_link(self):
        # Signature from: printf '%s' "1800000000 $NAME $TOKEN" | openssl md5 -binary
        #                 | openssl base64 | tr '+/' '-_' | tr -d =
        _, logged = self.run_job()
        self.assertIn(
            f"(https://192.0.2.10:9443/upload/#exp=1800000000&sig=_AjvnFiwPaiNg-7QMmz_dg&name={NAME}"
            f"&url=http%3A%2F%2F192.0.2.10%2Fimages%2F{NAME})",
            logged[-1],
        )

    def test_bad_names_refused(self):
        for name in ("", "../x", "a/b", ".hidden", "-x", "a b", "a&url=x", "a)", "é.bin", "a" * 129):
            with self.subTest(name=name):
                result, logged = self.run_job(name)
                self.assertIsInstance(result, ValueError)
                self.assertNotIn("sig=", " ".join(logged))

    def test_unusable_token_refused(self):
        result, _ = self.run_job(env={**ENV, "FIRMWARE_UPLOAD_TOKEN": "short"})
        self.assertIn("FIRMWARE_UPLOAD_TOKEN", str(result))

    def test_page_address(self):
        page = load_job()[0].upload_page_url
        self.assertEqual(page(ENV), "https://192.0.2.10:9443/upload/")
        override = "https://firmware.example.com:9443/upload/"
        self.assertEqual(page({**ENV, "FIRMWARE_UPLOAD_URL": override}), override)
        for env in (
            {},
            {"FIRMWARE_BASE_URL_HTTPS": "192.0.2.10"},
            {"FIRMWARE_BASE_URL_HTTPS": "http://192.0.2.10/images/"},
            {"FIRMWARE_UPLOAD_URL": "http://firmware.example.com/upload/"},
            {"FIRMWARE_UPLOAD_URL": "https://firmware.example.com/upload"},
            {"FIRMWARE_UPLOAD_URL": "https://firmware.example.com/"},
            {"FIRMWARE_UPLOAD_URL": "https://firmware.example.com/upload/#x"},
        ):
            with self.subTest(env=env), self.assertRaisesRegex(ValueError, "FIRMWARE_"):
                page(env)


class SameRulesEverywhereTest(unittest.TestCase):
    """The Job, the nginx script and compose must agree, or links silently don't work."""

    def test_patterns_match_nginx(self):
        module, _ = load_job()
        self.assertIn(f"(?<fw_name>{module.NAME_RE.pattern})", RENDER)
        self.assertIn(f"/^{module.NAME_RE.pattern}$/.test(name)", (ROOT / "firmware/nginx/upload.html").read_text())
        self.assertEqual(module.TOKEN_RE.pattern, "[A-Za-z0-9]{32,128}")
        for rule in ("*[!A-Za-z0-9]*)", '"${#TOKEN}" -ge 32', '"${#TOKEN}" -le 128'):
            self.assertIn(rule, RENDER)

    def test_compose(self):
        services = yaml.safe_load((ROOT / "docker-compose.yml").read_text())["services"]
        mount = "./firmware/jobs:/opt/nautobot/jobs/composer_firmware:ro"
        for name in ("nautobot", "celery_worker", "celery_beat"):
            self.assertIn(mount, services[name]["volumes"], name)
        self.assertIn("nautobot_firmware:/srv", services["firmware-download"]["volumes"])
        self.assertIn("FIRMWARE_UPLOAD_TOKEN", services["firmware-download"]["environment"])

    def test_template_tolerates_missing_upload_config(self):
        template = (ROOT / "firmware/nginx/default.conf.template").read_text()
        self.assertIn("include /etc/nginx/firmware/upload*.conf;", template)


if __name__ == "__main__":
    unittest.main()
