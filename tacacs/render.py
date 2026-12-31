#!/usr/bin/env python3
"""Render the tac_plus-ng configuration from Nautobot.

Nautobot is the AUTHORING surface; this renderer is the only writer of the
daemon's config.  The rendered file is a derived cache: regenerated on every
change, validated with `tac_plus-ng -P` before it can replace the last-good
config, and never edited by hand.

Data sources (all authored in Nautobot / the stack's .env):
  * enabled devices   — custom field tacacs_enabled, with the key from the
                        Secret related by tacacs_secret; delivered by the Job "TACACS+:
                        Apply and Report" (tacacs/jobs), since Nautobot's API
                        never gives out secret values
  * tagged devices    — devices carrying TACACS_DEVICE_TAG, from GraphQL and
                        from the same Job; the key is
                        /secrets/tacacs/<device-name>.key, else
                        TACACS_DEFAULT_KEY
  * policy            — AD group names from env (TACACS_ADMIN_GROUP /
                        TACACS_READONLY_GROUP) mapped to priv-15 / priv-1
                        profiles in the rendered ruleset

Runs as a library for entrypoint.py, or standalone for field debugging:
    python3 render.py --oneshot          # render + validate + apply + SIGHUP
    python3 render.py --dry-run          # print the rendered config, touch nothing
"""

import fcntl
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.request

STATE_DIR = "/var/lib/tac_plus-ng"
CURRENT_CFG = os.path.join(STATE_DIR, "current.cfg")
HEALTH_CREDS = os.path.join(STATE_DIR, "healthcheck.creds")
INVENTORY = os.path.join(STATE_DIR, "inventory.json")  # holds keys: private volume, 0600
LOG_DIR = os.path.join(STATE_DIR, "log")  # its own volume, shared with the Nautobot worker
DELIVERY = os.path.join(LOG_DIR, "request", "devices.json")
STATUS = os.path.join(LOG_DIR, "status.json")
SECRETS_DIR = "/secrets/tacacs"
TAC_PLUS_NG = "/usr/local/sbin/tac_plus-ng"
MAVIS_LDAP = "/usr/local/lib/mavis/mavis_tacplus_ldap.py"


def env(name, default=""):
    return os.environ.get(name, default).strip()


def log(msg):
    print(f"tacacs-render: {msg}", flush=True)


# -- config text helpers ------------------------------------------------------

def cfg_quote(value):
    """Quote a string for the tac_plus-ng config grammar."""
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def safe_ident(name):
    """Device names become config identifiers; keep them unambiguous.

    Strips every character outside [A-Za-z0-9_.-] — importantly '/' and control
    characters — so the result is safe both as a tac_plus-ng identifier and as a
    single filesystem path component (no separators survive, so no traversal).
    """
    ident = re.sub(r"[^A-Za-z0-9_.-]", "_", name)
    return ident or "unnamed"


def safe_comment(text):
    """Strip control characters so untrusted text can't break out of a
    tac_plus-ng '#' comment (which runs to end-of-line) into live config."""
    return re.sub(r"[\x00-\x1f\x7f]", " ", text)


# tac_plus-ng device addresses are bare IPs/CIDRs (unquoted in the grammar), so
# a value that reaches that sink must be shape-validated, never interpolated raw.
_IP_RE = re.compile(r"^[0-9A-Fa-f:.]+(?:/\d{1,3})?$")


def valid_address(ip):
    return bool(ip) and bool(_IP_RE.match(ip))


# -- Nautobot inventory -------------------------------------------------------

nautobot_answered = False  # since this process started (entrypoint.py retries quickly until then)
_last_error = None


