#!/usr/bin/perl

# backuppc-fusefs.pl - mount BackupPC backups as a read-only filesystem
#
# Version 0.9.1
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
#------------------------------------------------------------------------------------------
# DIFFERENCES FROM BACKUPPCFS.PL
#
# Compared to backuppcfs.pl, this is a complete rewrite, with the following benefits and new
# functionality.
#
# Performance
#
#   Elapsed time in seconds for a directory tree of 161,434 files and directories:
#
#     Operation                            backuppcfs.pl   backuppc-fusefs.pl
#     ----------------------------------   -------------   ------------------
#     find -name                                    12.8                  2.9
#     find -printf %s, first run                    13.7                  6.1
#     find -printf %s, second run                   19.4                  3.3
#     du                                            14.2                  5.9
#
# Features
#
#   - File history: /versions lists every distinct version of each file, including files that
#     have since been deleted.
#   - New hosts and backups appear within seconds, without remounting. In backuppcfs.pl, they
#     can take up to 22 and 11 hours, respectively.
#   - Direct access to the latest and oldest completed backup of every host through /latest and
#     /oldest. Partial backups and backups in progress are skipped.
#   - ISO 8601 names for backups, without spaces (2026-12-29T12:00:00).
#   - Host directories carry the date of the latest completed backup.
#   - Support for numeric user and group IDs in the ACLs of tar backups.
#   - Integrated manual (--man).
#
# Reliability
#
#   - Existing backups remain complete when BackupPC adds or removes a backup while the
#     filesystem is mounted.
#   - An internal error is confined to the operation in which it occurs.
#   - The filesystem is unmounted when the program is terminated by a signal.
#   - Mount failures are reported to the caller, and run-time errors are logged to syslog.
#   - Read errors are returned to applications as EIO.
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
#   `-- versions
#       `-- HOST
#           `-- etc
#               `-- fstab                          distinct versions of /etc/fstab
#                   |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
#                   |-- 2021-04-20T11:00:01 -> ../../../../all/HOST/112/etc/fstab
#                   `-- 2025-05-27T16:48:39 -> ../../../../all/HOST/1817/etc/fstab
#
# Command line options
#
#   Added:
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

