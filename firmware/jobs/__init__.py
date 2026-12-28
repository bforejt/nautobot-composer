"""Firmware Jobs for the composer's firmware server (README: Firmware Server).

docker-compose.yml mounts this directory read-only into Nautobot's JOBS_ROOT
as the package `composer_firmware`.  It is not kept in ./jobs because
setup.sh hands that directory to the container user, and a later `git pull`
could then not update the file.

Upload Link registers only when FIRMWARE_UPLOAD_TOKEN is usable (setup.sh
writes one when the firmware profile is on); Report and Remove Files register
when the firmware profile is in .env.
"""

import base64
import contextlib
import hashlib
import os
import re
import shutil
import stat
import time
from urllib.parse import quote, unquote, urlsplit

from django import forms
from nautobot.apps.jobs import BooleanVar, Job, MultiChoiceVar, StringVar, register_jobs
from nautobot.dcim.models import SoftwareImageFile

name = "Firmware Files"

LINK_LIFETIME = 600  # seconds in which the upload may START
# Both patterns must match firmware/nginx/30-render-upload.sh (the name also upload.html).
NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
TOKEN_RE = re.compile(r"[A-Za-z0-9]{32,128}")


def upload_page_url(env):
    """The upload page's URL, or raise ValueError saying what to set."""
    url = (env.get("FIRMWARE_UPLOAD_URL") or "").strip()
    if not url:
        # The page is on the same HTTPS port as the device downloads.
        base = urlsplit((env.get("FIRMWARE_BASE_URL_HTTPS") or "").strip())
        if not base.netloc:
            raise ValueError(
                "No address for the upload page: set FIRMWARE_BASE_URL_HTTPS (or FIRMWARE_UPLOAD_URL) in .env."
            )
        url = f"{base.scheme}://{base.netloc}/upload/"
    parts = urlsplit(url)
    if parts.scheme != "https" or not parts.netloc:
        raise ValueError(
            "The upload page address must start with https:// (FIRMWARE_UPLOAD_URL or FIRMWARE_BASE_URL_HTTPS in .env)."
        )
    if parts.query or parts.fragment or not parts.path.endswith("/upload/"):
        raise ValueError("The upload page address must end in /upload/ with no ? or # (FIRMWARE_UPLOAD_URL in .env).")
    return url


def sign(expires, file_name, token):
    """What nginx's secure_link_md5 "<expires> <name> <token>" expects: base64url, no padding."""
    # Stock nginx has no HMAC.  usedforsecurity=False only keeps a FIPS build
    # of Python from refusing md5.
    digest = hashlib.md5(f"{expires} {file_name} {token}".encode(), usedforsecurity=False).digest()
    return base64.urlsafe_b64encode(digest).decode().rstrip("=")


class FirmwareUploadLink(Job):
    file_name = StringVar(
        label="File name",
        description="Exact name of the file you will upload, e.g. cat9k_iosxe.17.09.04.SPA.bin. "
        "Letters, digits, dot, dash and underscore.",
        max_length=128,
    )

    class Meta:
        name = "Firmware: Upload Link"
        description = "Make a link, valid for 10 minutes, to upload one new file to the firmware server."
        has_sensitive_variables = False
        soft_time_limit = 60
        time_limit = 90

    def run(self, *, file_name):
        file_name = file_name.strip()
        try:
            if not NAME_RE.fullmatch(file_name):
                raise ValueError(
                    "File name: use letters, digits, dot, dash and underscore only "
                    "(no folder, no leading dot, at most 128 characters)."
                )
            page = upload_page_url(os.environ)
            token = os.environ.get("FIRMWARE_UPLOAD_TOKEN", "")
            if not TOKEN_RE.fullmatch(token):
                raise ValueError("FIRMWARE_UPLOAD_TOKEN is not usable on this worker; see the README, Upload by link.")
        except ValueError as exc:
            self.logger.error("%s", exc)
            raise

        expires = int(time.time()) + LINK_LIFETIME
        fragment = f"exp={expires}&sig={sign(expires, file_name, token)}&name={file_name}"
        base = (os.environ.get("FIRMWARE_BASE_URL") or "").strip()
        if base:
            download_url = f"{base.rstrip('/')}/{file_name}"
            fragment += f"&url={quote(download_url, safe='')}"
            self.logger.info("After the upload, devices can download it from `%s`", download_url)
        self.logger.info(
            "[Upload `%s`](%s#%s) (valid for 10 minutes, for this file name only). "
            "Anyone who can read this log can use the link.",
            file_name,
            page,
            fragment,
        )
        return f"The upload link for {file_name} is in the job log."


# --- Report and Remove Files: these work on the firmware volume itself --------
STORE = "/firmware"  # docker-compose.yml: read-only in nautobot (for the form), writable in celery_worker
# File owners: nginx (upload link), and File Browser on installs that had it.  Any other is another service's file.
OURS = (101, 1000)
HASHES = ("md5", "sha1", "sha224", "sha256", "sha384", "sha512")  # Nautobot's names that hashlib knows too


