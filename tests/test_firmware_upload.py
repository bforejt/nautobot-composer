"""Unit tests for the firmware Jobs, and that they agree with nginx and compose.

Run inside the Nautobot image, like tests/test_sso_config.py:

    docker run --rm -v "$PWD:/src:ro" -w /src --entrypoint python \
        networktocode/nautobot:3.3-py3.14 -m unittest discover -s tests -v

The nginx side (what a link can and can't do) is tests/firmware-upload.sh.
"""

import importlib.util
import os
import pathlib
import re
import tempfile
import types
import unittest
from unittest import mock

import nautobot
import yaml
from django import forms

nautobot.setup()

from nautobot.core.templatetags.helpers import render_markdown  # noqa: E402  (needs setup)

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
    """Only `env` set among the variables the Jobs read."""
    clean = {key: value for key, value in os.environ.items() if not key.startswith(("FIRMWARE_", "COMPOSE_"))}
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

    def test_report_and_remove_follow_the_profile(self):
        for profiles in ("firmware", "gitlab,firmware", "gitlab, firmware"):
            for token in ({}, {"FIRMWARE_UPLOAD_TOKEN": "off"}):
                module, registered = load_job({"COMPOSE_PROFILES": profiles, **token})
                self.assertEqual(registered, [module.FirmwareReport, module.FirmwareRemove])
        for profiles in ("", "gitlab", "firmware-x"):
            self.assertEqual(load_job({"COMPOSE_PROFILES": profiles})[1], [])
        self.assertEqual(len(load_job({**ENV, "COMPOSE_PROFILES": "firmware"})[1]), 3)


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


def record(name, url="", size=None, algorithm="", checksum=""):
    return types.SimpleNamespace(
        image_file_name=name,
        download_url=url,
        image_file_size=size,
        hashing_algorithm=algorithm,
        image_file_checksum=checksum,
    )


