"""Unit tests for the TACACS+ Jobs and the renderer they talk to.

Run inside the Nautobot image, like tests/test_firmware_upload.py.  Neither a
database nor tac_plus-ng is there, so both are stubbed.
"""

import contextlib
import datetime
import importlib.util
import io
import json
import os
import pathlib
import tempfile
import types
import unittest
from unittest import mock

import nautobot
import yaml

nautobot.setup()

from nautobot.core.utils.logging import sanitize  # noqa: E402  (needs setup)

ROOT = pathlib.Path(__file__).resolve().parent.parent
KEY = "FAKE-key-0123456789"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_jobs(profiles="tacacs"):
    with (
        mock.patch.dict(os.environ, {"COMPOSE_PROFILES": profiles}),
        mock.patch("nautobot.apps.jobs.register_jobs") as register,
    ):
        module = load("composer_tacacs", "tacacs/jobs/__init__.py")
    return module, [job for call in register.call_args_list for job in call.args]


def device(pk, address="192.0.2.1", **extra):
    return {"id": pk, "name": f"sw-{pk}", "address": address, **extra}


def enabled(pk, address="192.0.2.1", key=KEY, secret="a"):
    return device(pk, address, key=key, secret=secret)


class RendererTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state = pathlib.Path(folder.name)
        self.render = load("render", "tacacs/render.py")
        for name, path in {
            "STATE_DIR": "",
            "CURRENT_CFG": "current.cfg",
            "HEALTH_CREDS": "healthcheck.creds",
            "INVENTORY": "inventory.json",
            "LOG_DIR": "log",
            "DELIVERY": "log/request/devices.json",
            "STATUS": "log/status.json",
            "SECRETS_DIR": "secrets",
        }.items():
            setattr(self.render, name, str(self.state / path))
        (self.state / "log/request").mkdir(parents=True)
        (self.state / "secrets").mkdir()
        self.valid = True
        self.render.validate = self.validate
        clean = {key: value for key, value in os.environ.items() if not key.startswith("TACACS_")}
        env = mock.patch.dict(
            os.environ, {**clean, "TACACS_DEFAULT_KEY": "default", "TACACS_NAUTOBOT_TOKEN": "t"}, clear=True
        )
        env.start()
        self.addCleanup(env.stop)
        self.output = io.StringIO()
        redirect = contextlib.redirect_stdout(self.output)
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)

    def validate(self, text):
        if not self.valid:
            return None
        path = self.state / "candidate"
        path.write_text(text)
        return str(path)

    def config(self):
        return (self.state / "current.cfg").read_text()

    def run_once(self, tagged=None, delivery=None):
        self.render.fetch_devices = lambda: tagged
        return self.render.render_once(delivery=delivery)

    def deliver(self, *found, tagged=(), run=1):
        self.assertTrue(self.run_once(delivery={"id": run, "tagged": list(tagged), "enabled": list(found)}))
        return json.loads((self.state / "log/status.json").read_text())

    def test_first_start_after_the_update_keeps_the_config(self):
        (self.state / "current.cfg").write_text("from before")
        self.assertTrue(self.run_once(None))
        self.assertEqual(self.config(), "from before")
        self.run_once([device("1")])
        self.assertIn("device sw-1 {", self.config())

    def test_lists_survive_a_nautobot_outage(self):
        self.deliver(enabled("1"), tagged=[device("2", "192.0.2.2")])
        os.environ["TACACS_OPEN_DEFAULT"] = "true"
        self.run_once(None)
        for text in ("device sw-1 {", "device sw-2 {", "device world {"):
            self.assertIn(text, self.config())
        self.run_once([])  # the tag is gone: that does not touch an enabled device
        self.assertIn("device sw-1 {", self.config())
        self.assertNotIn("device sw-2 {", self.config())

    def test_damaged_list_keeps_the_config(self):
        self.deliver(enabled("1"))
        (self.state / "inventory.json").write_text("")
        self.assertTrue(self.run_once([]))
        self.assertIn(KEY, self.config())
        self.assertEqual(self.deliver(enabled("1"))["served"], {"1": "secret a"})

    def test_which_key(self):
        (self.state / "secrets/sw-3.key").write_text("own")
        tagged = [device(pk, f"192.0.2.{pk}") for pk in "1234"]
        status = self.deliver(enabled("1"), enabled("2", "192.0.2.2", key=None), tagged=tagged)
        origins = {"1": "secret a", "2": "default key", "3": "key file", "4": "default key"}
        self.assertEqual(status["served"], origins)
        # Without the tag, a device whose Secret never worked is not served.
        status = self.deliver(enabled("2", "192.0.2.2", key=None))
        self.assertEqual(status["served"], {})
        self.assertNotIn('"default"', self.config())

    def test_last_key_is_kept(self):
        self.deliver(enabled("1"))
        status = self.deliver(enabled("1", key=None, secret="b"))
        self.assertEqual(status["served"], {"1": "secret a"})
        self.assertIn(KEY, self.config())
        self.assertEqual(self.deliver()["served"], {})
        self.assertNotIn(KEY, self.config())

    def test_refused_config_changes_nothing(self):
        self.deliver(enabled("1"))
        before = (self.state / "inventory.json").read_text()
        self.valid = False
        self.assertFalse(self.run_once(delivery={"id": 2, "tagged": [], "enabled": []}))
        self.assertIn(KEY, self.config())
        self.assertEqual((self.state / "inventory.json").read_text(), before)
        self.assertFalse(json.loads((self.state / "log/status.json").read_text())["ok"])

    def test_duplicate_and_reserved(self):
        reserved = {**enabled("3", "192.0.2.3"), "name": "healthcheck-localhost"}
        status = self.deliver(enabled("1"), enabled("2"), reserved)
        self.assertEqual(list(status["served"]), ["1"])
        self.assertIn("already used by sw-1", status["skipped"]["2"])
        self.assertIn("3", status["skipped"])

    def test_nothing_breaks_out_of_the_config(self):
        hostile = {**enabled("1", key='a"b\\c}#'), "name": 'x" }\nuser y {', "secret": "s\nuser z {"}
        self.deliver(hostile)
        self.assertIn('key = "a\\"b\\\\c}#"\n', self.config())
        self.assertNotRegex(self.config(), r"(?m)^\s*user [yz] ")

    def test_keys_stay_private(self):
        self.deliver(enabled("1"))
        self.assertNotIn(KEY, (self.state / "log/status.json").read_text() + self.output.getvalue())
        self.assertEqual((self.state / "inventory.json").stat().st_mode & 0o777, 0o600)

    def test_take_delivery(self):
        path = self.state / "log/request/devices.json"
        good = {"id": 1, "tagged": [device("1")], "enabled": [enabled("2"), enabled("3", key=None)]}
        path.write_text(json.dumps(good))
        self.assertEqual(self.render.take_delivery(), good)
        self.assertIsNone(self.render.take_delivery())

        bad = [
            "",
            "[]",
            "{}",
            "[" * 100000,
            json.dumps({**good, "id": "1"}),
            json.dumps({**good, "tagged": None}),
            json.dumps({**good, "enabled": [device("1")]}),
            json.dumps({**good, "enabled": [enabled("1", address="192.0.2.1 }")]}),
            *(
                json.dumps({**good, "enabled": [enabled("1", key=key)]})
                for key in ("", "a b", "a\n", "é", "a" * 256, 1)
            ),
        ]
        for text in bad:
            with self.subTest(text=text[:80]):
                path.write_text(text)
                self.assertIsNone(self.render.take_delivery())
                self.assertFalse(path.exists())
        path.symlink_to(self.state / "healthcheck.creds")
        self.assertIsNone(self.render.take_delivery())
        os.mkfifo(path)
        self.assertIsNone(self.render.take_delivery())
        (path / "x").mkdir(parents=True)
        self.assertIsNone(self.render.take_delivery())
        self.assertEqual(sorted(os.listdir(self.state / "log")), ["request"])


