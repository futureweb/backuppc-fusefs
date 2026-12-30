# backuppc-fusefs

Mount [BackupPC](https://github.com/backuppc/backuppc) backups as a read-only filesystem.

`backuppc-fusefs.pl` makes all backups of a BackupPC server available as ordinary directories, so
that they can be searched, compared and restored with standard tools such as `ls`, `find`, `du`,
`diff`, `cp`, `tar` and `rsync`. Files are presented uncompressed, with their original names,
ownership, permissions, modification times, symlinks, extended attributes and ACLs. Every backup
appears as a complete directory tree, including incremental backups.

**Status:** beta. Please report problems through the issue tracker. The program never modifies
the backups.

## Features

- **File history:** `/versions` lists every distinct version of each file, including files that
  have since been deleted.
- **Direct access to the latest completed backup** of every host through `/latest`.
- **Fast directory traversal** with `find` and `du`.
- **Automatic updates:** new hosts and backups appear within seconds, without remounting.
- **Checksums without reading the files:** `user.backuppc.md5` contains the MD5 checksum of each
  file, for example to compare a system with its backup.
- **Access to a copy of the BackupPC data** or the data of another server.
- **A single Perl script** without configuration files.

## Mount layout

```
MOUNTPOINT
|-- all
|   `-- HOST
|       |-- 0                                  oldest backup
|       |-- ...
|       |-- 2468                               latest backup
|       |-- 2026-12-29T12:00:00 -> 2468        backups by start time
|       |-- ...
|       |-- oldest -> 0
|       `-- latest -> 2468
|-- latest
|   `-- HOST -> ../all/HOST/2468               latest completed backup of each host
|-- oldest
|   `-- HOST -> ../all/HOST/0                  oldest completed backup of each host
`-- versions
    `-- HOST
        `-- etc
            `-- fstab                          distinct versions of /etc/fstab
                |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
                `-- 2025-05-27T16:48:39 -> ../../../../all/HOST/1817/etc/fstab
```

## Requirements

- BackupPC 4 and its Perl libraries. Backups created by BackupPC 3 are supported.
- FUSE 2 and the Perl module `Fuse`: package `libfuse-perl` on Debian and Ubuntu, `perl-Fuse` on
  Fedora.
- A 64-bit version of Perl.
- Read access to the BackupPC configuration and data, for example as user `backuppc` or as a
  member of its group.

## Installation

```
sudo install -m 755 backuppc-fusefs.pl /usr/local/bin/
```

## Usage

```
backuppc-fusefs.pl /mnt/backups                          # mount
ls /mnt/backups/latest/myhost/etc                        # browse the latest backup
ls -l /mnt/backups/versions/myhost/etc/fstab             # list all versions of a file
grep -l word /mnt/backups/versions/myhost/etc/fstab/*    # find the versions that contain a word
cp -a /mnt/backups/latest/myhost/home/user/project /tmp  # restore a directory
fusermount -u /mnt/backups                               # unmount
```

Further options:

```
backuppc-fusefs.pl --hosts 'web*,mail' /mnt/backups      # include only some hosts
backuppc-fusefs.pl --topdir /media/disk/backuppc --config-dir /media/disk/etc /mnt/backups
getfattr -n user.backuppc.md5 /mnt/backups/latest/myhost/etc/fstab
```

By default, only the user who mounts the filesystem can access it. This excludes root. To give
access to others:

| Access | Options |
|---|---|
| Current user | (none) |
| Current user and root | `-o allow_root` |
| Current user, root and group `backuppc` | `-G backuppc -m 750 -o allow_other` |
| All users | `-o allow_other` |

File permissions still apply. Unless the program is run by root, `allow_root` and `allow_other`
require `user_allow_other` in `/etc/fuse.conf`.

`backuppc-fusefs.pl --help` summarises the options, and `backuppc-fusefs.pl --man` displays the
complete manual.

## Differences from backuppcfs.pl

This is a complete rewrite of `backuppcfs.pl`. Hosts are now located in `MOUNTPOINT/all` instead of
`MOUNTPOINT`.

Elapsed time in seconds for a directory tree of 161,434 files and directories:

| Operation | backuppcfs.pl | backuppc-fusefs.pl |
|---|---:|---:|
| `find -name` | 12.8 | 2.9 |
| `find -printf %s`, first run | 13.7 | 6.1 |
| `find -printf %s`, second run | 19.4 | 3.3 |
| `du` | 14.2 | 5.9 |

New hosts and backups appear within seconds, without remounting. In `backuppcfs.pl`, they can take
up to 22 and 11 hours, respectively.

The comments at the top of the script list all differences.

## Tests

```
prove tests/
```

The tests generate their own sample backups. They require the BackupPC libraries, but neither a
mount nor access to existing backups.

## Credits

This is a brand new implementation, but the idea and many of the features come from the developers
of the original `backuppc-fuse.pl` and its successor `backuppcfs.pl`: Stephen Day, Pieter Wuille,
Craig Barratt, Orion Poplawski and Paul Fox. Craig Barratt is also the author of BackupPC.

## License

Copyright (C) 2026 Jeffrey J. Kosowsky

GNU General Public License, version 3 or later. See [LICENSE](LICENSE).
