# Changelog

## 0.9.1 (2026-12-30)

- The default filesystem name, as displayed by `mount` and `df`, is `backuppc-fusefs`.
- Added `--no-foreground` and `--no-correct-links`, which `backuppcfs.pl` also accepts.
- Added a warning if the mount options allow all users to read all files.
- Added tables of all options and their defaults to the manual, and documented `allow_root`.

## 0.9.0 (2026-12-29)

Initial release. A complete rewrite of `backuppcfs.pl`; see the
[README](README.md#differences-from-backuppcfspl) for the differences.
