#!/usr/bin/env python3
"""Build-time patches to upstream's mavis_tacplus_ldap.py (AD review, 2026-10).

Each patch replaces an exact upstream snippet that must occur exactly once;
anything else fails the image build, so an EDS_COMMIT bump forces a re-check
of every patch instead of silently shipping an unpatched module.

  1. ad-skip-disabled: the AD user filter matched disabled accounts, so
     authorization-only (INFO) lookups returned group membership, i.e.
     priv 15, for a disabled NetAdmins user.

Upstream has since adopted the other review fixes (EDS_COMMIT b5d0c7e).  REQUIRED
lists the upstream code that carries each one; it must also occur exactly
once, so a bump that drops or reshapes a fix fails the build the same way:

  * service-account bind per request, user binds on their own connection
    (a failed login no longer costs the victim a second AD bad-password count)
  * LDAP filter escaping of the user name
  * bounded server pool (one try per DC, then a fast ERROR) and no
    POOLING_LOOP_TIMEOUT sleep after the last cycle
  * TCP keepalive on the real socket (the old code broke every AD lookup)
  * TLS_OPTIONS builds a real ldap3.Tls and validates by default
    (entrypoint.py composes TLS_OPTIONS from the TACACS_AD_TLS_* settings)
"""
import sys

PATH = sys.argv[1]
src = open(PATH).read()

PATCHES = [
    ("ad-skip-disabled",
     "LDAP_FILTER = '(&(objectclass=user)(sAMAccountName={}))'",
     "LDAP_FILTER = '(&(objectclass=user)(sAMAccountName={})"
     "(!(userAccountControl:1.2.840.113556.1.4.803:=2)))'"),
]

REQUIRED = [
    ("service-account-bind", "bound = ldap_bind(conn)"),
    ("separate-user-bind", "bound = user_bind(entry.entry_dn, D.password)"),
    ("escape-filter", "search_filter=LDAP_FILTER.format(escape_filter_chars(D.user)),"),
    ("bounded-pool", "ldap3.ServerPool(servers, ldap3.FIRST, active=1)"),
    ("pool-loop-timeout", "ldap3.set_config_parameter('POOLING_LOOP_TIMEOUT', 0)"),
    ("socket-keepalive", "c.socket.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)"),
    ("tls-options", 'tls = ldap3.Tls(**{"validate": ssl.CERT_REQUIRED, **tls_options})'),
]

for name, anchor in REQUIRED:
    n = src.count(anchor)
    if n != 1:
        sys.exit(f"patch_mavis: upstream fix '{name}': found {n} times (expected 1); "
                 "upstream changed, re-check it")
    print(f"patch_mavis: upstream has {name}")

for name, old, new in PATCHES:
    n = src.count(old)
    if n != 1:
        sys.exit(f"patch_mavis: '{name}': anchor found {n} times (expected 1); "
                 "upstream changed, re-check this patch")
    src = src.replace(old, new)
    print(f"patch_mavis: applied {name}")

open(PATH, "w").write(src)
