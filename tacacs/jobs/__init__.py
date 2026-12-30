"""TACACS+ Jobs for the composer's TACACS+ server (README: TACACS+ Server).

docker-compose.yml mounts this directory read-only into Nautobot's JOBS_ROOT
as the package `composer_tacacs`, like firmware/jobs.  The Jobs register when
the tacacs profile is in .env.

They reach the server only through the log volume, /tacacs on the Celery
worker: Apply leaves a file in request/, and tacacs/render.py takes it,
deletes it and answers in status.json.  Which devices are served is set by two
custom fields that the user creates; the Jobs only read them.
"""

import collections
import contextlib
import datetime
import json
import os
import pathlib
import re
import tempfile
import time

from celery.exceptions import SoftTimeLimitExceeded
from nautobot.apps.jobs import BooleanVar, ChoiceVar, IntegerVar, Job, ObjectVar, StringVar, register_jobs
from nautobot.dcim.models import Device
from nautobot.extras.models import CustomField, Secret

name = "TACACS+"

SHARED = pathlib.Path("/tacacs")
ENABLED = "tacacs_enabled"
SECRET = "tacacs_secret"
FIELDS = {ENABLED: ("boolean", "Boolean"), SECRET: ("select", "Select")}
# The same rule as valid_key() in tacacs/render.py.
KEY_RE = re.compile(r"[\x21-\x7e]{1,255}")
WAIT = 60  # seconds for the server to answer; it may be in a 15 s query to Nautobot


def code(text):
    """`text` as Markdown code, so that it can't format the job log."""
    text = "".join(char if char.isprintable() else "\N{REPLACEMENT CHARACTER}" for char in str(text))
    ticks = "`" * (1 + max(map(len, re.findall("`+", text)), default=0))
    return f"{ticks} {text} {ticks}" if "`" in text else f"`{text}`"


def field_problems():
    """What is wrong with the two custom fields, one sentence each."""
    problems = []
    for key, (kind, label) in FIELDS.items():
        field = CustomField.objects.filter(key=key).first()
        if field is None:
            problems.append(f"The custom field {code(key)} does not exist: create it, type {label}, for dcim | device.")
        elif field.type != kind:
            problems.append(f"The custom field {code(key)} has the wrong type: it must be {label}.")
        elif not field.content_types.filter(app_label="dcim", model="device").exists():
            problems.append(f"The custom field {code(key)} is not for devices: add the content type dcim | device.")
    return problems


def secret_key(device):
    """(name of the device's Secret, its key or None, why there is no key).

    Nautobot blanks the word after "secret" in a job log, so no message may
    have the name there.
    """
    secret_name = device.cf.get(SECRET) or ""
    if not secret_name:
        return "", None, f"nothing is chosen in {code(SECRET)}"
    secret = Secret.objects.filter(name=secret_name).first()
    if secret is None:
        return secret_name, None, f"{code(secret_name)} is not the name of a Nautobot Secret"
    try:
        key = str(secret.get_value(obj=device) or "").strip()
    except SoftTimeLimitExceeded:
        raise
    except Exception as exc:  # the message can name the provider's details, so only its kind
        return secret_name, None, f"the key {code(secret_name)} can't be read ({type(exc).__name__})"
    if not KEY_RE.fullmatch(key):
        problem = f"the key {code(secret_name)} is empty, too long, or has a space or a non-ASCII character"
        return secret_name, None, problem
    return secret_name, key, None


