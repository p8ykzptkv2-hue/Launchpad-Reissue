#!/usr/bin/env python3
"""Create or reuse a persistent local code-signing identity for Launchpad Revived.

Preserves macOS Accessibility permissions across rebuilds and updates, following
the same pattern as VirtualIntelMacOnAppleSilicon. No Apple Developer account is
required; trust is scoped strictly to code signing in the user's login keychain.
"""
import hashlib
import os
from pathlib import Path
import plistlib
import secrets
import subprocess
import sys
import tempfile

SCRIPT_DIR = Path(__file__).resolve().parent
RECEIPT = SCRIPT_DIR.parent / "signing" / "DevelopmentSigning.plist"
CERT_NAME = "Launchpad Revived Local Development"


def find_identities() -> str:
    return subprocess.check_output(
        ["security", "find-identity", "-v", "-p", "codesigning"], text=True
    )


def main() -> None:
    if RECEIPT.is_file():
        try:
            identity = plistlib.loads(RECEIPT.read_bytes())["Identity"]
        except (KeyError, plistlib.InvalidFileException, TypeError, ValueError):
            identity = None
        if isinstance(identity, str) and identity in find_identities():
            print(f"Persistent signing identity ready: {identity} ({CERT_NAME})")
            return
        print(
            f"Configured signing identity {identity or '<invalid receipt>'} is no longer "
            "available; creating a replacement local identity.",
            file=sys.stderr,
        )

    keychain = (
        subprocess.check_output(["security", "default-keychain", "-d", "user"], text=True)
        .strip()
        .strip('"')
    )
    password = secrets.token_hex(32)
    env = dict(os.environ, LP_KEY_EXPORT_PASSWORD=password)

    with tempfile.TemporaryDirectory(prefix="lp-signing-") as tmp:
        d = Path(tmp)
        cfg = d / "certificate.cnf"
        cfg.write_text(
            f"""[req]
prompt = no
distinguished_name = subject
x509_extensions = extensions
[subject]
CN = {CERT_NAME}
[extensions]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
"""
        )
        key, cert, p12 = d / "private.pem", d / "certificate.pem", d / "identity.p12"
        subprocess.run(
            [
                "openssl", "req", "-new", "-x509", "-newkey", "rsa:3072",
                "-nodes", "-days", "3650", "-config", str(cfg),
                "-keyout", str(key), "-out", str(cert),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        key.chmod(0o600)
        subprocess.run(
            [
                "openssl", "pkcs12", "-export",
                "-inkey", str(key), "-in", str(cert),
                "-name", CERT_NAME, "-out", str(p12),
                "-passout", "env:LP_KEY_EXPORT_PASSWORD",
            ],
            check=True,
            env=env,
        )
        subprocess.run(
            [
                "security", "import", str(p12), "-k", keychain,
                "-P", password, "-T", "/usr/bin/codesign",
            ],
            check=True,
        )
        subprocess.run(
            [
                "security", "add-trusted-cert", "-r", "trustRoot",
                "-p", "codeSign", "-k", keychain, str(cert),
            ],
            check=True,
        )
        der = subprocess.check_output(["openssl", "x509", "-in", str(cert), "-outform", "DER"])
        identity = hashlib.sha1(der).hexdigest().upper()
        if identity not in find_identities():
            raise SystemExit(
                "The certificate was imported, but macOS did not accept it as a valid "
                "code-signing identity. Check Keychain Access trust settings and retry."
            )
        RECEIPT.parent.mkdir(parents=True, exist_ok=True)
        RECEIPT.write_bytes(
            plistlib.dumps({"Identity": identity, "Name": CERT_NAME, "Keychain": keychain})
        )
    print(f"Configured persistent local signing identity: {identity} ({CERT_NAME})")


if __name__ == "__main__":
    main()
