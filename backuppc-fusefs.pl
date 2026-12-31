#!/usr/bin/perl

# backuppc-fusefs.pl - mount BackupPC backups as a read-only filesystem
#
# Version 0.9.4
# Copyright (C) 2026  Jeffrey J. Kosowsky
#
#------------------------------------------------------------------------------------------
# CREDITS
#
# This is a brand new implementation, but the idea and many of the features come from others,
# who developed and maintained the original backuppc-fuse.pl and its successor backuppcfs.pl:
#
#   Stephen Day       2009   The original backuppc-fuse.pl program
#   Pieter Wuille     2009   backuppcfs.pl: cached directory tree, merged view of incremental
#                            backups, shares inside shares, hardlinks, device files, and links
#                            to the latest and oldest backup
#   Craig Barratt     2017   Support for BackupPC 4 and extended attributes
#   Orion Poplawski   2026   ACLs of tar and rsync backups and faster caching
#   Paul Fox          2026   Always read-only and support for both Debian and Fedora
#
# Craig Barratt is also the author of BackupPC, whose libraries this program uses.
#
# Other contributors to backuppc-fusefs.pl:
#
#   Andreas Schnederle-Wagner   2026   Review and fixes
#
#------------------------------------------------------------------------------------------
# DIFFERENCES FROM BACKUPPCFS.PL
#
# Compared to backuppcfs.pl, this is a complete rewrite, with the following benefits and new
# functionality.
#
# Performance
#
#   Elapsed time in seconds for a directory tree of about 161,000 files and directories in a
#   full backup, unless stated otherwise (version 0.9.3, median of three runs, new mount for
#   each run):
#
#     Operation                            backuppcfs.pl   backuppc-fusefs.pl
#     ----------------------------------   -------------   ------------------
#     find -name                                    13.0                  3.7
#     find -printf %s, first run                    13.7                  6.7
#     find -printf %s, second run                   13.6                  3.9
#     find -printf %s, incremental                  14.5                  6.6
#     du                                            13.0                  6.1
#
# Features
#
#   - File history: /versions lists every distinct version of each file, including files that
#     have since been deleted. /versions-metadata lists every change of its owner, permissions,
#     ACLs and other extended attributes.
#   - New hosts and backups appear within seconds, without remounting. In backuppcfs.pl, they
#     can take up to 22 and 11 hours, respectively.
#   - Selective restores with rsync, including a preview, exclusion of files and retention of
#     replaced files.
#   - Direct access to the latest and oldest completed backup of every host through /latest and
#     /oldest. Partial backups and backups in progress are skipped.
#   - ISO 8601 names for backups, without spaces (2026-12-29T12:00:00).
#   - Host directories carry the date of the latest completed backup.
#   - Support for numeric user and group IDs in the ACLs of tar backups.
#   - MD5 checksum of every file as an extended attribute, without reading the file.
#   - Access to a copy of the BackupPC data, and selection of hosts.
#   - Integrated manual (--man).
#
# Reliability
#
#   - Existing backups remain complete when BackupPC adds or removes a backup while the
#     filesystem is mounted.
#   - An internal error is confined to the operation in which it occurs.
#   - The filesystem is unmounted when the program is terminated by a signal.
#   - Mount failures are reported to the caller, and run-time errors are logged to syslog.
#   - Read errors, incomplete files and damaged directories are returned to applications as EIO, and
#     directories that BackupPC is currently changing as EBUSY.
#   - Stored attributes are verified before use, as damaged ones can crash the BackupPC libraries.
#   - The pool is never modified, not even if the program has write access to it.
#   - Hardlinked files share an inode number, as du, tar and rsync require.
#
# Mount layout
#
#   MOUNTPOINT
#   |-- all
#   |   `-- HOST                                   (backuppcfs.pl: MOUNTPOINT/HOST)
#   |       |-- 0                                  oldest backup
#   |       |-- ...
#   |       |-- 2467
#   |       |-- 2468                               latest backup
#   |       |-- 2021-01-03T10:11:14 -> 0           backups by start time
#   |       |-- ...
#   |       |-- 2026-12-28T12:00:00 -> 2467
#   |       |-- 2026-12-29T12:00:00 -> 2468
#   |       |-- oldest -> 0
#   |       `-- latest -> 2468
#   |-- latest
#   |   `-- HOST -> ../all/HOST/2468               latest completed backup of each host
#   |-- oldest
#   |   `-- HOST -> ../all/HOST/0                  oldest completed backup of each host
#   |-- versions
#   |   `-- HOST
#   |       `-- etc
#   |           `-- fstab                          distinct versions of /etc/fstab
#   |               |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
#   |               |-- 2021-04-20T11:00:01 -> ../../../../all/HOST/112/etc/fstab
#   |               `-- 2025-05-27T16:48:39 -> ../../../../all/HOST/1817/etc/fstab
#   `-- versions-metadata                          the same for changes of permissions etc.
#
# Command line options
#
#   Added:
#     --topdir          Use the BackupPC data in another directory.
#     --config-dir      Use the BackupPC configuration in another directory.
#     --hosts           Include only the specified hosts.
#     --exclude-hosts   Exclude the specified hosts.
#     --man             Display the complete manual.
#     -V, --version     Display the program version.
#
#   Changed:
#     -c, --cache       The default cache size is 131072 nodes instead of 16384.
#     -m, --mode        The mode is interpreted as octal, with or without a leading zero.
#     -o fsname=NAME    The default filesystem name is backuppc-fusefs.
#     -o no_OPTION      Default mount options, such as default_permissions, can be disabled.
#
#------------------------------------------------------------------------------------------
# CHANGELOG
#
#   0.9.4   2026-12-30   Renamed /versions-attributes to /versions-metadata. Added the mount
#                        option nofail, and documented mounting by means of /etc/fstab. The
#                        filesystem is also unmounted on systems without fusermount when the
#                        program is terminated. The IDs of users and groups in the ACLs of
#                        tar backups are looked up only once.
#
#   0.9.3   2026-12-30   Added /versions-attributes, which lists the changes of the owner,
#                        permissions and extended attributes of each file. Damaged or
#                        incomplete files, attributes and hardlinks, and unreadable
#                        directories result in an error instead of appearing shorter, empty
#                        or different. Damaged attributes no longer crash the program. The
#                        pool is never modified. Copies made while a backup starts are
#                        complete. Incremental backups are read directly, which is faster.
#                        Searching the versions of all files in a large directory takes
#                        seconds instead of minutes. Backups in progress are updated every 10
#                        seconds. Files that change during a backup are read up to their
#                        current size. Shares have their stored permissions, which also apply
#                        in /versions. Corrected the mask of ACLs. The number of open files
#                        is limited. Shares with the same location, such as "home" and
#                        "/home", are all displayed. A change of the permissions of a list of
#                        backups is detected. Documented how to restore files with rsync, and
#                        added a troubleshooting section.
#   0.9.2   2026-12-30   Added --topdir, --config-dir, --hosts and --exclude-hosts. Added the
#                        extended attribute user.backuppc.md5. Fixed outdated file contents
#                        after a backup is replaced. Damaged directories and files without
#                        stored contents result in an error instead of appearing empty. Empty
#                        attrib files are no longer renamed. Default mount options such as
#                        attr_timeout can be disabled with no_. Repeated errors are logged
#                        again after 10 minutes. Backups with the same start time have distinct
#                        names. A host whose list of backups cannot be read results in an
#                        error instead of appearing to have no backups. Documented how to
#                        search all versions of a file with grep.
#   0.9.1   2026-12-30   The default filesystem name is backuppc-fusefs. Added --no-foreground
#                        and --no-correct-links. Added a warning if all users can read all
#                        files. Added tables of all options to the manual. A backup whose list
#                        of shares is missing results in an error instead of appearing empty.
#   0.9.0   2026-12-29   Initial release.
#
#------------------------------------------------------------------------------------------
# LICENSE
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.

=head1 NAME

backuppc-fusefs.pl - mount BackupPC backups as a read-only filesystem

=head1 SYNOPSIS

B<backuppc-fusefs.pl> [I<options>] I<mountpoint>

B<fusermount -u> I<mountpoint>

=head1 DESCRIPTION

B<backuppc-fusefs.pl> makes all backups of a BackupPC server available as a filesystem, so that
they can be searched, compared and restored with standard tools such as ls(1), find(1), du(1),
diff(1), cp(1), tar(1) and rsync(1).

Files are presented uncompressed, with their original names, ownership, permissions,
modification times, symlinks, extended attributes and ACLs. Every backup appears as a complete
directory tree, including backups that BackupPC stores as differences from another backup.

The filesystem is always mounted read-only, and the program never modifies the backups.