def scan(folder=""):
    """({path below STORE: lstat} of the files, [subfolders]) of one folder, without dotfiles and symlinks."""
    if not os.path.isdir(STORE):
        raise FileNotFoundError(f"The firmware volume is not mounted at {STORE}: run 'docker compose up -d'.")
    files, folders = {}, []
    with os.scandir(os.path.join(STORE, folder)) as entries:
        for entry in entries:
            if entry.name.startswith("."):
                continue
            try:
                info = entry.stat(follow_symlinks=False)
            except FileNotFoundError:  # deleted just now
                continue
            if stat.S_ISDIR(info.st_mode):
                folders.append(f"{folder}{entry.name}/")
            elif stat.S_ISREG(info.st_mode):
                files[folder + entry.name] = info
    return files, folders


def image_records():
    """[(Software Image File, the names and /images/ paths it may mean)].

    The server in its URL is ignored on purpose: this one has several addresses.
    """
    found = []
    for record in SoftwareImageFile.objects.all():
        path = unquote(re.split("[?#]", record.download_url)[0])
        found.append((record, {record.image_file_name, path.rsplit("/", 1)[-1], path.partition("/images/")[2]}))
    return found


def removable():
    """{name: lstat} of the files Remove Files may delete: the one rule, for its form and for its run()."""
    files, _ = scan()
    used = set().union(*(names for _, names in image_records()))
    return {
        file_name: files[file_name]
        for file_name in sorted(files)
        # Control characters and names that are not UTF-8 would not survive the form.
        if files[file_name].st_uid in OURS and file_name not in used and file_name.isprintable()
    }


def size(number):
    if number < 2**20:
        return f"{number} bytes"
    return f"{number / 2**30:.2f} GB" if number >= 2**30 else f"{number / 2**20:.1f} MB"


def date(info):
    return time.strftime("%Y-%m-%d", time.gmtime(info.st_mtime))


def code(text):
    """`text` as Markdown code, so that a file name can't format the job log."""
    text = "".join(char if char.isprintable() else "\N{REPLACEMENT CHARACTER}" for char in str(text))
    ticks = "`" * (1 + max(map(len, re.findall("`+", text)), default=0))
    return f"{ticks} {text} {ticks}" if "`" in text else f"`{text}`"


class FirmwareReport(Job):
    checksums = BooleanVar(
        label="Check checksums",
        description="Read every file: compare it with the checksum on its Software Image File, or show its SHA-256 "
        "if there is none. Takes a few seconds per GB.",
        default=False,
    )

    class Meta:
        name = "Firmware: Report"
        description = "List the files on the firmware server, what Nautobot knows about them, and the free space."
        has_sensitive_variables = False
        soft_time_limit = 3600
        time_limit = 3900

    def run(self, *, checksums):
        files, folders, problems = {}, [""], 0
        while folders:
            folder = folders.pop()
            try:
                found, subfolders = scan(folder)
            except OSError as exc:
                self.logger.error("Can't read the folder %s: %s", code(folder or STORE), exc.strerror or exc)
                if not folder:
                    raise
                problems += 1
                continue
            files.update(found)
            folders += subfolders

        records = image_records()
        base = (os.environ.get("FIRMWARE_BASE_URL") or "").strip().rstrip("/")
        for path in sorted(files):
            info = files[path]
            used = [record for record, names in records if names & {path, path.rsplit("/", 1)[-1]}]
            notes = [size(info.st_size), date(info)]
            if base:
                notes.append(code(f"{base}/{quote(os.fsencode(path))}"))
            notes.append(f"used by {len(used)} Software Image File(s)" if used else "not in Nautobot")
            if info.st_uid not in OURS:
                notes.append("another service's file, Remove Files leaves it alone")
            bad = [
                f"Nautobot has size {record.image_file_size}, the file has {info.st_size}"
                for record in used
                if record.image_file_size not in (None, info.st_size)
            ]
            if checksums:
                self.check(path, used, notes, bad)
            problems += bool(bad)
            log = self.logger.warning if bad else self.logger.info
            log("%s: %s", code(path), "; ".join(notes + bad), extra={"object": used[0]} if used else None)

        # Only records that point at this server can miss a file here.
        here = re.compile(
            "|".join(
                rf"https?://\[?{re.escape(host)}\]?(:\d+)?/images/"
                for key in ("FIRMWARE_BASE_URL", "FIRMWARE_BASE_URL_HTTPS")
                if (host := urlsplit((os.environ.get(key) or "").strip()).hostname)
            )
            or "(?!)",  # no address known: matches nothing
            re.IGNORECASE,
        )
        for record, _ in records:
            match = here.match(record.download_url)
            if match and unquote(re.split("[?#]", record.download_url[match.end() :])[0]) not in files:
                problems += 1
                self.logger.warning(
                    "%s is not on the firmware server", code(record.download_url), extra={"object": record}
                )
        disk = shutil.disk_usage(STORE)
        return (
            f"{len(files)} file(s), {size(sum(info.st_size for info in files.values()))}; "
            f"{size(disk.free)} free of {size(disk.total)}; {problems} problem(s), see the warnings in the log."
        )

    def check(self, path, used, notes, bad):
        """Read one file and add what its checksums say to `notes` or `bad`."""
        want = [
            (record.hashing_algorithm, record.image_file_checksum.strip().lower())
            for record in used
            if record.image_file_checksum and record.hashing_algorithm in HASHES
        ]
        for record in used:
            if record.image_file_checksum and record.hashing_algorithm not in HASHES:
                notes.append(f"Nautobot's {record.hashing_algorithm or 'untyped'} checksum can't be checked here")
        digests = {name: hashlib.new(name, usedforsecurity=False) for name in dict(want) or ["sha256"]}
        try:
            with open(
                os.path.join(STORE, path), "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW)
            ) as handle:
                while chunk := handle.read(2**20):
                    for digest in digests.values():
                        digest.update(chunk)
        except OSError as exc:
            bad.append(f"can't be read: {exc.strerror}")
            return
        if not want:
            notes.append(f"sha256 {digests['sha256'].hexdigest()}")
        for name, checksum in want:
            if digests[name].hexdigest() == checksum:
                notes.append(f"{name} matches Nautobot")
            else:
                bad.append(f"{name} is {digests[name].hexdigest()}, Nautobot has {code(checksum)}")


