# Precompiled Liquid Glass app icon

These two files are the compiled output of:

`Launchpad/Launchpad/Resources/AppIcon.icon`

They were produced by Xcode's `actool` for the upstream Launchpad Revived 1.0.2 release. The no-Xcode builder copies them into the app bundle so macOS 26/27 renders the layered Liquid Glass icon instead of placing the legacy `.icns` artwork on a gray compatibility plate.

They are intentionally kept outside `Launchpad/Launchpad/Resources`: Xcode automatically compiles that project folder from `AppIcon.icon`, and a second `Assets.car` in the same target would produce duplicate build outputs.

When `AppIcon.icon` changes, regenerate these files with full Xcode using `actool` (or copy the corresponding assets from a release built from that change) before rebuilding with `build-without-xcode.py`.