=head2 Filesystem layout

  MOUNTPOINT
  |-- all
  |   `-- HOST
  |       |-- 0                                  oldest backup
  |       |-- ...
  |       |-- 2467
  |       |-- 2468                               latest backup
  |       |-- 2021-01-03T10:11:14 -> 0           backups by start time
  |       |-- ...
  |       |-- 2026-12-28T12:00:00 -> 2467
  |       |-- 2026-12-29T12:00:00 -> 2468
  |       |-- oldest -> 0
  |       `-- latest -> 2468
  |-- latest
  |   `-- HOST -> ../all/HOST/2468               latest completed backup of each host
  |-- oldest
  |   `-- HOST -> ../all/HOST/0                  oldest completed backup of each host
  |-- versions
  |   `-- HOST
  |       `-- etc
  |           `-- fstab                          distinct versions of /etc/fstab
  |               |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
  |               |-- 2021-04-20T11:00:01 -> ../../../../all/HOST/112/etc/fstab
  |               `-- 2025-05-27T16:48:39 -> ../../../../all/HOST/1817/etc/fstab
  `-- versions-metadata
      `-- HOST
          `-- etc
              `-- fstab                          changes of the metadata of /etc/fstab
                  |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
                  `-- 2024-08-15T12:00:03 -> ../../../../all/HOST/1530/etc/fstab

F</versions> and F</versions-metadata> are described in L</FILE VERSIONS>. Backup times are
local times in ISO 8601 format. If several backups of a host have the same local start time,
for example at the end of daylight saving time, an underscore is appended to the names of the
later ones.

Each share is located at the path that corresponds to its name. For example, the shares C</> and
C</boot/firmware> together reproduce the filesystem of the host, whereas a share named C<home>
appears as the directory F<home>. If a file already exists at the location of a share, an
underscore is appended to the name of the share.

If a directory exists in several shares, for example in shares named C<home> and C</home>, it
contains the files of all of them and has the attributes of the first. An underscore is appended to
the names of files that already exist in a preceding share.

The symlinks named F<latest> and F<oldest>, and those in F</latest> and F</oldest>, refer to
completed backups only. Partial backups and backups in progress are skipped, because files can be
missing from them. They remain accessible by number and date. A host without a completed backup
does not have these symlinks.

The modification time of a host directory is the time of its latest completed backup, and that of
a backup directory is the time at which the backup started.

The filesystem can remain mounted while BackupPC is running. New hosts and backups appear within
seconds, without remounting, and the symlinks to the latest and oldest backup are updated.

If BackupPC replaces a backup under the same number, which can occur with partial backups, files
have their new contents when they are next opened. The kernel can report the previous size,
permissions and modification time of a file for up to 5 minutes; see B<attr_timeout>.

=head1 FILE VERSIONS

The directory F</versions> provides the history of each file. Every file is represented by a
directory that contains one symlink for each distinct version:

  $ ls -l /mnt/backups/versions/myhost/etc/fstab
  2026-03-01T12:00:09 -> ../../../../all/myhost/2170/etc/fstab
  2026-11-02T12:00:11 -> ../../../../all/myhost/2411/etc/fstab

A symlink is named after the first backup that contains the version, and has the modification
time of the file. In this example, the file did not change between the backups of March 1 and
November 2. Versions can be used like any other file:

  $ cd /mnt/backups/versions/myhost/etc/fstab
  $ diff 2026-03-01* 2026-11-02*
  $ cp 2026-03-01* /tmp/fstab.old

Searching all versions of a file shows when a line was added or removed. The option B<-l> of
L<grep(1)> lists the versions that contain the line, and B<-L> those that do not:

  $ cd /mnt/backups/versions/myhost/etc
  $ grep -l '^iperf3:' passwd/*
  passwd/2025-04-10T12:00:01
  passwd/2025-05-27T16:48:39
  $ grep -L '^iperf3:' passwd/*
  passwd/2024-02-21T01:00:02

In this example, the line was added between the backup of April 10, 2025 and the backup preceding
it. The following command searches all versions of all files in two directories, including deleted
files:

  $ grep -Rls 'iperf3' default init.d

The option B<-R> is required, because B<-r> ignores symlinks and therefore finds nothing. The
option B<-s> suppresses error messages about symlinks whose target does not exist. An absolute
symlink in a backup, such as F</etc/localtime>, refers to the system on which the backups are
mounted, and B<grep -R> searches that file instead. The option B<--correct-links> prevents this.

A directory lists all names that occur in any backup, including those of deleted files. It is
accessible only to users who have access to the corresponding directory in every backup.

The following rules apply:

=over 4

=item *

Versions are distinguished by content only. Changes of ownership, permissions or modification
time alone do not result in a new version. See L</Changes of metadata>.

=item *

Contents are compared by means of the checksums stored by BackupPC. Files in BackupPC 3 backups
that have no checksum are considered identical if their size and modification time are equal.

=item *

A file that is deleted and later restored with the same contents is listed once.

=item *

Partial backups are included. Backups in progress are ignored.

=back

Listing a directory below F</versions> requires reading that directory in every backup of the
host. The first access can therefore take several seconds, during which other requests are
delayed. Limit a recursive search to the directories of interest, as a search of an entire host
can take very long.

=head2 Changes of metadata

The directory F</versions-metadata> has the same structure as F</versions>, but lists the changes
of the owner, group, permissions, ACLs and other extended attributes of each file. The option B<-L>
of L<ls(1)> displays the attributes of the files instead of those of the symlinks:

  $ ls -lL /mnt/backups/versions-metadata/myhost/etc/ssh/sshd_config
  -rw-r--r-- 1 root root 3264 Mar  1  2025 2025-04-10T12:00:01
  -rw------- 1 root root 3264 Mar  1  2025 2026-11-02T12:00:11

In this example, the permissions were changed between the backup of November 2, 2026 and the backup
preceding it. L<getfacl(1)> and L<getfattr(1)> display ACLs and other extended attributes.

The rules above apply accordingly, with the following differences:

=over 4

=item *

Changes of the contents or modification time alone do not result in a new version.

=item *

A change of the type, for example the replacement of a file by a symlink, results in a new version.
The option B<-L> then displays the target of the symlink. Use C<ls -l> in the backup to which the
version refers.

=item *

Changes of directories are included. The symlinks to the versions of a directory are located next to
the names that it contains. The option B<-d> of L<ls(1)> displays the directories themselves:

  $ ls -dlL /mnt/backups/versions-metadata/myhost/etc/ssh/20*

=item *

The first backup after an upgrade from BackupPC 3, or after a change of the transfer settings, can
appear as a change, because additional attributes are stored from then on.

=back

=head1 RESTORING FILES

Any tool that copies files can restore them from the mounted backups. L<rsync(1)> is particularly
suitable: all of its options are available to select exactly what is restored, where and how,
independently of the restore function and the transfer settings of BackupPC. For example, it can
display the changes in advance, restore only files that differ, leave out files and retain the
files that it replaces.

Display what would be restored, without changing anything (B<-n>):

  rsync -aHAXn --itemize-changes /mnt/backups/latest/myhost/etc/ /etc/

Restore a directory except for some files, and retain the replaced files under another name:

  rsync -aHAX --exclude='*.log' --backup --suffix=.before-restore \
      /mnt/backups/latest/myhost/home/user/project/ /home/user/project/

Restore only files that are missing, from the backup of a certain date:

  rsync -aHAX --ignore-existing \
      /mnt/backups/all/myhost/2026-12-28T12:00:00/home/user/ /home/user/

Restore a directory to another system through SSH, as root and with the original numeric user and
group IDs:

  sudo rsync -aHAX --numeric-ids /mnt/backups/latest/myhost/etc/ root@myhost:/etc/

The following should be considered:

=over 4

=item *

A slash at the end of the source copies the contents of the directory. Without it, the directory
itself is copied into the destination.

=item *

Root privileges are required to restore the ownership of files, and to read files that are not
accessible to the current user. If the filesystem is not mounted by root, this requires the mount
option B<allow_root> or B<allow_other>.

=item *

User and group names are those of the system on which the backups are mounted. Use the option
B<--numeric-ids> of rsync to restore the files of another system.

=item *

SELinux labels are not displayed if SELinux is active on the system on which the backups are mounted,
because the kernel would replace them by the label of the filesystem. In this case, add the option
B<--filter='-x security.selinux'> to B<rsync -X>, and assign the labels to the restored files with
restorecon(8).

=item *

The option B<--delete> of rsync also removes files that were created after the backup. Preview its
effect with B<-n>.

=item *

Do not use the option B<--correct-links> of this program for a mount from which files are restored,
because absolute symlinks would be restored with a target inside the mount point.

=back

=head1 CHECKSUMS

The extended attribute C<user.backuppc.md5> contains the MD5 checksum of the contents of a file:

  $ getfattr --only-values -n user.backuppc.md5 /mnt/backups/latest/myhost/etc/fstab
  0f3a9d4c1b7e52c86d0a4f7be91c3582

BackupPC stores this checksum with each file. Reading it does not require access to the contents,
so that even large files are processed immediately. It has the following uses:

=over 4

=item *

Compare a file with its backup, without reading the backup. The attribute equals the output of
L<md5sum(1)> for an identical file.

=item *

Verify a backup. If the output of B<md5sum> for a file in the backup differs from the attribute,
the stored contents are damaged.

=item *

Find identical files in different directories or on different hosts.

=back

The following commands, run on the host itself, list the files in F</etc> that differ from the
latest backup or are missing from it:

  cd /etc
  find . -type f | while IFS= read -r file; do
    stored=$(getfattr --only-values -n user.backuppc.md5 \
      "/mnt/backups/latest/myhost/etc/$file" 2>/dev/null)
    [ "$(md5sum < "$file" | cut -c 1-32)" = "$stored" ] || echo "$file"
  done

The attribute is available for regular files only, and not for files in BackupPC 3 backups that have
no checksum. Reading it requires permission to read the file. If the name refers to an absolute
symlink, the file on the current system is used instead of the one in the backup, unless the option
B<--correct-links> is specified. The attribute has to be requested by name. It is omitted from the
list of attributes, as B<cp -a> and B<rsync -X> would otherwise add it to restored files.

=head1 OPTIONS

  Option                 Default          Effect
  -f, --foreground       off              Run in the foreground
  -u, --uid UID          current user     Owner of the upper directories
  -U, --user NAME        current user     Same as --uid, by name
  -g, --gid GID          primary group    Group of the upper directories
  -G, --group NAME       primary group    Same as --gid, by name
  -m, --mode MODE        0755             Permissions of the upper directories
  -l, --correct-links    off              Redirect absolute symlinks
  -c, --cache NODES      131072           Maximum size of the cache
  --hosts LIST           all hosts        Include only these hosts
  --exclude-hosts LIST   none             Exclude these hosts
  --topdir DIR           from BackupPC    Location of the BackupPC data
  --config-dir DIR       from BackupPC    Location of the BackupPC configuration
  -o OPTION[,OPTION...]                   Mount options
  -h, --help                              Display a summary of the options
  --man                                   Display the complete manual
  -V, --version                           Display the program version

The upper directories are those that are not part of a backup: the mount point, F</all>,
F</latest>, F</oldest>, F</versions>, F</versions-metadata> and the host directories. All
access to the backups passes through them. Files in a backup always retain their original
owner, group and permissions.

=over 4

=item B<-f>, B<--foreground>

Run in the foreground and write error messages to standard error. By default, or with
B<--no-foreground>, the program continues in the background once the filesystem is mounted, and
logs errors to syslog.

=item B<-u>, B<--uid> I<uid>

=item B<-U>, B<--user> I<name>

Set the owner of the upper directories. The default is the user who runs the program. This option
is rarely required.

=item B<-g>, B<--gid> I<gid>

=item B<-G>, B<--group> I<name>

Set the group of the upper directories. The default is the primary group of the user who runs the
program.

=item B<-m>, B<--mode> I<mode>

Set the permissions of the upper directories, as an octal number. The default is 0755. In
combination with B<--group> and B<allow_other>, this option restricts access to the members of a
group. It has no effect on access with B<no_default_permissions>. See L</ACCESS>.

=item B<-l>, B<--correct-links>

Redirect absolute symlinks to the corresponding path within the same backup. This is useful for
browsing and searching. By default, or with B<--no-correct-links>, the original target is
preserved, which refers to the system on which the backups are mounted.

Do not use this option to restore or compare backups. Restored symlinks would refer to the mount
point, and the targets differ between backups.

=item B<-c>, B<--cache> I<nodes>

Set the maximum number of nodes (files and directories) in the cache. The default is 131072.
Each node requires approximately 1 kB of memory. Directories that are identical in several backups
are counted once. See L</PERFORMANCE>.

=item B<--hosts> I<host>[,I<host>...]

=item B<--exclude-hosts> I<host>[,I<host>...]

Include only the specified hosts, or exclude the specified hosts. The names can contain the
wildcards C<*> and C<?>, which have to be quoted to protect them from the shell. Both options can
be repeated and combined; an excluded host is never included. A warning is printed for each name
that does not match any host.

=item B<--topdir> I<directory>

Use the BackupPC data in the specified directory, for example a copy of the data on another disk
or from another server. This is the directory that contains F<pc>, F<pool> and F<cpool>. By
default, the location is determined by the BackupPC installation.

=item B<--config-dir> I<directory>

Use the BackupPC configuration in the specified directory, which contains F<config.pl> and
F<hosts>. By default, the location is determined by the BackupPC installation. Only hosts listed
in the file F<hosts> are available. To access data from another server, a copy of its
configuration is therefore usually required as well. As F<config.pl> consists of Perl code that
is executed, specify only a directory from a trusted source.

=item B<-o> I<option>[,I<option>...]

Specify mount options. See L</MOUNT OPTIONS>. This option can be repeated.

=item B<-h>, B<--help>

Display a summary of the options.

=item B<--man>

Display the complete manual.

=item B<-V>, B<--version>

Display the program version.

=back

=head1 MOUNT OPTIONS

  Option                      Default             Effect
  allow_root                  off                 Root has access
  allow_other                 off                 All users have access
  default_permissions         on                  File permissions are enforced
  nonempty                    off                 The mount point can contain files
  fsname=NAME                 backuppc-fusefs     Name of the filesystem
  attr_timeout=SECONDS        300                 Caching of file attributes
  entry_timeout=SECONDS       300                 Caching of file names
  negative_timeout=SECONDS    10                  Caching of missing names
  auto_cache                  on                  File contents are cached until they change

An option can be disabled with the prefix C<no_>, for example B<no_default_permissions>. The
filesystem is always mounted read-only and with the options B<nosuid> and B<nodev>, so that programs
and device files in a backup do not give additional privileges; the options B<rw>, B<suid> and
B<dev> are ignored. The option B<nofail> of F</etc/fstab> is accepted without effect on the
filesystem. Options that are not listed here are passed to FUSE. See mount.fuse(8).

=over 4

=item B<allow_root>

Allow root to access the filesystem, in addition to the user who mounts it. This option cannot be
combined with B<allow_other>. For users other than root, both options require the setting
C<user_allow_other> in F</etc/fuse.conf>.

=item B<allow_other>

Allow all users of the system, including root, to access the filesystem. File permissions still
apply. They are based on numeric user and group IDs, which can belong to different users on the
system that was backed up.

=item B<default_permissions>

Enforce the permissions of files and directories. With B<no_default_permissions>, every user who
can access the filesystem can read B<all files in all backups>, including password hashes and
private keys. The permissions set with B<--mode> are not enforced either. Combine
B<no_default_permissions> with B<allow_other> only if the mount point is located in a protected
directory. See L</Access to all files>.

=item B<fsname>=I<name>

Set the name of the filesystem as displayed by mount(8) and df(1).

=item B<nonempty>

Allow mounting on a directory that is not empty. Its contents are hidden until the filesystem is
unmounted.

=item B<attr_timeout>=I<seconds>, B<entry_timeout>=I<seconds>

Set the time for which the kernel caches file attributes and names. The default is 300 seconds.
With B<no_attr_timeout> and B<no_entry_timeout>, the default of FUSE applies, which is 1 second.
When a file of a backup that is in progress or has recently changed is opened, its attributes are
refreshed, so that it is read up to its current size.

=item B<negative_timeout>=I<seconds>

Set the time for which the kernel caches the absence of a name. The default is 10 seconds. With
B<no_negative_timeout>, it is not cached.

=item B<auto_cache>

Retain the contents of a file in the kernel cache after it is closed. The contents are discarded
if the size or modification time of the file has changed when it is opened again. With
B<no_auto_cache>, they are always discarded. The FUSE options B<kernel_cache>, which omits the
check, and B<direct_io>, which disables caching, replace this option.

=back

=head1 ACCESS

By default, only the user who mounts the filesystem can access it. This excludes root. The
following options give access to others:

  Access                               Options
  Current user                         (none)
  Current user and root                -o allow_root
  Current user, root and a group       -G GROUP -m 750 -o allow_other
  All users                            -o allow_other

The permissions of the files in a backup apply in addition, unless they are disabled with
B<no_default_permissions>.

The option B<--group> has no effect on access unless B<--mode> restricts the permissions of other
users. It is also unrelated to the access of the program itself to the BackupPC data, which
depends on the user who runs it.

=head2 Access to all files

With B<no_default_permissions>, all files in all backups can be read by everyone who can access
the filesystem:

  Access                               Options
  Current user                         -o no_default_permissions
  Current user and root                -o allow_root,no_default_permissions
  Current user, root and a group       -o allow_other,no_default_permissions

The last combination B<requires a protected parent directory>, because neither B<--group> nor
B<--mode> restricts access without permission checks. For example, the following commands give
access to all files to the members of group backuppc, which include the current user, and to root:

  sudo mkdir -p /mnt/private/backuppc
  sudo chown -R backuppc:backuppc /mnt/private
  sudo chmod 750 /mnt/private
  sudo chmod 770 /mnt/private/backuppc
  backuppc-fusefs.pl -o allow_other,no_default_permissions /mnt/private/backuppc

The permissions of F</mnt/private> exclude all other users. The program prints a warning if all
users can reach the mount point.

=head1 MOUNTING WITH /ETC/FSTAB

The following entry in F</etc/fstab> mounts the backups for all users when the system starts:

  /usr/local/bin/backuppc-fusefs.pl /mnt/backups fuse allow_other,nofail 0 0

The first field is the absolute path of the program. The fourth field contains the
L</MOUNT OPTIONS>; the other options of the program cannot be specified. With B<nofail>, the
system also starts if the backups cannot be mounted. With B<noauto> instead, they are mounted only
on request:

  sudo mount /mnt/backups
  sudo umount /mnt/backups

This requires mount.fuse(8), which is part of the package fuse. The program is run by root. It
executes F<config.pl>, which usually belongs to the user backuppc and can be changed through the web
interface of BackupPC. With the additional option B<setuid=backuppc>, the program is run by that user
instead. This requires that the mount point belongs to the user, and the setting
C<user_allow_other> in F</etc/fuse.conf>:

  /usr/local/bin/backuppc-fusefs.pl /mnt/backups fuse setuid=backuppc,allow_other,nofail 0 0

=head1 EXAMPLES

Mount the backups, list a directory and unmount:

  backuppc-fusefs.pl /mnt/backups
  ls /mnt/backups/latest/myhost/etc
  fusermount -u /mnt/backups

Mount the backups for the current user and root:

  backuppc-fusefs.pl -o allow_root /mnt/backups

Mount the backups for the members of group backuppc:

  backuppc-fusefs.pl -G backuppc -m 750 -o allow_other /mnt/backups

Compare a directory between two backups:

  diff -r /mnt/backups/all/myhost/2467/etc /mnt/backups/latest/myhost/etc

Restore a directory from the latest completed backup (see L</RESTORING FILES> for more examples):

  cp -a /mnt/backups/latest/myhost/home/user/project /tmp

Search the latest completed backup of every host. The trailing slash is required to follow the
symlinks:

  find /mnt/backups/latest/*/ -name fstab

Mount the backups of selected hosts only:

  backuppc-fusefs.pl --hosts 'web*,mail' --exclude-hosts webtest /mnt/backups

Mount a copy of the data and configuration of a BackupPC server:

  backuppc-fusefs.pl --topdir /media/disk/backuppc --config-dir /media/disk/etc /mnt/backups

Run in the foreground to diagnose a problem, and terminate with Ctrl-C:

  backuppc-fusefs.pl -f /mnt/backups

=head1 REQUIREMENTS

=over 4

=item *

BackupPC 4 and its Perl libraries, installed in F</usr/share/backuppc/lib> (Debian) or
F</usr/share/BackupPC/lib> (Fedora). Backups created by BackupPC 3 are supported. The program has
been tested with the development version of BackupPC 4.4.1 (December 2026), BackupPC::XS 0.63,
Perl 5.26 and Fuse 0.16.1 on Ubuntu 18.04.

=item *

The Perl module Fuse (package libfuse-perl on Debian, perl-Fuse on Fedora) and FUSE 2. Fedora also
requires the package perl-Sys-Syslog.

=item *

Read access to the BackupPC configuration and data, for example as user backuppc or as a member
of its group. Write access is not required. For additional protection of the backups, run the
program as a user who only has read access.

=item *

A 64-bit version of Perl.

=back

=head1 PERFORMANCE

The first traversal of a directory tree reads the attributes of every directory from disk.
Subsequent traversals are considerably faster, provided that the tree fits in the cache of the
program (B<--cache>) or that of the kernel (B<attr_timeout> and B<entry_timeout>).

File contents are decompressed on demand and cached by the kernel. Sequential reads are
efficient. Seeking backwards in a compressed file is not, because decompression has to restart
at the beginning of the file.

=head1 LIMITATIONS

=over 4

=item *

Requests are processed sequentially, because the BackupPC libraries are not thread-safe.

=item *

The link count of directories is always 1, which indicates that the number of subdirectories is
unknown.

=item *

Free space is reported as zero.

=item *

BackupPC 4 records the shares of a backup in an F<attrib> file at the top of that backup. If this
file is missing although the backup contains shares, accessing the backup results in an I/O error,
and the reason is logged. Such a backup is omitted from F</versions> and
F</versions-metadata>.

=item *

If the current user is not permitted to read the list of backups of a host, accessing the
directories of that host results in the error "Permission denied", and a message is logged. The host
is omitted from F</latest> and F</oldest>. A host without any backups is displayed as empty.

=item *

If the stored list of files of a directory is damaged, or if the current user is not permitted to
read it, listing the directory results in an I/O error and a message is logged. If a directory has
no such list, it is normally empty. If it nevertheless contains subdirectories on disk, it is
displayed as empty and a message is logged.

=item *

If the stored contents of a file are damaged, or if their length differs from the recorded size,
reading the file results in an I/O error, and a message is logged. The checksum of compressed
contents is verified when the end of the file is read. The MD5 checksum of the file is not.

=item *

BackupPC 3 does not store a checksum of the attributes of a directory. If they are damaged, the
BackupPC libraries can display wrong attributes or terminate the program.

=item *

While a backup is in progress, BackupPC usually stores the preceding backups as differences from it.
It writes the new attributes of a directory first, and the previous ones later, often only at the end
of the backup. In the meantime, the contents of the directory in the preceding backups, including the
latest completed one, are not known. Listing the directory and accessing its files then results in
the error "Device or resource busy", and a message is logged. Other directories, including those
below it, remain accessible, although the owner, permissions and modification time of the latter can
be those of the backup in progress. F</versions> and F</versions-metadata> do not include the
affected backups in the meantime. If the backup is terminated prematurely, this lasts until the next
one starts. BackupPC can lose the previous attributes in this case, so that the preceding backups
contain newer files permanently.

=item *

The same applies to directories that BackupPC is changing because it deletes a backup. The removal of
the backup itself is detected for an hour after a directory has been changed. If the data have been
copied without retaining the modification times, directories can be inaccessible for this time.

=item *

ACLs are displayed and can be restored, but are not used for permission checks. The kernel checks
only the owner, group and mode of a file. For a file with an ACL, the group permissions are the
mask of the ACL, and can be more extensive than those of the group.

=item *

The top directory of a backup, and the shares of BackupPC 3 backups, do not have stored
permissions. They are accessible to all users who can access the filesystem.

=item *

The number of open files is limited to the maximum for the process (C<ulimit -n>) minus 64.
Opening more files results in the error "Too many open files".

=item *

An incremental BackupPC 3 backup also contains files that were deleted since the backup on which it
is based. This is caused by the libraries of BackupPC 4.

=item *

ACLs of tar backups that contain names without numeric IDs are converted by means of the users and
groups of the system on which the backups are mounted. Names that do not exist there are left out,
and a message is logged. Changes of the users and groups take effect when the filesystem is mounted
again.

=item *

The BackupPC libraries use files named F<LOCK> in the configuration directory and in the directory
of each host. If the user who runs the program has write access, these empty files are created or
updated. No other files are modified. In particular, the pool is only read.

=back

=head1 TROUBLESHOOTING

Run-time errors are logged to syslog, or displayed in the terminal with B<--foreground>.

=over 4

=item The program reports that BackupPC/Lib.pm or Fuse cannot be loaded

The BackupPC libraries or the Perl module Fuse are not installed in the expected location. See
L</REQUIREMENTS>.

=item "Permission denied" or I/O errors for all backups

The user who runs the program requires read access to the BackupPC data. Run the program as user
backuppc, or add the user to its group. The change takes effect at the next login.

=item Other users or root cannot access the mount point

This is the default of FUSE. See L</MOUNT OPTIONS> for B<allow_root> and B<allow_other>.

=item "Transport endpoint is not connected"

The program was terminated without unmounting, for example with SIGKILL. Remove the mount with
C<fusermount -u -z> I<mountpoint>, and mount again.

=item rsync does not follow the symlinks in F</latest> or F</oldest>

Recent versions of rsync that are run by root refuse to follow symlinks that belong to another user.
Specify the directory of the backup, such as F</mnt/backups/all/myhost/2468/etc/>, instead.

=item "Device or resource busy" for a directory

BackupPC is changing the backup. Access the directory again when the current backup has finished, or
use an earlier backup. See L</LIMITATIONS>.

=item An I/O error for a single file or directory

The stored data are damaged or cannot be read. The log contains the affected file. An intact copy
may be available in another backup; see L</FILE VERSIONS>.

=back

=head1 AUTHOR

Jeffrey J. Kosowsky

Based on ideas and features of backuppc-fuse.pl by Stephen Day, and its successor backuppcfs.pl
by Pieter Wuille, with contributions by Craig Barratt, Orion Poplawski and Paul Fox. The source
code contains detailed credits.

=head1 COPYRIGHT AND LICENSE

Copyright (C) 2026 Jeffrey J. Kosowsky

This program is free software, licensed under the GNU General Public License, version 3 or
later. There is no warranty, to the extent permitted by law.

=head1 SEE ALSO

BackupPC(8), fusermount(1), mount.fuse(8)

=cut

#------------------------------------------------------------------------------------------
# CODE STRUCTURE
#
#   Configuration        Default settings
#   Logging              Error reporting to stderr or syslog
#   Host state           Backup list of each host, reloaded when it changes
#   Entries              Attributes of files and directories
#   Directory loading    Contents of the directories at each level of the filesystem
#   File versions        Contents of the directories below /versions
#   Directory cache      Path lookup and caching of loaded directories
#   File contents        Access to files in the pool
#   ACLs                 Conversion of stored ACLs to the format of the Linux kernel
#   FUSE operations      Callbacks for the FUSE library
#   Startup              Command line, BackupPC data, daemonization and mounting
#------------------------------------------------------------------------------------------

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::MD5 qw(md5 md5_hex);
use Errno qw(EBUSY EINVAL EIO EMFILE ENODATA ENOENT ENOTDIR EOPNOTSUPP EROFS ESTALE);
use Fcntl qw(:mode);
use File::Basename qw(basename dirname);
use Getopt::Long;
use List::Util qw(max min);
use Pod::Usage qw(pod2usage);
use POSIX qw(setsid sigaction strftime SIGHUP SIGINT SIGTERM);
use Sys::Syslog qw(openlog syslog);
use Time::HiRes ();

# Library locations used by the Debian and Fedora packages.
use lib grep { -d } qw(/usr/share/backuppc/lib /usr/share/BackupPC/lib);
use BackupPC::Lib;
use BackupPC::View;
use BackupPC::XS qw(:all);

our $VERSION = '0.9.4';

use constant {
    BLOCK_SIZE     => 4096,         # preferred I/O size reported by stat()
    VIRTUAL_SIZE   => 1024,         # size reported for directories that have none
    SKIP_CHUNK     => 1 << 20,      # maximum number of bytes to skip in one read
    MAX_LINK_DATA  => 65536,        # maximum size of a symlink target or device number
    MAX_ID         => 0xFFFFFFFE,   # largest valid uid or gid
    MAX_TIME       => 0x7FFFFFFF,   # largest time that the Fuse module accepts as a number
    LOG_INTERVAL   => 600,          # seconds until an identical message is logged again
    LOG_MEMORY     => 1000,         # number of logged messages to remember
    MAX_ATTEMPTS   => 5,            # attempts to load a directory while the backups change
    WAIT_ATTEMPTS  => 20,           # attempts to wait for a change of the list of backups
    WAIT_INTERVAL  => 0.1,          # seconds between these attempts
    RETRY_TIME     => 10,           # seconds until an incomplete directory is reloaded
    MAX_REPORTED   => 4000,         # maximum number of files with remembered attributes
    REMOVAL_TIME   => 3600,         # seconds for which a change indicates the removal of a backup
    MAX_HARDLINKS  => 10,           # maximum length of a chain of BackupPC 3 hardlinks
    INODE_FILES    => 768,          # maximum number of cached files with attributes by inode
    NODE_LINKS     => 10,           # references to entries that need as much memory as one node
    RESERVED_FILES => 64,           # file descriptors that are not used for files opened by users
    INODE_MASK     => ~(3 << 62),   # bits of an inode number that contain a hash
    INODE_LINKED   => 1 << 62,      # bit that is set in the inode number of hardlinked files
    MD5_ATTRIBUTE  => 'user.backuppc.md5',
    NO_DIRECTORY   => 'no directory',    # result of attrib_version()
};

#------------------------------------------------------------------------------------------
# CONFIGURATION
#
# Default settings, which can be changed by command line options.
#------------------------------------------------------------------------------------------

my $OwnerUid     = $<;                      # owner of virtual directories and links
my($OwnerGid)    = split(/ /, $();
my $DirMode      = oct('755');              # permissions of virtual directories and links
my $CorrectLinks = 0;                       # redirect absolute symlinks into the backup
my $MaxEntries   = 131072;                  # maximum number of nodes in the directory cache
my $Foreground   = 0;                       # run in the foreground
my $MountPoint;                             # absolute path of the mount point
my $TopDir;                                 # BackupPC data, if not the default location
my $ConfDir;                                # BackupPC configuration, if not the default location
my @IncludeHosts;                           # patterns of the hosts to include; all if empty
my @ExcludeHosts;                           # patterns of the hosts to exclude

# The kernel can cache extensively, because backups rarely change. The absence of a name is cached
# only briefly, as new backups can appear at any time. Cached file contents are verified when a
# file is opened (auto_cache), because BackupPC can replace a backup under the same number. A
# value of 0 for ac_attr_timeout ensures that this check uses the current attributes.
my %MountOptions = (                        # option => 1 or "=value"
    default_permissions => 1,
    fsname              => '=backuppc-fusefs',
    attr_timeout        => '=300',
    entry_timeout       => '=300',
    negative_timeout    => '=10',
    auto_cache          => 1,
    ac_attr_timeout     => '=0',
);

my $Program = basename($0);
my $Bpc;                                    # the BackupPC::Lib object

#------------------------------------------------------------------------------------------
# LOGGING
#------------------------------------------------------------------------------------------

my $LogToSyslog = 0;
my %Logged;    # message => time at which it was logged

# Report an error. Identical messages are logged once per LOG_INTERVAL, because a single damaged
# directory can cause the same error many times.
sub log_error
{
    my($message) = @_;

    $message =~ s/\s+$//;
    my $now = time;
    return if ( $now - ($Logged{$message} || 0) < LOG_INTERVAL );
    %Logged = () if ( keys(%Logged) >= LOG_MEMORY );
    $Logged{$message} = $now;
    if ( $LogToSyslog ) {
        eval { syslog('err', '%s', $message); 1 } or return;    # syslog is unavailable
    } else {
        print STDERR "$Program: $message\n";
    }
    return;
}

#------------------------------------------------------------------------------------------
# CACHES
#
# A cache consists of two hashes. Values are added to the first when they are created or used. When
# their size reaches half of the maximum, the first hash replaces the second. This discards the
# values that have not been used since the previous replacement, and approximates a least recently
# used policy at low cost.
#------------------------------------------------------------------------------------------

my $Nodes      = new_cache(\$MaxEntries);    # path => directory, and digest => attributes
my $InodeFiles = new_cache(\INODE_FILES);    # location => BackupPC::XS::Attrib object

# Return an empty cache. $limit is a reference to the maximum size.
sub new_cache
{
    my($limit) = @_;

    return {limit => $limit, size => 0, recent => {}, older => {}};
}

# Remove all values from a cache.
sub clear_cache
{
    my($cache) = @_;

    @{$cache}{qw(size recent older)} = (0, {}, {});
    return;
}

# Return a value, or undef if it is not in the cache.
sub cached
{
    my($cache, $key) = @_;

    return $cache->{recent}{$key} || $cache->{older}{$key};
}

# Add a value of a certain size to a cache, or mark it as recently used. The value is a reference.
sub remember
{
    my($cache, $key, $value, $size) = @_;

    my $known = $cache->{recent}{$key};
    return if ( $known && $known == $value );
    if ( $cache->{size} + $size > ${$cache->{limit}} / 2 ) {
        @{$cache}{qw(size recent older)} = (0, {}, $cache->{recent});
    }
    $cache->{recent}{$key} = $value;
    $cache->{size} += $size;
    return;
}

#------------------------------------------------------------------------------------------
# HOST STATE
#
# BackupPC stores the most recent backup of a host in full, and converts it to a set of
# differences when a newer backup is made. An outdated backup list would therefore cause
# existing backups to be interpreted incorrectly. To prevent this, the 'backups' file of a host
# is checked for changes at most once per second before any cached data of the host is used.
# Each change increments the generation number, which invalidates cached directories. As the list
# can also change while a directory is being loaded, it is checked again afterwards.
#------------------------------------------------------------------------------------------

# Host name => state, a hash with the following keys:
#
#   host        Name of the host
#   location    Directory on disk that contains the backups
#   signature   Version of the 'backups' file that is in use
#   written     Modification time of this version, with a resolution of less than a second
#   checked     Time of the last check of the file
#   generation  Number of times the file has been read
#   error       Error code if the file cannot be read, and 0 otherwise
#   backups     Records of all backups, in the order of their numbers. The following keys are
#               added to those of BackupPC:
#                 index     Position in the list
#                 location  Directory on disk
#                 isLegacy  True if the backup was created by BackupPC 3 or an earlier version
#                 isMissing  True if the directory does not exist, although the backup is in the list
#                 topNames   Names in the directory that exist until the backup is removed
#                 dateName  Name that consists of the start time
#                 isCopy    True if the last backup is a copy of the preceding one, made in preparation
#                           of the next backup
#                 changed   Time at which the backup was found to be new or changed, and 0 if this
#                           has not occurred since the filesystem was mounted
#                 waited    Number of times the program has waited for the backup to be renamed
#   hasMissing  True if the directory of any backup does not exist
#   oldest      Record of the oldest completed backup, if any
#   latest      Record of the latest completed backup, if any
#   view        BackupPC::View object for the backups
my %Hosts;

# Attributes that have been read within the current second, see read_attributes().
my %CurrentAttributes;
my %CurrentVersions;    # directory on disk => version of the attrib file, see attrib_version()
my $CurrentSecond = 0;

# Return a string that identifies the current version of a file. BackupPC replaces files rather
# than modifying them, so that at least one of the components changes. The last component also
# reflects a change of permissions.
sub file_signature
{
    my($file) = @_;

    my @s = Time::HiRes::stat($file);
    return @s ? join('.', @s[1, 7, 9, 10]) : 'missing';    # inode, size, mtime, ctime
}

# Return the state of a host, after updating it if necessary.
sub host_state
{
    my($host) = @_;

    my $state = $Hosts{$host} ||= {
        host       => $host,
        location   => $Bpc->TopDir() . "/pc/$host",
        signature  => '',
        checked    => 0,
        generation => 0,
    };
    my $now = time;
    return $state if ( $state->{checked} == $now );
    $state->{checked} = $now;
    update_backups($state)
      if ( file_signature("$state->{location}/backups") ne $state->{signature} );
    return $state;
}

# Return true if the backup list of a host has changed since it had the specified generation. In
# contrast to host_state(), the file is always checked.
sub has_changed
{
    my($state, $generation) = @_;

    $state->{checked} = 0;
    return host_state($state->{host})->{generation} != $generation;
}

# Read the backup list of a host.
sub update_backups
{
    my($state) = @_;
    my $host = $state->{host};

    (my $signature, $state->{written}, my @backups) = read_backup_list($state);
    @backups = sort { $a->{num} <=> $b->{num} } @backups;
    $state->{error} = @backups ? 0 : backup_list_error($state);
    assign_date_names(\@backups);

    my $is_first = !$state->{backups};
    my %previous = map { $_->{num} => $_ } @{$state->{backups} || []};
    foreach my $index ( 0 .. $#backups ) {
        my $backup  = $backups[$index];
        my $old     = $previous{$backup->{num}};
        my $is_same = $old && !grep { $old->{$_} ne $backup->{$_} } qw(type startTime endTime);
        $backup->{index}     = $index;
        $backup->{location}  = "$state->{location}/$backup->{num}";
        $backup->{isLegacy}  = $backup->{version} =~ /^[0-3]\./;
        $backup->{isMissing} = !-d $backup->{location};
        $backup->{topNames}  = [names_in($backup->{location}, qr/^(?:f|inode$|backupInfo$|refCnt$)/)];
        $backup->{changed}   = $is_first ? 0 : $is_same ? $old->{changed} : time;
        $backup->{isCopy} = $index && $index == $#backups
          && !grep { $backup->{$_} ne $backups[$index - 1]{$_} } qw(startTime endTime);
    }

    # Files can be missing from partial backups and backups in progress. Before BackupPC starts some
    # backups, it duplicates the latest one, and adds the copy to the list with the times of the
    # original. As the copy will be modified in place, it does not count as a completed backup.
    my @completed = grep { $_->{type} !~ /^(?:partial|active)$/ && !$_->{isCopy} } @backups;
    @{$state}{qw(oldest latest)} = @completed[0, -1];

    $state->{backups}    = \@backups;
    $state->{hasMissing} = !!grep { $_->{isMissing} } @backups;
    $state->{view}       = BackupPC::View->new($Bpc, $host, \@backups);
    $state->{generation}++;

    # An error can be temporary. Without a stored signature, the next check reads the list again.
    $state->{signature} = $state->{error} ? '' : $signature;

    # Data that have been checked or read within the current second can be outdated.
    foreach my $node ( map { values(%$_) } @{$Nodes}{qw(recent older)} ) {
        $node->{checked} = 0 if ( $node->{checked} );
    }
    %CurrentAttributes = ();
    clear_cache($InodeFiles);
    return;
}

# Return the signature, modification time and records of the backup list of a host. BackupPC replaces
# the list by renaming the old and then the new file. If the list is missing or changes in the
# meantime, read it again.
sub read_backup_list
{
    my($state) = @_;
    my $file = "$state->{location}/backups";
    local $_;    # BackupInfoRead() modifies it

    for ( my $attempt = 1 ; ; $attempt++ ) {
        my $signature = file_signature($file);
        my $written   = (Time::HiRes::stat($file))[9] || 0;
        my @backups   = $Bpc->BackupInfoRead($state->{host});
        my $is_stable = $signature eq file_signature($file)
          && ($signature ne 'missing' || !-e "$file.old");
        return ($signature, $written, @backups)
          if ( $is_stable || $state->{error} || $attempt >= WAIT_ATTEMPTS );
        select(undef, undef, undef, WAIT_INTERVAL);
    }
}

# Return the error code if the backup list of a host exists but cannot be read, and 0 otherwise.
# BackupInfoRead() returns an empty list in both cases.
sub backup_list_error
{
    my($state) = @_;

    my $file = "$state->{location}/backups";
    return 0 if ( open(my $fh, '<', $file) );
    return 0 if ( $! == ENOENT && !-e "$file.old" );    # a new host
    my $error = $! + 0;
    log_error("can't read the list of backups of $state->{host}: $file: $!");
    return $error == ENOENT ? EIO : $error;
}

# If BackupPC is renaming a backup, wait for the update of the backup list.
#
# When a backup starts, BackupPC 4 renames the directory of the latest backup, creates an empty one
# in its place, and then updates the list. In the meantime, the latest backup and those that are
# based on it would appear to be empty, and copies of them would be incomplete.
sub await_renaming
{
    my($state, $backup) = @_;
    return if ( $backup != $state->{backups}[-1] );

    # The new name of the directory is a number that is not in the list yet.
    my $generation = $state->{generation};
    while ( !names_in($backup->{location}, qr/^attrib/)
        && grep { $_ > $backup->{num} } names_in($state->{location}, qr/^\d+$/) ) {
        die("backup $backup->{num} of $state->{host} is being renamed\n")
          if ( ($backup->{waited} || 0) >= WAIT_ATTEMPTS );
        $backup->{waited}++;
        select(undef, undef, undef, WAIT_INTERVAL);
        return if ( has_changed($state, $generation) );
    }
    return;
}

# Return the names in a directory on disk that match a pattern.
sub names_in
{
    my($location, $pattern) = @_;

    opendir(my $dh, $location) or return;
    return grep { $_ =~ $pattern } readdir($dh);
}

# Assign a name to each backup of a sorted list, which consists of its start time in ISO 8601
# format. If the local times of several backups are equal, a suffix is appended to the names of the
# later ones.
sub assign_date_names
{
    my($backups) = @_;
    my %used;

    foreach my $backup ( @$backups ) {
        my $date = strftime("%Y-%m-%dT%H:%M:%S", localtime($backup->{startTime}));
        $backup->{dateName} = unused_name(\%used, $date);
        $used{$backup->{dateName}} = 1;
    }
    return;
}

# Return $name if it is not a key of the hash. Otherwise, append the first suffix of "_", "_1",
# "_2" and so on that results in an unused name.
sub unused_name
{
    my($used, $name) = @_;

    return $name if ( !$used->{$name} );
    my $suffix = '_';
    for ( my $i = 1 ; $used->{$name . $suffix} ; $i++ ) {
        $suffix = "_$i";
    }
    return $name . $suffix;
}

# Return true if a host is selected by the options --hosts and --exclude-hosts.
sub is_selected
{
    my($host) = @_;

    return 0 if ( grep { $host =~ $_->{regex} } @ExcludeHosts );
    return !@IncludeHosts || !!grep { $host =~ $_->{regex} } @IncludeHosts;
}

#------------------------------------------------------------------------------------------
# ENTRIES
#
# An entry is a hash that describes a file, directory or symlink. Entries of files in a backup
# are the attribute hashes supplied by the BackupPC libraries, with keys such as type, mode, uid,
# gid, size, mtime, nlinks, inode, digest, compress and xattr. Files without a digest, which
# occur in BackupPC 3 backups, are located through the key fullPath.
#
# Virtual entries represent objects that are not part of a backup, such as host directories.
# They have the same basic keys. The following keys are specific to this program:
#
#   target      Virtual symlink: the target
#   list        Top-level directory: its name, as used by load_hosts()
#   host        Host directory: the name of the host
#   backup      Backup directory: the record of the backup in the 'backups' file
#   layers      Directory in a backup: the sources of its contents, see DIRECTORY LOADING
#   tree        Directory in a backup: the tree of shares located below it
#   share       Directory in a backup: true if it is the top directory of a share and has the
#               attributes stored for the share
#   damaged     Hardlinked file: true if its attributes are missing or unreadable
#   uncertain   Hardlinked file: true if BackupPC is changing its attributes, see pending_changes()
#   history     Directory below /versions or /versions-metadata: the name of the latter
#   versions    The same: the corresponding path within a backup
#   restricted  The same: true if it has the permissions of the backups
#   rdev        Device file: the cached device number
#   acls        Cached ACLs in kernel format
#------------------------------------------------------------------------------------------

# File type bits of st_mode for each BackupPC file type. BackupPC 3 hardlinks are replaced by the
# entries of their targets in find_entry(), and have no type of their own.
my %ModeOfType = (
    BPC_FTYPE_FILE()     => S_IFREG,
    BPC_FTYPE_HARDLINK() => 0,
    BPC_FTYPE_SYMLINK()  => S_IFLNK,
    BPC_FTYPE_CHARDEV()  => S_IFCHR,
    BPC_FTYPE_BLOCKDEV() => S_IFBLK,
    BPC_FTYPE_DIR()      => S_IFDIR,
    BPC_FTYPE_FIFO()     => S_IFIFO,
    BPC_FTYPE_SOCKET()   => S_IFSOCK,
    BPC_FTYPE_UNKNOWN()  => 0,
    BPC_FTYPE_DELETED()  => 0,
);

# Return a virtual directory entry. If $mtime is undefined, current_mtime() determines the
# modification time on each request.
sub virtual_dir
{
    my($mtime, %extra) = @_;

    return {
        type  => BPC_FTYPE_DIR,
        mode  => $DirMode,
        uid   => $OwnerUid,
        gid   => $OwnerGid,
        size  => 0,
        mtime => $mtime,
        %extra,
    };
}

# Return a virtual symlink entry.
sub virtual_link
{
    my($target, $mtime) = @_;

    return {
        type   => BPC_FTYPE_SYMLINK,
        mode   => $DirMode,
        uid    => $OwnerUid,
        gid    => $OwnerGid,
        size   => length($target),
        mtime  => $mtime,
        target => $target,
    };
}

# Return the inode number of the entry at $path in directory $dir, which is a 62-bit hash.
#
# For hardlinked files, it is a hash of the inode number stored by BackupPC, which allows
# applications to identify links to the same file. Stored inode numbers are unique only within a
# backup, so the host and the number of the backup are included. For all other entries, it is a
# hash of the path, which remains stable when a directory is reloaded. Bit 62 distinguishes the two
# types.
sub inode_number
{
    my($path, $entry, $dir) = @_;

    if ( ($entry->{nlinks} || 0) > 1 && $entry->{inode} && $dir->{backup} ) {
        my $id = "$dir->{host}/$dir->{backup}{num}/$entry->{inode}";
        return unpack('Q', md5($id)) & INODE_MASK | INODE_LINKED;
    }
    return unpack('Q', md5($path)) & INODE_MASK | 2;    # avoid the reserved values 0 and 1
}

# Return the start time of the latest completed backup of a host. If there is none, return the
# modification time of the hosts file.
sub host_mtime
{
    my($host) = @_;

    my $latest = host_state($host)->{latest};
    return $latest->{startTime} || 0 if ( $latest );
    return (stat($Bpc->ConfDir() . "/hosts"))[9] || 0;
}

# Return the modification time of a host directory, or of a directory above the hosts, which has
# the time of the most recently updated host.
sub current_mtime
{
    my($entry) = @_;

    return host_mtime($entry->{host}) if ( defined($entry->{host}) );
    return max(0, map { host_mtime($_) } keys(%{get_directory('/all')->{entries}}));
}

# Return the attributes of an entry in the order of stat(). Only device files require access to
# the pool.
sub entry_stat
{
    my($path, $entry, $dir) = @_;

    my $type   = $entry->{type};
    my $size   = $entry->{size} || 0;
    my $blocks = int(($size + 511) / 512);
    my $mtime  = defined($entry->{mtime}) ? $entry->{mtime} : current_mtime($entry);
    my $nlinks = $entry->{nlinks} || 1;
    my $rdev   = 0;

    # The Fuse module converts a number to 32 bits, which ends in January 2038. This does not apply to
    # a pair of seconds and nanoseconds.
    $mtime = [$mtime, 0] if ( $mtime > MAX_TIME );

    if ( $type == BPC_FTYPE_DIR ) {
        # A link count of 1 indicates that the number of subdirectories is unknown. Determining
        # it would require loading every directory when its parent is listed.
        $nlinks = 1;
        ($size, $blocks) = (VIRTUAL_SIZE, VIRTUAL_SIZE / 512) if ( $size == 0 );
    } elsif ( $type == BPC_FTYPE_CHARDEV || $type == BPC_FTYPE_BLOCKDEV ) {
        $rdev = device_number($entry);
    }
    return (
        0,                                                    # dev
        inode_number($path, $entry, $dir),
        $ModeOfType{$type} | ($entry->{mode} & ~S_IFMT),
        $nlinks, $entry->{uid}, $entry->{gid}, $rdev, $size,
        $mtime, $mtime, $mtime,                               # atime, mtime, ctime
        BLOCK_SIZE, $blocks,
    );
}

#------------------------------------------------------------------------------------------
# STORED ATTRIBUTES
#
# BackupPC stores the attributes of the files in a directory in a file called attrib. BackupPC 4
# adds the digest of the attributes to the name of this file, and stores the attributes themselves
# in the pool.
#------------------------------------------------------------------------------------------

# Return the contents stored for directory $path of a share, as a hash with the keys entries, size
# and parts of a loaded directory, see DIRECTORY LOADING. Unreadable attributes cause an exception,
# because the directory would otherwise appear to be empty or to have the contents of another
# backup.
#
# BackupPC 4 stores the latest backup in full ("filled"), and earlier backups as differences from
# the next one. The result is determined by starting with the next filled backup and applying the
# differences in reverse chronological order. BackupPC::View provides the same result, but requires
# much more time and does not report all errors. It is used for backups of BackupPC 3 only.
sub stored_files
{
    my($state, $backup, $share, $path) = @_;
    return view_files($state, $backup, $share, $path) if ( $backup->{isLegacy} );

    my $location = stored_location($share, $path);
    my $backups  = $state->{backups};
    my $first    = $backup->{index};
    my $filled   = $first;
    $filled++ while ( $filled < $#$backups && $backups->[$filled]{noFill} );

    # The last backup is always filled, and all backups in the list exist.
    die("the last backup of $state->{host} contains only differences\n")
      if ( $backups->[$filled]{noFill} );
    if ( $state->{hasMissing} ) {
        my($missing) = grep { !-d $_->{location} } @{$backups}[$first .. $filled];
        die("$missing->{location} does not exist, although it is in the list of backups\n")
          if ( $missing );
    }

    # If BackupPC is changing the attributes, they can be incomplete, or have been replaced while they
    # were read. In the latter case, read them again.
    my($found, $is_pending);
    foreach ( 1 .. MAX_ATTEMPTS ) {
        ($found, my $files) = read_chain($backups, $first, $filled, $location);
        $is_pending = pending_changes($state, $first, $filled, $share, $path, $found);
        last if ( !defined($is_pending) );
        last if ( !is_replaced($backups, $first, $filled, $location, $files) );
        $is_pending = 1;
        %CurrentAttributes = ();
    }
    my %status = $is_pending ? (uncertain => 1, expires => time + RETRY_TIME) : ();
    my $base = $found->{$filled} || missing_attributes($state, $backups->[$filled], $location);
    my @differences =    # pairs of an index and attributes, in reverse chronological order
      map { [$_, $found->{$_}] }
      grep { $_ < $filled && $found->{$_} } sort { $b <=> $a } keys(%$found);

    # Most directories do not differ between backups, and share the same entries.
    my @parts = ($base, map { $_->[1] } @differences);
    return {entries => $base->{entries}, size => 1, parts => \@parts, %status}
      if ( !@differences && !@{$base->{linked}} );

    my %entries = %{$base->{entries}};
    my %linked  = map { $_ => $filled } @{$base->{linked}};    # name => index of the backup
    foreach my $difference ( @differences ) {
        my($i, $stored) = @$difference;
        my @names = keys(%{$stored->{entries}});
        delete(@entries{@{$stored->{deleted}}});
        delete(@linked{@{$stored->{deleted}}, @names});
        @entries{@names} = values(%{$stored->{entries}});
        $linked{$_} = $i foreach ( @{$stored->{linked}} );
    }
    foreach my $name ( keys(%linked) ) {
        my @range = @{$backups}[$first .. $linked{$name}];
        $entries{$name} = linked_entry($state, $entries{$name}, @range);
        $status{expires} = time + RETRY_TIME if ( $entries{$name}{uncertain} );
    }
    my $size = 1 + keys(%linked) + int(keys(%entries) / NODE_LINKS);
    return {entries => \%entries, size => $size, parts => \@parts, %status};
}

# Read the attributes that consecutive backups store for a directory. Return two references to hashes:
# index of a backup that contains the directory => attributes, or 0 if there are none, and
# index of the same backup => version of the attrib file, see attrib_version().
sub read_chain
{
    my($backups, $first, $filled, $location) = @_;
    my(%found, %files);

    # Start with the last backup. If BackupPC moves attributes to the preceding backup in the meantime,
    # they are found in at least one of them.
    for ( my $i = $filled ; $i >= $first ; $i-- ) {
        my $stored = read_attributes($backups->[$i], $location);
        next if ( !defined($stored) );    # applies to most backups
        $found{$i} = $stored;
        $files{$i} = $CurrentVersions{"$backups->[$i]{location}/$location"};
    }
    return (\%found, \%files);
}

# Return true if any of the attributes returned by read_chain() have been replaced since.
sub is_replaced
{
    my($backups, $first, $filled, $location, $files) = @_;

    foreach my $i ( $first .. $filled ) {
        my $version = attrib_version("$backups->[$i]{location}/$location");
        return 1 if ( $version ne ($files->{$i} // NO_DIRECTORY) );
    }
    return 0;
}

# Determine whether BackupPC is changing the attributes of a directory in a BackupPC 4 backup. $first is
# the index of the backup, $filled that of the next filled one, and $found contains the attributes that
# have been read by read_chain(). Return undef if the attributes are not affected, 0 if the changes that
# affect them are complete, and 1 if the contents of the directory are uncertain. This occurs in the
# following cases:
#
#   - A backup is in progress. BackupPC stores the new attributes of a directory in it, and the
#     previous ones in the preceding backup. As the latter are written later, and often only at the
#     end, the preceding backup would appear to contain files that have been changed since.
#   - A backup is deleted. BackupPC removes its attributes, and then adds them to the preceding backup.
#     In the meantime, the preceding backup would appear to be incomplete.
#
# If a directory has been modified since the operation began, it is affected. The operation is complete
# for this directory as soon as the preceding backup has received its attributes.
sub pending_changes
{
    my($state, $first, $filled, $share, $path, $found) = @_;
    my $backups   = $state->{backups};
    my $location  = stored_location($share, $path);
    my $is_active = $backups->[$filled]{type} eq 'active';
    my $result;

    # If a directory does not exist in a backup in progress, it has possibly been deleted since the
    # preceding one, which can already contain a part of its attributes.
    if ( $is_active && $filled > $first && !defined($found->{$filled}) ) {
        return 1 if ( is_listed($state, $backups->[$filled - 1], $share, $path) );
    }

    # The list of shares rarely changes, and is not checked.
    foreach my $i ( $location eq '' ? () : grep { $_ > $first } keys(%$found) ) {
        my($backup, $preceding) = @{$backups}[$i, $i - 1];
        my $is_new  = $is_active && $i == $filled;
        my $since   = $is_new ? change_time($state, $backup) : merge_time($preceding) || next;
        my $changed = modification_time("$backup->{location}/$location");
        next if ( defined($changed) && $changed < $since );
        my $stored = attrib_time($backup, $location);
        next if ( $stored && $stored < $since );    # only a subdirectory has changed
        $result = 0;
        next if ( !defined($changed) );             # removed in the meantime
        my $added = attrib_time($preceding, $location);
        return 1 if ( $is_new && $added <= ($stored || $changed) );
        return 1
          if ( !$is_new && $added < $since
            && !has_changed_subdirectory($backup, $location, $since, $found->{$i - 1}) );
    }
    return 1 if ( !$found->{$first} && is_being_removed($state, $first, $location) );
    return $result;
}

# Return true if a directory exists in a backup according to the attributes of its parent directory, or
# if this is uncertain.
sub is_listed
{
    my($state, $backup, $share, $path) = @_;
    my $i = rindex($path, '/');
    return 0 if ( $i < 0 );    # the top directory of a share

    my $parent = stored_files($state, $backup, $share, substr($path, 0, $i));
    my $entry  = $parent->{entries}{substr($path, $i + 1)};
    return $parent->{uncertain} || ($entry && $entry->{type} == BPC_FTYPE_DIR);
}

# Return the time since which the attributes of a backup in progress have been changing. The list of
# backups can also be written later, for example if a comment is changed.
sub change_time
{
    my($state, $backup) = @_;

    return min($state->{written}, ($backup->{startTime} || 0) + 1);
}

# Return true if a directory of a backup that is being deleted contains a subdirectory that has been
# modified since the specified time. BackupPC processes a directory before its subdirectories. The
# directory itself is therefore complete, even if the preceding backup did not need its attributes. This
# applies only to subdirectories that the preceding backup contains as well, because others are moved or
# removed before. $preceding are the attributes that it stores for the directory.
sub has_changed_subdirectory
{
    my($backup, $location, $time, $preceding) = @_;
    my $dir = "$backup->{location}/$location";

    foreach my $name ( $preceding ? names_in($dir, qr/^f/) : () ) {
        my $entry = $preceding->{entries}{$Bpc->fileNameUnmangle($name)};
        next if ( !$entry || $entry->{type} != BPC_FTYPE_DIR );
        return 1 if ( (modification_time("$dir/$name") || 0) > $time );
    }
    return 0;
}

# Return true if BackupPC is probably deleting a backup that is still in the list. The arguments are the
# index of the backup, and a directory for which it does not contain attributes. If this directory, or
# the one that contained it, has been modified since the list was written, the attributes have probably
# been removed. Otherwise, this occurs only if a backup is in progress, or if BackupPC is adding the
# attributes of another backup.
sub is_being_removed
{
    my($state, $index, $location) = @_;
    my $backups = $state->{backups};
    my $backup  = $backups->[$index];

    my $is_merged = $index && merge_time($backups->[$index - 1]);
    return 0 if ( !$is_merged && $index >= $#$backups - 1 && $backups->[-1]{type} eq 'active' );
    my $top = $backup->{location};
    my $dir = $location eq '' ? $top : "$top/$location";
    my $changed;
    while ( !defined($changed = modification_time($dir)) ) {
        return 1 if ( $dir eq $top );
        $dir = dirname($dir);
    }
    return 0 if ( $changed <= $state->{written} || time - $changed > REMOVAL_TIME );

    # The top directory of a backup is also modified on other occasions, for example by a restore. Check
    # whether anything has been removed from it.
    return 0 if ( $dir eq $top && !grep { !-e "$top/$_" } @{$backup->{topNames}} );
    return !merge_time($backup);
}

# If BackupPC is adding the attributes of a deleted backup to the specified one, return the time at
# which this began, and 0 otherwise. BackupPC creates a file before, and removes it afterwards.
sub merge_time
{
    my($backup) = @_;

    return modification_time("$backup->{location}/refCnt/needFsck.del") || 0;
}

# Return true if a backup receives attributes from the next one, because the latter is in progress or
# being deleted.
sub is_receiving
{
    my($state, $backup) = @_;
    my $backups = $state->{backups};

    return 1 if ( $backups->[-1]{type} eq 'active' && $backup->{index} == $#$backups - 1 );
    return merge_time($backup) != 0;
}

# Return the modification time of a file or directory, or undef if it does not exist.
sub modification_time
{
    my($file) = @_;

    return (Time::HiRes::stat($file))[9];
}

# Return the time at which BackupPC has written the attributes of a directory, or 0 if there are none.
sub attrib_time
{
    my($backup, $location, $prefix) = @_;
    my $dir = "$backup->{location}/$location";

    my($file) = find_attrib($dir, $prefix // 'attrib');
    return defined($file) ? modification_time("$dir/$file") || 0 : 0;
}

# Return a string that identifies the version of the attributes that are stored in a directory on disk.
# Without arguments for the attrib file, it is determined first.
sub attrib_version
{
    my($dir, @attrib) = @_;

    @attrib = find_attrib($dir, 'attrib') if ( !@attrib );
    return NO_DIRECTORY if ( !@attrib );
    my($file, $digest) = @attrib;
    return 'no attributes' if ( !defined($file) );
    return defined($digest) ? $file : join('/', $file, modification_time("$dir/$file") || 0);
}

# Return the location of a directory within a BackupPC 4 backup, relative to the directory of the
# backup. BackupPC adds the prefix "f" to each name and encodes special characters. The result
# equals that of the methods fileNameEltMangle() and fileNameMangle() of BackupPC::Lib, which
# require more time because they process each component of the path separately.
sub stored_location
{
    my($share, $path) = @_;
    return '' if ( $share eq '' );

    $share =~ s{([%/\n\r])}{sprintf('%%%02x', ord($1))}eg;
    $path  =~ s{([%\n\r])}{sprintf('%%%02x', ord($1))}eg;
    $path  =~ s{/}{/f}g;
    return "f$share$path";
}

# Return empty attributes for a directory that has none in a filled backup. BackupPC does not
# always store an attrib file for an empty directory, so its absence alone is not an error. If the
# directory has subdirectories, a message is logged. load_backup() handles a missing list of shares.
sub missing_attributes
{
    my($state, $backup, $location) = @_;

    await_renaming($state, $backup);
    my $dir = "$backup->{location}/$location";
    log_error("the list of files is missing from $dir, which contains subdirectories")
      if ( $location ne '' && $backup->{type} ne 'active' && names_in($dir, qr/^f/) );
    return {entries => {}, deleted => [], linked => []};
}

# Return the attributes that a BackupPC 4 backup stores for a directory. If there are none, return 0, or
# undef if the directory does not exist either.
# The result is a hash with the following keys:
#
#   key         Key in the cache, which is missing if the attributes are not cached
#   entries     Files: name => entry. They are shared by all directories with this digest.
#   deleted     Names of the files that the next backup contains, but not this one
#   linked      Names of the hardlinked files, whose attributes are stored separately
#
# The results are retained until the end of the current second, because the differences of a backup
# also apply to all preceding backups up to a filled one, which load_versions() reads in succession.
sub read_attributes
{
    my($backup, $location) = @_;
    my $dir = "$backup->{location}/$location";
    my $now = time;

    if ( $CurrentSecond != $now ) {
        $CurrentSecond = $now;
        %CurrentAttributes = ();
        %CurrentVersions   = ();
    }
    $CurrentAttributes{$dir} = load_attributes($dir, $backup->{compress})
      if ( !exists($CurrentAttributes{$dir}) );
    return $CurrentAttributes{$dir};
}

# Read the attributes in a directory on disk, see read_attributes() for the result. They are retrieved
# from the cache by their digest, because most directories are identical in many backups.
sub load_attributes
{
    my($dir, $compress) = @_;

    foreach ( 1 .. MAX_ATTEMPTS ) {
        my($file, $digest) = my @attrib = find_attrib($dir, 'attrib') or return undef;
        $CurrentVersions{$dir} = attrib_version($dir, @attrib);
        return 0 if ( !defined($file) );
        my $key    = "$compress/" . ($digest || "$dir/$file");
        my $stored = $digest ? cached($Nodes, $key) : undef;
        if ( !$stored ) {
            my $attrib = read_attrib($dir, $file, $digest, $compress);
            if ( !$attrib ) {
                next if ( !-e "$dir/$file" );    # replaced in the meantime
                die("can't read the attributes of $dir\n");
            }
            $stored = new_attributes($attrib->get() || {});
            $stored->{key} = $key;
        }
        remember_attributes($stored);
        return $stored;
    }
    die("the attributes of $dir are changing\n");
}

# Add attributes to the cache, or mark them as recently used.
sub remember_attributes
{
    my($stored) = @_;

    return if ( !$stored->{key} );
    remember($Nodes, $stored->{key}, $stored, 1 + keys(%{$stored->{entries}}));
    return;
}

# Convert the entries supplied by the library to the format described in read_attributes().
sub new_attributes
{
    my($entries) = @_;
    my(@deleted, @linked);

    foreach my $entry ( values(%$entries) ) {
        my $name = delete($entry->{name});    # equals the key
        if ( $entry->{type} == BPC_FTYPE_DELETED ) {
            push(@deleted, $name);
        } elsif ( $entry->{nlinks} ) {
            push(@linked, $name);
        }
    }
    delete(@{$entries}{@deleted});
    return {entries => $entries, deleted => \@deleted, linked => \@linked};
}

# Find the attrib file with the specified prefix in a directory of a BackupPC 4 backup. Return its
# name and digest, nothing if the directory does not exist, or undef if it does not contain such a
# file. The digest is undefined if the name does not contain it, and 0 if there are no attributes. Early
# versions of BackupPC 4 used an empty file instead.
#
# BackupPC first creates an empty file with the prefix and a process ID, such as attrib.1234, renames
# it, and then removes the previous attrib file. The temporary file is ignored, and the newer attrib
# file is used if there are two. As a large directory is not read at once, both can be missed, which
# requires reading it again.
sub find_attrib
{
    my($dir, $prefix) = @_;

    my($file, $dh);
    foreach ( 1 .. MAX_ATTEMPTS ) {
        if ( !opendir($dh, $dir) ) {
            return if ( $! == ENOENT || $! == ENOTDIR );
            die("can't read the directory $dir: $!\n");
        }
        ($file, my @others) = grep { index($_, $prefix) == 0 && !/\.\d+\z/ } readdir($dh);
        foreach my $other ( @others ) {
            my($time, $time_other) = map { modification_time("$dir/$_") || 0 } ($file, $other);
            $file = $other if ( $time_other > $time );
        }
        last if ( defined($file) || time - ((stat($dh))[9] || 0) > 1 );
    }
    return undef if ( !defined($file) );
    my($digest) = $file =~ /_(.+)/;
    $digest = 0 if ( !defined($digest) && is_empty_attrib("$dir/$file") );
    return ($file, $digest);
}

# The original method, which is replaced for BackupPC::View below.
my $LibraryRead = \&BackupPC::XS::Attrib::read;

# Read an attrib file that was found by find_attrib(). Return an object of class
# BackupPC::XS::Attrib, or undef if the attributes are missing or damaged.
#
# The attributes are verified before they are passed to the library, because damaged data can cause
# it to crash or to return wrong attributes. The digest is the MD5 checksum of the attributes, to
# which a number is appended if different data have the same checksum.
sub read_attrib
{
    my($dir, $file, $digest, $compress) = @_;

    my $attrib = BackupPC::XS::Attrib::new($compress);
    return $attrib if ( defined($digest) && $digest eq '0' );
    if ( defined($digest) ) {
        my $stored = $Bpc->MD52Path(pack('H*', $digest), $compress);
        my $found  = BackupPC::XS::FileDigest::digest($stored, $compress);
        return if ( !defined($found) || unpack('H*', $found) ne substr($digest, 0, 32) );
    }
    return if ( !$LibraryRead->($attrib, $dir, $file) );

    # If the attrib file has been removed or replaced in the meantime, the library reports success
    # without any entries, and does not return a digest. The directory would appear to be empty.
    my($found) = $attrib->digest();
    my $is_read = defined($digest) ? length($found // '') : $attrib->count() || -e "$dir/$file";
    return $is_read ? $attrib : undef;
}

# Return the entry of a hardlinked file with the attributes that are stored by inode number. The
# arguments are the state of the host, the entry in the directory, the backup to which the file belongs,
# and the later backups up to the one that contains the entry. The first of these backups that has
# attributes for the inode applies.
sub linked_entry
{
    my($state, $entry, @backups) = @_;

    foreach my $i ( 0 .. $#backups ) {
        my $attributes = inode_attributes($state, $backups[$i], $entry->{inode}) or next;
        return {%$entry, xattr => undef, %$attributes} if ( !$i || $backups[$i]{type} ne 'active' );

        # If a backup is in progress, it can contain new attributes, whereas the previous ones are
        # written to the preceding backup later, see pending_changes().
        my($dir, $prefix) = inode_location($entry->{inode});
        my $changed = attrib_time($backups[$i], $dir, $prefix);
        return {%$entry, xattr => undef, %$attributes}
          if ( $changed < change_time($state, $backups[$i]) );
        my $is_complete = attrib_time($backups[$i - 1], $dir, $prefix) > $changed;

        # They can also have been written since the search above.
        my $previous = inode_attributes($state, $backups[$i - 1], $entry->{inode});
        return {%$entry, xattr => undef, %{$previous || $attributes}}
          if ( $previous || $is_complete );
        return {%$entry, xattr => undef, %$attributes, uncertain => 1};
    }
    return {%$entry, uncertain => 1} if ( is_receiving($state, $backups[-1]) );
    return {%$entry, damaged => !length($entry->{digest} // '')};
}

# Return the attributes of an inode in a backup, or undef if it does not contain any. If they cannot
# be read, return only the key damaged.
#
# The class BackupPC::XS::AttribCache is not used, because it is made for writing. If extended
# attributes were stored by an early version of BackupPC::XS, it rewrites the file in the current
# format, but does not count the reference to the new pool file. BackupPC_nightly would then delete
# it, and the contents of the hardlinked files would be lost.
sub inode_attributes
{
    my($state, $backup, $inode) = @_;

    # The key of an inode is its number in hexadecimal format, starting with the least significant byte
    # and without trailing zero bytes.
    my($location, $prefix) = inode_location($inode);
    my $dir = "$backup->{location}/$location";
    (my $key = unpack('H*', pack('Q<', $inode))) =~ s/(?<=..)(?:00)+$//;

    my $attrib = cached($InodeFiles, "$dir/$prefix");
    for ( my $attempt = 1 ; !$attrib ; $attempt++ ) {
        my($file, $digest) = find_attrib($dir, $prefix);
        $attrib = read_attrib($dir, $file // $prefix, $file ? $digest : 0, $backup->{compress});
        next if ( $attrib || ($attempt < MAX_ATTEMPTS && !-e "$dir/$file") );
        log_error("can't read the attributes of hardlinked files in $dir/$file");
        return {damaged => 1};
    }

    # A backup in progress also adds attributes to the preceding backup.
    my $backups = $state->{backups};
    my $current = $backups->[-1]{type} eq 'active' ? $#$backups - 1 : @$backups;
    remember($InodeFiles, "$dir/$prefix", $attrib, 1) if ( $backup->{index} < $current );
    my $attributes = $attrib->get($key) or return;
    delete($attributes->{name});
    return $attributes;
}

# Return the location of the attributes of an inode within a backup: the directory, and the prefix of
# the attrib file. Each file contains the attributes of 1024 inodes.
sub inode_location
{
    my($inode) = @_;

    my $dir = sprintf('inode/%02x', ($inode >> 17) & 0x7F);
    return ($dir, sprintf('attrib%02x', ($inode >> 10) & 0x7F));
}

# Directories on disk whose attributes could not be read since the list was last cleared.
my @UnreadableDirs;

# Implementation of stored_files() for backups of BackupPC 3.
sub view_files
{
    my($state, $backup, $share, $path) = @_;
    my $view = $state->{view};

    @UnreadableDirs = ();
    undef($view->{dir});    # prevents BackupPC::View from reusing an incomplete result
    my $files = $view->dirAttrib($backup->{num}, $share, $path) || {};

    # BackupPC 3 stores files under their own names. They are available even if the attrib file is
    # damaged, but not if the directory is unreadable.
    log_error($_) foreach ( splice(@{$view->{error}}) );
    my @failed = grep { is_unreadable($_) } @UnreadableDirs;
    die("can't read the directory $failed[0]\n") if ( @failed );

    # The hash is copied because BackupPC::View retains a reference to it. Unused keys are removed
    # to reduce memory usage by about one third.
    my %entries = %$files;
    foreach my $entry ( values(%entries) ) {
        delete(@{$entry}{qw(name relPath backupNum)});
        delete($entry->{fullPath}) if ( length($entry->{digest}) );
    }
    return {entries => \%entries};
}

# Replacement for the method read() of BackupPC::XS::Attrib when it is called by BackupPC::View. It
# differs from the original in two respects:
#
#   - The original renames an empty file called attrib to attrib_0. This function returns an empty
#     directory instead, without modifying the backup.
#   - The original reports a directory without read permission as empty. This function fails, and
#     records the directory, because BackupPC::View does not report all errors.
{
    no warnings 'redefine';
    *BackupPC::XS::Attrib::read = sub {
        my($attrib, $dir, $file) = @_;

        $file = 'attrib' if ( !defined($file) );
        return 1 if ( $file eq 'attrib' && is_empty_attrib("$dir/$file") );
        my $ok = $LibraryRead->($attrib, $dir, $file)
          && ($attrib->count() > 0 || !is_unreadable($dir));
        push(@UnreadableDirs, $dir) if ( !$ok );
        return $ok;
    };
}

# Return true if a directory exists but cannot be read.
sub is_unreadable
{
    my($dir) = @_;

    use filetest 'access';    # query the kernel, which also considers ACLs
    return !-r $dir && $! != ENOENT && $! != ENOTDIR;
}

# Return true if a file exists and has no contents. A compressed file without contents consists of
# a few bytes, and larger files do not have to be read.
sub is_empty_attrib
{
    my($file) = @_;

    my $size = (stat($file))[7];
    return 0 if ( !defined($size) || !-f _ || $size > 16 );
    return 1 if ( $size == 0 );
    my $zio = BackupPC::XS::FileZIO::open($file, 0, 1) or return 0;
    my $length = $zio->read(\my $data, 1);
    $zio->close();
    return $length == 0;
}

#------------------------------------------------------------------------------------------
# DIRECTORY LOADING
#
# A loaded directory is a hash with the following keys. Only 'entries' is always present.
#
#   entries     Contents of the directory: name => entry
#   size        Size in the cache, if it is not the number of entries: the entries that belong to
#               the parts are not included
#   parts       Attributes that supply the entries, see read_attributes()
#   layers      Sources of the entries: a list of [share, path within the share]
#   backup      Record of the backup in the 'backups' file
#   host        Name of the host
#   generation  Generation of the host state from which the directory was loaded
#   uncertain   Directory in a backup: true if BackupPC is changing the stored attributes, so that
#               only its subdirectories are accessible, see pending_changes()
#   volatile    True if the directory depends on the backups of all hosts. Such directories are
#               reloaded instead of being checked for changes.
#   expires     Directory in a backup in progress, or with uncertain contents, or with versions that
#               could not be loaded completely: time at which it is loaded again
#   checked     Time at which the directory was last verified to be current
#
# A share is located at the path given by its name, and can therefore be inside another share.
# With the shares "/" and "/boot/firmware", for example, the directory /boot of the first share
# also has to contain the second share. Such directories are merged from multiple layers.
#------------------------------------------------------------------------------------------

# Top-level directories with the history of files: name => hash with the following keys:
#
#   isSame       Function that returns true if two entries belong to the same version
#   directories  True if the history includes the versions of directories
my %Histories = (
    'versions'          => {isSame => \&same_contents, directories => 0},
    'versions-metadata' => {isSame => \&same_metadata, directories => 1},
);

# Load the root directory.
sub load_root
{
    my @names   = (qw(all latest oldest), keys(%Histories));
    my %entries = map { $_ => virtual_dir(undef, list => $_) } @names;
    return {entries => \%entries};
}

# Load one of the top-level directories, which contain an entry for each host: a directory in
# "all" and the histories, or a symlink to a backup in "latest" and "oldest".
sub load_hosts
{
    my($list) = @_;
    my $links = $list eq 'latest' || $list eq 'oldest';
    my %entries;

    # HostInfoRead() returns an empty list if it cannot read the file.
    my $hosts = $Bpc->HostInfoRead();
    if ( !%$hosts && !open(my $fh, '<', $Bpc->ConfDir() . "/hosts") ) {
        die("can't read the list of hosts: $!\n");
    }
    foreach my $host ( grep { is_selected($_) } keys(%$hosts) ) {
        if ( $links ) {
            my $backup = host_state($host)->{$list} or next;
            $entries{$host} = virtual_link("../all/$host/$backup->{num}", $backup->{startTime});
        } else {
            my @extra = $Histories{$list} ? (history => $list, versions => '') : ();
            $entries{$host} = virtual_dir(undef, host => $host, @extra);
        }
    }
    return {entries => \%entries, volatile => $links};
}

# Load a host directory, which contains the backups and the symlinks to them.
sub load_host
{
    my($state) = @_;
    my %entries;

    foreach my $backup ( @{$state->{backups}} ) {
        my($num, $start) = @{$backup}{qw(num startTime)};
        $entries{$num} = virtual_dir($start, backup => $backup);
        $entries{$backup->{dateName}} = virtual_link($num, $start);
    }
    foreach my $name ( qw(oldest latest) ) {
        my $backup = $state->{$name} or next;
        $entries{$name} = virtual_link($backup->{num}, $backup->{startTime});
    }
    return {entries => \%entries};
}

# Load the top directory of a backup. The shares are arranged in a tree with nodes of the form
# { layers => [layers of the shares at this location], entry => attributes of the first of them,
# below => { name => node } }. Several shares can have the same location, for example "home" and
# "/home".
sub load_backup
{
    my($state, $backup) = @_;
    my $tree = {layers => [], below => {}};

    # BackupPC 4 stores the shares as entries of a directory at the top of the backup. Method
    # shareList() of BackupPC::View is not used for these backups, because it can return the
    # shares of the backup for which it was previously called.
    my $list =
      $backup->{isLegacy}
      ? {entries => {map { $_ => undef } $state->{view}->shareList($backup->{num})}}
      : stored_files($state, $backup, '', '');
    my $shares = $list->{entries};
    if ( !%$shares && $backup->{type} ne 'active' && has_share_directories($state, $backup) ) {
        die("the list of shares is missing from backup $backup->{num} of $state->{host}\n");
    }

    foreach my $share ( sort(keys(%$shares)) ) {
        my $node = $tree;
        foreach my $name ( split(/[\\\/]+/, $share) ) {
            next if ( $name eq '' || $name eq '.' || $name eq '..' );
            $node = $node->{below}{$name} ||= {layers => [], below => {}};
        }
        push(@{$node->{layers}}, [$share, '']);
        $node->{entry} ||= $shares->{$share};
    }
    my $dir = load_layers($state, $backup, $tree->{layers}, $tree);
    @{$dir}{qw(uncertain expires)} = @{$list}{qw(uncertain expires)} if ( $list->{uncertain} );
    return $dir;
}

# Return true if a backup contains share directories on disk. A backup that is stored as a set of
# differences also depends on the later backups up to the next one that is stored in full. The names
# of shares, files and directories are stored with the prefix "f".
sub has_share_directories
{
    my($state, $backup) = @_;

    my $backups = $state->{backups};
    foreach my $source ( @{$backups}[$backup->{index} .. $#$backups] ) {
        return 1 if ( names_in($source->{location}, qr/^f/) );
        last if ( !$source->{noFill} );
    }
    return 0;
}

# Load a directory in a backup, by merging its layers and adding the shares directly below it.
sub load_layers
{
    my($state, $backup, $layers, $tree) = @_;
    my $below = $tree ? $tree->{below} : {};

    if ( @$layers == 1 && !%$below ) {
        # Most directories have a single layer. Their entries do not need a 'layers' key, as
        # child_layers() derives the layers from those of the directory.
        my $files = stored_files($state, $backup, @{$layers->[0]});
        return {%$files, layers => $layers, backup => $backup};
    }

    my(%entries, %status);
    foreach my $layer ( @$layers ) {
        my($share, $path) = @$layer;
        my $stored = stored_files($state, $backup, $share, $path);
        my $files  = $stored->{entries};
        $status{$_} ||= $stored->{$_} foreach ( qw(uncertain expires) );
        foreach my $name ( sort(keys(%$files)) ) {
            add_entry(\%entries, $name, {%{$files->{$name}}, layers => [[$share, "$path/$name"]]});
        }
    }
    foreach my $name ( sort(keys(%$below)) ) {
        my $node = $below->{$name};
        my %own  = $node->{entry} ? (%{$node->{entry}}, share => 1) : ();
        my $new  = virtual_dir(
            $backup->{startTime}, %own,
            layers => $node->{layers},
            tree   => $node,
        );
        add_entry(\%entries, $name, $new);
    }
    return {entries => \%entries, layers => $layers, backup => $backup, %status};
}

# Add an entry to a directory that is merged from multiple layers. Directories with the same name
# are combined, and have the attributes of the first, unless the second is the top directory of a
# share. Any other conflict is resolved by appending a suffix to the name of the added entry.
sub add_entry
{
    my($entries, $name, $new) = @_;

    my $old = $entries->{$name};
    if ( $old && $old->{type} == BPC_FTYPE_DIR && $new->{type} == BPC_FTYPE_DIR ) {
        $entries->{$name} = {
            %{$new->{share} ? $new : $old},
            layers => [@{$old->{layers}}, @{$new->{layers}}],
            tree   => $old->{tree} || $new->{tree},
        };
        return;
    }
    $entries->{unused_name($entries, $name)} = $new;
    return;
}

# Return the layers of entry $name in directory $dir.
sub child_layers
{
    my($dir, $name, $entry) = @_;

    return $entry->{layers} if ( $entry->{layers} );
    my($share, $path) = @{$dir->{layers}[0]};
    return [[$share, "$path/$name"]];
}

#------------------------------------------------------------------------------------------
# FILE VERSIONS
#
# Every path below /versions/HOST is a directory, whose contents are collected from all backups
# of the host. For each backup in which the path is a directory, the names in that directory are
# added as subdirectories. For each backup in which the path is a file that differs from the
# preceding version, a symlink to the file is added. A path that was a file in some backups and
# a directory in others contains both.
#
# /versions-metadata has the same structure, but its symlinks represent changes of metadata.
# They are also added for directories.
#------------------------------------------------------------------------------------------

# Load the directory for a path in one of the %Histories. The path is empty for the root of the
# host, and otherwise starts with a slash.
sub load_versions
{
    my($state, $history, $path) = @_;
    my($is_same, $has_directories) = @{$Histories{$history}}{qw(isSame directories)};
    my(%entries, @links, $previous, $expires);
    my $known = {};    # contents of the directory in the preceding backup

    # Relative links remain valid if the filesystem is accessed through another path.
    my $all = '../' x (2 + ($path =~ tr{/}{})) . 'all';

    my $backups = $state->{backups};    # retains the list if it is replaced during the loop
    foreach my $backup ( @$backups ) {
        next if ( $backup->{type} eq 'active' );

        # Skip a backup in which the path is damaged, so that the other versions remain
        # accessible. Loading can take several seconds, and is not repeated on every access.
        my $location = "/$state->{host}/$backup->{num}$path";
        my($entry, $dir);
        my $ok = eval {
            ($entry) = find_entry("/all$location");
            $dir = get_directory("/all$location") if ( $entry && $entry->{type} == BPC_FTYPE_DIR );
            check_certainty($dir) if ( $dir );
            1;
        };
        if ( !$ok ) {
            log_error($@) if ( !ref($@) );
            $expires = time + RETRY_TIME;
        }
        next if ( !$ok || !$entry );

        # The root of the host has no versions, as BackupPC does not store its attributes.
        if ( (!$dir || ($has_directories && $path ne ''))
            && !($previous && $is_same->($previous, $entry)) ) {
            push(@links, [$backup->{dateName}, virtual_link("$all$location", $entry->{mtime})]);
            $previous = $entry;
        }
        next if ( !$dir || $dir->{entries} == $known );    # shared by identical directories
        $known = $dir->{entries};
        foreach my $name ( keys(%$known) ) {
            # Backups are processed in chronological order, so the latest time is retained.
            my $found   = $known->{$name};
            my $version = $entries{$name} ||=
              virtual_dir(undef, history => $history, versions => "$path/$name");
            $version->{mtime} = $found->{mtime};
            restrict_access($version, $found) if ( $found->{type} == BPC_FTYPE_DIR );
        }
    }
    add_entry(\%entries, @$_) foreach ( @links );
    return {entries => \%entries, expires => $expires};
}

# Apply the owner and permissions of a directory in a backup to the corresponding directory in a
# history, which would otherwise reveal the names in private directories. Since it contains the
# names of all backups, access is granted only to users who have it in each of them. If the owner or
# group differs between backups, a user can belong to different classes, so that the permissions
# common to these classes apply.
sub restrict_access
{
    my($version, $found) = @_;
    my $mode = $found->{mode} & 07777;

    # The group permissions of a directory with an ACL are the mask, and not those of the group.
    $mode &= ~S_IRWXG if ( $found->{xattr} && kernel_acls($found)->{'system.posix_acl_access'} );

    if ( $version->{restricted} ) {
        my($user, $group, $other) = map { ($version->{mode} >> $_) & 7 } (6, 3, 0);
        if ( $version->{uid} != $found->{uid} ) {
            $user = $group = $other = $user & $group & $other;
        } elsif ( $version->{gid} != $found->{gid} ) {
            $group = $other = $group & $other;
        }
        $mode &= $user << 6 | $group << 3 | $other;
    }
    @{$version}{qw(mode uid gid restricted)} = ($mode, @{$found}{qw(uid gid)}, 1);
    return;
}

# Return true if two entries, neither of which is a directory, have the same contents.
sub same_contents
{
    my($first, $second) = @_;

    return 0 if ( $first->{type} != $second->{type} || $first->{size} != $second->{size} );
    return 1 if ( $first->{size} == 0 && $first->{type} == BPC_FTYPE_FILE );
    if ( length($first->{digest} // '') && length($second->{digest} // '') ) {
        return $first->{digest} eq $second->{digest};
    }
    return $first->{mtime} == $second->{mtime};    # no digest in BackupPC 3 backups
}

# Return true if two entries have the same type, owner, group, permissions and extended attributes.
sub same_metadata
{
    my($first, $second) = @_;

    return 1 if ( $first == $second );    # shared by identical directories
    return 0 if ( grep { $first->{$_} != $second->{$_} } qw(type mode uid gid) );
    return 1 if ( !$first->{xattr} && !$second->{xattr} );
    my($old, $new) = map { visible_xattrs($_) } ($first, $second);
    return 0 if ( keys(%$old) != keys(%$new) );
    return !grep { !defined($new->{$_}) || $old->{$_} ne $new->{$_} } keys(%$old);
}

#------------------------------------------------------------------------------------------
# DIRECTORY CACHE
#
# Loaded directories are cached by path. Before a cached directory is used, it is verified to be
# current, at most once per second.
#
# The cache also contains the attributes of which the directories consist. As many directories share
# the same entries, for example in different backups, these are counted only once, as part of the
# attributes.
#------------------------------------------------------------------------------------------

my $HostsSignature = '';    # version of the hosts file that is in use
my $HostsChecked   = 0;     # time of the last check of the hosts file

# Clear the cache if the hosts file has changed.
sub check_hosts_file
{
    my $now = time;
    return if ( $HostsChecked == $now );
    $HostsChecked = $now;
    my $signature = file_signature($Bpc->ConfDir() . "/hosts");
    return if ( $signature eq $HostsSignature );
    $HostsSignature = $signature;
    clear_cache($Nodes);
    return;
}

# Return the directory at $path, or nothing if it does not exist.
sub get_directory
{
    my($path) = @_;
    my $now = time;

    # Consecutive requests usually concern the same directory. Avoid all checks in this case.
    my $dir = $Nodes->{recent}{$path};
    return $dir if ( $dir && $dir->{checked} == $now );

    check_hosts_file();
    $dir = cached($Nodes, $path);
    if ( !$dir || !is_current($dir) ) {
        $dir = load_directory($path) or return;
    }
    $dir->{checked} = $now;

    # The attributes remain in memory as long as the directory. Do not remove them before it.
    remember($Nodes, $path, $dir, $dir->{size} || 1 + keys(%{$dir->{entries}}));
    remember_attributes($_) foreach ( @{$dir->{parts} || []} );
    return $dir;
}

# Return true if a cached directory is based on the current backup list of its host.
sub is_current
{
    my($dir) = @_;

    return 0 if ( $dir->{volatile} || ($dir->{expires} && time >= $dir->{expires}) );
    my $host = $dir->{host};
    return !defined($host) || host_state($host)->{generation} == $dir->{generation};
}

# Load the directory at $path. If the backup list of the host changes in the meantime, the result
# can be a mixture of different states, and the directory is loaded again.
sub load_directory
{
    my($path) = @_;

    return load_root() if ( $path eq '/' );
    foreach ( 1 .. MAX_ATTEMPTS ) {
        my($entry, $parent, $name) = find_entry($path);
        return if ( !$entry || $entry->{type} != BPC_FTYPE_DIR );
        return load_hosts($entry->{list}) if ( defined($entry->{list}) );

        my $host  = defined($entry->{host}) ? $entry->{host} : $parent->{host};
        my $state = host_state($host);
        die({errno => $state->{error}}) if ( $state->{error} );
        my $generation = $state->{generation};
        next if ( ($parent->{generation} // $generation) != $generation );

        my $dir = load_contents($state, $entry, $parent, $name);
        next if ( has_changed($state, $generation) );
        @{$dir}{qw(host generation)} = ($host, $generation);
        $dir->{expires} = time + RETRY_TIME
          if ( $dir->{backup} && $dir->{backup}{type} eq 'active' );
        return $dir;
    }
    die("the backups are changing\n");
}

# Load the directory that is described by an entry, whose keys determine its type.
sub load_contents
{
    my($state, $entry, $parent, $name) = @_;

    return load_versions($state, @{$entry}{qw(history versions)}) if ( $entry->{history} );
    return load_host($state) if ( defined($entry->{host}) );
    return load_backup($state, $entry->{backup}) if ( $entry->{backup} );
    my $layers = child_layers($parent, $name, $entry);
    return load_layers($state, $parent->{backup}, $layers, $entry->{tree});
}

# Look up a path. Return its entry, the directory that contains it and its name in that directory,
# or an empty list if the path does not exist.
sub find_entry
{
    my($path) = @_;

    return (virtual_dir(undef), {}, '') if ( $path eq '/' );
    my $i    = rindex($path, '/');
    my $name = substr($path, $i + 1);
    my $dir  = get_directory($i ? substr($path, 0, $i) : '/') or return;
    my $entry = $dir->{entries}{$name};
    check_certainty($dir, $entry);
    return if ( !$entry );
    if ( $entry->{type} == BPC_FTYPE_HARDLINK ) {
        $entry = $dir->{entries}{$name} = resolve_hardlink($dir, $name, $entry);
    }
    return ($entry, $dir, $name);
}

# Fail if the attributes of a directory are uncertain, because BackupPC is changing them. If the entry
# of a subdirectory is specified, it remains accessible, as its contents are checked separately.
sub check_certainty
{
    my($dir, $entry) = @_;

    return if ( !$dir->{uncertain} && !($entry && $entry->{uncertain}) );
    return if ( $entry && $entry->{type} == BPC_FTYPE_DIR );
    log_error("BackupPC is changing backup $dir->{backup}{num} of $dir->{host}: some of its directories"
          . " are not accessible at the moment");
    die({errno => EBUSY});
}

# Return the entry of the file to which a BackupPC 3 hardlink refers. The hardlink is stored as a
# file that contains the path of its target within the share.
sub resolve_hardlink
{
    my($dir, $name, $entry) = @_;

    my $share = child_layers($dir, $name, $entry)->[0][0];
    my $view  = host_state($dir->{host})->{view};
    foreach ( 1 .. MAX_HARDLINKS ) {
        (my $path = read_whole($entry)) =~ s{^(?:\.?/+)+}{};    # tar can store "./etc/fstab"
        $entry = $view->fileAttrib($dir->{backup}{num}, $share, "/$path")
          or die("the target of the hardlink is missing: /$path\n");
        return $entry if ( $entry->{type} != BPC_FTYPE_HARDLINK );
    }
    die("the target of the hardlink is another hardlink\n");
}

#------------------------------------------------------------------------------------------
# FILE CONTENTS
#------------------------------------------------------------------------------------------

# Open the pool file, or the file in a BackupPC 3 backup, with the contents of an entry. Return
# undef on failure, with the error in $!. An entry whose contents are not known causes an exception,
# because it would otherwise appear to be an empty file.
sub open_contents
{
    my($entry) = @_;

    # Only files of BackupPC 3 backups have a path. If it is /dev/null, there are no contents.
    my $file = $entry->{fullPath} // '/dev/null';
    if ( length($entry->{digest} // '') ) {
        $file = $Bpc->MD52Path($entry->{digest}, $entry->{compress});
    } elsif ( $entry->{damaged} ) {
        die("the attributes of this hardlinked file are missing\n");
    } elsif ( $file eq '/dev/null' && $entry->{size} ) {
        die("the backup does not include the contents of this file ($entry->{size} bytes)\n");
    }
    my $zio = BackupPC::XS::FileZIO::open($file, 0, $entry->{compress});
    if ( !defined($zio) ) {
        my $error = $!;
        log_error("can't open $file: $error");

        # The file exists in the backup. If the error was ENOENT, applications such as rsync and tar
        # would assume that the file has been deleted in the meantime, and ignore it.
        $! = $error == ENOENT ? EIO : $error;
    }
    return $zio;
}

# Return the contents of a symlink, device file or BackupPC 3 hardlink.
sub read_whole
{
    my($entry) = @_;

    my $zio    = open_contents($entry) or die({errno => $! + 0});
    my $length = $zio->read(\my $data, MAX_LINK_DATA);
    my $rest   = $length > 0 ? $zio->read(\my $unused, 1) : 0;    # verifies the checksum
    $zio->close();
    my $is_wrong_link = $entry->{type} == BPC_FTYPE_SYMLINK && length($entry->{digest} // '')
      && $length != $entry->{size};
    die("the stored contents are damaged\n") if ( $length < 0 || $rest || $is_wrong_link );
    return $length ? $data : '';
}

# Return the device number of a device file. BackupPC stores it as the string "major,minor".
sub device_number
{
    my($entry) = @_;

    if ( !defined($entry->{rdev}) ) {
        my $data = read_whole($entry);
        $entry->{rdev} = $data =~ /(\d+),(\d+)/ ? make_dev($1, $2) : 0;
    }
    return $entry->{rdev};
}

# Combine a major and a minor number in the format of makedev() on Linux.
sub make_dev
{
    my($major, $minor) = @_;

    return (($major & 0xFFF) << 8) | ($minor & 0xFF) | (($minor & 0xFFF00) << 12);
}

#------------------------------------------------------------------------------------------
# ACLS
#
# BackupPC stores an ACL as an extended attribute, in a format that depends on the transfer
# method. Applications such as getfacl expect the binary format of the Linux kernel, under a
# different attribute name. The stored ACLs are decoded into lists of [tag, permissions, id],
# from which the kernel format is generated.
#------------------------------------------------------------------------------------------

# Kernel attribute => stored attributes and their decoders, in order of preference.
my %AclSources = (
    'system.posix_acl_access' => [
        ['user.gtar.%aacl',  \&acl_from_text],
        ['user.rsync.%aacl', \&acl_from_rsync],
    ],
    'system.posix_acl_default' => [
        ['user.gtar.%dacl',  \&acl_from_text],
        ['user.rsync.%dacl', \&acl_from_rsync],
    ],
);

# ACL tags defined in linux/posix_acl.h. The first tag applies to the owner or group of the file,
# and the second to a user or group that is specified by its ID.
my %AclTags = (
    user  => [0x01, 0x02],
    group => [0x04, 0x08],
    mask  => [0x10],
    other => [0x20],
);

use constant {
    ACL_VERSION     => 2,             # version of the kernel format, see linux/posix_acl_xattr.h
    ACL_NO_ID       => 0xFFFFFFFF,    # ID of entries without a specific user or group
    RSYNC_ACL_UNSET => 0x80,          # rsync: permissions that are not stored
    RSYNC_ACL_USER  => 0x80000000,    # rsync: flag that distinguishes users from groups
};

my %KnownIds;    # "user" or "group" => {name => ID, or undef if the name does not exist}

# Return the ACLs of an entry in kernel format: attribute name => value. The result is cached in
# the entry.
sub kernel_acls
{
    my($entry) = @_;

    return $entry->{acls} ||= do {
        my %acls;
        foreach my $name ( keys(%AclSources) ) {
            foreach my $source ( @{$AclSources{$name}} ) {
                my($stored, $decode) = @$source;
                next if ( !defined($entry->{xattr}{$stored}) );
                my $mode = $name eq 'system.posix_acl_access' ? $entry->{mode} || 0 : undef;
                my @acl  = $decode->($entry->{xattr}{$stored}, $mode) or next;
                $acls{$name} = pack('V (vvV)*', ACL_VERSION, map { @$_ } @acl);
                last;
            }
        }
        \%acls;
    };
}

# Return the extended attributes of an entry: name => value. A stored ACL that has been converted is
# left out, because applications would add it to restored files.
sub visible_xattrs
{
    my($entry) = @_;
    return {} if ( !$entry->{xattr} );

    my $acls   = kernel_acls($entry);
    my %xattrs = (%{$entry->{xattr}}, %$acls);
    delete(@xattrs{map { $_->[0] } map { @{$AclSources{$_}} } keys(%$acls)});
    return \%xattrs;
}

# Return the ID of a user or group, or undef if the name does not exist. The result is retained,
# because a query of a directory service can delay all requests.
sub find_id
{
    my($kind, $name) = @_;
    my $ids = $KnownIds{$kind} ||= {};

    $ids->{$name} = $kind eq 'user' ? getpwnam($name) : getgrnam($name)
      if ( !exists($ids->{$name}) );
    return $ids->{$name};
}

# Decode the text format of tar, which consists of items such as "user::rwx", "group:staff:r-x"
# and "mask::r--", separated by newlines or commas. An optional fourth field contains the
# numeric ID.
sub acl_from_text
{
    my($text) = @_;
    my @acl;

    foreach my $item ( split(/[\n,]/, $text) ) {
        $item =~ s/\s*(#.*)?$//;
        my($kind, $who, $letters, $id) = split(/:/, $item);
        my $tags = $AclTags{defined($kind) ? $kind : ''};
        next if ( !$tags || !defined($letters) );

        my $permissions = 0;
        $permissions |= 4 if ( $letters =~ /r/ );
        $permissions |= 2 if ( $letters =~ /w/ );
        $permissions |= 1 if ( $letters =~ /x/ );
        if ( $who eq '' ) {
            push(@acl, [$tags->[0], $permissions, ACL_NO_ID]);
            next;
        }
        next if ( !defined($tags->[1]) );
        $id = $who if ( !defined($id) && $who =~ /^\d+$/ );
        $id = find_id($kind, $who) if ( !defined($id) );
        if ( !defined($id) ) {
            log_error("ACL entry left out: there is no $kind called $who on this system");
            next;
        }
        push(@acl, [$tags->[1], $permissions, $id]);
    }
    return @acl;
}

# Decode the format of rsync, which consists of 32-bit little-endian integers: the permissions of
# the owner, group, mask and others, followed by pairs of an ID and permissions for specific
# users and groups. Permissions that equal the file mode are not stored. $mode is undefined for a
# default ACL, which does not depend on it.
sub acl_from_rsync
{
    my($data, $mode) = @_;

    return if ( length($data) < 16 || length($data) % 8 );
    my($owner, $group, $mask, $other, @named) = unpack('V*', $data);
    if ( defined($mode) ) {
        $mode &= 0777;    # otherwise, the setgid bit could result in the value RSYNC_ACL_UNSET
        $owner = $mode >> 6 if ( $owner == RSYNC_ACL_UNSET );
        $group = $mode >> 3 if ( $group == RSYNC_ACL_UNSET );
        $other = $mode      if ( $other == RSYNC_ACL_UNSET );

        # The mask, which is required for specific users or groups, equals the group permissions of
        # the file mode. The stored value is unreliable: if the ACLs of several files differ only in
        # the mask, rsync transfers one of them, and BackupPC stores it for all of these files.
        $mask = ($mode >> 3) & 7 if ( $mask != RSYNC_ACL_UNSET || @named );
    }

    my(@users, @groups);
    while ( my($id, $access) = splice(@named, 0, 2) ) {
        if ( $access & RSYNC_ACL_USER ) {
            push(@users, [$AclTags{user}[1], $access & 7, $id]);
        } else {
            push(@groups, [$AclTags{group}[1], $access & 7, $id]);
        }
    }

    # The kernel requires this order.
    return (
        [$AclTags{user}[0], $owner & 7, ACL_NO_ID], @users,
        [$AclTags{group}[0], $group & 7, ACL_NO_ID], @groups,
        $mask == RSYNC_ACL_UNSET ? () : [$AclTags{mask}[0], $mask & 7, ACL_NO_ID],
        [$AclTags{other}[0], $other & 7, ACL_NO_ID],
    );
}

#------------------------------------------------------------------------------------------
# FUSE OPERATIONS
#
# All operations return a negative error number on failure.
#------------------------------------------------------------------------------------------

# Attributes that the kernel has received for files that can change: path => reference to a string, see
# needs_refresh()
my $Reported = new_cache(\MAX_REPORTED);

# Return the attributes of a file.
sub fuse_getattr
{
    my($path) = @_;

    my($entry, $dir) = find_entry($path);
    return -ENOENT() if ( !$entry );
    my $reported = cached($Reported, $path);
    if ( $reported || can_change($dir->{backup}) ) {
        my $version = attribute_version($entry);
        $reported = \$version if ( !$reported || $$reported ne $version );
        remember($Reported, $path, $reported, 1);
    }
    return entry_stat($path, $entry, $dir);
}

# Return the target of a symlink.
sub fuse_readlink
{
    my($path) = @_;

    my($entry, $dir) = find_entry($path);
    return -ENOENT() if ( !$entry );
    return -EINVAL() if ( $entry->{type} != BPC_FTYPE_SYMLINK );
    return $entry->{target} if ( defined($entry->{target}) );

    my $target = read_whole($entry);
    if ( $CorrectLinks && $target =~ m{^/} ) {
        $target =~ s{^(?:/+\.\.?(?=/|\z))+}{};    # the parent directory of "/" is "/" itself
        $target = "$MountPoint/all/$dir->{host}/$dir->{backup}{num}$target";
    }
    return $target;
}

# Return the contents of a directory. The type and inode number of each entry are included, which
# allows applications such as find to omit a lookup of each file. FUSE ignores the remaining
# attributes.
sub fuse_readdir
{
    my($path) = @_;

    # The directory existed when it was opened, so the backup has been removed since. The error
    # ENOENT would indicate the end of the directory, which would therefore appear to be empty.
    my $dir = get_directory($path) or return -ESTALE();
    check_certainty($dir);
    my $entries = $dir->{entries};
    my $prefix  = $path eq '/' ? '/' : "$path/";
    my @list    = ('.', '..');
    foreach my $name ( keys(%$entries) ) {
        my $entry = $entries->{$name};
        my $inode = inode_number($prefix . $name, $entry, $dir);
        my @stat  = (0, $inode, $ModeOfType{$entry->{type}}, 1, 0, 0, 0, 0, 0, 0, 0, BLOCK_SIZE, 0);
        push(@list, [0, $name, \@stat]);
    }
    return (@list, 0);
}

# The number of open files is limited, because the BackupPC libraries report a directory as empty if
# no file descriptor is available for reading it.
my $OpenFiles    = 0;
my $MaxOpenFiles = max(1, (POSIX::sysconf(POSIX::_SC_OPEN_MAX()) || 1024) - RESERVED_FILES);


# Return true if the attributes of the files in a backup can differ from those that the kernel has
# cached. Files change only while a backup is in progress, or if BackupPC continues a partial backup.
sub can_change
{
    my($backup) = @_;
    return 0 if ( !$backup );

    my($timeout) = ($MountOptions{attr_timeout} // '') =~ /([\d.]+)/;
    $timeout = 1 + int($timeout // 1);
    return $backup->{type} =~ /^(?:partial|active)$/ || time - $backup->{changed} <= $timeout;
}

# Return a string that identifies the version of a file.
sub attribute_version
{
    my($entry) = @_;

    return join('/', map { $_ // '' } @{$entry}{qw(size mtime digest)});
}

# Return true if the kernel may have outdated attributes of a file.
#
# If a file has grown, applications would read it only up to the previous size until attr_timeout
# expires. If opening a file fails with ESTALE, the kernel requests the attributes and repeats the
# operation, which applications do not notice. As the kernel repeats it only once, the second attempt
# must succeed, even if many other files are opened in the meantime. The version that the kernel has
# received is therefore remembered in fuse_getattr(), immediately before the second attempt.
sub needs_refresh
{
    my($path, $entry, $backup) = @_;
    return 0 if ( !can_change($backup) );

    my $reported = cached($Reported, $path);
    return !$reported || $$reported ne attribute_version($entry);
}

# Open a file. The file handle is a hash with the following keys:
#
#   zio         BackupPC::XS::FileZIO object, which is missing for an empty file
#   position    Number of bytes that have been read
#   size        Size of the file as recorded in the backup
sub fuse_open
{
    my($path) = @_;

    my($entry, $dir) = find_entry($path);
    return -ENOENT() if ( !$entry );
    return -ESTALE() if ( needs_refresh($path, $entry, $dir->{backup}) );
    if ( !$entry->{size} && !$entry->{damaged} ) {
        my $digest = $entry->{digest} // '';
        die("the contents of this empty file are not empty\n")
          if ( $entry->{type} == BPC_FTYPE_FILE && $digest ne '' && $digest ne md5('') );
        return (0, {});
    }
    return -EMFILE() if ( $OpenFiles >= $MaxOpenFiles );
    my $zio = open_contents($entry);
    return -($! + 0 || EIO) if ( !defined($zio) );
    $OpenFiles++;
    return (0, {zio => $zio, position => 0, size => $entry->{size}});
}

# Read from a file. Compressed files can only be read sequentially. Seeking backwards therefore
# restarts at the beginning of the file, and seeking forwards discards the intermediate data.
#
# The library returns fewer bytes than requested at the end of the contents, and also if the
# contents are damaged. If this occurs before the recorded size is reached, the operation fails, as
# applications would otherwise treat the file as complete. The checksum of compressed contents is
# verified when the library is requested to read beyond their end. If it returns more data instead,
# the contents are damaged as well: a changed bit often causes the remaining data to be decompressed
# to a longer sequence of wrong bytes, so that the end and the checksum are not reached.
sub fuse_read
{
    my($path, $size, $offset, $handle) = @_;

    my $zio = $handle->{zio} or return '';
    if ( $handle->{position} > $offset ) {
        die("can't return to the beginning of the file\n") if ( $zio->rewind() < 0 );
        $handle->{position} = 0;
    }
    while ( 1 ) {
        my $skip   = $offset - $handle->{position};
        my $want   = $skip ? min($skip, SKIP_CHUNK) : $size;
        my $length = $zio->read(\my $data, $want);
        my $end    = $handle->{position} + $length;
        my $rest   = $end == $handle->{size} ? $zio->read(\my $unused, 1) : 0;
        $handle->{position} = $end;
        if ( $length < 0 || $rest || $end > $handle->{size}
            || ($length < $want && $end < $handle->{size}) ) {
            $zio->rewind();
            $handle->{position} = 0;
            log_error("the contents of $path are damaged or incomplete");
            return -EIO();
        }
        return $length ? $data : '' if ( !$skip );
        return '' if ( $length < $want );    # the offset is beyond the end of the file
    }
}

# Close a file.
sub fuse_release
{
    my($path, $flags, $handle) = @_;

    if ( $handle && $handle->{zio} ) {
        $handle->{zio}->close();
        $OpenFiles--;
    }
    return 0;
}

# Return true if SELinux is active. The kernel then does not request the attribute security.selinux, but
# returns the label that applies to the whole filesystem.
sub has_selinux
{
    open(my $fh, '<', '/proc/filesystems') or return 0;
    return !!grep { /\bselinuxfs$/ } <$fh>;
}
my $HasLabels = has_selinux();

# Return the names of the extended attributes of a file. A stored SELinux label is left out if the
# kernel would return another one, which applications would assign to restored files.
sub fuse_listxattr
{
    my($path) = @_;

    my($entry) = find_entry($path);
    return -ENOENT() if ( !$entry );
    my $xattrs = visible_xattrs($entry);
    delete($xattrs->{'security.selinux'}) if ( $HasLabels );
    return (sort(keys(%$xattrs)), 0);
}

# Return the MD5 checksum of a regular file in hexadecimal format, or undef if it is not known.
sub stored_md5
{
    my($entry) = @_;

    return if ( $entry->{type} != BPC_FTYPE_FILE || $entry->{damaged} );
    return md5_hex('') if ( !$entry->{size} );
    return if ( !length($entry->{digest} // '') );

    # If different files have the same checksum, BackupPC appends a number to the digest.
    return unpack('H32', $entry->{digest});
}

# Return the value of an extended attribute. MD5_ATTRIBUTE is not included in the list of
# attributes, because applications would add it to restored files.
sub fuse_getxattr
{
    my($path, $name) = @_;

    my($entry) = find_entry($path);
    return -ENOENT() if ( !$entry );
    my $value = $entry->{xattr} ? visible_xattrs($entry)->{$name} : undef;
    $value //= stored_md5($entry) if ( $name eq MD5_ATTRIBUTE );
    return $value // -ENODATA();
}

# Return the filesystem statistics. Only the maximum name length and the block size are relevant.
sub fuse_statfs
{
    return (255, 0, 0, 0, 0, BLOCK_SIZE);
}

# Return a wrapper that converts an exception in an operation into an error code. Otherwise, the
# exception would terminate the program and leave an unusable mount point. An exception is either
# a message, which is logged and results in an I/O error, or a hash with the key errno, whose cause
# has already been logged.
sub guarded
{
    my($name, $operation) = @_;

    return sub {
        my @result = eval { $operation->(@_) };
        my $error  = $@;

        # The library retains its messages until they are requested, which would require more and more
        # memory.
        log_error($_) foreach ( @{BackupPC::XS::Lib::logMsgGet() || []} );
        return -$error->{errno} if ( ref($error) );
        if ( $error ne '' ) {
            log_error("$name " . (defined($_[0]) ? $_[0] : '') . ": $error");
            return -EIO();
        }
        # The Fuse module calls some operations in scalar context, which requires a single value.
        return wantarray ? @result : $result[-1];
    };
}

#------------------------------------------------------------------------------------------
# STARTUP
#------------------------------------------------------------------------------------------

# Process the argument of -o: a comma-separated list of NAME, NAME=VALUE or no_NAME.
sub add_mount_options
{
    my($list) = @_;

    foreach my $option ( grep { $_ ne '' } split(/,/, $list) ) {
        my($name, $value) = split(/=/, $option, 2);
        $name = lc($name);
        if ( $name =~ /^no_(.+)/ ) {
            delete($MountOptions{$1});
        } else {
            $MountOptions{$name} = defined($value) ? "=$value" : 1;
        }
    }
    return;
}

# Return an option handler that validates and stores a number.
sub number_option
{
    my($variable, $min, $max) = @_;

    return sub {
        my($name, $value) = @_;
        die("invalid value for --$name: $value\n") if ( $value < $min || $value > $max );
        $$variable = $value;
    };
}

# Return an option handler that converts the name of a user or group to an ID, and stores it.
sub name_option
{
    my($variable, $lookup) = @_;

    return sub {
        my($name, $value) = @_;
        my $id = $lookup->($value);
        die("there is no $name called $value\n") if ( !defined($id) );
        $$variable = $id;
    };
}

# Return an option handler that stores the absolute path of an existing directory. A relative path
# would become invalid when the program continues in the background.
sub directory_option
{
    my($variable) = @_;

    return sub {
        my($name, $value) = @_;
        die("invalid value for --$name: $value is not a directory\n") if ( !-d $value );
        $$variable = abs_path($value) // die("can't determine the path of $value: $!\n");
    };
}

# Return an option handler that adds a comma-separated list of host names, which can contain
# wildcards, to a list of patterns. BackupPC converts the names of hosts to lower case.
sub host_option
{
    my($patterns) = @_;

    return sub {
        my($name, $value) = @_;
        my @names = grep { $_ ne '' } split(/[\s,]+/, $value);
        die("invalid value for --$name: no host specified\n") if ( !@names );
        foreach my $host ( @names ) {
            my $regex = join('', map { $_ eq '*' ? '.*' : $_ eq '?' ? '.' : quotemeta($_) }
                  split(//, lc($host)));
            push(@$patterns, {name => $host, regex => qr/^$regex\z/s});
        }
    };
}

# Process the argument of --mode, which is octal with or without a leading zero.
sub mode_option
{
    my($name, $value) = @_;

    die("invalid value for --$name: $value\n") if ( $value !~ /^0?[0-7]{1,4}$/ );
    $DirMode = oct($value);
    return;
}

# Process the command line. Exit with a message if it is invalid.
sub parse_command_line
{
    my($help, $manual, $version);

    Getopt::Long::Configure('bundling');
    my $ok = GetOptions(
        'foreground|f!'    => \$Foreground,
        'uid|u=i'          => number_option(\$OwnerUid, 0, MAX_ID),
        'gid|g=i'          => number_option(\$OwnerGid, 0, MAX_ID),
        'user|U=s'         => name_option(\$OwnerUid, sub { return scalar(getpwnam($_[0])) }),
        'group|G=s'        => name_option(\$OwnerGid, sub { return scalar(getgrnam($_[0])) }),
        'mode|m=s'         => \&mode_option,
        'cache|c=i'        => number_option(\$MaxEntries, 32, 1 << 24),
        'correct-links|l!' => \$CorrectLinks,
        'hosts=s'          => host_option(\@IncludeHosts),
        'exclude-hosts=s'  => host_option(\@ExcludeHosts),
        'topdir=s'         => directory_option(\$TopDir),
        'config-dir=s'     => directory_option(\$ConfDir),
        'o=s'              => sub { add_mount_options($_[1]) },
        'help|h|?'         => \$help,
        'man'              => \$manual,
        'version|V'        => \$version,
    );

    if ( $version ) {
        print "$Program $VERSION\n";
        exit(0);
    }

    # The usage and manual are generated from the POD documentation in this file.
    pod2usage(-exitval => 0, -verbose => 1) if ( $help );
    pod2usage(-exitval => 0, -verbose => 2, -noperldoc => 1) if ( $manual );
    pod2usage(-exitval => 1, -verbose => 0) if ( !$ok );
    pod2usage(-exitval => 1, -verbose => 0, -message => "Give one directory to mount on.")
      if ( @ARGV != 1 );

    die("$ARGV[0] is not a directory\n") if ( !-d $ARGV[0] );
    $MountPoint = abs_path($ARGV[0]) // die("can't determine the path of $ARGV[0]: $!\n");
    die("the mount options allow_root and allow_other cannot be combined\n")
      if ( $MountOptions{allow_root} && $MountOptions{allow_other} );
    return;
}

# Return the mount options as a comma-separated string.
sub mount_options
{
    # The BackupPC pool must never be modified. Always mount the filesystem read-only.
    delete($MountOptions{rw});
    $MountOptions{ro} = 1;

    # This option in /etc/fstab applies to the start of the system, and is unknown to FUSE.
    delete($MountOptions{nofail});

    # Programs with the setuid bit and device files in a backup must not have an effect on this
    # system. FUSE disables them by default, but the program mount.fuse, which is used for entries in
    # /etc/fstab, adds the options "suid" and "dev".
    delete(@MountOptions{qw(suid dev)});
    @MountOptions{qw(nosuid nodev)} = (1, 1);

    # Use the inode numbers supplied by this program instead of those generated by FUSE.
    $MountOptions{use_ino} = 1;

    # These options replace the default method of caching file contents.
    delete($MountOptions{auto_cache})
      if ( $MountOptions{kernel_cache} || $MountOptions{direct_io} );

    my @options;
    foreach my $name ( sort(keys(%MountOptions)) ) {
        push(@options, $MountOptions{$name} eq '1' ? $name : $name . $MountOptions{$name});
    }
    return join(',', @options);
}

# Return true if the permissions of all parent directories of a path allow every user to pass.
sub reachable_by_all
{
    my($path) = @_;

    while ( $path ne '/' ) {
        $path = dirname($path);
        my $mode = (stat($path))[2];
        return 0 if ( !defined($mode) || !($mode & S_IXOTH) );
    }
    return 1;
}

# Print a warning if the mount options allow every user to read all files.
sub check_access
{
    return if ( !$MountOptions{allow_other} || $MountOptions{default_permissions} );
    return if ( !reachable_by_all($MountPoint) );
    print STDERR "$Program: warning: all users can read all files in all backups, because"
      . " allow_other is combined with no_default_permissions\n";
    return;
}

# Return a BackupPC::Lib object for the data and configuration specified by the options, or for the
# default locations.
sub open_backuppc
{
    local $ENV{PATH} = $ENV{PATH};    # new() replaces it by the setting MyPath of BackupPC
    my $bpc = BackupPC::Lib->new($TopDir, undef, $ConfDir // '', 1)
      or die("Can't read the BackupPC configuration\n");

    # Paths in config.pl take precedence over the arguments, but refer to the original location of
    # the data. Restore the specified paths.
    my %paths;
    $paths{TopDir}  = $TopDir  if ( defined($TopDir) );
    $paths{ConfDir} = $ConfDir if ( defined($ConfDir) );
    if ( %paths ) {
        $bpc->{storage}->setPaths(\%paths);
        @{$bpc}{keys(%paths)} = values(%paths);
        @{$bpc}{qw(PoolDir CPoolDir)} = map { $bpc->TopDir() . "/$_" } qw(pool cpool);
        my @settings = map { $_ // 0 } @{$bpc->{Conf}}{qw(HardLinkMax PoolV3Enabled XferLogLevel)};
        BackupPC::XS::Lib::ConfInit($bpc->TopDir(), @settings);
    }
    BackupPC::XS::Lib::logLevelSet(0);    # only errors

    my $data = $bpc->TopDir() . '/pc';
    die("There are no BackupPC data in " . $bpc->TopDir() . ": can't read $data: $!\n")
      if ( !-d $data );
    return $bpc;
}

# Print a warning for each name in --hosts and --exclude-hosts that does not match any host.
sub check_hosts
{
    my @hosts = keys(%{$Bpc->HostInfoRead()});
    foreach my $pattern ( @IncludeHosts, @ExcludeHosts ) {
        next if ( grep { $_ =~ $pattern->{regex} } @hosts );
        print STDERR "$Program: warning: there is no host called $pattern->{name}\n";
    }
    return;
}

my $ReadyPipe;    # signals a successful mount to the original process

# Continue in the background. The original process waits until the filesystem is mounted, and
# reports a failure in its exit status.
sub daemonize
{
    pipe(my $reader, $ReadyPipe) or die("Can't create pipe: $!\n");
    my $pid = fork();
    die("Can't fork: $!\n") if ( !defined($pid) );
    if ( $pid ) {
        close($ReadyPipe);
        exit(0) if ( defined(readline($reader)) );
        print STDERR "$Program: mounting on '$MountPoint' failed\n";
        exit(1);
    }
    close($reader);
    setsid() or die("Can't start a new session: $!\n");
    chdir('/') or die("Can't change to /: $!\n");
    open(STDIN, '<', '/dev/null') or die("Can't read /dev/null: $!\n");
    return;
}

# Complete the transition to the background. FUSE calls this when the filesystem is mounted.
sub fuse_init
{
    if ( $ReadyPipe ) {
        openlog($Program, 'pid', 'daemon');
        $LogToSyslog = 1;
        foreach my $stream ( *STDOUT, *STDERR ) {
            open($stream, '>', '/dev/null') or log_error("can't write to /dev/null: $!");
        }
        syswrite($ReadyPipe, "mounted\n");
        close($ReadyPipe);
        undef($ReadyPipe);
    }
    return;
}

# Unmount the filesystem when the program is terminated by a signal. Otherwise, the mount point
# would remain in an unusable state.
#
# The handlers are installed with sigaction(), because Perl defers regular signal handlers until
# control returns from the FUSE library, which can take indefinitely. The program ends when the
# library detects the unmount. A lazy unmount is used to support filesystems that are in use.
sub unmount_on_signals
{
    # The first command that is installed is executed. Systems with only FUSE 3 programs can lack
    # fusermount. The command umount requires root, who can mount without any of the others.
    my @commands = (['fusermount', '-u', '-z'], ['fusermount3', '-u', '-z'], ['umount', '-l']);

    my $unmount = sub {
        my $pid = fork();
        return if ( !defined($pid) || $pid );
        no warnings 'exec';
        exec(@$_, $MountPoint) foreach ( @commands );
        POSIX::_exit(1);
    };
    foreach my $signal ( SIGINT, SIGTERM, SIGHUP ) {
        sigaction($signal, POSIX::SigAction->new($unmount));
    }
    return;
}

# Return the list of FUSE callbacks: name => function.
sub operations
{
    my %operations = (
        getattr   => \&fuse_getattr,
        readlink  => \&fuse_readlink,
        readdir   => \&fuse_readdir,
        open      => \&fuse_open,
        read      => \&fuse_read,
        release   => \&fuse_release,
        listxattr => \&fuse_listxattr,
        getxattr  => \&fuse_getxattr,
        statfs    => \&fuse_statfs,
        init      => \&fuse_init,
    );

    # There is no operation called flush. Otherwise, the kernel would send an additional request
    # whenever a file is closed.

    # The kernel rejects modifications of a read-only filesystem. These handlers provide
    # additional protection.
    my @changes = qw(
      write mknod mkdir unlink rmdir symlink rename link chmod chown truncate utimens
    );
    foreach my $name ( @changes ) {
        $operations{$name} = sub { return -EROFS() };
    }
    foreach my $name ( qw(setxattr removexattr) ) {
        $operations{$name} = sub { return -EOPNOTSUPP() };
    }
    return map { $_ => guarded($_, $operations{$_}) } keys(%operations);
}

# Mount the filesystem and process requests until it is unmounted.
sub main
{
    parse_command_line();
    check_access();
    eval { require Fuse } or die("Can't load the Perl module Fuse: $@");
    $Bpc = open_backuppc();
    check_hosts();
    daemonize() if ( !$Foreground );
    unmount_on_signals();

    # The BackupPC libraries are not thread-safe, which requires single-threaded operation.
    Fuse::main(
        mountpoint => $MountPoint,
        mountopts  => mount_options(),
        threaded   => 0,
        operations(),
    );
    return;
}

main();
