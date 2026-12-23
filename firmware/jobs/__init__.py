"""Firmware Jobs for the composer's firmware server (README: Firmware Server).

docker-compose.yml mounts this directory read-only into Nautobot's JOBS_ROOT
as the package `composer_firmware`.  It is not kept in ./jobs because
setup.sh hands that directory to the container user, and a later `git pull`
could then not update the file.

Registers nothing unless FIRMWARE_UPLOAD_TOKEN is usable (setup.sh writes one
when the firmware profile is on).
"""

import base64
import hashlib
import os
import re
import time
from urllib.parse import quote, urlsplit

from nautobot.apps.jobs import Job, StringVar, register_jobs

name = "Firmware Files"

LINK_LIFETIME = 1800  # seconds in which the upload may START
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
        description = "Make a link, valid for 30 minutes, to upload one new file to the firmware server."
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
            "[Upload `%s`](%s#%s) (valid for 30 minutes, for this file name only). "
            "Anyone who can read this log can use the link.",
            file_name,
            page,
            fragment,
        )
        return f"The upload link for {file_name} is in the job log."


if TOKEN_RE.fullmatch(os.environ.get("FIRMWARE_UPLOAD_TOKEN", "")):
    register_jobs(FirmwareUploadLink)