The filesystem is always mounted read-only, and the program never writes to the BackupPC pool.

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
  `-- versions
      `-- HOST
          `-- etc
              `-- fstab                          distinct versions of /etc/fstab
                  |-- 2021-01-03T10:11:14 -> ../../../../all/HOST/0/etc/fstab
                  |-- 2021-04-20T11:00:01 -> ../../../../all/HOST/112/etc/fstab
                  `-- 2025-05-27T16:48:39 -> ../../../../all/HOST/1817/etc/fstab

F</versions> is described in L</FILE VERSIONS>. Backup times are local times in ISO 8601
format.

Each share is located at the path that corresponds to its name. For example, the shares C</> and
C</boot/firmware> together reproduce the filesystem of the host, whereas a share named C<home>
appears as the directory F<home>. If a file already exists at the location of a share, an
underscore is appended to the name of the share.

The symlinks named F<latest> and F<oldest>, and those in F</latest> and F</oldest>, refer to
completed backups only. Partial backups and backups in progress are skipped, because files can be
missing from them. They remain accessible by number and date. A host without a completed backup
does not have these symlinks.

The modification time of a host directory is the time of its latest completed backup, and that of
a backup directory is the time at which the backup started.

The filesystem can remain mounted while BackupPC is running. New hosts and backups appear within
seconds, without remounting, and the symlinks to the latest and oldest backup are updated.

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

A directory lists all names that occur in any backup, including those of deleted files.

The following rules apply:

=over 4

=item *

Versions are distinguished by content only. Changes of ownership, permissions or modification
time alone do not result in a new version.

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
delayed.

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
  -o OPTION[,OPTION...]                   Mount options
  -h, --help                              Display a summary of the options
  --man                                   Display the complete manual
  -V, --version                           Display the program version

The upper directories are those that are not part of a backup: the mount point, F</all>,
F</latest>, F</oldest>, F</versions> and the host directories. All access to the backups passes
through them. Files in a backup always retain their original owner, group and permissions.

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
browsing. By default, or with B<--no-correct-links>, the original target is preserved, which
refers to the system on which the backups are mounted.

Do not use this option to restore or compare backups. Restored symlinks would refer to the mount
point, and the targets differ between backups.

=item B<-c>, B<--cache> I<nodes>

Set the maximum number of nodes (files and directories) in the cache. The default is 131072.
Each node requires approximately 1 kB of memory. See L</PERFORMANCE>.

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

An option can be disabled with the prefix C<no_>, for example B<no_default_permissions>. The
filesystem is always mounted read-only; the option B<rw> is ignored. Options that are not listed
here are passed to FUSE. See mount.fuse(8).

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

=item B<negative_timeout>=I<seconds>

Set the time for which the kernel caches the absence of a name. The default is 10 seconds.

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

Restore a directory from the latest completed backup:

  cp -a /mnt/backups/latest/myhost/home/user/project /tmp

Search the latest completed backup of every host. The trailing slash is required to follow the
symlinks:

  find /mnt/backups/latest/*/ -name fstab

Run in the foreground to diagnose a problem, and terminate with Ctrl-C:

  backuppc-fusefs.pl -f /mnt/backups

=head1 REQUIREMENTS

=over 4

=item *

BackupPC 4 and its Perl libraries, installed in F</usr/share/backuppc/lib> (Debian) or
F</usr/share/BackupPC/lib> (Fedora). Backups created by BackupPC 3 are supported.

=item *

The Perl module Fuse (package libfuse-perl on Debian, perl-Fuse on Fedora) and FUSE 2.

=item *

Read access to the BackupPC configuration and data, for example as user backuppc or as a member
of its group.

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
and the reason is logged. Such a backup is omitted from F</versions>.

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
#   Startup              Command line, daemonization and mounting
#------------------------------------------------------------------------------------------

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::MD5 qw(md5);
use Errno qw(EINVAL EIO EMFILE ENODATA ENOENT EOPNOTSUPP EROFS ESTALE);
use Fcntl qw(:mode);
use File::Basename qw(basename dirname);
use Getopt::Long;
use List::Util qw(max);
use Pod::Usage qw(pod2usage);
use POSIX qw(setsid sigaction strftime SIGHUP SIGINT SIGTERM);
use Sys::Syslog qw(openlog syslog);

# Library locations used by the Debian and Fedora packages.
use lib grep { -d } qw(/usr/share/backuppc/lib /usr/share/BackupPC/lib);
use BackupPC::Lib;
use BackupPC::View;
use BackupPC::XS qw(:all);

our $VERSION = '0.9.1';

use constant {
    BLOCK_SIZE    => 4096,          # preferred I/O size reported by stat()
    VIRTUAL_SIZE  => 1024,          # size reported for directories that have none
    SKIP_CHUNK    => 1 << 20,       # maximum number of bytes to skip in one read
    MAX_LINK_DATA => 65536,         # maximum size of a symlink target or device number
    MAX_ID        => 0xFFFFFFFE,    # largest valid uid or gid
    MAX_BUCKETS   => 768,           # maximum number of cached inode files
    RETRY_TIME    => 10,            # seconds until a damaged directory is read again in /versions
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
my %MountOptions = (                        # option => 1 or "=value"
    default_permissions => 1,
    fsname              => '=backuppc-fusefs',
);

my $Program = basename($0);
my $Bpc;                                    # the BackupPC::Lib object

#------------------------------------------------------------------------------------------
# LOGGING
#------------------------------------------------------------------------------------------

my $LogToSyslog = 0;
my $LastMessage = '';

# Report an error. Consecutive identical messages are logged once, because a single damaged
# directory can cause the same error many times.
sub log_error
{
    my($message) = @_;

    $message =~ s/\s+$//;
    return if ( $message eq $LastMessage );
    $LastMessage = $message;
    if ( $LogToSyslog ) {
        eval { syslog('err', '%s', $message); 1 } or return;    # syslog is unavailable
    } else {
        print STDERR "$Program: $message\n";
    }
    return;
}

#------------------------------------------------------------------------------------------
# HOST STATE
#
# BackupPC stores the most recent backup of a host in full, and converts it to a set of
# differences when a newer backup is made. An outdated backup list would therefore cause
# existing backups to be interpreted incorrectly. To prevent this, the 'backups' file of a host
# is checked for changes at most once per second before any cached data of the host is used.
# Each change increments the generation number, which invalidates cached directories.
#------------------------------------------------------------------------------------------

my %Hosts;    # host name => { host, signature, checked, generation, view, backups }

# Return a string that identifies the current version of a file. BackupPC replaces files rather
# than modifying them, so that at least one of the components changes.
sub file_signature
{
    my($file) = @_;

    my @s = stat($file);
    return @s ? join('.', @s[1, 7, 9]) : 'missing';    # inode, size, mtime
}

# Return the state of a host, after updating it if necessary.
sub host_state
{
    my($host) = @_;

    my $state = $Hosts{$host} ||= {host => $host, signature => '', checked => 0, generation => 0};
    my $now   = time;
    return $state if ( $state->{checked} == $now );

    # Obtain the signature before reading the file. A change that occurs during the read is then
    # detected by the next check.
    my $list      = $Bpc->TopDir() . "/pc/$host/backups";
    my $signature = file_signature($list);
    if ( $signature ne $state->{signature} ) {
        my @backups = $Bpc->BackupInfoRead($host);

        # BackupPC renames the old list before the new one. The library waits for the new one only if
        # it is permitted to write to the lock file.
        for ( 1 .. 20 ) {
            last if ( @backups || -e $list || !-e "$list.old" );
            select(undef, undef, undef, 0.05);
            $signature = file_signature($list);
            @backups   = $Bpc->BackupInfoRead($host);
        }
        $backups[$_]{index} = $_ foreach ( 0 .. $#backups );    # used by stored_files()
        $state->{backups}   = \@backups;
        $state->{view}      = BackupPC::View->new($Bpc, $host, \@backups);
        $state->{signature} = $signature;
        $state->{error}     = undef;
        if ( !@backups && !open(my $fh, '<', $list) && $! != ENOENT ) {
            # The library returns an empty list in this case. Try again on the next check.
            $state->{error}     = "can't read $list: $!";
            $state->{signature} = '';
        }
        $state->{generation}++;
        $state->{view}{generation} = $state->{generation};    # used by inode_attributes()
    }
    $state->{checked} = $now;
    return $state;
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
#   versions    Directory below /versions/HOST: the corresponding path within a backup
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

# Return the inode number of the entry at $path in directory $dir.
#
# For hardlinked files, the number is derived from the inode number stored by BackupPC, which
# allows applications to identify links to the same file. Stored inode numbers are unique only
# within a backup, and are therefore combined with a base value for each backup; see
# inode_base(). For all other entries, the number is a hash of the path, which remains stable
# when a directory is reloaded. Bit 62 distinguishes the two types.
sub inode_number
{
    my($path, $entry, $dir) = @_;

    if ( ($entry->{nlinks} || 0) > 1 && $entry->{inode} && $dir->{inodeBase} ) {
        return $dir->{inodeBase} | ($entry->{inode} & ((1 << 34) - 1));
    }
    return (unpack('Q', md5($path)) & ((1 << 62) - 1)) | 2;    # avoid the reserved values 0 and 1
}

# Return the start time of the latest completed backup of a host. If there is none, return the
# modification time of the hosts file.
sub host_mtime
{
    my($host) = @_;

    my(undef, $latest) = oldest_and_latest(host_state($host));
    return $latest->{startTime} if ( $latest );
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
# DIRECTORY LOADING
#
# A loaded directory is a hash with the following keys. Only 'entries' is always present.
#
#   entries     Contents of the directory: name => entry
#   layers      Sources of the entries: a list of [share, path within the share]
#   backup      Record of the backup in the 'backups' file
#   inodeBase   Base value for inode numbers, see inode_base()
#   host        Name of the host
#   generation  Generation of the host state from which the directory was loaded
#   volatile    True if the directory depends on the backups of all hosts. Such directories are
#               reloaded instead of being checked for changes.
#   expires     Directory below /versions that could not be read completely: time after which it is
#               reloaded
#   checked     Time at which the directory was last verified to be current
#
# A share is located at the path given by its name, and can therefore be inside another share.
# With the shares "/" and "/boot/firmware", for example, the directory /boot of the first share
# also has to contain the second share. Such directories are merged from multiple layers.
#------------------------------------------------------------------------------------------

# Load the root directory.
sub load_root
{
    my %entries = map { $_ => virtual_dir(undef, list => $_) } qw(all latest oldest versions);
    return {entries => \%entries};
}

# Load one of the top-level directories, which contain an entry for each host: a directory in
# "all" and "versions", or a symlink to a backup in "latest" and "oldest".
sub load_hosts
{
    my($list) = @_;
    my $links = $list eq 'latest' || $list eq 'oldest';
    my %entries;

    my $hosts = $Bpc->HostInfoRead();
    if ( !%$hosts && !open(my $fh, '<', $Bpc->ConfDir() . "/hosts") ) {
        die("can't read the list of hosts: $!\n");
    }
    foreach my $host ( keys(%$hosts) ) {
        if ( $links ) {
            my($oldest, $latest) = oldest_and_latest(host_state($host)) or next;
            my $backup = $list eq 'latest' ? $latest : $oldest;
            $entries{$host} = virtual_link("../all/$host/$backup->{num}", $backup->{startTime});
        } else {
            my @extra = $list eq 'versions' ? (versions => '') : ();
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
    die("$state->{error}\n") if ( $state->{error} );

    foreach my $backup ( @{$state->{backups}} ) {
        my($num, $start) = @{$backup}{qw(num startTime)};
        $entries{$num} = virtual_dir($start, backup => $backup);
        $entries{date_name($backup)} = virtual_link($num, $start);
    }
    if ( my($oldest, $latest) = oldest_and_latest($state) ) {
        $entries{oldest} = virtual_link($oldest->{num}, $oldest->{startTime});
        $entries{latest} = virtual_link($latest->{num}, $latest->{startTime});
    }
    return {entries => \%entries};
}

# Return the oldest and the latest completed backup of a host, or an empty list if there is none.
# Partial backups and backups in progress do not qualify, as files can be missing from them.
sub oldest_and_latest
{
    my($state) = @_;

    my @completed = grep { $_->{type} !~ /^(?:partial|active)$/ } @{$state->{backups}};
    return if ( !@completed );
    @completed = sort { $a->{num} <=> $b->{num} } @completed;
    return @completed[0, -1];
}

# Return the start time of a backup in ISO 8601 format.
sub date_name
{
    my($backup) = @_;

    return strftime("%Y-%m-%dT%H:%M:%S", localtime($backup->{startTime}));
}

# Load the top directory of a backup. The shares are arranged in a tree with nodes of the form
# { share => name of the share at this location, if any, below => { name => node } }.
sub load_backup
{
    my($state, $backup) = @_;
    my $tree = {below => {}};

    # BackupPC 4 stores the shares as entries of a directory at the top of the backup. Method
    # shareList() of BackupPC::View is not used for these backups, because it can return the
    # shares of the backup for which it was previously called.
    my @shares =
      $backup->{version} =~ /^[0-3]\./
      ? $state->{view}->shareList($backup->{num})
      : keys(%{stored_files($state, $backup, '', '')});
    if ( !@shares && $backup->{type} ne 'active' && has_share_directories($state, $backup) ) {
        die("the list of shares is missing from backup $backup->{num} of $state->{host}\n");
    }

    foreach my $share ( @shares ) {
        my $node = $tree;
        foreach my $name ( split(/[\\\/]+/, $share) ) {
            next if ( $name eq '' || $name eq '.' || $name eq '..' );
            $node = $node->{below}{$name} ||= {below => {}};
        }
        $node->{share} = $share;
    }
    my @layers = defined($tree->{share}) ? ([$tree->{share}, '']) : ();
    return load_layers($state, $backup, \@layers, $tree);
}

# Return true if a backup contains share directories on disk. A backup that is stored as a set of
# differences also depends on the later backups up to the next one that is stored in full.
sub has_share_directories
{
    my($state, $backup) = @_;

    foreach my $source ( sort { $a->{num} <=> $b->{num} } @{$state->{backups}} ) {
        next if ( $source->{num} < $backup->{num} );
        if ( opendir(my $dh, $Bpc->TopDir() . "/pc/$state->{host}/$source->{num}") ) {
            return 1 if ( grep { /^f/ } readdir($dh) );    # names of shares start with "f"
        }
        last if ( !$source->{noFill} );
    }
    return 0;
}

# Load a directory in a backup, by merging its layers and adding the shares directly below it.
sub load_layers
{
    my($state, $backup, $layers, $tree) = @_;
    my $below = $tree ? $tree->{below} : {};
    my %dir   = (layers => $layers, backup => $backup, inodeBase => inode_base($state, $backup));

    if ( @$layers == 1 && !%$below ) {
        # Most directories have a single layer. Their entries do not need a 'layers' key, as
        # child_layers() derives the layers from those of the directory.
        $dir{entries} = stored_files($state, $backup, @{$layers->[0]});
        return \%dir;
    }

    my %entries;
    foreach my $layer ( @$layers ) {
        my($share, $path) = @$layer;
        my $files = stored_files($state, $backup, $share, $path);
        foreach my $name ( keys(%$files) ) {
            add_entry(\%entries, $name, {%{$files->{$name}}, layers => [[$share, "$path/$name"]]});
        }
    }
    foreach my $name ( keys(%$below) ) {
        my $node  = $below->{$name};
        my @share = defined($node->{share}) ? ([$node->{share}, '']) : ();
        my $new   = virtual_dir($backup->{startTime}, layers => \@share, tree => $node);
        add_entry(\%entries, $name, $new);
    }
    $dir{entries} = \%entries;
    return \%dir;
}

# Return the entries stored for directory $path of a share: name => entry. If they can't be read,
# throw an exception, which is returned to the application as an I/O error. Otherwise, the
# directory would appear to be empty, and restoring it would seem to succeed.
#
# BackupPC::View supports all types of backups, but it applies the differences of all later backups
# again for each request. The attributes of BackupPC 4 backups are therefore read directly. In this
# way, damaged differences are also noticed, for which BackupPC::View returns the contents of a later
# backup.
sub stored_files
{
    my($state, $backup, $share, $path) = @_;
    my $view = $state->{view};

    if ( $backup->{version} =~ /^[0-3]\./ ) {
        my $files = $view->dirAttrib($backup->{num}, $share, $path) || {};
        check_view($view);

        # The hash is copied because BackupPC::View retains a reference to it. Unused keys are
        # removed to reduce memory usage by about one third.
        my %entries = %$files;
        foreach my $entry ( values(%entries) ) {
            delete(@{$entry}{qw(name relPath backupNum)});
            delete($entry->{fullPath}) if ( length($entry->{digest}) );
        }
        return \%entries;
    }

    # Start with the next backup that is stored in full, and apply the differences of the preceding
    # ones in reverse order.
    my $location = $Bpc->fileNameEltMangle($share) . $Bpc->fileNameMangle($path);
    my $stored   = retained_layers("$state->{host}/$state->{generation}/$location");
    my $backups  = $state->{backups};
    my $first    = $backup->{index};
    my $i        = $first;
    $i++ while ( $i < $#$backups && $backups->[$i]{noFill} );

    my(%entries, %hardlinks);
    for ( ; $i >= $first ; $i-- ) {
        my($num, $compress) = @{$backups->[$i]}{qw(num compress)};
        my $layer = $stored->[$i] ||=
          read_attributes($Bpc->TopDir() . "/pc/$state->{host}/$num/$location", $compress);
        foreach my $name ( keys(%$layer) ) {
            my $entry = $layer->{$name};
            if ( $entry->{type} == BPC_FTYPE_DELETED ) {
                delete($entries{$name});
                delete($hardlinks{$name});
                next;
            }
            if ( $entry->{nlinks} ) {
                # The attributes of hardlinked files are stored separately, by inode number.
                $entry = {%{inode_attributes($view, $entry, $i)}, compress => $compress};
                $hardlinks{$name} = $i;
            } else {
                delete($hardlinks{$name});
            }
            $entries{$name} = $entry;
        }

        # If the attributes of a hardlinked file can't be read here, only its contents are missing.
        log_error($_) foreach ( splice(@{$view->{error}}) );

        # The attributes of a hardlinked file can change without a change of the directory. If they
        # can't be read, those of a later backup would be used.
        foreach my $name ( grep { $hardlinks{$_} != $i } keys(%hardlinks) ) {
            my $new = inode_attributes($view, $entries{$name}, $i);
            next if ( $new == $entries{$name} );
            $entries{$name}   = {xattr => undef, %$new, compress => $compress};
            $hardlinks{$name} = $i;
        }
        check_view($view);
    }
    delete($entries{$_}{name}) foreach ( keys(%hardlinks) );
    return \%entries;
}

# Return the list in which stored_files() retains the attributes of a directory in each backup. This
# is useful for load_versions(), which requests the same directory in all backups. The list is
# discarded after a second at the latest, because a backup can be renamed or repaired.
my %Layers;

sub retained_layers
{
    my($key) = @_;

    %Layers = (key => $key, time => time, stored => [])
      if ( !%Layers || $Layers{key} ne $key || $Layers{time} != time );
    return $Layers{stored};
}

# Return the attributes stored in a directory of a single backup: name => entry. The result is
# cached by the digest in the name of the attrib file, because most directories do not change
# between backups, and refer to the same pool file. It must not be modified.
my %RecentAttributes;    # used in the same way as %Recent, see DIRECTORY CACHE
my %OlderAttributes;
my $RecentAttributes = 0;    # number of entries in %RecentAttributes

sub read_attributes
{
    my($location, $compress) = @_;
    my $file;

    # A missing directory is valid, as it is only created when its contents have changed.
    if ( !opendir(my $dh, $location) ) {
        return {} if ( $! == ENOENT );
        die("can't open $location: $!\n");
    } else {
        ($file) = sort(grep { /^attrib(?:_|$)/ } readdir($dh));
    }
    return {} if ( !defined($file) || $file eq 'attrib_0' );

    # Early versions of BackupPC 4 used the name "attrib". The library would rename an empty file.
    my $is_old = $file eq 'attrib';
    return {} if ( $is_old && -z "$location/attrib" );

    my $key     = "$compress/$file";
    my $entries = $is_old ? undef : $RecentAttributes{$key} || $OlderAttributes{$key};
    if ( !$entries ) {
        my $attrib = BackupPC::XS::Attrib::new($compress);
        if ( !$attrib->read($location, $file) || !is_intact($attrib, $compress) ) {
            die("can't read the attributes of $location\n");
        }

        # If the file has been removed in the meantime, the library returns an empty directory.
        die("the attributes of $location have changed\n")
          if ( !$is_old && $file ne 'attrib_' . unpack('H*', $attrib->digest() // '') );

        # Empty directories have no attributes, so this file can't be read.
        $entries = $attrib->get() || {};
        die("the attributes of $location are damaged\n") if ( !%$entries );
        delete($_->{name}) foreach ( values(%$entries) );
        return $entries if ( $is_old );
    }
    if ( !$RecentAttributes{$key} ) {
        my $count = 1 + keys(%$entries);
        if ( $RecentAttributes + $count > $MaxEntries / 4 ) {
            %OlderAttributes  = %RecentAttributes;
            %RecentAttributes = ();
            $RecentAttributes = 0;
        }
        $RecentAttributes{$key} = $entries;
        $RecentAttributes += $count;
    }
    return $entries;
}

# Return true if the attributes that were read from an attrib file are intact. The library does not
# notice if the file can't be decompressed, and returns an empty directory. The digest of an attrib
# file is the MD5 checksum of its contents.
sub is_intact
{
    my($attrib, $compress) = @_;

    my $digest = $attrib->digest() // '';
    return 1 if ( $digest eq '' );    # no attrib file, or one of BackupPC 3
    my $found = BackupPC::XS::FileDigest::digest($Bpc->MD52Path($digest, $compress), $compress);
    return defined($found) && $found eq substr($digest, 0, 16);
}

# Throw an exception if BackupPC::View has reported an error during the last request.
sub check_view
{
    my($view) = @_;

    my @errors = splice(@{$view->{error}});
    chomp(@errors);

    # An empty attrib file is valid, see stored_files(). The library reports an error if it isn't
    # permitted to rename the file.
    @errors = grep { !m{^Can't read attribute file in (.+)$}s || !-z "$1/attrib" } @errors;
    return if ( !@errors );
    $view->{dir} = undef;    # otherwise, the next request would return the incomplete result
    die("$errors[0]\n");
}

# Return the attributes of a hardlinked file, which are stored by inode number. If there are none
# in this backup, return $entry itself. $index is the position of the backup in the list.
#
# This replaces method hardLinkGet() of BackupPC::View, which uses BackupPC::XS::AttribCache. That
# cache is made for writing: if an extended attribute was stored by an old version of BackupPC::XS,
# reading it schedules the attributes to be rewritten in the current format. When the cache is
# full, they are written to the pool, but not added to the reference counts. BackupPC_nightly would
# therefore delete them, and the contents of the hardlinked files would be lost.
my %RecentInodes;    # inode file => BackupPC::XS::Attrib object
my %OlderInodes;

sub inode_attributes
{
    my($view, $entry, $index) = @_;
    my $backup = $view->{backups}[$index];
    my $inode  = $entry->{inode};

    # Each file contains the attributes of 1024 inodes. The key is the inode number in hexadecimal,
    # starting with the least significant byte.
    my $dir    = sprintf('inode/%02x', ($inode >> 17) & 0x7F);
    my $file   = sprintf('attrib%02x', ($inode >> 10) & 0x7F);

    # The files are cached in the same way as directories, see DIRECTORY CACHE.
    my $location = $Bpc->TopDir() . "/pc/$view->{host}/$backup->{num}/$dir";
    my $bucket   = ($view->{generation} || 0) . ":$location/$file";
    my $attrib   = $RecentInodes{$bucket} || $OlderInodes{$bucket};
    if ( !$attrib ) {
        $attrib = BackupPC::XS::Attrib::new($backup->{compress});
        if ( !$attrib->read($location, $file) || !is_intact($attrib, $backup->{compress}) ) {
            push(@{$view->{error}}, "can't read the attributes in $location/$file");
            return $entry;
        }
    }
    if ( !$RecentInodes{$bucket} ) {
        if ( keys(%RecentInodes) >= MAX_BUCKETS / 2 ) {
            %OlderInodes  = %RecentInodes;
            %RecentInodes = ();
        }
        $RecentInodes{$bucket} = $attrib;
    }
    (my $key = unpack('H*', pack('Q<', $inode))) =~ s/(?<=..)(?:00)+$//;
    my $stored = $attrib->get($key) or return $entry;
    return {%$stored, name => $entry->{name}};
}

{
    no warnings 'redefine';
    *BackupPC::View::hardLinkGet = \&inode_attributes;
}

# Return the base value for the inode numbers of hardlinked files in a backup. Bit 62 is set, and
# bits 34 to 61 contain a hash of the host and backup number. Bits 0 to 33 are reserved for the
# inode number stored by BackupPC.
sub inode_base
{
    my($state, $backup) = @_;

    my $id = unpack('N', md5("$state->{host}/$backup->{num}"));
    return (1 << 62) | (($id & 0xFFFFFFF) << 34);
}

# Add an entry to a directory that is merged from multiple layers. Directories with the same name
# are combined, and retain the attributes of the first. Any other conflict is resolved by
# appending a suffix to the name of the added entry.
sub add_entry
{
    my($entries, $name, $new) = @_;

    my $old = $entries->{$name};
    if ( $old && $old->{type} == BPC_FTYPE_DIR && $new->{type} == BPC_FTYPE_DIR ) {
        $entries->{$name} = {
            %$old,
            layers => [@{$old->{layers}}, @{$new->{layers}}],
            tree   => $old->{tree} || $new->{tree},
        };
        return;
    }
    if ( $old ) {
        my $suffix = '_';
        for ( my $i = 1 ; $entries->{$name . $suffix} ; $i++ ) {
            $suffix = "_$i";
        }
        $name .= $suffix;
    }
    $entries->{$name} = $new;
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
#------------------------------------------------------------------------------------------

# Load the directory for $path, which is empty for the root of the host and otherwise starts with
# a slash.
sub load_versions
{
    my($state, $path) = @_;
    my(%entries, @links, $previous, $incomplete);
    die("$state->{error}\n") if ( $state->{error} );

    # Relative links remain valid if the filesystem is accessed through another path.
    my $all = '../' x (2 + ($path =~ tr{/}{})) . 'all';

    # The list is copied, because it can be replaced while the directories are being loaded.
    my @backups = sort { $a->{num} <=> $b->{num} } @{$state->{backups}};
    foreach my $backup ( @backups ) {
        next if ( $backup->{type} eq 'active' );
        my $location = "/$state->{host}/$backup->{num}$path";

        # A damaged directory in one backup, or a backup without a list of shares, must not hide the
        # versions in the others.
        my($entry, $dir);
        eval {
            ($entry) = find_entry("/all$location");
            $dir = get_directory("/all$location") if ( $entry && $entry->{type} == BPC_FTYPE_DIR );
            1;
        } or do {
            log_error("versions of $path in backup $backup->{num} of $state->{host}: $@");
            $incomplete = 1;
        };
        next if ( !$entry );
        if ( $entry->{type} == BPC_FTYPE_DIR ) {
            next if ( !$dir );
            foreach my $name ( keys(%{$dir->{entries}}) ) {
                # Backups are processed in chronological order, so the latest time is retained.
                my $mtime = $dir->{entries}{$name}{mtime};
                if ( $entries{$name} ) {
                    $entries{$name}{mtime} = $mtime;
                } else {
                    $entries{$name} = virtual_dir($mtime, versions => "$path/$name");
                }
            }
        } elsif ( !$previous || !same_contents($previous, $entry) ) {
            push(@links, [date_name($backup), virtual_link("$all$location", $entry->{mtime})]);
            $previous = $entry;
        }
    }
    add_entry(\%entries, @$_) foreach ( @links );

    # Try again after some time, but not on every access, as loading can take several seconds.
    return {entries => \%entries, expires => $incomplete ? time + RETRY_TIME : undef};
}

# Return true if two entries, neither of which is a directory, have the same contents.
sub same_contents
{
    my($first, $second) = @_;

    return 0 if ( $first->{type} != $second->{type} || $first->{size} != $second->{size} );
    return 1 if ( $first->{size} == 0 );
    if ( length($first->{digest} // '') && length($second->{digest} // '') ) {
        return $first->{digest} eq $second->{digest};
    }
    return $first->{mtime} == $second->{mtime};    # no digest in BackupPC 3 backups
}

#------------------------------------------------------------------------------------------
# DIRECTORY CACHE
#
# Loaded directories are cached by path in two hashes. Directories are added to %Recent when they
# are loaded or used. When %Recent reaches half of the maximum number of nodes, it replaces
# %Older. This discards the directories that have not been used since the previous replacement,
# and approximates a least recently used policy at low cost.
#------------------------------------------------------------------------------------------

my %Recent;
my %Older;
my $RecentEntries  = 0;     # number of nodes in %Recent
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
    %Recent         = ();
    %Older          = ();
    $RecentEntries  = 0;
    return;
}

# Return the directory at $path, or nothing if it does not exist.
sub get_directory
{
    my($path) = @_;
    my $now = time;

    # Consecutive requests usually concern the same directory. Avoid all checks in this case.
    my $dir = $Recent{$path};
    return $dir if ( $dir && $dir->{checked} == $now );

    check_hosts_file();
    $dir = $Recent{$path} || $Older{$path};
    if ( !$dir || !is_current($dir) ) {
        $dir = load_directory($path) or return;
    }
    $dir->{checked} = $now;
    remember($path, $dir);
    return $dir;
}

# Add a directory to the cache, or mark it as recently used.
sub remember
{
    my($path, $dir) = @_;

    my $known = $Recent{$path};
    if ( $known ) {
        return if ( $known == $dir );
        $RecentEntries -= 1 + keys(%{$known->{entries}});    # replaced by the new version
    }
    my $count = 1 + keys(%{$dir->{entries}});
    if ( $RecentEntries + $count > $MaxEntries / 2 ) {
        %Older         = %Recent;
        %Recent        = ();
        $RecentEntries = 0;
    }
    $Recent{$path} = $dir;
    $RecentEntries += $count;
    return;
}

# Return true if a cached directory is based on the current backup list of its host.
sub is_current
{
    my($dir) = @_;

    return 0 if ( $dir->{volatile} || ($dir->{expires} && time > $dir->{expires}) );
    my $host = $dir->{host};
    return !defined($host) || host_state($host)->{generation} == $dir->{generation};
}

# Load the directory at $path. The type of the directory is determined by the keys of its entry.
sub load_directory
{
    my($path) = @_;

    return load_root() if ( $path eq '/' );
    my($entry, $parent, $name) = find_entry($path);
    return if ( !$entry || $entry->{type} != BPC_FTYPE_DIR );
    return load_hosts($entry->{list}) if ( defined($entry->{list}) );

    my $host  = defined($entry->{host}) ? $entry->{host} : $parent->{host};
    my $state = host_state($host);
    my $dir;
    if ( defined($entry->{versions}) ) {
        $dir = load_versions($state, $entry->{versions});
    } elsif ( defined($entry->{host}) ) {
        $dir = load_host($state);
    } elsif ( $entry->{backup} ) {
        $dir = load_backup($state, $entry->{backup});
    } else {
        my $layers = child_layers($parent, $name, $entry);
        $dir = load_layers($state, $parent->{backup}, $layers, $entry->{tree});
    }
    $dir->{host}       = $host;
    $dir->{generation} = $state->{generation};
    return $dir;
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
    my $entry = $dir->{entries}{$name} or return;
    if ( $entry->{type} == BPC_FTYPE_HARDLINK ) {
        $entry = resolve_hardlink($dir, $name, $entry) or return;
        $dir->{entries}{$name} = $entry;
    }
    return ($entry, $dir, $name);
}

# Return the entry of the file to which a BackupPC 3 hardlink refers. The hardlink is stored as a
# file that contains the path of its target within the share.
sub resolve_hardlink
{
    my($dir, $name, $entry) = @_;

    my $share = child_layers($dir, $name, $entry)->[0][0];
    my $view  = host_state($dir->{host})->{view};
    for ( my $depth = 0 ; $depth < 10 ; $depth++ ) {
        my $path = read_whole($entry);
        return if ( !defined($path) );
        $entry = $view->fileAttrib($dir->{backup}{num}, $share, "/$path");
        check_view($view);
        return if ( !$entry );
        return $entry if ( $entry->{type} != BPC_FTYPE_HARDLINK );
    }
    log_error("too many levels of hardlinks: $name in backup $dir->{backup}{num} of $dir->{host}");
    return;
}

#------------------------------------------------------------------------------------------
# FILE CONTENTS
#------------------------------------------------------------------------------------------

# Open the pool file, or the file in a BackupPC 3 backup, with the contents of an entry. Return
# undef on failure, with the error in $!.
sub open_contents
{
    my($entry) = @_;

    my $file = '/dev/null';
    if ( length($entry->{digest} // '') ) {
        $file = $Bpc->MD52Path($entry->{digest}, $entry->{compress});
    } elsif ( defined($entry->{fullPath}) ) {
        $file = $entry->{fullPath};
    }
    my $zio = BackupPC::XS::FileZIO::open($file, 0, $entry->{compress});
    if ( !defined($zio) ) {
        my $error = $!;
        log_error("can't open $file: $error");
        $! = $error;    # logging can change it
    }
    return $zio;
}

# Return the contents of a symlink, device file or BackupPC 3 hardlink, or nothing on failure.
sub read_whole
{
    my($entry) = @_;
    my $data;

    my $zio    = open_contents($entry) or return;
    my $length = $zio->read(\$data, MAX_LINK_DATA);
    my $extra  = $length > 0 ? $zio->read(\my $rest, 1) : 0;    # verifies the checksum
    $zio->close();
    if ( $length < 0 || $extra < 0 ) {
        log_error("can't read the contents of a symlink, device or hardlink");
        return;
    }
    return $length ? $data : '';
}

# Return the device number of a device file. BackupPC stores it as the string "major,minor".
sub device_number
{
    my($entry) = @_;

    if ( !defined($entry->{rdev}) ) {
        my $data = read_whole($entry);
        die("can't read the device number\n") if ( !defined($data) );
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
                my @acl = $decode->($entry->{xattr}{$stored}, $entry->{mode} || 0) or next;
                $acls{$name} = pack('V (vvV)*', ACL_VERSION, map { @$_ } @acl);
                last;
            }
        }
        \%acls;
    };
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
        $id = $kind eq 'user' ? getpwnam($who) : getgrnam($who) if ( !defined($id) );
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
# users and groups. Permissions that equal the file mode are not stored.
sub acl_from_rsync
{
    my($data, $mode) = @_;

    return if ( length($data) < 16 || length($data) % 8 );
    my($owner, $group, $mask, $other, @named) = unpack('V*', $data);
    $owner = $mode >> 6 if ( $owner == RSYNC_ACL_UNSET );
    $group = $mode >> 3 if ( $group == RSYNC_ACL_UNSET );
    $other = $mode      if ( $other == RSYNC_ACL_UNSET );

    # An ACL with specific users or groups requires a mask.
    $mask = $group if ( $mask == RSYNC_ACL_UNSET && @named );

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

# Return the attributes of a file.
sub fuse_getattr
{
    my($path) = @_;

    my($entry, $dir) = find_entry($path);
    return -ENOENT() if ( !$entry );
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
    return -EIO() if ( !defined($target) );
    if ( $CorrectLinks && $target =~ m{^/} ) {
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

    my $dir     = get_directory($path) or return -ENOENT();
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

# The number of open files is limited, so that some file descriptors remain for reading directories.
# The library treats a directory that it can't open as empty.
my $OpenFiles    = 0;
my $MaxOpenFiles = do {
    my $limit = POSIX::sysconf(POSIX::_SC_OPEN_MAX()) || 1024;
    $limit - ($limit < 256 ? int($limit / 4) : 64);
};

# Open a file. The file handle is [zio, position, size], in which zio is undefined for an empty
# file.
sub fuse_open
{
    my($path) = @_;

    my($entry) = find_entry($path);
    return -ENOENT() if ( !$entry );
    return (0, [undef, 0, 0]) if ( !$entry->{size} );
    return -EMFILE() if ( $OpenFiles >= $MaxOpenFiles );
    my $zio = open_contents($entry);

    # The file exists in the backup. With ENOENT, tools such as rsync and tar would assume that it has
    # been deleted in the meantime, and ignore it.
    return -($! == ENOENT ? EIO : $! + 0 || EIO) if ( !defined($zio) );
    $OpenFiles++;
    return (0, [$zio, 0, $entry->{size}]);
}

# Read from a file. Compressed files can only be read sequentially. Seeking backwards therefore
# restarts at the beginning of the file, and seeking forwards discards the intermediate data.
#
# The library returns fewer bytes than requested only at the end of the file or before an error. If
# the end is reached too early, the pool file is damaged. This has to be reported as an error,
# because the kernel treats a short read as the end of the file, and a copy would silently be
# incomplete.
sub fuse_read
{
    my($path, $size, $offset, $handle) = @_;
    my($data, $length);

    my $zio = $handle->[0];
    return '' if ( !defined($zio) );
    if ( $handle->[1] > $offset ) {
        $zio->rewind();
        $handle->[1] = 0;
    }
    do {
        my $skip = $offset - $handle->[1];
        my $want = $skip == 0 ? $size : $skip < SKIP_CHUNK ? $skip : SKIP_CHUNK;
        $length = $zio->read(\$data, $want);
        if ( $length < 0 ) {
            log_error("can't read the contents of $path");
            return -EIO();
        }
        $handle->[1] += $length;
        if ( $length < $want && $handle->[1] < $handle->[2] ) {
            log_error("$path is damaged: the contents end after $handle->[1] of $handle->[2] bytes");
            return -EIO();
        }

        # The checksum of a compressed file is verified after the last byte has been read.
        if ( $length > 0 && $handle->[1] == $handle->[2] ) {
            my $extra = $zio->read(\my $rest, 1);
            if ( $extra < 0 ) {
                log_error("$path is damaged: the checksum is wrong");
                return -EIO();
            }
            if ( $extra > 0 ) {    # longer than recorded: start again for the next read
                $zio->rewind();
                $handle->[1] = 0;
            }
        }
        return $data if ( $skip == 0 && $length > 0 );
    } while ( $length > 0 );
    return '';    # end of file
}

# Close a file.
sub fuse_release
{
    my($path, $flags, $handle) = @_;

    if ( $handle && defined($handle->[0]) ) {
        $handle->[0]->close();
        $OpenFiles--;
    }
    return 0;
}

# Return the names of the stored extended attributes and the converted ACLs of a file.
sub fuse_listxattr
{
    my($path) = @_;

    my($entry) = find_entry($path);
    return -ENOENT() if ( !$entry );
    return 0 if ( !$entry->{xattr} );
    my %names = map { $_ => 1 } keys(%{$entry->{xattr}}), keys(%{kernel_acls($entry)});
    return (sort(keys(%names)), 0);
}

# Return the value of an extended attribute.
sub fuse_getxattr
{
    my($path, $name) = @_;

    my($entry) = find_entry($path);
    return -ENOENT() if ( !$entry );
    return -ENODATA() if ( !$entry->{xattr} );
    my $value = $entry->{xattr}{$name};
    $value = kernel_acls($entry)->{$name} if ( !defined($value) && $AclSources{$name} );
    return defined($value) ? $value : -ENODATA();
}

# Return the filesystem statistics. Only the maximum name length and the block size are relevant.
sub fuse_statfs
{
    return (255, 0, 0, 0, 0, BLOCK_SIZE);
}

# Return a wrapper that converts an exception in an operation into an I/O error. Otherwise, the
# exception would terminate the program and leave an unusable mount point.
sub guarded
{
    my($name, $operation) = @_;

    return sub {
        my @result = eval { $operation->(@_) };
        if ( $@ ne '' ) {
            log_error("$name " . (defined($_[0]) ? $_[0] : '') . ": $@");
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
    $MountPoint = abs_path($ARGV[0]);
    return;
}

# Return the mount options as a comma-separated string.
sub mount_options
{
    # The BackupPC pool must never be modified. Always mount the filesystem read-only.
    delete($MountOptions{rw});
    $MountOptions{ro} = 1;

    # Use the inode numbers supplied by this program instead of those generated by FUSE.
    $MountOptions{use_ino} = 1;

    # The contents of a backup do not change, which allows extensive caching by the kernel. The
    # absence of a name is cached only briefly, as new backups can appear at any time.
    $MountOptions{kernel_cache} = 1 if ( !$MountOptions{direct_io} );
    $MountOptions{attr_timeout}     ||= '=300';
    $MountOptions{entry_timeout}    ||= '=300';
    $MountOptions{negative_timeout} ||= '=10';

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
    umask(0);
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
# library detects the unmount. A lazy unmount (-z) is used to support filesystems that are in
# use.
sub unmount_on_signals
{
    my $unmount = sub {
        my $pid = fork();
        return if ( !defined($pid) || $pid );
        exec('fusermount', '-u', '-z', $MountPoint) or POSIX::_exit(1);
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
        flush     => sub { return 0 },
        fsync     => sub { return 0 },
    );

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
    $Bpc = BackupPC::Lib->new(undef, undef, "", 1)
      or die("Can't read the BackupPC configuration\n");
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
