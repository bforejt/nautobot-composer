#!/usr/bin/env python3
"""Supervisor for the tacacs container.

One container, two responsibilities, one process tree:
  * run tac_plus-ng in the foreground (spawnd `background = no`)
  * run the Nautobot render loop, which validates every candidate config
    with `tac_plus-ng -P` and SIGHUPs the daemon only on a good change

The renderer lives in-container (not a sidecar) deliberately: SIGHUP and -P
validation both need the daemon's binary and PID namespace, and sharing those
across containers costs more machinery than it saves.

Availability contract: the daemon never waits for Nautobot.  Boot order is
last-good config if present, else a freshly rendered seed (empty inventory —
accepts only the loopback healthcheck user).  Renders that fail leave the
last-good config serving.  Until Nautobot first answers, the render loop asks
every 15 seconds.
"""

import os
import signal
import subprocess
import sys
import threading
import time

sys.path.insert(0, "/usr/local/lib/tacacs")
import render  # noqa: E402

DAEMON = "/usr/local/sbin/tac_plus-ng"
PID_FILE = os.path.join(render.STATE_DIR, "daemon.pid")


def log(msg):
    print(f"tacacs-entrypoint: {msg}", flush=True)


def _int_env(name, default):
    """Parse an int env var, falling back with a WARNING rather than raising —
    a bad value must not kill the thread that guards against 'silently stale'."""
    raw = os.environ.get(name, str(default)).strip()
    try:
        return int(raw)
    except ValueError:
        log(f"WARNING: {name}='{raw}' is not an integer — using {default}")
        return default


LOG_DIR = render.LOG_DIR


def prune_logs():
    """Delete date-bucketed log files older than TACACS_LOG_RETENTION_DAYS.
    0 disables pruning (keep everything)."""
    days = _int_env("TACACS_LOG_RETENTION_DAYS", 30)
    if days <= 0:
        return
    cutoff = time.time() - days * 86400
    for sub in ("acct", "access", "conn"):
        d = os.path.join(LOG_DIR, sub)
        try:
            entries = os.listdir(d)
        except OSError:
            continue
        for fname in entries:
            fpath = os.path.join(d, fname)
            try:
                if os.path.isfile(fpath) and os.path.getmtime(fpath) < cutoff:
                    os.unlink(fpath)
                    log(f"pruned old log {fpath}")
            except OSError:
                pass


CA_FILE_DEFAULT = "/secrets/tacacs/ad-ca.pem"
ORG_CA_FILE = "/certs/ca/org-ca.pem"  # ./setup.sh --ca FILE


def ad_tls_kwargs():
    """ldap3.Tls keyword arguments for the AD connection, from TACACS_AD_TLS_*.

    Returns None when certificate validation is off (or AD is not configured).
    Fails closed: validation is on unless TACACS_AD_TLS_VERIFY is exactly
    "false", and an explicitly named CA file that is missing is still passed
    through, so every AD login fails visibly instead of silently trusting less.
    """
    import ssl
    if not os.environ.get("TACACS_AD_URLS", "").strip():
        return None
    verify = os.environ.get("TACACS_AD_TLS_VERIFY", "true").strip().lower() or "true"
    if verify == "false":
        log("WARNING: TACACS_AD_TLS_VERIFY=false: the DC certificate is NOT "
            "validated, so anything that can intercept the LDAPS connection can "
            "collect users' AD passwords")
        return None
    if verify != "true":
        log(f"WARNING: TACACS_AD_TLS_VERIFY='{verify}' is not true/false; validating")
    kwargs = {"validate": ssl.CERT_REQUIRED}
    ca = os.environ.get("TACACS_AD_CA_FILE", "").strip()
    if ca:
        if not os.path.isfile(ca):
            log(f"ERROR: TACACS_AD_CA_FILE={ca} does not exist; every AD login will fail")
        kwargs["ca_certs_file"] = ca
    elif os.path.isfile(CA_FILE_DEFAULT):
        kwargs["ca_certs_file"] = CA_FILE_DEFAULT
    elif os.path.isfile(ORG_CA_FILE):
        kwargs["ca_certs_file"] = ORG_CA_FILE
    else:
        log(f"no CA file ({ORG_CA_FILE} and {CA_FILE_DEFAULT} absent, TACACS_AD_CA_FILE unset): "
            "trusting the system CA store only")
    names = []
    for n in os.environ.get("TACACS_AD_TLS_NAME", "").split():
        if "*" in n:
            # ldap3 treats a valid name of "*" as "accept any certificate name".
            log(f"ERROR: TACACS_AD_TLS_NAME entry '{n}' contains '*', ignored "
                "(wildcards would disable the certificate name check)")
            continue
        names.append(n)
    if names:
        kwargs["valid_names"] = names
    if os.environ.get("TACACS_AD_TLS_ALLOW_SHORT_KEY", "").strip().lower() == "true":
        log("WARNING: TACACS_AD_TLS_ALLOW_SHORT_KEY=true: 1024-bit keys are accepted "
            "from the DC and its CAs; remove it once the certificate is reissued")
        # OpenSSL's level 1 accepts 1024 bits.  Same ciphers as without it.
        ciphers = [c["name"] for c in ssl.create_default_context().get_ciphers()]
        kwargs["ciphers"] = ":".join(ciphers + ["@SECLEVEL=1"])
    return kwargs


