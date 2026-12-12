# BetterCmdTab Swipe

The `four-finger-swipe-down` branch of `intro-950/Test-BetterCmdTab`
contains the source for this fork's reversible trackpad patch. Swift sources
and tests live in `BetterCmdTab/` and `BetterCmdTabTests/`.

## GitHub builds

A push to the branch starts **BetterCmdTab Swipe Test** on an Apple silicon
macOS runner. The workflow pins the official BetterCmdTab 26.8 archive and
verifies its checksum and signature. Swift dependencies use the revisions in
`BetterCmdTab.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
The runner tests the gestures and the install-and-undo cycle before it
uploads `BetterCmdTab-Swipe-Patch.zip` as a workflow artifact.

Ready-to-install archives are attached to the fork's Releases. They contain
`Инсталлятор.command`, `Деинсталлятор.command`, and `Readme.txt`. The current
patch targets the upstream 26.8 build `20261129211504` for Apple silicon.

## Reproduce the build on macOS

Use the official app extracted from the ZIP pinned in the workflow. From
the repository root, run:

```sh
python3 -B scripts/swipe-patch/build.py \
  --official-app /path/to/BetterCmdTab.app \
  --output /path/to/BetterCmdTab-Swipe-Patch.zip
```

The script uses temporary copies. It leaves the original app in place and
does its installation and rollback checks on an isolated copy. The final
installer applies the patch offline. A physical trackpad is needed to
verify gesture interaction with Mission Control and macOS permissions.
