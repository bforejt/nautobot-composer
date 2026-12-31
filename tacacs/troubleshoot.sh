#!/usr/bin/env bash
# =============================================================================
# troubleshoot.sh — find out why AD logins fail on the TACACS+ server.
#
#   ./tacacs/troubleshoot.sh              check the settings, the connection to
#                                         AD and the bind account
#   ./tacacs/troubleshoot.sh USERNAME     also look up this user and its groups,
#                                         and test its password if you enter it
#   ./tacacs/troubleshoot.sh --manual     step by step: asks for the bind account
#                                         and the user, tries what you type instead
#                                         of what .env has, and says what to change
#
# Runs in the tacacs container as it is (no rebuild) and changes nothing.  It
# stops at the first problem.  Passwords are never printed; names of servers,
# users and groups are.
#
# AD counts a refused password toward its lockout limit: at most one try for
# the bind account and one for USERNAME per run.  --manual makes one for each
# password you enter, and asks before the next.
# =============================================================================
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
export DOCKER_CLI_HINTS=false

MANUAL=false
case "${1:-}" in
    --manual) MANUAL=true ;;
    -*) sed -n '/^# troubleshoot.sh/,/^# ====/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
esac
if [[ $# -gt 1 ]]; then
    echo "Usage: ./tacacs/troubleshoot.sh [USERNAME | --manual]" >&2
    exit 1
fi
if [[ "$MANUAL" == true && ! ( -t 0 && -t 1 ) ]]; then
    echo "--manual needs a terminal, also for its output: run it without a pipe or '>'." >&2
    exit 1
fi

CID="$(docker compose ps -q --status running tacacs)" || {
    echo "PROBLEM  Docker Compose can't look for the tacacs container (see above)." >&2; exit 1; }
if [[ -z "$CID" ]]; then
    echo "PROBLEM  The tacacs container is not running."
    echo "         Start it:  docker compose up -d --no-deps tacacs"
    echo "         If it stops again:  docker compose logs --tail 30 tacacs"
    exit 1
fi

# The container keeps the settings of the moment it was created.
WANT="$(docker compose config --hash tacacs 2>/dev/null | awk '{print $NF}' || true)"
HAVE="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$CID")"
if [[ -n "$WANT" && "$WANT" != "$HAVE" ]]; then
    echo "WARNING  .env or docker-compose.yml has changed since the container was created, so"
    echo "         this checks the old settings.  Apply the new ones, then run this script again:"
    echo "           docker compose up -d --no-deps tacacs"
    echo ""
fi

PASSWORD=""
if [[ "$MANUAL" == false && -n "${1:-}" && -t 0 ]]; then
    IFS= read -r -s -p "AD password of $1 (Enter = don't test it): " PASSWORD
    echo ""
fi

IFS= read -r -d '' CHECK <<'PY' || true
import contextlib, getpass, io, os, re, runpy, socket, ssl, subprocess, sys
import ldap3
from ldap3.utils.conv import escape_filter_chars

user = sys.argv[1] if len(sys.argv) > 1 else ""
manual = user == "--manual"
password = "" if manual else sys.stdin.read()[:-1]
env = {k: v.strip() for k, v in os.environ.items() if k.startswith("TACACS_AD_")}

CODES = {
    "525": "AD doesn't know this user name",
    "52e": "wrong password, or a user name that AD doesn't know",
    "530": "the account may not log on at this time",
    "531": "the account may not log on from this computer ('Log On To' in AD)",
    "532": "the password has expired",
    "533": "the account is disabled",
    "701": "the account has expired",
    "773": "the password must be changed first",
    "775": "the account is locked out",
}

def show(kind, text, *more):
    print(f"{kind:<8} {text}", *(f"         {line}" for line in more), sep="\n", flush=True)

def ok(*text): show("OK", *text)
def warn(*text): show("WARNING", *text)

def stop(*text):
    show("PROBLEM", *text)
    sys.exit(1)

def crash(kind, exc, _):
    """One line instead of a traceback."""
    if kind in (KeyboardInterrupt, EOFError):
        print("\nStopped.")
    else:
        show("PROBLEM", f"Unexpected error: {kind.__name__}: {exc}")

sys.excepthook = crash

def why(conn):
    """AD's reason for a refused bind, and its code."""
    text = conn.result.get("message") or ""
    code = re.search(r"data ([0-9a-f]+)", text)
    code = code.group(1) if code else ""
    return CODES.get(code) or f"{conn.result.get('description')} {text}".strip(), code

if manual and not sys.stdin.isatty():
    stop("No terminal in the container, so what you type can't be hidden.")

# -- settings -----------------------------------------------------------------
urls = env.get("TACACS_AD_URLS", "").split()
base = os.environ.get("LDAP_BASE", "").strip()
bind_dn = os.environ.get("LDAP_USER", "")
bind_pw = os.environ.get("LDAP_PASSWD", "")
groups = {name: os.environ.get(name, "").strip() for name in ("TACACS_ADMIN_GROUP", "TACACS_READONLY_GROUP")}

print("Settings in the container")
print(f"  TACACS_AD_URLS           {' '.join(urls) or '(empty)'}")
print(f"  TACACS_AD_TLS_VERIFY     {env.get('TACACS_AD_TLS_VERIFY') or 'true'}")
print(f"  TACACS_AD_BASE_DN        {base or '(empty)'}")
print(f"  TACACS_AD_BIND_DN        {bind_dn or '(empty)'}")
print(f"  TACACS_AD_BIND_PASSWORD  {len(bind_pw)} characters")
for name, value in groups.items():
    print(f"  {name:<24} {value or '(empty)'}")
print(f"  TACACS_AD_GROUP_BASE_DN  {env.get('TACACS_AD_GROUP_BASE_DN') or '(empty)'}\n")

if not urls:
    stop("TACACS_AD_URLS is empty, so no AD user can log in.")
if not base:
    stop("TACACS_AD_BASE_DN is empty.  Example: DC=ad,DC=example,DC=com")
if not manual and (not bind_dn or not bind_pw):
    stop("TACACS_AD_BIND_DN or TACACS_AD_BIND_PASSWORD is empty.  AD doesn't answer searches without them.")
if bind_pw and (bind_pw != bind_pw.strip() or bind_pw[0] in "'\"" or bind_pw[-1] in "'\""):
    warn("TACACS_AD_BIND_PASSWORD starts or ends with a space or a quote.  Is that part of the password?")
if not any(groups.values()):
    warn("TACACS_ADMIN_GROUP and TACACS_READONLY_GROUP are both empty, so no AD user gets access.")

# The server's own settings for the AD module: sets LDAP_HOSTS and TLS_OPTIONS.
with contextlib.redirect_stdout(io.StringIO()):
    tls = runpy.run_path("/usr/local/bin/tacacs-entrypoint.py")["configure_ad_tls"]()
verify = tls is not None
ca_file = (tls or {}).get("ca_certs_file", "the system's CAs")
short_key = "ciphers" in (tls or {})  # TACACS_AD_TLS_ALLOW_SHORT_KEY=true
try:
    tls = ldap3.Tls(**(tls or {"validate": ssl.CERT_NONE}))
except Exception:
    stop(f"TACACS_AD_CA_FILE={env.get('TACACS_AD_CA_FILE')} doesn't exist in the container.",
         "The host's ./secrets/tacacs/ is /secrets/tacacs/ there, and ./certs/ca/ is /certs/ca/.")

# -- connection ---------------------------------------------------------------
def certificate(host, port):
    """Lines about the certificate the server shows.  Sends no credentials."""
    context = ssl.create_default_context()
    context.check_hostname, context.verify_mode = False, ssl.CERT_NONE
    try:
        with socket.create_connection((host, port), 5) as sock, context.wrap_socket(sock) as wrapped:
            der = wrapped.getpeercert(True)
        def x509(*options):
            return subprocess.run(["openssl", "x509", "-inform", "DER", "-noout", *options],
                                  input=der, capture_output=True).stdout.decode()
        text = x509("-subject", "-issuer", "-enddate", "-ext", "subjectAltName")
        text += "\n".join(re.findall(r"Public-Key: .*|^    Signature Algorithm: .*", x509("-text"), re.M))
        return ["The certificate it shows:"] + ["  " + line.strip() for line in text.splitlines() if line.strip()]
    except Exception:
        return []

def connect(url):
    """An open, encrypted connection, or None after a message."""
    try:
        server = ldap3.Server(url, tls=tls, connect_timeout=5, get_info=ldap3.NONE)
    except Exception:
        warn(f"{url}: can't be read.  Write ldaps://dc1.example.com:636, with a space (no comma)",
             "between two servers.")
        return None
    if verify and not server.ssl:
        warn(f"{url}: ignored, only ldaps:// works while TACACS_AD_TLS_VERIFY is on.")
        return None
    if "://" not in url:
        warn(f"{url}: has no ldaps:// in front.")
    try:
        address = socket.getaddrinfo(server.host, server.port, type=socket.SOCK_STREAM)[0][4][0]
    except OSError as exc:
        warn(f"{url}: the name {server.host} has no address in DNS ({exc}).")
        return None
    try:
        socket.create_connection((server.host, server.port), 5).close()
    except OSError as exc:
        warn(f"{url}: no connection to {address} port {server.port} ({exc}).",
             "Check the address, routing and firewalls.")
        return None
    conn = ldap3.Connection(server, bind_dn, bind_pw, receive_timeout=10, auto_referrals=False)
    try:
        conn.open()
        if not server.ssl and not conn.start_tls():
            raise RuntimeError(f"StartTLS refused: {conn.result}")
    except Exception as exc:
        text = str(exc)
        if "CERTIFICATE_VERIFY_FAILED" in text:
            text = re.sub(r"^.*verify failed: | \(_ssl.*$", "", text).strip("()\"', ")
            shown = certificate(server.host, server.port)
            if "too weak" in text:
                if text.startswith("CA certificate key"):
                    why = ["The weak key is not in this certificate but in a CA above it, which needs an RSA key",
                           "of 2048 bits or more.  Have the CA renewed with a longer key."]
                else:
                    why = ["The CA file is not the cause.  A certificate needs an RSA key of 2048 bits or more, and",
                           "a SHA-256 signature.  ('EE certificate' is the domain controller's own.)  Have it issued",
                           "again, or use a domain controller with a stronger one."]
                if "key too weak" in text and short_key:
                    why += ["TACACS_AD_TLS_ALLOW_SHORT_KEY=true is set, but accepts no less than 1024 bits."]
                elif "key too weak" in text:
                    why += ["Until then, TACACS_AD_TLS_ALLOW_SHORT_KEY=true in .env accepts 1024 bits.  Then run",
                            "'docker compose up -d --no-deps tacacs'."]
                warn(f"{url}: the certificate is refused: {text}", *shown, *why)
                return None
            warn(f"{url}: the certificate is refused: {text}", *shown,
                 f"Checked with: {ca_file}",
                 "If its CA isn't in there, install your organization's root CA:  ./setup.sh --ca FILE",
                 "In a lab, TACACS_AD_TLS_VERIFY=false skips the check.")
        elif "match any name" in text:
            warn(f"{url}: the certificate is for another name.",
                 *certificate(server.host, server.port),
                 "Use a name from the certificate in TACACS_AD_URLS, or set TACACS_AD_TLS_NAME to it.")
        elif "NO_CERTIFICATE" in text or "PEM" in text:
            warn(f"The CA file is not a PEM certificate: {ca_file}",
                 "Remove it and install the CA with  ./setup.sh --ca FILE  which converts it.")
        else:
            warn(f"{url}: the port is open, but there is no TLS: {text}",
                 "Has the domain controller a certificate for LDAPS?")
        return None
    ok(f"{url}: connected ({address}, {conn.socket.version()}, "
       f"certificate {'NOT checked' if not verify else 'checked, short keys allowed' if short_key else 'checked'})")
    return conn

conn = None
for url in urls:
    found = connect(url)
    conn = conn or found
if conn is None:
    stop("None of the servers in TACACS_AD_URLS can be used, see above.")

# -- bind account -------------------------------------------------------------
def fresh(name=None, secret=None):
    """A new connection to the same server: AD closes one that waits while somebody types."""
    new = ldap3.Connection(conn.server, name, secret, receive_timeout=10, auto_referrals=False)
    new.open()
    if not new.server.ssl and not new.start_tls():
        raise RuntimeError(f"StartTLS refused: {new.result}")
    return new

root = ""
with contextlib.suppress(Exception):
    probe = fresh()
    probe.search("", "(objectClass=*)", ldap3.BASE, attributes=["defaultNamingContext"])
    root = str(probe.entries[0].defaultNamingContext)
domain = ".".join(re.findall(r"DC=([^,]+)", root, re.I)) or "ad.example.com"
forms = ("The name must have one of these forms:",
         f"  TACACS_AD_BIND_DN='LOGINNAME@{domain}'      (the easiest)",
         f"  TACACS_AD_BIND_DN='CN=Full Name,OU=...,{root or 'DC=ad,DC=example,DC=com'}'",
         "In the second form CN is the name shown in AD, often not the login name.")

def ask_bind():
    """Try what the user types until AD accepts it.  Returns the connection, name and password."""
    print("\nStep 1: the bind account, which the server uses to look up users.\n\n"
          f"Enter it as DOMAIN\\LOGINNAME, with the short domain name of the Windows sign-in, or as\n"
          f"LOGINNAME@{domain}.  An e-mail address can differ from that.  The password is hidden\n"
          "while you type.  AD counts each refused try toward the account's lockout limit.\n")
    name, refused = bind_dn, 0
    while True:
        entered = input(f"Bind account{f' (Enter = {name})' if name else ''}: ").strip() or name
        if not re.search(r"[@\\=]", entered):
            warn("Enter DOMAIN\\LOGINNAME: AD refuses a login name alone.  Not tried.")
            continue
        name = entered
        typed = getpass.getpass(f"Password{' (Enter = the one from .env)' if bind_pw else ''}: ") or bind_pw
        if not typed:
            continue
        attempt = fresh(name, typed)
        if attempt.bind():
            return attempt, name, typed
        refused += 1
        reason, code = why(attempt)
        show("REFUSED", f"{reason}{f' (code {code})' if code else ''}",
             f"This password is {'the same as' if typed == bind_pw else 'NOT the same as'} the one from .env.")
        if input(f"\nRefused {refused} time(s) in this run.  Try again? [y/N] ").strip().lower() not in ("y", "yes"):
            stop("AD accepts none of these, also without .env.  Check with your AD admin:",
                 "- Is it the password of the AD account?  A Windows Hello PIN isn't, and the Entra",
                 "  password can be another one.",
                 f"- Is the account in the domain of this server ({domain}), or one it trusts?",
                 "- Is it locked, or was its password changed a moment ago?")

def compare(name, typed):
    """What .env must have instead, without showing the password.  True if anything differs."""
    lines = []
    if name != bind_dn:
        quoted = name.replace("'", "\\'")
        lines += ["The name is another one.  Set:", f"  TACACS_AD_BIND_DN='{quoted}'"]
    if typed != bind_pw:
        lines += [f"The password is another one: you typed {len(typed)} characters, the container has {len(bind_pw)}.",
                  "Put it in single quotes:", "  TACACS_AD_BIND_PASSWORD='...'"]
        if "'" in typed:
            lines += ["  It has a single quote in it: write that as \\'"]
        if typed.endswith("\\"):
            lines += ["  It ends in a backslash, which doesn't work in .env: change the password in AD."]
    if lines:
        show("CHANGE", "in .env, unless it has this already:", *lines,
             "Then apply it:  docker compose up -d --no-deps tacacs")
    return bool(lines)

changes = False
if manual:
    conn, name, typed = ask_bind()
    ok(f"bind account: AD accepts {name}")
    changes = compare(name, typed)
    if not changes:
        ok("That is the same name and password as in the container.")
    bind_dn, bind_pw = name, typed
elif not re.search(r"[@\\=]", bind_dn):
    stop(f"TACACS_AD_BIND_DN is only a login name ({bind_dn}), which AD refuses.  Not tried.", *forms)
elif not conn.bind():
    reason, code = why(conn)
    more = ()
    if code in ("", "52e", "525"):
        more = (*forms, f"The password has {len(bind_pw)} characters here.  If that is wrong, put it in",
                "single quotes in .env.  To try other names and passwords:  ./tacacs/troubleshoot.sh --manual")
    stop(f"AD refuses the bind account: {reason}{f' (code {code})' if code else ''}.", *more)
else:
    ok(f"bind account: AD accepts {bind_dn}")

# -- base DN ------------------------------------------------------------------
try:
    conn.search(base, "(objectClass=*)", ldap3.BASE, attributes=["objectClass"])
except ldap3.core.exceptions.LDAPInvalidDnError:
    stop(f"TACACS_AD_BASE_DN is not a DN: {base}", f"The domain's own is: {root or 'DC=ad,DC=example,DC=com'}")
if not conn.entries:
    stop(f"TACACS_AD_BASE_DN doesn't exist, or the bind account can't see it: {base}",
         f"The domain's own is: {root}" if root else "")
ok(f"base DN: {base}")

if manual:
    user = input("\nStep 2: a user.\n\nAD login name to check (Enter = stop here): ").strip()
    if not user:
        sys.exit(0)
elif not user:
    print("\nNo problem up to here.  To check a user too: ./tacacs/troubleshoot.sh USERNAME")
    sys.exit(0)

# -- user ---------------------------------------------------------------------
if re.search(r"[@\\]", user):
    warn(f"Users log in with the short name (sAMAccountName), so AD won't find '{user}'.")
conn.search(base, f"(&(objectClass=user)(sAMAccountName={escape_filter_chars(user)}))",
            attributes=["userAccountControl", "memberOf"])
if not conn.entries:
    stop(f"AD has no user with the login name '{user}' under {base}.")
entry = conn.entries[0]
ok(f"user: {entry.entry_dn}")
if int(entry.userAccountControl.value or 0) & 2:
    stop("The user's account is disabled.")

# The groups as the server sees them: its own AD module, which also finds nested groups.
answer = subprocess.run([sys.executable, "/usr/local/lib/mavis/mavis_tacplus_ldap.py"], capture_output=True, text=True,
                        input=f"0 TACPLUS\n4 {user}\n49 INFO\n=\n",
                        env={**os.environ, "LDAP_USER": bind_dn, "LDAP_PASSWD": bind_pw})
fields = dict(line.split(" ", 1) for line in answer.stdout.splitlines() if " " in line)
if fields.get("6") != "ACK":
    stop(f"The server's own lookup fails ({fields.get('6', 'no answer')}).", *answer.stderr.strip().splitlines()[-5:])
member = re.findall(r'"((?:[^"\\]|\\.)*)"', fields.get("47", ""))
matching = [name for name, value in groups.items() if value and value in member]
if not matching:
    direct = [str(dn) for dn in entry.memberOf.values] if "memberOf" in entry else []
    stop("The user is in neither TACACS_ADMIN_GROUP nor TACACS_READONLY_GROUP, so the login is refused.",
         f"Groups the server sees: {', '.join(member) or 'none'}",
         "Groups in AD (direct):", *(f"  {dn}" for dn in direct or ["none"]),
         "The settings need the group's CN, with the same upper and lower case.  With",
         "TACACS_AD_GROUP_BASE_DN set, the group must be directly in that container.")
ok(f"groups: the user is in {' and '.join(f'{groups[n]} ({n})' for n in matching)}")

# -- the user's password ------------------------------------------------------
if manual:
    password = getpass.getpass(f"\nStep 3: the password of {user} (hidden, Enter = don't test it): ")
if not password:
    print("\nNo problem up to here.  The user's password was not tested.")
    sys.exit(0)
conn = fresh(entry.entry_dn, password)
if not conn.bind():
    reason, code = why(conn)
    reason = "it is wrong" if code == "52e" else reason
    stop(f"AD refuses the user's password: {reason}{f' (code {code})' if code else ''}.")
ok("password: AD accepts it")
if changes:
    print("\nThis user can log in once you have changed .env as shown above.")
    sys.exit(0)
print("\nAD logins work for this user.  If a device still refuses it, run the Job\n"
      "'TACACS+: Show Logs' in Nautobot and look under Refused connections.")
PY

# The password goes through stdin, so that it isn't in the process list.
if [[ "$MANUAL" == true ]]; then
    exec docker compose exec tacacs python3 -c "$CHECK" --manual
fi
printf '%s\n' "$PASSWORD" | docker compose exec -T tacacs python3 -c "$CHECK" ${1:+"$1"}