class JobsTest(unittest.TestCase):
    def setUp(self):
        self.jobs, _ = load_jobs()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.jobs.SHARED = pathlib.Path(folder.name)

    def test_registered_with_the_profile(self):
        module, registered = load_jobs("firmware, tacacs")
        self.assertEqual(registered, [module.TacacsApply, module.TacacsLogs])
        self.assertEqual(load_jobs("firmware")[1], [])

    def test_secret_key(self):
        def key(value=None, error=None, names="a"):
            secrets = [mock.Mock() for _ in names]
            for secret, name in zip(secrets, names):
                secret.name = name
                secret.get_value.side_effect = error
                secret.get_value.return_value = value
            return self.jobs.secret_key(mock.Mock(), secrets)

        self.assertEqual(key(f"{KEY}\n"), ("a", KEY, None))
        self.assertIn("nothing is chosen", key(names="")[2])
        self.assertEqual(self.jobs.secret_key(mock.Mock(), None), key(names=""))
        self.assertIsNone(key(KEY, names="ba")[1])
        self.assertIn("more than one is chosen in the relationship `tacacs_secret`: `a`, `b`", key(KEY, names="ba")[2])
        for value in ("", None, "two words", "é", "a" * 256):
            self.assertIsNone(key(value)[1])
            self.assertIsNotNone(key(value)[2])
        for result in (key(names=""), key(names="ab"), key(""), key(error=ValueError())):
            self.assertEqual(sanitize(result[2]), result[2])
        problem = key(error=ValueError(f"/path {KEY}"))[2]
        self.assertIn("ValueError", problem)
        self.assertNotIn(KEY, problem)

    def test_setup_problems(self):
        jobs = self.jobs
        good = mock.Mock(type="boolean")

        def problems(field=good, ends=(jobs.Secret, jobs.Device)):
            ends = [mock.Mock(**{"model_class.return_value": model}) for model in ends or ()]
            relationship = types.SimpleNamespace(source_type=ends[0], destination_type=ends[1]) if ends else None
            with (
                mock.patch.object(jobs, "CustomField") as fields,
                mock.patch.object(jobs, "Relationship") as relationships,
            ):
                fields.objects.filter.return_value.first.return_value = field
                relationships.objects.filter.return_value.first.return_value = relationship
                found = jobs.setup_problems()
                side = jobs.device_side()
            for problem in found:
                self.assertEqual(sanitize(problem), problem)
            return len(found), side

        self.assertEqual(problems(), (0, "destination"))
        self.assertEqual(problems(ends=(jobs.Device, jobs.Secret)), (0, "source"))
        self.assertEqual(problems(ends=(jobs.Device, jobs.Device)), (1, None))
        self.assertEqual(problems(ends=None), (1, None))
        self.assertEqual(problems(field=None), (1, "destination"))
        self.assertEqual(problems(field=mock.Mock(type="text"), ends=None), (2, None))

    def test_report_is_not_redacted(self):
        job = self.jobs.TacacsApply()
        job.logger = mock.Mock()
        switch = types.SimpleNamespace(name="sw1", primary_ip4=types.SimpleNamespace(host="192.0.2.1"))
        job.report(switch, "secret tac-a", None)
        job.report(switch, "secret tac-a", "the key `tac-b` can't be read (X)")
        job.report(switch, None, "nothing is chosen in the relationship `tacacs_secret`")
        logged = [call.args[0] % call.args[1:] for call in job.logger.method_calls]
        self.assertEqual(logged[0], "`sw1`: served at `192.0.2.1`, with the key `tac-a`.")
        self.assertEqual([sanitize(line) for line in logged], logged)

    def test_no_answer_leaves_no_keys(self):
        (self.jobs.SHARED / "request").mkdir()
        job = self.jobs.TacacsApply()
        job.logger = mock.Mock()
        with mock.patch.object(self.jobs.time, "sleep"), self.assertRaisesRegex(RuntimeError, "did not answer"):
            job.deliver({"tagged": [], "enabled": [enabled("1")]})
        self.assertEqual(os.listdir(self.jobs.SHARED / "request"), [])

    def write(self, folder, *lines):
        now = datetime.datetime.now(datetime.timezone.utc)
        (self.jobs.SHARED / folder).mkdir()
        old = now - datetime.timedelta(hours=3)
        text = "".join(
            f"{when:%Y-%m-%d %H:%M:%S} +0000 {line}\n" for when, line in [(old, lines[0]), *((now, x) for x in lines)]
        )
        (self.jobs.SHARED / folder / f"{now:%Y-%m-%d}.log").write_text("not a log line\n" + text)
        return now - datetime.timedelta(hours=1)

    def test_logins(self):
        since = self.write(
            "access",
            "192.0.2.1\tann\ttty1\t198.51.100.9\tshell login succeeded",
            "192.0.2.1\tann\ttty1\t198.51.100.9\tshell login failed",
            "192.0.2.1\thunter2\ttty1\t198.51.100.9\tshell login failed",
        )
        job = self.jobs.TacacsLogs()
        good, bad, hidden = job.logins(since, False)
        self.assertEqual(good[1:], ("192.0.2.1", "`ann`: `shell login succeeded`, from `198.51.100.9`", True))
        self.assertIn("`ann`", bad[2])
        self.assertNotIn("hunter2", hidden[2])
        self.assertEqual(len(list(job.logins(since, True))), 2)

    def test_commands_and_refused(self):
        since = self.write(
            "acct",
            "192.0.2.1\tann\ttty1\t198.51.100.9\tstop\tshell\tshow `run`",
            "192.0.2.1\tann\ttty1\t198.51.100.9\tstart\tshell\t",
        )
        job = self.jobs.TacacsLogs()
        found = [line[2] for line in job.commands(since, False)]
        self.assertEqual(found, ["`ann`: `` show `run` ``", "`ann`: session `start`"])
        since = self.write(
            "conn",
            "reject\t192.0.2.7\t",
            "reject\t192.0.2.7\t",
            "stop\t192.0.2.1\tkey mismatch",
            "start\t127.0.0.1\t",
            "stop\t127.0.0.1\t",
        )
        lines = {line[1]: line[2] for line in job.refused(since, False)}
        self.assertEqual(list(lines), ["192.0.2.7", "192.0.2.1"])
        self.assertIn("refused 2 time(s)", lines["192.0.2.7"])
        self.assertIn("key", lines["192.0.2.1"])


class ComposeTest(unittest.TestCase):
    def test_compose(self):
        compose = yaml.safe_load((ROOT / "docker-compose.yml").read_text())
        services = compose["services"]
        for name in ("nautobot", "celery_worker", "celery_beat"):
            self.assertIn("./tacacs/jobs:/opt/nautobot/jobs/composer_tacacs:ro", services[name]["volumes"], name)
        # Only the server may see the volume with the keys.
        users = [name for name, service in services.items() if "nautobot_tacacs:" in str(service.get("volumes"))]
        self.assertEqual(users, ["tacacs"])
        self.assertIn("nautobot_tacacs_log:/var/lib/tac_plus-ng/log", services["tacacs"]["volumes"])
        self.assertNotIn("depends_on", services["tacacs"])
        self.assertLessEqual({"nautobot_tacacs", "nautobot_tacacs_log"}, set(compose["volumes"]))


if __name__ == "__main__":
    unittest.main()
