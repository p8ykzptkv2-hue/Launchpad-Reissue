#!/usr/bin/env python3
"""Build Launchpad.app using only the macOS Command Line Tools.

This compiles the Objective-C sources with the system clang, assembles the app
bundle from the checked-in resources, then delegates signing and uninstall-helper
embedding to sign-app.py. It does not invoke xcodebuild.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
PROJECT_DIR = REPO_ROOT / "Launchpad"
SOURCE_DIR = PROJECT_DIR / "Launchpad" / "src"
RESOURCE_DIR = PROJECT_DIR / "Launchpad" / "Resources"
INFO_TEMPLATE = PROJECT_DIR / "Info.plist"
ORIGINAL_APP_CONTENTS = (
    REPO_ROOT / "Launchpad" / "Bringup" / "originals" / "Launchpad.app" / "Contents"
)
PRECOMPILED_ICON_DIR = REPO_ROOT / "Launchpad" / "Bringup" / "prebuilt" / "AppIcon"
SIGN_SCRIPT = REPO_ROOT / "Launchpad" / "Bringup" / "scripts" / "sign-app.py"
PROJECT_FILE = PROJECT_DIR / "Launchpad.xcodeproj" / "project.xcproj"
DEFAULT_OUTPUT = Path.home() / "Applications" / "Launchpad.app"

FRAMEWORKS = [
    "Foundation",
    "AppKit",
    "QuartzCore",
    "CoreImage",
    "CoreGraphics",
    "CoreText",
    "CoreServices",
    "ApplicationServices",
    "UniformTypeIdentifiers",
    "ServiceManagement",
    "Carbon",
    "Security",
    "ImageIO",
    "CoreFoundation",
]

# Match the warning suppressions in Launchpad.xcodeproj. These are inherited
# from the reconstructed Dock sources and are not worth rewriting for a local
# build.
WARNING_FLAGS = [
    "-Wno-deprecated-declarations",
    "-Wno-objc-protocol-method-implementation",
    "-Wno-incompatible-pointer-types",
    "-Wno-incomplete-implementation",
    "-Wno-arc-performSelector-leaks",
    "-Wno-unused-variable",
    "-Wno-unused-function",
    "-Wno-shorten-64-to-32",
    "-Wno-implicit-int-conversion",
    "-Wno-float-conversion",
    "-Wno-sign-conversion",
    "-Wno-undeclared-selector",
    "-Wno-strict-prototypes",
    "-Wno-unguarded-availability",
    "-Wno-unguarded-availability-new",
]


def run_capture(*cmd: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, capture_output=True, text=True)


def xcrun(*args: str) -> str:
    proc = run_capture("xcrun", *args)
    if proc.returncode != 0:
        raise SystemExit(
            "Command Line Tools are missing or incomplete. Install them with:\n"
            "  xcode-select --install\n"
            f"xcrun {' '.join(args)} failed:\n{proc.stderr.strip()}"
        )
    return proc.stdout.strip()


def project_setting(pattern: str, fallback: str) -> str:
    text = PROJECT_FILE.read_text(encoding="utf-8")
    match = re.search(pattern, text)
    return match.group(1) if match else fallback


def substitute_build_settings(value):
    if isinstance(value, str):
        for key, replacement in BUILD_SETTINGS.items():
            value = value.replace(f"$({key})", replacement)
        return value
    if isinstance(value, list):
        return [substitute_build_settings(item) for item in value]
    if isinstance(value, dict):
        return {key: substitute_build_settings(item) for key, item in value.items()}
    return value


def compile_objects(build_dir: Path, arch: str, sdk: str) -> list[Path]:
    build_dir.mkdir(parents=True, exist_ok=True)
    sources = sorted(SOURCE_DIR.glob("*.m"))
    if not sources:
        raise SystemExit(f"No Objective-C sources found in {SOURCE_DIR}")

    common = [
        "xcrun", "clang",
        "-arch", arch,
        "-mmacosx-version-min=15.0",
        "-Os",
        "-fobjc-arc",
        "-fblocks",
        "-DNDEBUG",
        f"-I{SOURCE_DIR}",
        "-isysroot", sdk,
        *WARNING_FLAGS,
    ]

    def compile_one(source: Path) -> tuple[Path, int, str]:
        obj = build_dir / f"{source.stem}.o"
        proc = subprocess.run(
            [*common, "-c", str(source), "-o", str(obj)],
            capture_output=True,
            text=True,
        )
        return source, proc.returncode, proc.stderr

    workers = max(1, min(os.cpu_count() or 4, 8))
    failures = []
    completed = 0
    started = time.time()
    print(f"Compiling {len(sources)} source files with {workers} workers...")
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as executor:
        for source, returncode, stderr in executor.map(compile_one, sources):
            completed += 1
            if returncode != 0:
                failures.append((source, stderr))
            elif completed % 20 == 0 or completed == len(sources):
                print(f"  {completed}/{len(sources)} compiled")

    if failures:
        for source, stderr in failures[:8]:
            print(f"\n--- {source.name} ---\n{stderr.strip()}", file=sys.stderr)
        raise SystemExit(f"{len(failures)} source file(s) failed to compile")

    print(f"Compilation finished in {time.time() - started:.1f}s")
    return [build_dir / f"{source.stem}.o" for source in sources]


def assemble_bundle(app: Path, objects: list[Path], arch: str, sdk: str) -> str:
    if app.exists():
        shutil.rmtree(app)

    contents = app / "Contents"
    macos_dir = contents / "MacOS"
    resources_dir = contents / "Resources"
    macos_dir.mkdir(parents=True)
    resources_dir.mkdir(parents=True)

    executable = macos_dir / "Launchpad"
    link_cmd = [
        "xcrun", "clang",
        "-arch", arch,
        "-mmacosx-version-min=15.0",
        "-Os",
        "-isysroot", sdk,
        "-Wl,-rpath,@executable_path/../Frameworks",
        *[str(obj) for obj in objects],
        *[item for framework in FRAMEWORKS for item in ("-framework", framework)],
        "-lsqlite3",
        "-o", str(executable),
    ]
    proc = run_capture(*link_cmd)
    if proc.returncode != 0:
        print(proc.stderr.strip(), file=sys.stderr)
        raise SystemExit("Linking failed")
    executable.chmod(0o755)

    shutil.copytree(
        RESOURCE_DIR,
        resources_dir,
        dirs_exist_ok=True,
        ignore=shutil.ignore_patterns("AppIcon.icon"),
    )

    # AppIcon.icon requires Xcode's actool. Prefer the checked-in compiled
    # output so macOS 26/27 uses the layered Liquid Glass icon instead of
    # placing the legacy .icns on a gray compatibility plate.
    compiled_car = PRECOMPILED_ICON_DIR / "Assets.car"
    compiled_icns = PRECOMPILED_ICON_DIR / "AppIcon.icns"
    if compiled_car.is_file() and compiled_icns.is_file():
        shutil.copy2(compiled_car, resources_dir / "Assets.car")
        shutil.copy2(compiled_icns, resources_dir / "AppIcon.icns")
        icon_mode = "compiled Liquid Glass"
    else:
        for name in ("AppIcon.icns", "Assets.car"):
            source = ORIGINAL_APP_CONTENTS / "Resources" / name
            if source.is_file():
                shutil.copy2(source, resources_dir / name)
        icon_mode = "legacy fallback"
    pkg_info = ORIGINAL_APP_CONTENTS / "PkgInfo"
    if pkg_info.is_file():
        shutil.copy2(pkg_info, contents / "PkgInfo")

    info = plistlib.loads(INFO_TEMPLATE.read_bytes())
    info = substitute_build_settings(info)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    return icon_mode


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--signing-identity",
        default=os.environ.get("LP_CODESIGN_IDENTITY", "auto"),
        help="Signing identity SHA-1/common name ('auto' uses the local setup-signing receipt, else ad-hoc; '-' is ad-hoc)",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help=f"Destination Launchpad.app bundle (default: {DEFAULT_OUTPUT})",
    )
    args = parser.parse_args()

    global BUILD_SETTINGS
    BUILD_SETTINGS = {
        "EXECUTABLE_NAME": "Launchpad",
        "PRODUCT_BUNDLE_IDENTIFIER": project_setting(
            r'"PRODUCT_BUNDLE_IDENTIFIER":\s*"([^"]+)"', "com.mac.launchpad"
        ),
        "MARKETING_VERSION": project_setting(
            r'"MARKETING_VERSION":\s*"([^"]+)"', "1.0.1"
        ),
        "CURRENT_PROJECT_VERSION": project_setting(
            r'"CURRENT_PROJECT_VERSION":\s*"([^"]+)"', "3"
        ),
        "MACOSX_DEPLOYMENT_TARGET": project_setting(
            r'"MACOSX_DEPLOYMENT_TARGET":\s*"([^"]+)"', "15.0"
        ),
    }

    xcrun("--find", "clang")
    sdk = xcrun("--show-sdk-path")
    arch = platform.machine()
    if arch not in ("arm64", "x86_64"):
        raise SystemExit(f"Unsupported build architecture: {arch}")

    with tempfile.TemporaryDirectory(prefix="lp-no-xcode-") as tmp:
        tmp_path = Path(tmp)
        objects = compile_objects(tmp_path / "objects", arch, sdk)
        staged_app = tmp_path / "Launchpad.app"
        icon_mode = assemble_bundle(staged_app, objects, arch, sdk)

        # Build output lives in /tmp so Finder/File Provider metadata is not
        # reattached while codesign is sealing the bundle. The signed result is
        # then copied into the workspace without extended attributes.
        xattr_proc = run_capture("xattr", "-cr", str(staged_app))
        if xattr_proc.returncode != 0:
            print(xattr_proc.stderr.strip(), file=sys.stderr)
            raise SystemExit("Failed to clear extended attributes before signing")

        sign_proc = subprocess.run(
            [
                sys.executable,
                str(SIGN_SCRIPT),
                str(staged_app),
                "--signing-identity",
                args.signing_identity,
            ]
        )
        if sign_proc.returncode != 0:
            raise SystemExit("Signing failed")

        output_app = args.output.expanduser().absolute()
        output_app.parent.mkdir(parents=True, exist_ok=True)
        if output_app.exists():
            shutil.rmtree(output_app)
        copy_proc = run_capture(
            "ditto", "--noextattr", "--noacl", str(staged_app), str(output_app)
        )
        if copy_proc.returncode != 0:
            print(copy_proc.stderr.strip(), file=sys.stderr)
            raise SystemExit(
                f"Failed to copy the signed app to {output_app}. "
                "Choose another location with --output if this directory is not writable."
            )

    verify_proc = run_capture("codesign", "--verify", "--deep", "--strict", str(output_app))
    if verify_proc.returncode != 0:
        print(verify_proc.stderr.strip(), file=sys.stderr)
        raise SystemExit("Signature verification failed after copying the app")

    print(f"\nBuilt: {output_app}")
    if args.signing_identity == "-" or "Signature=adhoc" in run_capture(
        "codesign", "-dv", "--verbose=2", str(output_app)
    ).stderr:
        print("Signed: ad-hoc (uninstall helper and permission persistence are disabled)")
    else:
        print("Signed: keychain identity (uninstall helper embedded)")
    print(f"Icon: {icon_mode}")

    old_app = Path("/Applications/Launchpad.app")
    if old_app.exists() and old_app.resolve() != output_app.resolve():
        print(
            f"\nWarning: an older copy exists at {old_app}. "
            "Quit Launchpad and remove/replace it so macOS does not run the old build by mistake."
        )
    print(f"Open the containing folder and drag Launchpad.app into /Applications if you prefer:")
    print(f"  open '{output_app.parent}'")


if __name__ == "__main__":
    main()