class RemovableFiles:
    """The choices of the Remove Files form: a new iteration, so a new look at the volume, for every form."""

    def __iter__(self):
        try:
            files = removable()
        except OSError:  # not mounted or not readable: the page must still load
            files = {}
        return iter([(name, f"{name} ({size(info.st_size)}, {date(info)})") for name, info in files.items()])


class FileBoxes(forms.CheckboxSelectMultiple):
    def get_context(self, name, value, attrs):
        # Nautobot styles the whole list as one text input: drop its CSS classes.
        return super().get_context(name, value, {**(attrs or {}), "class": ""})

    def render(self, *args, **kwargs):
        if not list(self.choices):
            return "There is no file to delete here. Run Firmware: Report to see why."
        return super().render(*args, **kwargs)


class FirmwareRemove(Job):
    # Not `required`: Nautobot 3.3 would then make the browser ask for every box.
    files = MultiChoiceVar(
        choices=RemovableFiles(),
        label="Files",
        description="Not listed: files that a Software Image File points at, files of another service, "
        "and files in folders.",
        required=False,
        widget=FileBoxes,
    )
    delete = BooleanVar(
        label="Delete the selected files",
        description="Can't be undone. Unticked, the job only says what it would delete.",
        default=False,
    )

    class Meta:
        name = "Firmware: Remove Files"
        description = "Delete the files you tick from the firmware server."
        has_sensitive_variables = False
        soft_time_limit = 120
        time_limit = 150

    def run(self, *, files, delete):
        files = list(dict.fromkeys(files or ()))
        try:
            if not files:
                raise ValueError("No file was selected.")
            # The form checked this too, but that may be a while ago.
            allowed = removable()
            refused = [file_name for file_name in files if file_name not in allowed]
            for file_name in refused:
                self.logger.error(
                    "%s can't be deleted: it is gone, or a Software Image File points at it, "
                    "or it is another service's file.",
                    code(file_name),
                )
            if refused:
                raise ValueError("Nothing was deleted: every selected file must still be one that can be.")
            if delete and not os.access(STORE, os.W_OK):
                raise PermissionError(
                    "Nothing was deleted: the worker may not write to the firmware volume "
                    "(see the README, Report and remove files)."
                )
        except (OSError, ValueError) as exc:
            self.logger.error("%s", exc)  # else the job log would not say why
            raise
        done = "Deleted" if delete else "Would delete"
        for file_name in files:
            if delete:
                with contextlib.suppress(FileNotFoundError):  # someone else just deleted it
                    os.unlink(os.path.join(STORE, file_name))
            self.logger.info("%s %s (%s)", done, code(file_name), size(allowed[file_name].st_size))
        return f"{done} {len(files)} file(s), {size(sum(allowed[file_name].st_size for file_name in files))}."


if TOKEN_RE.fullmatch(os.environ.get("FIRMWARE_UPLOAD_TOKEN", "")):
    register_jobs(FirmwareUploadLink)
# setup.sh keeps COMPOSE_PROFILES in .env, which every Nautobot container reads.
if "firmware" in os.environ.get("COMPOSE_PROFILES", "").replace(" ", "").split(","):
    register_jobs(FirmwareReport, FirmwareRemove)
