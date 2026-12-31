#!/usr/bin/env python3
"""Ask a domain controller directly whether it accepts a name and password.

    python3 ad_login_test.py dc1.ad.example.com              LDAPS, port 636
    python3 ad_login_test.py ldap://dc1.ad.example.com       StartTLS, port 389
    python3 ad_login_test.py HOST --ca ad-ca.pem             check the certificate with this CA
    python3 ad_login_test.py HOST --ip 192.0.2.10            this one of the host's addresses

It shares nothing with the TACACS+ server: no Docker, no .env, no LDAP library,
only Python 3.8 or newer.  It sends the same kind of login (an LDAP simple bind
over TLS), exactly as typed.  So if AD refuses it here too, the cause is the
name, the password, the account or AD, and not the TACACS+ code.

It changes nothing and never prints a password.  AD counts each refused try
toward the account's lockout limit, so it stops after three.
"""

import argparse
import datetime
import getpass
import re
import socket
import ssl
import sys
import unicodedata
import urllib.parse

CODES = {
    "525": "AD doesn't know this name",
    "52e": "wrong password, or a name that AD can't match to an account",
    "52f": "the account has a restriction, for example the group Protected Users",
    "530": "the account may not log in at this hour",
    "531": "the account may not log in from this computer ('Log On To' in AD)",
    "532": "the password is RIGHT, but has expired",
    "533": "the account is disabled",
    "701": "the account has expired",
    "773": "the password is RIGHT, but must be changed at the next login",
    "775": "the account is locked",
}
HINTS = """
This was not the TACACS+ code: the server refused a login that came straight from this script.
Besides a wrong password, code 52e can come from:
  - The name: an e-mail address is often not the login name.  Try the other forms.
  - The domain: the account is in another domain than this server (see above).
  - 'Smart card is required for interactive logon' on the account: AD then replaces its password.
  - A password that works elsewhere but isn't the AD one: a Windows Hello PIN, or a cloud (Entra) password.
  - A password that was changed a moment ago and hasn't reached this server.

The server's own log knows which.  Give the AD admin the time and server of the refused try.  In its
Security log, event 4625 (or 4776) has a sub status: 0xC0000064 = no such name, 0xC000006A = wrong password.
And for the account:
  Get-ADUser LOGINNAME -Server THIS_SERVER -Properties UserPrincipalName,PasswordLastSet,LockedOut,
    SmartcardLogonRequired,badPwdCount"""


