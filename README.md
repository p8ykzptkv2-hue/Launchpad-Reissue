# Launchpad Revived

![Screenshot of Launchpad Revived](Launchpad/Screenshots/Launchpad.png)

<p align="center">
  <a href="https://github.com/nfzerox/LaunchpadRevived/releases/latest/download/Launchpad.zip"><img width="250" src="Launchpad/Screenshots/download.svg" alt="Download Launchpad Revived"></a>
</p>

Bring back the familiar Launchpad experience in a standalone Mac app, built with agentic coding through static recompilation of the original macOS Launchpad implementation.

Launchpad Revived preserves authentic animations, folders, instant search, drag and drop, app uninstallation, five-finger trackpad pinch, the F4 key, and Hot Corners without disabling System Integrity Protection or modifying the system Dock.

Launchpad Revived is a community project and not affiliated with Apple. Contributions are welcome! [Join our Discord server for discussions](https://discord.gg/sSZjc9rWem).

## Frequently Asked Questions

### How do I enable the five-finger trackpad gesture or F4 key?

Right click the Launchpad icon in the menu bar and choose Settings, then turn on Five-finger pinch on trackpad or System F4 key.

### How do I open Settings if I hid the menu bar icon?

Open Launchpad and press ⌘, (Command-Comma) to bring up the Settings window.

### How do I customize the window corner radius on macOS?
To customize the window corner radius on macOS Golden Gate or macOS Tahoe, open Terminal and run the following command. This works even if System Integrity Protection is enabled.

```
defaults write -g NSConvolutionOverride1 -float 9
```

You can replace `9` with the corner radius you'd like to use. `4` matches macOS Catalina, `9` matches macOS Sequoia, `15` matches macOS Golden Gate, `0.1` makes windows square.

On macOS Tahoe, you can also customize the sidebar glass platter corner radius, or use edge-to-edge sidebar (see next section):

```
defaults write -g NSSplitViewItemGlassMinimumCornerRadius -float 6
```

To reset, open Terminal and run the following command.

```
defaults delete -g NSConvolutionOverride1
defaults delete -g NSSplitViewItemGlassMinimumCornerRadius
```

### How do I enable edge-to-edge sidebar on macOS Tahoe?
To use edge-to-edge sidebar on macOS Tahoe, open Terminal and run the following command. This works even if System Integrity Protection is enabled.

```
defaults write -g NSSplitViewItemSidebarDefaultsToFloatingAppearance -bool false
```

To reset, open Terminal and run the following command.

```
defaults delete -g NSSplitViewItemSidebarDefaultsToFloatingAppearance
```

## Building and signing from source

You can build with full Xcode or with only the Xcode Command Line Tools. Signing keys are never stored in this repository.

### Building without Xcode

If you only want a local copy for yourself, the Command Line Tools are enough:

1. Install the Command Line Tools once: `xcode-select --install`. You do **not** need to install the full Xcode app.
2. Create a local signing identity: `python3 Launchpad/Bringup/scripts/setup-signing.py`.
3. Build the app: `python3 Launchpad/Bringup/scripts/build-without-xcode.py`.
4. The signed app is written to `~/Applications/Launchpad.app`. Remove any older copy from `/Applications`, then open the new copy once.

The no-Xcode builder compiles all Objective-C sources with the system `clang`, assembles the app bundle, embeds the uninstall helper, and signs with the local keychain identity. Pass `--output /path/to/Launchpad.app` to build somewhere else. Because compiling `AppIcon.icon` requires `actool` from full Xcode, the no-Xcode builder copies the precompiled Liquid Glass icon from `Launchpad/Bringup/prebuilt/AppIcon` instead of using the legacy icon. This prevents macOS 26/27 from placing the icon on a gray compatibility plate.

### Building with Xcode

- Local builds default to ad-hoc signing. To keep Accessibility permissions and uninstall-helper trust stable across rebuilds, run `python3 Launchpad/Bringup/scripts/setup-signing.py` once. It creates a development certificate in your login keychain and an ignored receipt under `Launchpad/Bringup/signing`; later builds use that local identity automatically.
- To use another identity, set `LP_CODESIGN_IDENTITY` to its certificate SHA-1 or keychain common name, or pass `--signing-identity` to `package-release.py` / `sign-app.py`.
- Official releases are built by `.github/workflows/release.yml` only from `main` or a version tag. The workflow requires the secrets `SIGNING_CERT_P12`, `SIGNING_CERT_PASSWORD`, and `SIGNING_IDENTITY`, and refuses to publish an ad-hoc build. Configure the `release` GitHub environment with required reviewers and protect `main` with branch protection before enabling releases.
- Branch and pull-request builds use `.github/workflows/build.yml`. They are ad-hoc signed, have read-only repository permissions, and never receive signing secrets.