def fetch_devices():
    """Return [{"id", "name", "address"}, ...] for devices tagged TACACS_DEVICE_TAG.

    Any error returns None (not []): the caller must treat 'Nautobot
    unavailable' as 'keep the last device list', never as 'the device list
    is now empty'.
    """
    global nautobot_answered, _last_error
    url = env("NAUTOBOT_URL", "http://nautobot:8080").rstrip("/") + "/api/graphql/"
    token = env("TACACS_NAUTOBOT_TOKEN")
    tag = env("TACACS_DEVICE_TAG", "tacacs")
    if not token:
        return None

    # `tags` rides along so a MISSING tag can be told apart from an outage:
    # Nautobot then errors the `devices` field ("... is not one of the
    # available choices") but answers `tags: []`.
    query = {
        "query": """
            query ($tag: [String]) {
              tags(name: $tag) { name }
              devices(tags: $tag) {
                id
                name
                primary_ip4 { host }
              }
            }
        """,
        "variables": {"tag": [tag]},
    }
    req = urllib.request.Request(
        url,
        data=json.dumps(query).encode(),
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Token {token}",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.load(resp)
        if not isinstance(payload, dict):
            raise ValueError("response is not a JSON object")
    # Any failure (URLError, http.client.HTTPException, bad JSON, ...) is an
    # outage, never an empty inventory.
    except Exception as exc:
        if str(exc) != _last_error:  # once, not on every retry
            log(f"Nautobot query failed ({exc}) — keeping the last device list, will retry")
        _last_error = str(exc)
        return None
    if _last_error:
        log("Nautobot answers again")
    nautobot_answered, _last_error = True, None

    data = payload.get("data") or {}
    if data.get("tags") == []:
        # Not an outage: the tag doesn't exist, so no device CAN be tagged and
        # the true list of tagged devices is empty.  Logged every cycle until
        # the tag exists.
        log(f"TACACS_DEVICE_TAG '{tag}' does not exist in Nautobot, so no device is served "
            "by its tag (devices with the custom field tacacs_enabled don't need it)")
        return []

    if payload.get("errors"):
        log(f"Nautobot GraphQL errors: {payload['errors']} — keeping the last device list")
        return None

    devices = []
    for dev in data.get("devices") or []:
        ip = (dev.get("primary_ip4") or {}).get("host")
        if not (dev.get("name") or "").strip():
            # Device.name is nullable in Nautobot; there is no identifier or
            # per-device key file to render for it.
            log(f"unnamed device (id {dev.get('id')}, primary IPv4 "
                f"'{safe_comment(str(ip))}') — skipped; give it a name in Nautobot")
            continue
        if not ip:
            log(f"device '{dev.get('name')}' has no primary IPv4 — skipped")
            continue
        devices.append({"id": dev["id"], "name": dev["name"], "address": ip})
    return devices


# -- device lists -------------------------------------------------------------

def load_inventory():
    """{"tagged": [...], "enabled": [...]}: the last list from each source.

    "tagged" is None until a first list has arrived.  Returns None if the file
    is damaged.
    """
    try:
        with open(INVENTORY) as fh:
            return json.load(fh)
    except FileNotFoundError:
        return {"tagged": None, "enabled": []}
    except (OSError, ValueError) as exc:
        log(f"ERROR: {INVENTORY} is unreadable ({type(exc).__name__}) — keeping the last "
            "config; run the Job 'TACACS+: Apply and Report' to repair it")
        return None


def write_json(path, data, mode):
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as fh:
        json.dump(data, fh)
    os.replace(tmp, path)


def remove(path):
    """Delete whatever is at `path`; the worker can write to its directory."""
    try:
        if stat.S_ISDIR(os.lstat(path).st_mode):
            shutil.rmtree(path)
        else:
            os.unlink(path)
    except FileNotFoundError:
        pass


def take_delivery():
    """The file the Apply Job left, or None.  It holds keys, so it is deleted at once.

    Every Job on the worker can write there: nothing in it is trusted.
    """
    taken = os.path.join(LOG_DIR, ".delivery")  # only root can write here
    remove(taken)
    try:
        os.rename(DELIVERY, taken)
    except FileNotFoundError:
        return None
    try:
        if not stat.S_ISREG(os.lstat(taken).st_mode):  # nobody else can change it by now
            raise ValueError
        with open(taken) as fh:
            delivery = json.loads(fh.read(8 * 2**20))
        ok = isinstance(delivery["id"], int)
        for source in ("tagged", "enabled"):
            for dev in delivery[source]:
                ok = ok and all(isinstance(dev[field], str) for field in ("id", "name", "address"))
                ok = ok and valid_address(dev["address"])
        for dev in delivery["enabled"]:
            ok = ok and isinstance(dev["secret"], str) and (dev["key"] is None or valid_key(dev["key"]))
        if not ok:
            raise ValueError
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        log("the file from the Apply Job is not valid — ignored")
        return None
    finally:
        remove(taken)
    return delivery


def valid_key(key):
    return isinstance(key, str) and bool(re.fullmatch(r"[\x21-\x7e]{1,255}", key))


def merge(inventory, delivery):
    """The lists after a delivery.  An enabled device whose Secret gave no key keeps its last one."""
    old = {dev["id"]: dev for dev in inventory["enabled"]}
    enabled = []
    for dev in delivery["enabled"]:
        if dev["key"] is None and dev["id"] in old:
            dev = {**dev, "key": old[dev["id"]]["key"], "secret": old[dev["id"]]["secret"]}
        enabled.append(dev)
    return {"tagged": delivery["tagged"], "enabled": enabled}


def clients(inventory):
    """[{"id", "name", "address", "key", "origin"}]: the devices to serve, each once.

    An enabled device gets the key of its Secret and never another one.  Until
    it had one, its tag, if it has that too, still counts.
    """
    found = [{**dev, "origin": f"secret {dev['secret']}"} for dev in inventory["enabled"] if dev["key"]]
    enabled = {dev["id"] for dev in found}
    for dev in inventory["tagged"] or []:
        if dev["id"] not in enabled:
            key, dedicated = device_key(dev["name"])
            found.append({**dev, "key": key, "origin": "key file" if dedicated else "default key"})
    return sorted(found, key=lambda dev: (dev["name"], dev["address"]))


def device_key(name):
    """Per-device PSK from the secrets mount, else the stack default key.

    /secrets/tacacs/<name>.key is the file a Nautobot Secret (provider
    "text file") points at — the association is authored in Nautobot, the
    material never enters Nautobot's database.
    """
    # safe_ident() strips path separators, so an adversarial Nautobot device
    # name (e.g. "../nodes/foo") can never escape SECRETS_DIR to read another
    # secret in the shared mount.  Normal DNS-style names are unchanged.
    path = os.path.join(SECRETS_DIR, f"{safe_ident(name)}.key")
    try:
        with open(path) as fh:
            key = fh.read().strip()
        if key:
            return key, True
    except OSError:
        pass
    return env("TACACS_DEFAULT_KEY"), False


# -- healthcheck credentials --------------------------------------------------

def healthcheck_password(persist=True):
    """A local, container-lifetime password for the loopback healthcheck user.

    persist=False (used by --dry-run) never creates the creds file, keeping the
    dry run truly side-effect-free; it returns a throwaway placeholder since the
    value only appears in stdout text that is never loaded by the daemon.
    """
    try:
        with open(HEALTH_CREDS) as fh:
            pw = fh.read().strip()
        if pw:
            return pw
    except OSError:
        pass
    if not persist:
        return "DRY-RUN-PLACEHOLDER-NOT-PERSISTED"
    pw = secrets.token_urlsafe(24)
    fd = os.open(HEALTH_CREDS, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write(pw + "\n")
    return pw


# -- rendering ----------------------------------------------------------------

def build_config(devices, dry_run=False, skipped=None):
    """Produce the full tac_plus-ng config text.

    devices: what clients() returns, or [] — the seed config is simply a render
    with an empty inventory, so first boot and steady state share one code path.
    skipped: a dict that gets {device id: reason} for devices left out.
    dry_run: when True, no side effects (the healthcheck creds file is not
    created) — the emitted text is for human inspection only.
    """
    default_key = env("TACACS_DEFAULT_KEY")
    admin_group = env("TACACS_ADMIN_GROUP")
    readonly_group = env("TACACS_READONLY_GROUP")
    ad_urls = env("TACACS_AD_URLS")
    open_default = env("TACACS_OPEN_DEFAULT", "false").lower() == "true"
    # Break-glass: a single LOCAL priv-15 user whose password is a crypt hash.
    # It authenticates against that local hash regardless of AD/Nautobot state —
    # a standing emergency account, present in every render (seed included).
    # The hash lives in a FILE (secrets/tacacs/breakglass.hash), not .env: a
    # crypt hash is full of '$', which Compose would mangle as interpolation.
    # Only the (dollar-free) username comes from the environment.
    bg_user = env("TACACS_BREAKGLASS_USER", "breakglass")
    bg_hash = ""
    try:
        with open(os.path.join(SECRETS_DIR, "breakglass.hash")) as fh:
            bg_hash = fh.read().strip()
    except OSError:
        pass
    # Settings that would make -P fail (duplicate user / group) are refused
    # here with a clear ERROR, instead of freezing every future render.
    if bg_hash and safe_ident(bg_user) == "healthcheck":
        log("ERROR: TACACS_BREAKGLASS_USER must not be 'healthcheck' (the renderer's "
            "loopback healthcheck user); break-glass user NOT rendered — pick another name")
        bg_hash = ""
    if admin_group and admin_group == readonly_group:
        log(f"ERROR: TACACS_ADMIN_GROUP and TACACS_READONLY_GROUP are both '{admin_group}'; "
            "mapping it to readonly only (fail closed) — set two different groups")
        admin_group = ""
    health_pw = healthcheck_password(persist=not dry_run)
    skipped = {} if skipped is None else skipped

    out = []
    out.append("# GENERATED by render.py — DO NOT EDIT.")
    out.append("# Authoring lives in Nautobot (device tag, secrets) and .env (policy).")
    out.append("")
    out.append("id = spawnd {")
    out.append("    background = no")
    out.append("    listen { port = 49 }")
    out.append("}")
    out.append("")
    out.append("id = tac_plus-ng {")
    # Accounting is durable data (the README lists it under what-to-back-up);
    # daemon diagnostics go to the container's stderr as usual.
    # Date-bucketed destinations (tac_plus-ng expands strftime) so the logs
    # don't grow as single unbounded files; entrypoint.py prunes old buckets.
    out.append(f"    log acct {{ destination = {STATE_DIR}/log/acct/%Y-%m-%d.log }}")
    out.append(f"    log access {{ destination = {STATE_DIR}/log/access/%Y-%m-%d.log }}")
    # Without this log a device with the wrong key, or with an address the
    # server doesn't know, leaves no trace anywhere.
    out.append(f"    log conn {{ destination = {STATE_DIR}/log/conn/%Y-%m-%d.log")
    out.append('        connection format = "${accttype}${FS}${peer.address}${FS}${hint}" }')
    out.append("    connection log = conn")
    out.append("    accounting log = acct")
    out.append("    access log = access")
    out.append("")

    if ad_urls:
        # Upstream's own AD/LDAP backend.  Its LDAP_* configuration arrives
        # via process environment (compose env block) — never rendered into
        # this file, so bind credentials stay out of the config cache.
        out.append("    mavis module = external {")
        out.append(f"        exec = {MAVIS_LDAP}")
        out.append("    }")
        out.append("    user backend = mavis")
        out.append("    login backend = mavis")
        out.append("    pap backend = mavis")
        # Upstream defaults to `authentication fallback = permit`, which turns
        # an AD/backend failure into a TACACS FAIL, and on FAIL a device does
        # NOT try its next method (`local`).  deny makes it a TACACS ERROR, so
        # the device falls through to `local` as documented.  Local users
        # defined here (break-glass, healthcheck) are unaffected.
        out.append("    authentication fallback = deny")
    else:
        out.append("    # TACACS_AD_URLS is unset — no MAVIS/AD backend; only the")
        out.append("    # local loopback healthcheck user can authenticate.")
    out.append("")

    # --- devices -------------------------------------------------------------
    out.append("    device healthcheck-localhost {")
    out.append("        address = 127.0.0.1")
    out.append(f"        key = {cfg_quote(health_pw)}")
    out.append("    }")
    if open_default:
        out.append("    # Catch-all client with the stack default key: ANY source IP holding")
        out.append("    # that one key may authenticate.  Needed only where Docker's NAT masks")
        out.append("    # device source IPs (Docker Desktop).  A native Linux engine preserves")
        out.append("    # them: set TACACS_OPEN_DEFAULT=false there (RFC 8907 §10.5.2).")
        out.append("    device world {")
        out.append("        address = 0.0.0.0/0")
        out.append(f"        key = {cfg_quote(default_key)}")
        out.append("    }")
    # One bad Nautobot device must never fail the whole -P validation (that
    # freezes the entire config, or crash-loops a first boot), so:
    #   * a name that is one of the renderer's own device identifiers above
    #     ("Host already defined") is skipped;
    #   * an address already taken by the blocks above or by an earlier device
    #     ("Address already assigned") is skipped — devices arrive sorted, so
    #     the same device wins every cycle;
    #   * two names that sanitize to the same token (e.g. "a/b" and "a b" ->
    #     "a_b") get a numeric suffix, with a log.
    reserved = {"healthcheck-localhost"}
    addr_owner = {"127.0.0.1": "healthcheck-localhost"}
    if open_default:
        reserved.add("world")
        addr_owner["0.0.0.0/0"] = "world"
    used_idents = set(reserved)
    for dev in devices:
        name, ip = dev["name"], dev["address"]
        if not valid_address(ip):
            skipped[dev["id"]] = "its primary IPv4 is not an address"
            log(f"device '{safe_comment(name)}' has a non-IP address '{safe_comment(str(ip))}' — skipped")
            continue
        ident = safe_ident(name)
        if ident in reserved:
            skipped[dev["id"]] = "the TACACS+ server reserves its name"
            log(f"device '{safe_comment(name)}' — skipped: '{ident}' is reserved for the "
                "renderer's own device entry; rename the device in Nautobot")
            continue
        if ip in addr_owner:
            skipped[dev["id"]] = f"address {ip} is already used by {addr_owner[ip]}"
            log(f"device '{safe_comment(name)}' — skipped: address {ip} is already used by "
                f"'{addr_owner[ip]}'; fix the duplicate primary IPv4 in Nautobot")
            continue
        if ident in used_idents:
            n = 2
            while f"{ident}-{n}" in used_idents:
                n += 1
            log(f"device name '{safe_comment(name)}' collides on identifier '{ident}' — rendering as '{ident}-{n}'")
            ident = f"{ident}-{n}"
        used_idents.add(ident)
        addr_owner[ip] = safe_comment(name)
        # safe_comment strips control chars so a crafted name cannot break out
        # of this end-of-line '#' comment into live config.
        out.append(f"    # {safe_comment(name)} ({safe_comment(dev['origin'])})")
        out.append(f"    device {ident} {{")
        out.append(f"        address = {ip}")
        out.append(f"        key = {cfg_quote(dev['key'])}")
        out.append("    }")
    out.append("")

    # --- users / groups / profiles -------------------------------------------
    out.append("    user healthcheck {")
    out.append(f"        password login = clear {cfg_quote(health_pw)}")
    out.append("    }")
    out.append("")
    # Break-glass local admin.  Self-contained inline priv-15 profile so it does
    # NOT depend on the AD groups/ruleset or a reachable Nautobot — it works even
    # in the seed config.  The password is a crypt hash; tac_plus-ng does not
    # expand the '$' in a quoted crypt value.  Only 'safe_ident' chars are
    # allowed in the username so it can't inject config.
    if bg_hash:
        out.append("    # Break-glass local admin (always available; hash from secrets file).")
        out.append(f"    user {safe_ident(bg_user)} {{")
        out.append(f"        password login = crypt {cfg_quote(bg_hash)}")
        out.append("        password pap = login")
        out.append("        profile {")
        out.append("            enable 15 = login")
        out.append("            script {")
        out.append("                if (service == shell) {")
        out.append("                    if (cmd == \"\") { set priv-lvl = 15 permit }")
        out.append("                    permit")
        out.append("                }")
        out.append("                deny")
        out.append("            }")
        out.append("        }")
        out.append("    }")
        out.append("")
    # `member == X` in ruleset scripts requires X to be a DECLARED group even
    # though actual membership arrives dynamically from AD via MAVIS TACMEMBER.
    for group in (admin_group, readonly_group):
        if group:
            out.append(f"    group {cfg_quote(group)} {{ }}")
    out.append("")
    out.append("    profile admin {")
    out.append("        # Enable password = the user's AD login password.")
    out.append("        enable 15 = login")
    out.append("        script {")
    out.append("            if (service == shell) {")
    out.append("                if (cmd == \"\") { set priv-lvl = 15 permit }")
    out.append("                # No per-command authorization (yet) — permit all.")
    out.append("                permit")
    out.append("            }")
    out.append("            deny")
    out.append("        }")
    out.append("    }")
    out.append("    profile readonly {")
    out.append("        script {")
    out.append("            if (service == shell) {")
    out.append("                if (cmd == \"\") { set priv-lvl = 1 permit }")
    out.append("                permit")
    out.append("            }")
    out.append("            deny")
    out.append("        }")
    out.append("    }")
    out.append("    profile healthcheck {")
    out.append("        script {")
    out.append("            if (service == shell) {")
    out.append("                if (cmd == \"\") { set priv-lvl = 0 permit }")
    out.append("            }")
    out.append("            deny")
    out.append("        }")
    out.append("    }")
    out.append("")

    # --- ruleset -------------------------------------------------------------
    out.append("    ruleset {")
    out.append("        rule healthcheck {")
    out.append("            script {")
    out.append("                if (device == healthcheck-localhost && user == healthcheck) {")
    out.append("                    profile = healthcheck")
    out.append("                    permit")
    out.append("                }")
    out.append("            }")
    out.append("        }")
    if admin_group:
        out.append("        rule admins {")
        out.append("            script {")
        out.append(f"                if (member == {cfg_quote(admin_group)}) {{")
        out.append("                    profile = admin")
        out.append("                    permit")
        out.append("                }")
        out.append("            }")
        out.append("        }")
    if readonly_group:
        out.append("        rule readonly {")
        out.append("            script {")
        out.append(f"                if (member == {cfg_quote(readonly_group)}) {{")
        out.append("                    profile = readonly")
        out.append("                    permit")
        out.append("                }")
        out.append("            }")
        out.append("        }")
    out.append("    }")
    out.append("}")
    return "\n".join(out) + "\n"


# -- validate / apply ---------------------------------------------------------

def validate(cfg_text):
    """`tac_plus-ng -P` parse-check: a broken render must never reach the daemon."""
    with tempfile.NamedTemporaryFile(
        "w", dir=STATE_DIR, prefix=".candidate-", suffix=".cfg", delete=False
    ) as fh:
        fh.write(cfg_text)
        candidate = fh.name
    ok = False
    try:
        proc = subprocess.run(
            [TAC_PLUS_NG, "-P", candidate],
            capture_output=True, text=True, timeout=30,
        )
        if proc.returncode != 0:
            log(f"validation FAILED — keeping last-good config:\n{proc.stderr.strip()}")
            return None
        ok = True
        return candidate
    except (OSError, subprocess.TimeoutExpired) as exc:
        log(f"validation error ({exc}) — keeping last-good config")
        return None
    finally:
        if not ok:
            try:
                os.unlink(candidate)
            except OSError:
                pass


def apply_config(cfg_text, daemon_pid=None):
    """Validate, atomically install, and SIGHUP the daemon.  True on success."""
    try:
        with open(CURRENT_CFG) as fh:
            if fh.read() == cfg_text:
                return True  # no change — no reload churn
    except OSError:
        pass

    candidate = validate(cfg_text)
    if candidate is None:
        return False
    os.replace(candidate, CURRENT_CFG)
    log(f"installed new config at {CURRENT_CFG}")
    if daemon_pid:
        try:
            os.kill(daemon_pid, __import__("signal").SIGHUP)
            log(f"sent SIGHUP to tac_plus-ng (pid {daemon_pid})")
        except OSError as exc:
            log(f"SIGHUP failed ({exc}) — daemon will pick the config up on restart")
    return True


def render_once(daemon_pid=None, delivery=None):
    """One render cycle.  Returns True if a valid config is in place.

    With a delivery from the Apply Job its lists count; otherwise Nautobot is
    asked for the tagged devices.
    """
    # add-secret.sh and people run --oneshot next to the render loop.
    with open(os.path.join(STATE_DIR, "render.lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        inventory = load_inventory()
        if inventory is None:
            if not delivery and os.path.exists(CURRENT_CFG):
                return True
            inventory = {"tagged": None, "enabled": []}
        if delivery:
            new = merge(inventory, delivery)
        else:
            tagged = fetch_devices()
            new = inventory if tagged is None else {**inventory, "tagged": tagged}
            if new["tagged"] is None and env("TACACS_NAUTOBOT_TOKEN") and os.path.exists(CURRENT_CFG):
                # Nautobot has not answered since the update to stored lists:
                # the last config may hold devices that are not in them yet.
                return True
        skipped = {}
        devices = clients(new)
        ok = apply_config(build_config(devices, skipped=skipped), daemon_pid)
        # Only a list that made a valid config is kept.
        if ok and new != inventory:
            write_json(INVENTORY, new, 0o600)
            log(f"serving {len(devices) - len(skipped)} device(s)")
        if delivery:
            write_json(STATUS, {
                "id": delivery["id"],
                "ok": ok,
                "open_default": env("TACACS_OPEN_DEFAULT", "false").lower() == "true",
                # Never a key: `origin` names where it came from.
                "served": {dev["id"]: dev["origin"] for dev in devices if dev["id"] not in skipped},
                "skipped": skipped,
            }, 0o644)
        return ok


if __name__ == "__main__":
    if "--dry-run" in sys.argv:
        lists = load_inventory() or {"tagged": None, "enabled": []}
        fetched = fetch_devices()
        if fetched is not None:
            lists["tagged"] = fetched
        sys.stdout.write(build_config(clients(lists), dry_run=True))
    elif "--oneshot" in sys.argv:
        pid = None
        try:
            pid = int(open(os.path.join(STATE_DIR, "daemon.pid")).read().strip())
        except (OSError, ValueError):
            pass
        sys.exit(0 if render_once(pid) else 1)
    else:
        print("usage: render.py [--dry-run | --oneshot]", file=sys.stderr)
        sys.exit(2)
