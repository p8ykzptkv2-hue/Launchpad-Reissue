#!/usr/bin/env python3
"""Build and embed Launchpad's one-time-authorized SMJobBless uninstall helper,
then sign Launchpad.app.

Signing keys are never stored in this repository. By default ("auto") the script
uses the local development identity created by setup-signing.py when its receipt
exists, otherwise it falls back to ad-hoc signing. An explicit keychain identity
(certificate SHA-1 or common name) can be supplied for local or CI builds.
"""
from __future__ import annotations
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

REPO_ROOT = Path(__file__).resolve().parents[3]
SIGNING_DIR = REPO_ROOT / "Launchpad" / "Bringup" / "signing"
HELPER_DIR = REPO_ROOT / "Launchpad" / "Bringup" / "helper"
SRC_DIR = REPO_ROOT / "Launchpad" / "Launchpad" / "src"
HELPER_LABEL = "com.mac.launchpad.uninstall-helper"
STABLE_DR = 'designated => identifier "com.mac.launchpad"'


def run(*cmd: str) -> None:
    subprocess.run(cmd, check=True)


def code_signing_identities() -> list[tuple[str, str]]:
    """Return (SHA-1, common name) pairs available to codesign."""
    proc = subprocess.run(
        ["security", "find-identity", "-v", "-p", "codesigning"],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise SystemExit(f"Unable to query code-signing identities: {proc.stderr.strip()}")
    identities = []
    for line in proc.stdout.splitlines():
        match = re.match(r'\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"(.+)"\s*$', line)
        if match:
            identities.append((match.group(1).upper(), match.group(2)))
    return identities


def local_receipt_identity() -> str | None:
    receipt = SIGNING_DIR / "DevelopmentSigning.plist"
    if not receipt.is_file():
        return None
    meta = plistlib.loads(receipt.read_bytes())
    identity = meta.get("Identity")
    if not isinstance(identity, str) or not re.fullmatch(r"[0-9A-Fa-f]{40}", identity):
        raise SystemExit(f"Invalid signing identity receipt: {receipt}")
    return identity.upper()


def resolve_signing_identity(identity: str) -> str:
    from_local_receipt = False
    if identity == "auto":
        receipt_identity = local_receipt_identity()
        from_local_receipt = receipt_identity is not None
        identity = receipt_identity or "-"
    if identity == "-":
        return identity

    identities = code_signing_identities()
    if re.fullmatch(r"[0-9A-Fa-f]{40}", identity):
        requested = identity.upper()
        if any(sha1 == requested for sha1, _ in identities):
            return requested
    else:
        for sha1, name in identities:
            if name == identity:
                return sha1

    if from_local_receipt:
        raise SystemExit(
            f"The local signing receipt points to {identity}, but that certificate/private "
            "key is not in the keychain. Run setup-signing.py again to create a replacement."
        )
    raise SystemExit(
        f"No usable code-signing identity found for {identity!r}. "
        "Install the local identity with setup-signing.py or pass its SHA-1/common name."
    )


def build_and_sign_uninstall_helper(app: Path, sha1: str) -> None:
    helper_main = HELPER_DIR / "main.m"
    protocol_hdr = SRC_DIR / "LPUninstallHelperProtocol.h"
    if not helper_main.is_file() or not protocol_hdr.is_file():
        raise RuntimeError("Missing uninstall helper source files")

    info_path = app / "Contents" / "Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    app_id = info["CFBundleIdentifier"]
    if not re.fullmatch(r"[A-Za-z0-9.-]+", app_id):
        raise RuntimeError(f"Invalid application identifier: {app_id}")

    fingerprint = sha1.upper()
    client_req = f'identifier "{app_id}" and certificate leaf = H"{fingerprint}"'
    helper_req = f'identifier "{HELPER_LABEL}" and certificate leaf = H"{fingerprint}"'

    digest = hashlib.sha256()
    digest.update(helper_main.read_bytes())
    digest.update(protocol_hdr.read_bytes())
    digest.update(client_req.encode("utf-8"))
    source_hash = digest.hexdigest()

    helper_dest = app / "Contents" / "Library" / "LaunchServices" / HELPER_LABEL
    helper_dest.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="lp-helper-build-") as work_str:
        work = Path(work_str)
        (work / "LPUninstallHelperTrust.h").write_text(
            f"#define LP_UNINSTALL_CLIENT_REQUIREMENT @{json.dumps(client_req)}\n"
            f"#define LP_UNINSTALL_SOURCE_HASH @{json.dumps(source_hash)}\n",
            encoding="utf-8",
        )
        helper_version = str(max(2, int(max(helper_main.stat().st_mtime, protocol_hdr.stat().st_mtime))))
        helper_info = {
            "CFBundleIdentifier": HELPER_LABEL,
            "CFBundleName": "Launchpad Uninstall Helper",
            "CFBundleVersion": helper_version,
            "CFBundleShortVersionString": "1.0",
            "SMAuthorizedClients": [client_req],
        }
        (work / "Info.plist").write_bytes(plistlib.dumps(helper_info))
        launchd_plist = {
            "Label": HELPER_LABEL,
            "MachServices": {HELPER_LABEL: True},
            "UserName": "root",
            "ProgramArguments": [f"/Library/PrivilegedHelperTools/{HELPER_LABEL}"],
            "AssociatedBundleIdentifiers": [app_id],
        }
        (work / "Launchd.plist").write_bytes(plistlib.dumps(launchd_plist))

        slices = []
        for arch in ("arm64", "x86_64"):
            out_slice = work / f"helper-{arch}"
            run(
                "xcrun", "clang",
                "-arch", arch,
                "-mmacosx-version-min=15.0",
                "-O2", "-fobjc-arc", "-Wall", "-Wextra",
                f"-I{work}",
                f"-I{SRC_DIR}",
                str(helper_main),
                "-framework", "Foundation",
                "-framework", "Security",
                "-framework", "CoreFoundation",
                f"-Wl,-sectcreate,__TEXT,__info_plist,{work / 'Info.plist'}",
                f"-Wl,-sectcreate,__TEXT,__launchd_plist,{work / 'Launchd.plist'}",
                "-o", str(out_slice),
            )
            slices.append(str(out_slice))
        run("lipo", "-create", *slices, "-output", str(helper_dest))

    helper_dest.chmod(0o755)
    sign_cmd = [
        "codesign", "--force",
        "--sign", sha1,
        "--identifier", HELPER_LABEL,
        "--timestamp=none",
    ]
    sign_cmd.append(str(helper_dest))
    run(*sign_cmd)
    run("codesign", "--verify", "--strict", "-R", f"={helper_req}", str(helper_dest))

    info.setdefault("SMPrivilegedExecutables", {})[HELPER_LABEL] = helper_req
    info["LPUninstallHelperSourceHash"] = source_hash
    info_path.write_bytes(plistlib.dumps(info))


