# Nautobot web TLS certificate

Nautobot's web UI is served over HTTPS (port 443 → container 8443) by uWSGI,
which reads its certificate and key from two files bind-mounted from this
directory:

| File | Mounted into the container as | Purpose |
|------|-------------------------------|---------|
| `nautobot.crt` | `/opt/nautobot/nautobot.crt` | Your certificate, then the CA's intermediate certificate(s) (PEM) |
| `nautobot.key` | `/opt/nautobot/nautobot.key` | Its private key (PEM, no passphrase) |

`setup.sh` generates a **self-signed** pair here if none exists, so the stack
always has a working certificate (browsers will still warn — it isn't trusted).

To install a certificate from your CA, don't copy files here by hand. Run:

```bash
./setup.sh --cert your.crt your.key
# add --cert-chain intermediate.crt if it says the chain is incomplete
```

It checks the pair (format, key match, passphrase, expiry, chain, names, and
that Nautobot's own TLS library loads it), writes both files in the format uWSGI needs, sets the permissions the
container user needs (key `640`, group 999), keeps the replaced pair as
`*.previous`, recreates only the nautobot container, and confirms port 443
serves the new certificate. No rebuild is needed. See the main README,
"Web TLS Certificate", for what each check means.

Files already placed here by hand: `./setup.sh --cert` (no files) checks and
applies them.

`ca/` holds your organization's CA (`./setup.sh --ca FILE`), see its README.

Everything in this directory except the READMEs is git-ignored — private keys
and certificates are never committed.