class StoreTest(unittest.TestCase):
    """Report and Remove Files on a temporary folder in place of the firmware volume."""

    def setUp(self):
        self.module, _ = load_job()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.store = pathlib.Path(folder.name)
        self.records = []
        objects = mock.Mock(all=lambda: self.records)
        for patch in (
            mock.patch.object(self.module, "STORE", folder.name),
            mock.patch.object(self.module, "OURS", (os.getuid(),)),
            mock.patch.object(self.module, "SoftwareImageFile", mock.Mock(objects=objects)),
        ):
            patch.start()
            self.addCleanup(patch.stop)
        self.add("a.bin")

    def add(self, name):
        path = self.store / name
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b"abc")

    def run_job(self, job_class, **data):
        """Run the Job's run(); return its result (or error) and its log as (level, message)."""
        job = getattr(self.module, job_class)()
        job.logger = mock.Mock()
        with environ(ENV):
            try:
                result = job.run(**data)
            except (OSError, ValueError) as exc:
                result = exc
        return result, [(call[0], call.args[0] % call.args[1:]) for call in job.logger.method_calls]

    def report(self, checksums=False):
        return self.run_job("FirmwareReport", checksums=checksums)

    def remove(self, *files, delete=True):
        return self.run_job("FirmwareRemove", files=list(files), delete=delete)

    def form(self):
        """A form with the job's `files` field, made the way Nautobot does (its own needs a database)."""
        return type("Form", (forms.Form,), {"files": self.module.FirmwareRemove.files.as_field()})()

    def offered(self):
        return [value for value, _ in self.form().fields["files"].choices]

    def test_what_is_offered(self):
        odd = ["with space.bin", "ünï.bin", "a`b.bin", "<b>'\".bin"]
        for name in (*odd, ".hidden", ".incoming/x", "sub/in.bin", "by-name.bin", "by-url.bin", "by url.bin", "new\nline"):
            self.add(name)
        (self.store / "link.bin").symlink_to("/etc/passwd")
        self.records = [
            record("by-name.bin"),
            record("other", "http://192.0.2.99:9080/images/by-url.bin?x=1"),
            record("other", "https://cdn.example.com/by%20url.bin"),
            record("other", "http://[broken"),
        ]
        self.assertEqual(self.offered(), sorted(["a.bin", *odd]))
        with mock.patch.object(self.module, "OURS", ()):
            self.assertEqual(self.offered(), [])

    def test_name_that_is_not_utf8(self):
        try:
            self.add(os.fsdecode(b"bad\xff.bin"))
        except OSError:
            self.skipTest("this filesystem refuses such names")
        self.assertEqual(self.offered(), ["a.bin"])
        for _, message in self.report(checksums=True)[1]:
            message.encode()

    def test_form(self):
        self.add("<b>'\".bin")
        html = str(self.form()["files"])
        self.assertIn('value="&lt;b&gt;&#x27;&quot;.bin"', html)
        self.assertNotIn("<b>", html)
        self.assertNotIn("required", html)
        self.assertNotIn("form-control", html)

    def test_form_loads_whatever_the_store(self):
        for problem in (FileNotFoundError, PermissionError):
            with self.subTest(problem), mock.patch.object(self.module, "scan", side_effect=problem):
                self.assertIn("Firmware: Report", str(self.form()["files"]))
        (self.store / "a.bin").unlink()
        self.assertIn("Firmware: Report", str(self.form()["files"]))

    def test_not_mounted(self):
        with mock.patch.object(self.module, "STORE", "/no/such/folder"):
            self.assertEqual(self.offered(), [])
            for result, _ in (self.report(), self.remove("a.bin")):
                self.assertIn("not mounted", str(result))

    def test_remove(self):
        self.add("b c.bin")
        result, logged = self.remove("a.bin", "b c.bin", delete=False)
        self.assertEqual(result, "Would delete 2 file(s), 6 bytes.")
        self.assertTrue((self.store / "a.bin").exists())
        self.assertEqual(self.remove("a.bin", "b c.bin", "a.bin")[0], "Deleted 2 file(s), 6 bytes.")
        self.assertEqual(list(self.store.iterdir()), [])

    def test_remove_is_all_or_nothing(self):
        self.add("sub/in.bin")
        self.add(".hidden")
        self.add("used.bin")
        (self.store / "link.bin").symlink_to(self.store / "a.bin")
        self.records = [record("used.bin")]
        before = sorted(self.store.rglob("*"))
        for bad in ("used.bin", "gone.bin", "sub", "sub/in.bin", "../x", ".hidden", "link.bin", "", "/etc/passwd"):
            with self.subTest(bad):
                self.assertIsInstance(self.remove("a.bin", bad)[0], ValueError)
        self.assertIn(("error", "No file was selected."), self.remove()[1])
        with mock.patch.object(self.module.os, "access", return_value=False):
            self.assertIn("may not write", str(self.remove("a.bin")[0]))
        self.assertEqual(sorted(self.store.rglob("*")), before)

    def test_report(self):
        for name in ("sub/in.bin", ".hidden", "bad.bin"):
            self.add(name)
        (self.store / "link.bin").symlink_to("/etc/passwd")
        md5 = "900150983cd24fb0d6963f7d28e17f72"  # of "abc"
        self.records = [
            record("a.bin", size=3, algorithm="md5", checksum=md5.upper()),
            record("bad.bin", size=4, algorithm="md5", checksum=md5),
            record("bad.bin", algorithm="md5", checksum="0" * 32),
            record("x", "http://192.0.2.10:9080/images/gone.bin"),
            record("x", "https://cdn.example.com/images/elsewhere.bin"),
        ]
        result, logged = self.report(checksums=True)
        self.assertIn("3 file(s), 9 bytes", result)
        self.assertIn("2 problem(s)", result)
        good, bad, unknown, gone = logged
        self.assertRegex(good[1], "^`a.bin`: 3 bytes.*`http://192.0.2.10/images/a.bin`.*used by 1.*md5 matches")
        self.assertEqual((good[0], bad[0], unknown[0], gone[0]), ("info", "warning", "info", "warning"))
        self.assertRegex(bad[1], "used by 2 .*md5 matches.*has size 4, the file has 3.*Nautobot has `0000")
        self.assertRegex(unknown[1], "^`sub/in.bin`.*not in Nautobot.*sha256 ba7816bf")
        self.assertIn("gone.bin` is not on the firmware server", gone[1])
        self.assertNotIn("sha256", self.report()[1][2][1])
        self.records = [record("a.bin", algorithm="blake2", checksum="0")]
        self.assertIn("blake2 checksum can't be checked here", self.report(checksums=True)[1][0][1])

    def test_names_do_not_format_the_log(self):
        for name in ("a`b", "``", "`", "<img src=x>", "**b**", "[x](http://example.com)", "a\n\n# b", "x\\", "```sh"):
            with self.subTest(name):
                html = render_markdown(self.module.code(name) + ": *end*")
                shown = html.replace("&lt;", "<").replace("&gt;", ">")
                self.assertEqual(
                    shown.strip(), f"<p><code>{re.sub(chr(10), chr(0xFFFD), name)}</code>: <em>end</em></p>"
                )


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
        compose = yaml.safe_load((ROOT / "docker-compose.yml").read_text())
        services = compose["services"]
        self.assertNotIn("firmware-filebrowser", services)
        self.assertNotIn("nautobot_firmware_db", compose["volumes"])
        mount = "./firmware/jobs:/opt/nautobot/jobs/composer_firmware:ro"
        for name in ("nautobot", "celery_worker", "celery_beat"):
            self.assertIn(mount, services[name]["volumes"], name)
        self.assertIn("nautobot_firmware:/srv", services["firmware-download"]["volumes"])
        self.assertIn("FIRMWARE_UPLOAD_TOKEN", services["firmware-download"]["environment"])
        # Beat has the shared list; the other two restate it and add to it.
        shared = services["celery_beat"]["volumes"]
        self.assertEqual(services["nautobot"]["volumes"], [*shared, "nautobot_firmware:/firmware:ro"])
        self.assertCountEqual(
            services["celery_worker"]["volumes"],
            [
                *shared,
                "./secrets/nodes:/opt/nautobot/secrets/nodes",
                "nautobot_firmware:/firmware",
                "nautobot_tacacs_log:/tacacs",
            ],
        )
        self.assertEqual(services["celery_worker"]["group_add"], ["101"])

    def test_template_tolerates_missing_upload_config(self):
        template = (ROOT / "firmware/nginx/default.conf.template").read_text()
        self.assertIn("include /etc/nginx/firmware/upload*.conf;", template)


if __name__ == "__main__":
    unittest.main()