def remove_embedded_uninstall_helper(app: Path) -> None:
    info_path = app / "Contents" / "Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    changed = False
    if "SMPrivilegedExecutables" in info:
        info.pop("SMPrivilegedExecutables")
        changed = True
    if "LPUninstallHelperSourceHash" in info:
        info.pop("LPUninstallHelperSourceHash")
        changed = True
    if changed:
        info_path.write_bytes(plistlib.dumps(info))

    helper_dest = app / "Contents" / "Library" / "LaunchServices" / HELPER_LABEL
    try:
        helper_dest.unlink()
    except FileNotFoundError:
        pass


def sign_app(app: Path, identity: str = "auto") -> None:
    if not app.is_dir():
        raise SystemExit(f"Expected .app bundle at {app}")
    resolved = resolve_signing_identity(identity)
    if resolved != "-":
        build_and_sign_uninstall_helper(app, resolved)
    else:
        remove_embedded_uninstall_helper(app)
    cmd = ["codesign", "--force", "--sign", resolved]
    if resolved == "-":
        cmd += ["--deep", "-r=" + STABLE_DR]
    cmd.append(str(app))
    run(*cmd)
    if resolved != "-":
        app_id = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())["CFBundleIdentifier"]
        client_req = f'identifier "{app_id}" and certificate leaf = H"{resolved}"'
        run("codesign", "--verify", "--strict", "-R", f"={client_req}", str(app))
    run("codesign", "--verify", "--deep", "--strict", str(app))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="Path to Launchpad.app bundle to sign")
    parser.add_argument(
        "--signing-identity",
        default=os.environ.get("LP_CODESIGN_IDENTITY", "auto"),
        help="Signing identity SHA-1/common name ('auto' uses the local setup-signing receipt, else ad-hoc; '-' is ad-hoc)",
    )
    args = parser.parse_args()
    sign_app(args.app, args.signing_identity)


if __name__ == "__main__":
    main()