class TacacsApply(Job):
    class Meta:
        name = "TACACS+: Apply and Report"
        description = (
            "Give the TACACS+ server the devices with tacacs_enabled and the keys from their Secrets, "
            "and report which devices it serves."
        )
        has_sensitive_variables = False
        soft_time_limit = 600
        time_limit = 660

    def run(self):
        problems = field_problems()
        for problem in problems:
            self.logger.error("%s", problem)
        if problems:
            raise RuntimeError("Nothing was changed: the custom fields are not ready, see the log.")

        # Every device, whoever runs the Job: the server must not lose one because this user can't see it.
        chosen = Device.objects.filter(_custom_field_data__tacacs_enabled=True)
        tag = os.environ.get("TACACS_DEVICE_TAG", "").strip() or "tacacs"
        lists = {"tagged": [], "enabled": []}
        devices, reasons = {}, {}
        for source, found in (("tagged", Device.objects.filter(tags__name=tag)), ("enabled", chosen)):
            for device in found.select_related("primary_ip4"):
                pk = str(device.pk)
                devices[pk] = device
                if not device.name:
                    reasons[pk] = "it has no name"
                elif not device.primary_ip4:
                    reasons[pk] = "it has no primary IPv4 address"
                else:
                    entry = {"id": pk, "name": device.name, "address": device.primary_ip4.host}
                    if source == "enabled":
                        entry["secret"], entry["key"], problem = secret_key(device)
                        if problem:
                            reasons[pk] = problem
                    lists[source].append(entry)

        status = self.deliver(lists)
        if not status["ok"]:
            message = "The server refused the new configuration and keeps the last: see 'docker compose logs tacacs'."
            self.logger.error("%s", message)
            raise RuntimeError(message)
        if status["open_default"]:
            self.logger.warning(
                "TACACS_OPEN_DEFAULT is true: the server also accepts any address that has the default key from .env. "
                "On Docker Desktop it can't see the devices' addresses, so there every device needs the default key "
                "and `tacacs_secret` has no effect."
            )
        for pk, device in sorted(devices.items(), key=lambda item: str(item[1].name)):
            self.report(device, status["served"].get(pk), reasons.get(pk) or status["skipped"].get(pk))
        if not devices:
            self.logger.warning("No device has %s set to Yes.", code(ENABLED))
        bad = sum(1 for pk in devices if pk in reasons or pk not in status["served"])
        return f"{len(status['served'])} device(s) served, {bad} with a problem."

    def report(self, device, origin, problem):
        extra = {"object": device}
        source = f"with the key {code((origin or '').removeprefix('secret '))}"
        if problem:
            state = f"still served, {source}" if origin else "not served"
            self.logger.error("%s: %s; %s.", code(device.name), problem, state, extra=extra)
        elif not origin:  # a second run replaced this one's lists
            self.logger.warning("%s: not in the server's list; run this Job again.", code(device.name), extra=extra)
        else:
            address = code(device.primary_ip4.host)
            self.logger.info("%s: served at %s, %s.", code(device.name), address, source, extra=extra)

    def deliver(self, lists):
        """Leave the lists, with the keys, for tacacs/render.py; return its status.json."""
        request = SHARED / "request"
        run = time.time_ns()
        temp = None
        answered = False
        try:
            handle, temp = tempfile.mkstemp(prefix=".devices-", dir=request)  # mode 0600
            with os.fdopen(handle, "w") as file:
                json.dump({"id": run, **lists}, file)
            os.replace(temp, request / "devices.json")
            for _ in range(WAIT):
                time.sleep(1)
                try:
                    status = json.loads((SHARED / "status.json").read_text())
                except (OSError, ValueError):
                    continue
                if status["id"] >= run:  # a later run's lists are newer than ours
                    answered = True
                    return status
        except OSError as exc:
            self.logger.error("Can't write to the TACACS+ server's volume (%s).", type(exc).__name__)
        finally:
            # They hold keys.  After an answer, devices.json could only be another run's.
            for path in (temp, None if answered else request / "devices.json"):
                if path:
                    with contextlib.suppress(OSError):
                        os.unlink(path)
        message = (
            "The TACACS+ server did not answer. Is its container running, and was its image rebuilt after "
            "the update ('./setup.sh --build --start')?"
        )
        self.logger.error("%s", message)
        raise RuntimeError(message)


LINE_RE = re.compile(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}) (.*)")
REFUSED = {
    "reject": "the server has no device with this address",
    "key mismatch": "the key on the device is not the one the server has for it",
}


def read_log(folder, since):
    """Yield (time, [fields]) of one log since `since`, oldest first."""
    first = str((since - datetime.timedelta(days=1)).date())
    for path in sorted((SHARED / folder).glob("*.log")):
        if path.stem < first:
            continue
        with open(path, errors="replace") as lines:
            for line in lines:
                match = LINE_RE.fullmatch(line.rstrip("\n"))
                if not match:
                    continue
                when = datetime.datetime.strptime(match[1], "%Y-%m-%d %H:%M:%S %z")
                if when >= since:
                    yield when, match[2].split("\t")