def configure_ad_urls(verify):
    """Drop the URLs that ldap3 can't read: the module would crash on them.
    With certificate validation on, accept only ldaps:// URLs.  Upstream
    now runs a mandatory StartTLS on ldap:// (LDAP_SKIP_STARTTLS=0), but the
    stack documents and probes ldaps:// only, so other URLs stay dropped from
    LDAP_HOSTS (fail closed), with a log line."""
    import ldap3
    urls = os.environ.get("TACACS_AD_URLS", "").split()
    if not urls:
        return
    keep = []
    for u in urls:
        try:
            ldap3.Server(u)
        except Exception:
            log(f"ERROR: TACACS_AD_URLS entry '{u}' can't be read and is IGNORED: write "
                "ldaps://dc1.example.com:636, with a space (no comma) between two")
            continue
        if verify and not u.lower().startswith("ldaps://"):
            log(f"ERROR: TACACS_AD_URLS entry '{u}' is not ldaps:// and is IGNORED: only "
                "ldaps:// is supported with certificate validation (use ldaps://)")
            continue
        keep.append(u)
    if not verify and any(u.lower().startswith("ldap://") for u in keep):
        log("WARNING: ldap:// URLs use StartTLS (certificate not checked); a DC without "
            "TLS refuses every login — there is no cleartext LDAP")
    if not keep:
        log("ERROR: no usable URL left in TACACS_AD_URLS; every AD login will fail")
    # The module falls back to ldaps://localhost when LDAP_HOSTS is empty.
    os.environ["LDAP_HOSTS"] = " ".join(keep) if keep else "ldaps://127.0.0.1:1"


def configure_ad_groups():
    """Pin the group mapping to exact DNs.  The module maps any memberOf whose
    CN is NetAdmins, in ANY OU, to the admin group, so whoever can create or
    rename a group anywhere could grant themselves priv 15.  With
    TACACS_AD_GROUP_BASE_DN set, only <group>,<base DN> counts (the module
    prefixes (?i), so the match is case-insensitive)."""
    import re
    base = os.environ.get("TACACS_AD_GROUP_BASE_DN", "").strip()
    groups = [g for g in (os.environ.get("TACACS_ADMIN_GROUP", "").strip(),
                          os.environ.get("TACACS_READONLY_GROUP", "").strip()) if g]
    if not os.environ.get("TACACS_AD_URLS", "").strip() or not groups:
        return
    if not base:
        log("WARNING: TACACS_AD_GROUP_BASE_DN unset: a group with the same CN as "
            f"{' / '.join(groups)} in ANY OU grants that privilege")
        return
    os.environ["LDAP_MEMBEROF_FILTER"] = (
        "^cn=(?:" + "|".join(re.escape(g) for g in groups) + ")," + re.escape(base) + "$")
    log(f"AD group mapping pinned to {', '.join(groups)} under {base}")


def configure_ad_tls():
    """Export TLS_OPTIONS for the MAVIS LDAP module (inherited by the daemon's
    MAVIS children).  The module eval()s the value, so it is built only from
    repr()-quoted strings and the ssl.CERT_REQUIRED constant, never from raw
    .env text."""
    os.environ.pop("TLS_OPTIONS", None)
    kwargs = ad_tls_kwargs()
    configure_ad_urls(kwargs is not None)
    configure_ad_groups()
    if kwargs is None:
        if os.environ.get("TACACS_AD_URLS", "").strip():
            # TACACS_AD_TLS_VERIFY=false.  The module validates unless
            # TLS_OPTIONS says otherwise, so "off" must be explicit.
            os.environ["TLS_OPTIONS"] = "validate=ssl.CERT_NONE"
        return None
    parts = ["validate=ssl.CERT_REQUIRED"]
    parts += [f"{k}={v!r}" for k, v in kwargs.items() if k != "validate"]
    os.environ["TLS_OPTIONS"] = ", ".join(parts)
    log("AD LDAPS certificate validation ON (" +
        ", ".join(f"{k}={v}" for k, v in kwargs.items() if k not in ("validate", "ciphers")) + ")")
    return kwargs


def probe_ad_tls(kwargs):
    """One TLS handshake per ldaps:// URL with the module's exact settings, so
    a certificate problem is named in the log.  The MAVIS module itself
    reports every failure as "No answer from LDAP backend."  Runs in a
    thread: the daemon never waits for AD."""
    import ldap3
    for url in os.environ.get("LDAP_HOSTS", "").split():
        if not url.lower().startswith("ldaps://"):
            log(f"AD TLS check {url}: not ldaps://, skipped")
            continue
        try:
            server = ldap3.Server(url, tls=ldap3.Tls(**kwargs), connect_timeout=5)
            conn = ldap3.Connection(server, receive_timeout=5)
            conn.open()
            conn.unbind()
            log(f"AD TLS check {url}: certificate OK")
        except Exception as exc:  # report, never crash the supervisor
            log(f"AD TLS check {url}: FAILED ({exc}); AD logins via this URL "
                "will fail with 'No answer from LDAP backend.'")


