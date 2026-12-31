# Changelog

## 0.9.2 (2026-12-30)

- Added `--topdir` and `--config-dir`, which give access to a copy of the BackupPC data or to the
  data of another server.
- Added `--hosts` and `--exclude-hosts`, which select the hosts to include.
- Added the extended attribute `user.backuppc.md5`, which contains the checksum of a file as stored
  by BackupPC. It is omitted from the list of attributes, so that it is not added to restored files.
- Fixed outdated file contents after BackupPC replaces a backup under the same number.
- A directory whose list of files cannot be read, and a file whose contents were not stored, result
  in an I/O error instead of appearing empty. A directory without a list that contains
  subdirectories on disk is reported in the log.
- A host whose list of backups cannot be read results in an error such as "Permission denied", and
  a message in the log, instead of appearing to have no backups.
- Empty `attrib` files of earlier versions of BackupPC are no longer renamed to `attrib_0`, which
  occurred if the program was run with write access to the backups.
- Default mount options such as `attr_timeout` can be disabled with the prefix `no_`.
- `allow_root` in combination with `allow_other` is rejected with a clear message.
- Backups of a host with the same local start time have distinct names.
- Repeated errors are logged again after 10 minutes.
- Hardlinked files have inode numbers based on a longer hash, and the process retains its umask.
- Documented how to search all versions of a file with `grep`.

## 0.9.1 (2026-12-30)

- The default filesystem name, as displayed by `mount` and `df`, is `backuppc-fusefs`.
- Added `--no-foreground` and `--no-correct-links`, which `backuppcfs.pl` also accepts.
- Added a warning if the mount options allow all users to read all files.
- A backup whose list of shares is missing results in an I/O error instead of appearing empty.
- Added tables of all options and their defaults to the manual, and documented `allow_root`.

## 0.9.0 (2026-12-29)

Initial release. A complete rewrite of `backuppcfs.pl`; see the
[README](README.md#differences-from-backuppcfspl) for the differences.