class TacacsLogs(Job):
    log = ChoiceVar(
        choices=(("logins", "Logins"), ("commands", "Sessions and commands"), ("refused", "Refused connections")),
        default="logins",
        description="Commands need accounting on the device. Refused: an unknown address or a wrong key.",
    )
    hours = IntegerVar(label="Hours back", default=24, min_value=1, max_value=87600)
    device = ObjectVar(model=Device, required=False, description="Only this device, by its primary IPv4 address.")
    text = StringVar(label="Contains", required=False, description="Only lines with this text, e.g. a user name.")
    failed = BooleanVar(label="Only failed logins", default=False)
    limit = IntegerVar(label="Lines", default=200, min_value=1, max_value=1000, description="The newest ones.")

    class Meta:
        name = "TACACS+: Show Logs"
        description = "Show logins, commands or refused connections from the TACACS+ server's logs."
        has_sensitive_variables = False
        soft_time_limit = 300
        time_limit = 330

    def run(self, *, log, hours, device=None, text="", failed=False, limit=200):
        if not (SHARED / "access").is_dir():
            message = "There are no TACACS+ logs here: is the tacacs container running, with its image rebuilt?"
            self.logger.error("%s", message)
            raise RuntimeError(message)
        if device and not device.primary_ip4:
            self.logger.error("%s has no primary IPv4 address.", code(device.name), extra={"object": device})
            raise RuntimeError("The device has no primary IPv4 address.")
        address = device.primary_ip4.host if device else None
        since = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=hours)

        lines = getattr(self, log)(since, failed)
        lines = (line for line in lines if address in (None, line[1]) and (text or "").lower() in line[2].lower())
        shown = collections.deque(lines, maxlen=limit)
        links = {
            found.primary_ip4.host: found
            for found in Device.objects.restrict(self.user, "view")
            .filter(primary_ip4__host__in={line[1] for line in shown})
            .select_related("primary_ip4")
        }
        for when, source, message, good in reversed(shown):
            write = self.logger.info if good else self.logger.warning
            extra = {"object": links[source]} if source in links else None
            when = when.astimezone(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
            write("%s UTC, %s: %s", when, code(source), message, extra=extra)
        if not shown:
            self.logger.info(
                "Nothing found. If a login worked but is not under Logins, the device let the user in with its own "
                "local account: look under Refused connections. Empty too? Then the device did not reach the server."
            )
        return f"{len(shown)} line(s), newest first. They stay in Nautobot until this Job Result is deleted."

    # Each view yields (time, address, Markdown message, whether it is good news), oldest first.

    def logins(self, since, failed):
        entries = [(when, fields) for when, fields in read_log("access", since) if len(fields) >= 5]
        known = {fields[1] for _, fields in entries if fields[4].endswith("succeeded")}
        known.add(os.environ.get("TACACS_BREAKGLASS_USER", "").strip() or "breakglass")
        for when, fields in entries:
            good = fields[4].endswith("succeeded")
            if failed and good:
                continue
            # People type their password at the user name prompt.
            user = code(fields[1]) if fields[1] in known else "a user name without a successful login (hidden)"
            yield when, fields[0], f"{user}: {code(fields[4])}, from {code(fields[3] or fields[2])}", good

    def commands(self, since, _failed):
        for when, fields in read_log("acct", since):
            if len(fields) >= 7:
                what = code(fields[6]) if fields[6] else f"session {code(fields[4])}"
                yield when, fields[0], f"{code(fields[1])}: {what}", True

    def refused(self, since, _failed):
        """One line for each address and reason: devices retry a lot."""
        found = {}
        for when, fields in read_log("conn", since):
            if len(fields) < 3:
                continue
            reason = REFUSED.get(fields[0]) or REFUSED.get(fields[2])
            if reason:
                count, _ = found.get((fields[1], reason), (0, None))
                found[fields[1], reason] = count + 1, when
        for (address, reason), (count, when) in sorted(found.items(), key=lambda item: item[1][1]):
            yield when, address, f"refused {count} time(s), this was the last: {reason}", False


# setup.sh keeps COMPOSE_PROFILES in .env, which every Nautobot container reads.
if "tacacs" in os.environ.get("COMPOSE_PROFILES", "").replace(" ", "").split(","):
    register_jobs(TacacsApply, TacacsLogs)