def tlv(tag, body):
    """One BER element."""
    size = len(body)
    if size < 128:
        return bytes([tag, size]) + body
    length = size.to_bytes((size.bit_length() + 7) // 8, "big")
    return bytes([tag, 0x80 | len(length)]) + length + body


def items(data):
    """[(tag, body)] of the BER elements in `data`."""
    found = []
    while data:
        size, start = data[1], 2
        if size & 0x80:
            start += size & 0x7F
            size = int.from_bytes(data[2:start], "big")
        found.append((data[0], data[start : start + size]))
        data = data[start + size :]
    return found


class Connection:
    number = 0  # of the last request

    def __init__(self, url, address, context):
        self.sock = socket.create_connection((address, url.port), 10)
        if url.scheme == "ldap":
            code, text, _ = self.ask(0x77, tlv(0x80, b"1.3.6.1.4.1.1466.20037"))[-1]
            if code:
                raise OSError(f"the server refuses StartTLS: {text or code}")
        self.sock = context.wrap_socket(self.sock, server_hostname=url.hostname)

    def read(self, count):
        data = b""
        while len(data) < count:
            chunk = self.sock.recv(count - len(data))
            if not chunk:
                raise OSError("the server closed the connection")
            data += chunk
        return data

    def ask(self, tag, body):
        """Send one request.  Returns [search entry, ..., (result code, text, all parts)]."""
        self.number += 1
        self.sock.sendall(tlv(0x30, tlv(0x02, bytes([self.number])) + tlv(tag, body)))
        answers = []
        while True:
            size = self.read(2)[1]
            if size & 0x80:
                size = int.from_bytes(self.read(size & 0x7F), "big")
            (_, number), (kind, body) = items(self.read(size))[:2]
            if kind == 0x64:
                answers.append(items(body))
            elif kind != 0x73:  # 0x73 only refers to other servers
                parts = items(body)
                text = parts[2][1].decode("utf-8", "replace").strip("\0\n ")
                if not any(number):
                    raise OSError(f"the server ended the connection: {text}")
                return [*answers, (int.from_bytes(parts[0][1], "big"), text, parts)]

    def describe(self):
        """What the server says about itself without a login: {attribute: [values]}."""
        names = ("defaultNamingContext", "rootDomainNamingContext", "dnsHostName", "supportedCapabilities")
        wanted = b"".join(tlv(0x04, name.encode()) for name in names)
        numbers = tlv(0x0A, b"\0") * 2 + tlv(0x02, b"\0") + tlv(0x02, b"\x0a") + tlv(0x01, b"\0")
        found = self.ask(0x63, tlv(0x04, b"") + numbers + tlv(0x87, b"objectClass") + tlv(0x30, wanted))
        if len(found) < 2:
            return {}
        pairs = [items(attribute) for _, attribute in items(found[0][1][1])]
        return {name[1].decode().lower(): [value.decode() for _, value in items(values[1])] for name, values in pairs}

    def login(self, name, password):
        """(result code, text) of one simple bind."""
        body = tlv(0x02, b"\x03") + tlv(0x04, name.encode()) + tlv(0x80, password.encode())
        return self.ask(0x60, body)[-1][:2]

    def whoami(self):
        parts = self.ask(0x77, tlv(0x80, b"1.3.6.1.4.1.4203.1.11.3"))[-1][2]
        return "".join(value.decode() for tag, value in parts if tag == 0x8B)


def connect(url, address, ca):
    """(function that opens a new connection, the first connection, note on the certificate)."""
    context = ssl.create_default_context(cafile=ca)
    try:
        return lambda: Connection(url, address, context), Connection(url, address, context), "certificate checked"
    except ssl.SSLCertVerificationError as exc:
        print(f"\nWARNING  The certificate can't be trusted: {exc.verify_message}")
    print("         Without that check, someone between here and the server could read the password.")
    if input("         Go on without it? Type yes: ").strip().lower() != "yes":
        sys.exit("Stopped.  --ca FILE gives the CA certificate to check it with.")
    context = ssl._create_unverified_context()
    return lambda: Connection(url, address, context), Connection(url, address, context), "certificate NOT checked"


def dns(naming_context):
    return ".".join(re.findall(r"DC=([^,]+)", naming_context, re.I))


def show_server(info):
    """Print what kind of server this is.  Returns its domain."""
    one = {name: values[0] for name, values in info.items()}
    kinds = info.get("supportedcapabilities", [])
    domain = dns(one.get("defaultnamingcontext", ""))
    forest = dns(one.get("rootdomainnamingcontext", ""))
    print(f"\nServer   {one.get('dnshostname', '(gives no name)')}")
    print(f"Domain   {domain or '(none)'}" + (f", in the forest {forest}" if forest not in ("", domain) else ""))
    if "1.2.840.113556.1.4.800" not in kinds:
        print("WARNING  This doesn't look like Active Directory.  Is it a proxy, or another LDAP server?")
    elif "1.2.840.113556.1.4.1851" in kinds:
        print("WARNING  This is AD LDS, not a domain controller: it may not know the domain's accounts.")
    elif "1.2.840.113556.1.4.1920" in kinds:
        print("WARNING  This is a read-only domain controller: it may not have this account's password.")
    return domain or "ad.example.com"


def show_password(password):
    """Print what could be wrong with a password, without showing it."""
    print(f"         The password has {len(password)} characters.")
    if password != password.strip():
        print("WARNING  It starts or ends with a space or a line break.")
    if any(unicodedata.category(char) == "Cc" for char in password):
        print("WARNING  It has a control character: the paste went wrong.  Type it, or paste with a right-click.")
    if not password.isascii():
        print("WARNING  It has characters outside plain ASCII, which programs don't all send the same way.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("server", help="host name, ldaps://host[:port] or ldap://host[:port]; IPv6 as [address]")
    parser.add_argument("--ca", metavar="FILE", help="CA certificate (PEM) of the server's certificate")
    parser.add_argument("--ip", metavar="ADDRESS", help="connect to this address of the server")
    args = parser.parse_args()
    if not (sys.stdin.isatty() and sys.stdout.isatty()):
        sys.exit("This needs a terminal, also for its output: run it without a pipe or '>'.")

    try:
        url = urllib.parse.urlsplit(args.server if "://" in args.server else f"ldaps://{args.server}")
        valid = url.scheme in ("ldap", "ldaps") and url.hostname and url.port != 0
    except ValueError:
        valid = False
    if not valid:
        sys.exit("The server must be HOST, ldaps://HOST[:PORT] or ldap://HOST[:PORT], with IPv6 as [ADDRESS].")
    if not url.port:
        url = url._replace(netloc=f"{url.netloc.rstrip(':')}:{636 if url.scheme == 'ldaps' else 389}")
    found = socket.getaddrinfo(args.ip or url.hostname, url.port, type=socket.SOCK_STREAM)
    addresses = list(dict.fromkeys(entry[4][0] for entry in found))
    print(f"Address  {addresses[0]}, port {url.port}")
    if addresses[1:]:
        print(f"         The name has others too, for --ip: {', '.join(addresses[1:])}")
    new, first, certificate = connect(url, addresses[0], args.ca)
    print(f"TLS      {first.sock.version()}, {certificate}")
    domain = show_server(first.describe())

    print(f"\nEnter the name as LOGINNAME@{domain}, or as DOMAIN\\LOGINNAME with the short domain name")
    print("of the Windows sign-in.  The password is hidden while you type.")
    password, tried = "", set()
    while len(tried) < 3:
        name = input("\nName: ").strip()
        if not re.search(r"[@\\=]", name):
            print(f"         Not tried: this needs NAME@{domain}, DOMAIN\\NAME or a full DN.")
            continue
        try:
            password = getpass.getpass(f"Password{' (Enter = the same again)' if password else ''}: ") or password
            password.encode()
        except UnicodeError:
            print("         The password has a character that this terminal garbles.  Not tried.")
            password = ""
            continue
        if not password:
            print("         Empty.  Not tried.")
            continue
        if (name, password) in tried:
            print("         That name and password were refused already.  Not tried again.")
            continue
        show_password(password)
        connection = new()
        now = datetime.datetime.now(datetime.timezone.utc)
        result, text = connection.login(name, password)
        if result == 0:
            print(f"\nACCEPTED by AD as {connection.whoami() or 'nobody, which is strange'}")
            print("This name and password are right, on this server.  If the TACACS+ server is refused with them,")
            print("it uses something else: compare the name, the password's length and the address with")
            print("what ./tacacs/troubleshoot.sh shows.")
            return
        tried.add((name, password))
        code = (re.findall(r"data ([0-9a-f]+)", text) or [""])[0]
        print(f"\nREFUSED  {CODES.get(code, 'no known reason')}")
        print(f"         at {now:%Y-%m-%d %H:%M:%S} UTC, LDAP result {result}: {text}")
        if result != 49 or code in CODES and code not in ("525", "52e"):
            sys.exit(1)
        if len(tried) == 3 or input("\nTry another name or password? [y/N] ").strip().lower() not in ("y", "yes"):
            break
    sys.exit(HINTS if code == "52e" else 1)


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit("\nStopped.")
    except OSError as error:
        sys.exit(f"\nPROBLEM  Not about the account: {error}")
    except (LookupError, ValueError):
        sys.exit("\nPROBLEM  Not about the account: the answer is not LDAP.  Is this the right server and port?")