def render_loop(get_pid):
    interval = max(30, _int_env("TACACS_RENDER_INTERVAL", 300))
    have_token = bool(os.environ.get("TACACS_NAUTOBOT_TOKEN", "").strip())
    if have_token:
        log(f"render loop active — reconciling with Nautobot every {interval}s")
    else:
        log("TACACS_NAUTOBOT_TOKEN unset — tagged devices are not looked up; devices "
            "come only from the Job 'TACACS+: Apply and Report'")
    started = last = time.monotonic()
    while True:
        time.sleep(2)
        try:
            delivery = render.take_delivery()
            if delivery:
                log("applying the devices from the Job 'TACACS+: Apply and Report'")
                render.render_once(get_pid(), delivery)
            # After a start Nautobot may take minutes longer than this container.
            waiting = have_token and not render.nautobot_answered and time.monotonic() - started < 1200
            if time.monotonic() - last < (15 if waiting else interval):
                continue
            last = time.monotonic()
            prune_logs()
            if have_token:
                render.render_once(get_pid())
        except Exception as exc:  # never let the loop die and go silently stale
            log(f"render/prune cycle crashed ({exc}) — will retry")


def main():
    # Forward termination signals so `docker stop` is graceful.  Installed
    # first: as PID 1 a signal without a handler is ignored, so a SIGTERM
    # during the boot render would otherwise wait for Docker's SIGKILL.
    daemon = None

    def forward(signum, _frame):
        if daemon is None:
            log(f"signal {signum} before tac_plus-ng started — exiting")
            sys.exit(128 + signum)
        try:
            daemon.send_signal(signum)
        except OSError:
            pass
    signal.signal(signal.SIGTERM, forward)
    signal.signal(signal.SIGINT, forward)

    # Devices without their own key file use the shared default key; an
    # empty one would render 'key = ""', i.e. unencrypted TACACS+.  Compose
    # can't require it (that would break every stack without this add-on),
    # so refuse here.
    if not os.environ.get("TACACS_DEFAULT_KEY", "").strip():
        log("FATAL: TACACS_DEFAULT_KEY is empty — set it in .env "
            "(./setup.sh --with-tacacs generates one)")
        sys.exit(1)

    # Create the date-bucket parents the daemon writes into (it expands the
    # strftime path but does not mkdir -p the directory tree itself).
    for sub in ("acct", "access", "conn"):
        os.makedirs(os.path.join(LOG_DIR, sub), exist_ok=True)
    # Where the Apply Job leaves its file: any user may add one, only its owner
    # and root may remove it.  An old one holds keys and nobody waits for it.
    request = os.path.dirname(render.DELIVERY)
    render.remove(request)
    os.mkdir(request)
    os.chmod(request, 0o1777)

    # First boot: materialise a config before the daemon starts.  With
    # Nautobot reachable this is already the real inventory; otherwise it is
    # the safe seed (healthcheck user only).  A failed (or crashed) render
    # with an existing last-good config is fine — we serve last-good.
    try:
        ok = render.render_once(None)
    except Exception as exc:
        log(f"boot render crashed ({exc!r})")
        ok = False
    if not ok:
        if not os.path.exists(render.CURRENT_CFG):
            log("FATAL: no last-good config and the seed render failed")
            sys.exit(1)
        log(f"boot render failed — starting with the last-good config {render.CURRENT_CFG}")

    tls_kwargs = configure_ad_tls()
    if os.environ.get("TACACS_OPEN_DEFAULT", "false").strip().lower() == "true":
        log("WARNING: TACACS_OPEN_DEFAULT=true: a catch-all client accepts ANY source IP "
            "holding the default key. Needed only on Docker Desktop (NAT hides device "
            "IPs); on a native Linux engine set it to false and enable devices in Nautobot")

    # The daemon, and the AD module through it, report only to syslog, for example
    # why an AD lookup failed.  Print that to the container's log.
    try:
        subprocess.Popen(["syslogd", "-n", "-S", "-O", "-"])
    except OSError as exc:  # logins matter more than their log
        log(f"WARNING: no syslogd ({exc}); the daemon's messages are not shown here")

    daemon = subprocess.Popen([DAEMON, render.CURRENT_CFG])
    with open(PID_FILE, "w") as fh:
        fh.write(str(daemon.pid))
    log(f"tac_plus-ng started (pid {daemon.pid})")

    threading.Thread(
        target=render_loop, args=(lambda: daemon.pid,), daemon=True
    ).start()
    if tls_kwargs is not None:
        threading.Thread(target=probe_ad_tls, args=(tls_kwargs,), daemon=True).start()

    # The daemon is the container's reason to exist: if it dies, exit with its
    # status and let `restart: unless-stopped` bring the pair back up.
    sys.exit(daemon.wait())


if __name__ == "__main__":
    main()
