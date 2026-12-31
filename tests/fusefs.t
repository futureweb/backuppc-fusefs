#!/usr/bin/perl

# Tests for backuppc-fusefs.pl. The FUSE callbacks are called directly on a set of generated
# sample backups, so neither a mount nor an existing BackupPC server is required.
#
# Usage: prove tests/

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use Errno qw(EACCES EIO ENODATA ENOENT EROFS);
use Fcntl qw(:mode);
use FindBin;
use POSIX qw(strftime);
use Test::More;

use lib "$FindBin::Bin/lib";

BEGIN {
    plan(skip_all => 'the BackupPC libraries are not available')
      if ( !eval { require SampleBackups; 1 } );
}

# Replacement for the Fuse module, which stores the callbacks instead of mounting.
my %Fuse;
{
    no warnings 'once';
    $INC{'Fuse.pm'} = __FILE__;
    *Fuse::main = sub { %Fuse = @_; return };
}

my $Top = SampleBackups::create();
my $Bpc = SampleBackups::library($Top);

#------------------------------------------------------------------------------------------
# Sample data
#
#   0   full      Shares "/" and "/boot/firmware"
#   1   full      The same data in a share named "home"
#   2   incr      Stored as differences from backup 3
#   3   full      Latest completed backup
#   4   partial
#------------------------------------------------------------------------------------------

my %Dir   = (etc => SampleBackups::directory(), boot => SampleBackups::directory());
my $Linked = SampleBackups::file("linked\n", nlinks => 2, inode => 7);

SampleBackups::store($Bpc, 'alpha', 0, {
    ''  => {'' => {'/' => SampleBackups::directory(), '/boot/firmware' => SampleBackups::directory()}},
    '/' => {
        ''      => {%Dir},
        '/etc'  => {
            fstab   => SampleBackups::file("version 1\n"),
            gone    => SampleBackups::file("deleted later\n"),
            empty   => SampleBackups::file(''),
            link    => SampleBackups::symlink_to('/etc/fstab'),
            tty     => SampleBackups::device('4,300'),
            one     => {%$Linked},
            two     => {%$Linked},
            'a b%c' => SampleBackups::file("special name\n"),
        },
        '/boot' => {kernel => SampleBackups::file("kernel\n")},
    },
    '/boot/firmware' => {'' => {config => SampleBackups::file("firmware\n")}},
});
SampleBackups::store_inode('alpha', 0, 7, $Linked);

SampleBackups::store($Bpc, 'alpha', $_->[0], {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => $_->[1]},
}) foreach (
    [1, {notes => SampleBackups::file("one\n")}],
    [3, {notes => SampleBackups::file("three\n"), new => SampleBackups::file("new\n")}],
    [4, {notes => SampleBackups::file("four\n")}],
);
SampleBackups::store($Bpc, 'alpha', 2, {
    home => {'' => {notes => SampleBackups::file("one\n"), new => SampleBackups::deleted()}},
});

my @Backups = (
    {num => 0}, {num => 1},
    {num => 2, type => 'incr', noFill => 1, level => 1},
    {num => 3}, {num => 4, type => 'partial'},
);
SampleBackups::backups($Bpc, 'alpha', @Backups);

# Host "damaged": the list of shares is missing from backups 1 and 2. Backup 3 is empty.
SampleBackups::store($Bpc, 'damaged', $_, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => {notes => SampleBackups::file("notes $_\n")}},
}) foreach ( 0, 2 );
unlink(glob("$Top/pc/damaged/2/attrib*")) or die("Can't remove the list of shares: $!\n");
mkdir("$Top/pc/damaged/$_") or die("Can't create backup $_: $!\n") foreach ( 1, 3 );
SampleBackups::backups(
    $Bpc, 'damaged',
    {num => 0}, {num => 1, type => 'incr', noFill => 1, level => 1}, {num => 2}, {num => 3},
);

SampleBackups::store($Bpc, 'unfinished', 0, {'' => {'' => {home => SampleBackups::directory()}}});
SampleBackups::backups($Bpc, 'unfinished', {num => 0, type => 'partial'});

# Host "special": two backups with the same start time, and directories with various defects.
my $Data = "$Top/pc/special";
SampleBackups::store($Bpc, 'special', $_, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {
        '' => {
            (map { $_ => SampleBackups::directory() } qw(blank compressed damaged incomplete)),
            absent => SampleBackups::file('', size => 5),
            acl    => SampleBackups::file("acl\n",
                xattr => {'user.gtar.%aacl' => "user::rw-\nuser:any:r--:1234\ngroup::r--\nmask::r--\nother::---"}),
            linked => SampleBackups::file("$_\n", nlinks => 2, inode => 7),
        },
        '/damaged'        => {notes => SampleBackups::file("damaged $_\n")},
        '/incomplete/sub' => {notes => SampleBackups::file("notes\n")},
    },
}) foreach ( 0, 1 );
SampleBackups::store_inode('special', $_, 7, SampleBackups::file("$_\n", nlinks => 2, inode => 7))
  foreach ( 0, 1 );

# An empty attrib file of an earlier version of BackupPC, without and with compression
mkdir("$Data/1/fhome/f$_") or die("Can't create $_: $!\n") foreach ( qw(blank compressed) );
SampleBackups::write_text("$Data/1/fhome/fblank/attrib", '');
{
    my $zio = BackupPC::XS::FileZIO::open("$Data/1/fhome/fcompressed/attrib", 1, SampleBackups::COMPRESS);
    $zio->write(\'');
    $zio->close();
}

# Remove the contents of the attrib file of directory "damaged" in backup 1 from the pool.
{
    my($attrib) = glob("$Data/1/fhome/fdamaged/attrib*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    unlink($Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS))
      or die("Can't remove the attributes from the pool: $!\n");
}
my $Start = 1_700_000_000;
SampleBackups::backups(
    $Bpc, 'special',
    {num => 0, type => 'incr', noFill => 1, level => 1, startTime => $Start},
    {num => 1, startTime => $Start},
);
SampleBackups::backups($Bpc, 'hidden', {num => 0});

SampleBackups::store($Bpc, 'locked', 0, {'' => {'' => {home => SampleBackups::directory()}}});
SampleBackups::backups($Bpc, 'locked', {num => 0});

#------------------------------------------------------------------------------------------
# Load the program with the sample data
#------------------------------------------------------------------------------------------

{
    no warnings 'redefine';
    local *BackupPC::Lib::new = sub { return $Bpc };
    local @ARGV = (
        '-f', '-m', '750', '-o', 'rw,no_default_permissions', '--exclude-hosts', 'HID*,none', $Top
    );
    my $script = "$FindBin::Bin/../backuppc-fusefs.pl";
    do $script;
    die($@) if ( $@ );
}

sub names
{
    my($path) = @_;

    my @list = $Fuse{readdir}->($path, 0);
    my $status = pop(@list);
    return "error $status" if ( $status );
    return join(' ', sort(grep { !/^\.\.?$/ } map { ref($_) ? $_->[1] : $_ } @list));
}

sub attributes
{
    my($path) = @_;

    my @stat = $Fuse{getattr}->($path);
    return @stat == 1 ? {error => $stat[0]} : {
        inode => $stat[1], mode => $stat[2], nlink => $stat[3], uid => $stat[4],
        rdev  => $stat[6], size => $stat[7], mtime => $stat[9],
    };
}

sub contents
{
    my($path, $size, $offset) = @_;

    my($status, $handle) = $Fuse{open}->($path, 0, {});
    return "error $status" if ( $status );
    my $data = $Fuse{read}->($path, $size || 4096, $offset || 0, $handle);
    $Fuse{release}->($path, 0, $handle);
    return $data;
}

sub target { return scalar($Fuse{readlink}->($_[0])) }

sub date { return strftime('%Y-%m-%dT%H:%M:%S', localtime(1_700_000_000 + 86400 * $_[0])) }

#------------------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------------------

subtest 'mount options' => sub {
    my %options = map { $_ => 1 } split(/,/, $Fuse{mountopts});
    ok($options{ro} && !$options{rw}, 'always read-only');
    ok(!$options{default_permissions}, 'default option disabled with no_');
    ok($options{'fsname=backuppc-fusefs'}, 'default filesystem name');
    add_mount_options('fsname=test');
    like(mount_options(), qr/(^|,)fsname=test(,|$)/, 'option with a value');

    ok($options{'attr_timeout=300'} && $options{auto_cache}, 'default caching');
    add_mount_options('no_attr_timeout,no_auto_cache');
    unlike(mount_options(), qr/(^|,)(attr_timeout|auto_cache)/, 'caching disabled with no_');
    add_mount_options('attr_timeout=5,auto_cache,kernel_cache');
    like(mount_options(),   qr/(^|,)attr_timeout=5(,|$)/, 'timeout changed');
    unlike(mount_options(), qr/(^|,)auto_cache/,          'auto_cache replaced by kernel_cache');
    add_mount_options('no_kernel_cache,auto_cache');

    local @ARGV = ('-o', 'allow_root,allow_other', $Top);
    ok(!eval { parse_command_line(); 1 }, 'allow_root and allow_other rejected');
    like($@, qr/cannot be combined/, 'reason');
    add_mount_options('no_allow_root,no_allow_other');
};

subtest 'access warning' => sub {
    my $warning = sub {
        my($mount_point, $options) = @_;
        local @ARGV = ('-o', $options, $mount_point);
        parse_command_line();
        my $text = '';
        {
            local *STDERR;
            open(STDERR, '>', \$text) or die("Can't redirect STDERR: $!\n");
            check_access();
        }
        return $text;
    };
    my $all = 'allow_other,no_default_permissions';
    chmod(oct('750'), $Top) or die("Can't change the permissions of $Top: $!\n");
    like($warning->('/usr', $all), qr/all users can read all files/, 'accessible mount point');
    is($warning->("$Top/conf", $all),                      '', 'protected parent directory');
    is($warning->('/usr', 'allow_other,default_permissions'), '', 'permissions enforced');
    is($warning->('/usr', 'no_allow_other,no_default_permissions'), '', 'current user only');
    local @ARGV = ($Top);
    parse_command_line();
};

subtest 'negated options' => sub {
    my $link = '/all/alpha/0/etc/link';
    local @ARGV = ('--correct-links', $Top);
    parse_command_line();
    is(target($link), "$Top/all/alpha/0/etc/fstab", '--correct-links');
    @ARGV = ('--no-correct-links', '--no-foreground', $Top);
    parse_command_line();
    is(target($link), '/etc/fstab', '--no-correct-links');
};

subtest 'layout' => sub {
    is(names('/'),    'all latest oldest versions', 'top level');
    is(names('/all'), 'alpha damaged empty locked special unfinished', 'hosts without the excluded host');
    my @names = (0 .. 4, 'latest', 'oldest', map { date($_) } 0 .. 4);
    is(names('/all/alpha'), join(' ', sort(@names)), 'backups');
    is(names('/all/empty'), '', 'host without backups');
    is(attributes('/all')->{mode}, S_IFDIR | oct('750'), 'option --mode');
    is(attributes('/all/none')->{error}, -ENOENT(), 'unknown host');
    is(attributes('/all/hidden/0')->{error}, -ENOENT(), 'excluded host');
};

subtest 'latest and oldest' => sub {
    is(names('/latest'), 'alpha damaged locked special', 'only hosts with a completed backup');
    is(target('/latest/alpha'), '../all/alpha/3', 'partial backup skipped');
    is(target('/oldest/alpha'), '../all/alpha/0', 'oldest');
    is(target('/all/alpha/latest'), '3', 'latest in the host directory');
    is(names('/all/unfinished'), join(' ', sort(0, date(0))), 'no symlinks without a completed backup');
    is(attributes('/all/alpha')->{mtime}, 1_700_000_000 + 86400 * 3, 'time of the host directory');
};

subtest 'shares' => sub {
    is(names("/all/alpha/$_->[0]"), $_->[1], "backup $_->[0]")
      foreach ( [0, 'boot etc'], [1, 'home'], [2, 'home'], [3, 'home'], [0, 'boot etc'] );
    is(names('/all/alpha/0/boot'), 'firmware kernel', 'share inside another share');
    is(contents('/all/alpha/0/boot/firmware/config'), "firmware\n", 'file in the inner share');
};

subtest 'incremental backup' => sub {
    is(names('/all/alpha/2/home'),          'notes', 'file added later is absent');
    is(contents('/all/alpha/2/home/notes'), "one\n", 'earlier contents');
    is(names('/all/alpha/3/home'),          'new notes', 'filled backup');
};

subtest 'files' => sub {
    my $etc = '/all/alpha/0/etc';
    is(names($etc), 'a b%c empty fstab gone link one tty two', 'names');
    my $fstab = attributes("$etc/fstab");
    is($fstab->{mode},  S_IFREG | oct('644'), 'mode');
    is($fstab->{uid},   1000,                 'owner');
    is($fstab->{size},  10,                   'size');
    is($fstab->{mtime}, 1_600_000_000,        'modification time');
    is(contents("$etc/fstab"),       "version 1\n", 'contents');
    is(contents("$etc/fstab", 1, 8), '1',           'read at an offset');
    is(contents("$etc/empty"),       '',            'empty file');
    my(undef, $handle) = $Fuse{open}->("$etc/fstab", 0, {});
    is($Fuse{read}->("$etc/fstab", 9, 0, $handle), 'version 1', 'sequential read');
    is($Fuse{read}->("$etc/fstab", 4, 3, $handle), 'sion',      'backward seek');
    $Fuse{release}->("$etc/fstab", 0, $handle);
    is(contents("$etc/a b%c"), "special name\n",    'special characters in a name');
    is(target("$etc/link"),    '/etc/fstab',        'symlink');
    is(attributes("$etc/tty")->{rdev}, (4 << 8) | 0x2C | (0x100 << 12), 'device number');
    is(attributes("$etc/none")->{error}, -ENOENT(), 'missing file');
};

subtest 'hardlinks' => sub {
    my($one, $two) = map { attributes("/all/alpha/0/etc/$_") } qw(one two);
    is($one->{nlink}, 2,             'link count');
    is($one->{inode}, $two->{inode}, 'same inode number');
    isnt($one->{inode}, attributes('/all/alpha/0/etc/fstab')->{inode}, 'different from other files');
    is(contents('/all/alpha/0/etc/two'), "linked\n", 'contents');
    my($old, $new) = map { attributes("/all/special/$_/home/linked") } 0, 1;
    isnt($old->{inode}, $new->{inode}, 'different backups with the same stored inode number');
};

subtest 'versions' => sub {
    is(names('/versions'), 'alpha damaged empty locked special unfinished', 'hosts');
    is(names('/versions/alpha'),         'boot etc home',          'names of all backups');
    is(names('/versions/alpha/home/notes'), join(' ', map { date($_) } 1, 3, 4), 'changes only');
    is(target('/versions/alpha/home/notes/' . date(3)), '../../../../all/alpha/3/home/notes', 'target');
    is(names('/versions/alpha/etc/gone'), date(0), 'deleted file');
};

# Return the names in a directory below /versions whose contents match, as "grep -l" does. Symlinks
# are followed. A target outside the mount point is returned as "outside TARGET".
sub search_versions
{
    my($path, $pattern) = @_;
    my @found;

    foreach my $name ( split(/ /, names($path)) ) {
        my $file = "$path/$name";
        while ( S_ISLNK(attributes($file)->{mode} || 0) ) {
            my $target = target($file);
            if ( $target =~ m{^/} ) {
                return "outside $target" if ( $target !~ s{^\Q$Top\E/}{/} );
                $file = $target;
            } else {
                $file =~ s{[^/]*$}{$target};
                1 while ( $file =~ s{/[^/]+/\.\.(?=/|$)}{} );
            }
        }
        push(@found, $name) if ( contents($file) =~ $pattern );
    }
    return join(' ', @found);
}

subtest 'search all versions' => sub {
    my $notes = '/versions/alpha/home/notes';
    is(search_versions($notes, qr/^three/),     date(3), 'one version');
    is(search_versions($notes, qr/^(?:one|four)/), join(' ', date(1), date(4)), 'several versions');
    is(search_versions($notes, qr/^none/),      '',      'no version');
    is(search_versions('/versions/alpha/etc/gone', qr/deleted/), date(0), 'deleted file');

    my $link = '/versions/alpha/etc/link';
    is(search_versions($link, qr/version/), 'outside /etc/fstab', 'absolute symlink');
    local @ARGV = ('--correct-links', $Top);
    parse_command_line();
    is(search_versions($link, qr/version/), date(0), 'absolute symlink with --correct-links');
    @ARGV = ('--no-correct-links', $Top);
    parse_command_line();
};

subtest 'changes while mounted' => sub {
    SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3], {num => 4});
    sleep(2);
    is(target('/latest/alpha'), '../all/alpha/4', 'completed backup becomes the latest');
    is(contents('/all/alpha/4/home/notes'), "four\n", 'contents of the new backup');
};

subtest 'missing list of shares' => sub {
    is(names('/all/damaged/0'), 'home',            'intact backup');
    is(names('/all/damaged/1'), 'error ' . -EIO(), 'incremental backup based on a damaged backup');
    is(names('/all/damaged/2'), 'error ' . -EIO(), 'damaged backup');
    is(names('/all/damaged/3'), '',                'empty backup');
    is(names('/versions/damaged/home/notes'), date(0), 'versions in the intact backup');
};

subtest 'unreadable list of backups' => sub {
    plan(skip_all => 'root can read all files') if ( $> == 0 );
    my $list   = "$Top/pc/locked/backups";
    my $denied = 'error ' . -EACCES();
    my $text   = '';
    {
        local *STDERR;
        open(STDERR, '>', \$text) or die("Can't redirect STDERR: $!\n");
        foreach my $locked ( $list, "$Top/pc/locked" ) {
            my $mode = (stat($locked))[2] & oct('7777');
            chmod(0, $locked) or die("Can't change the mode of $locked: $!\n");
            utime(undef, undef, $list);    # a list that has already been read would remain in use
            sleep(2);
            is(names("/$_/locked"), $denied, "/$_, no access to $locked") foreach ( qw(all versions) );
            is(attributes('/all/locked/0')->{error}, -EACCES(), 'backup');
            ok(attributes('/all/locked')->{mode}, 'the host itself is displayed');
            unlike(names('/latest'), qr/locked/, 'no latest backup');
            like(names('/latest'),   qr/alpha/,  'other hosts remain accessible');
            chmod($mode, $locked) or die("Can't restore the mode of $locked: $!\n");
            sleep(2);
            like(names('/all/locked'), qr/^0 /, 'accessible again without a new mount');
        }
    }
    my @messages = split(/\n/, $text);
    is(scalar(@messages), 1, 'logged once');
    like($messages[0], qr/can't read the list of backups of locked: /, 'message');
    is(names('/all/empty'), '', 'a host without backups is empty');
};

subtest 'errors' => sub {
    my $kernel = SampleBackups::file("kernel\n");
    unlink($Bpc->MD52Path($kernel->{digest}, $kernel->{compress}))
      or die("Can't remove the pool file: $!\n");
    is(contents('/all/alpha/0/boot/kernel'), 'error ' . -ENOENT(), 'missing pool file');
    is(contents('/all/alpha/0/etc/fstab'), "version 1\n", 'other files remain accessible');
    is(scalar($Fuse{mkdir}->('/x', 0)), -EROFS(), 'modifications rejected');
};

subtest 'backups with the same start time' => sub {
    my $date = strftime('%Y-%m-%dT%H:%M:%S', localtime($Start));
    is(names('/all/special'), join(' ', sort(0, 1, 'latest', 'oldest', $date, "${date}_")), 'names');
    is(target("/all/special/$date"),    '0', 'first');
    is(target("/all/special/${date}_"), '1', 'second');
    is(target("/versions/special/home/linked/${date}_"), '../../../../all/special/1/home/linked',
        'same name in /versions');
};

subtest 'damaged directories and files' => sub {
    my $home = '/all/special/1/home';
    foreach my $attempt ( 1, 2 ) {
        is(names("$home/damaged"), 'error ' . -EIO(), "unreadable list of files, attempt $attempt");
        is(names('/all/special/0/home/damaged'), 'error ' . -EIO(),
            "incremental backup based on it, attempt $attempt");
    }
    is(names('/versions/special/home/damaged'), '', 'versions remain accessible');
    is(names("$home/incomplete"),     '',      'missing list of files');
    is(names("$home/incomplete/sub"), 'error ' . -ENOENT(), 'directory below it');
    is(contents("$home/absent"), 'error ' . -EIO(), 'file without stored contents');
    is(contents('/all/special/0/home/absent'), 'error ' . -EIO(), 'the same in an incremental backup');
};

subtest 'backups are not modified' => sub {
    foreach my $name ( qw(blank compressed) ) {
        is(names("/all/special/$_/home/$name"), '', "empty attrib file, $name, backup $_") foreach ( 0, 1 );
        ok(-f "$Data/1/fhome/f$name/attrib",    'attrib file retained');
        ok(!-e "$Data/1/fhome/f$name/attrib_0", 'no new file');
    }
};

subtest 'extended attributes' => sub {
    my $md5 = sub { return scalar($Fuse{getxattr}->($_[0], 'user.backuppc.md5')) };
    is($md5->('/all/alpha/0/etc/fstab'),       md5_hex("version 1\n"), 'checksum');
    is($md5->('/all/alpha/2/home/notes'),      md5_hex("one\n"),       'incremental backup');
    is($md5->('/all/alpha/0/etc/empty'),       md5_hex(''),            'empty file');
    is($md5->('/all/special/1/home/absent'),   -ENODATA(),             'unknown checksum');
    is($md5->('/all/alpha/0/etc'),             -ENODATA(),             'directory');
    is($md5->('/latest/alpha'),                -ENODATA(),             'virtual symlink');
    is_deeply([$Fuse{listxattr}->('/all/alpha/0/etc/fstab')], [0], 'not listed');

    my $acl = $Fuse{getxattr}->('/all/special/1/home/acl', 'system.posix_acl_access');
    is_deeply(
        [unpack('V (vvV)*', $acl)],
        [2, 1, 6, 0xFFFFFFFF, 2, 4, 1234, 4, 4, 0xFFFFFFFF, 16, 4, 0xFFFFFFFF, 32, 0, 0xFFFFFFFF],
        'ACL of a tar backup with a numeric ID',
    );
};

subtest 'repeated messages' => sub {
    my $text = '';
    local *STDERR;
    open(STDERR, '>', \$text) or die("Can't redirect STDERR: $!\n");
    log_error($_) foreach ( 'first', 'second', 'first' );
    is($text =~ s/first//g, 1, 'logged once');
};

subtest 'selection of hosts' => sub {
    local @ARGV = ('--hosts', 'Alp*,hidden', '--hosts', 'empt?', $Top);
    parse_command_line();
    is(join(' ', grep { is_selected($_) } qw(al alp alpha beta empt empty hidden)), 'alp alpha empty',
        'wildcards, and exclusion of an included host');
};

subtest 'location of the data' => sub {
    # The configuration refers to a location that differs from the specified one.
    my $copy = SampleBackups::create();
    SampleBackups::write_text("$copy/conf/config.pl",
        "\$Conf{Language} = 'en';\n\$Conf{TopDir} = '/nonexistent';\n1;\n");
    local @ARGV = ('--topdir', $copy, '--config-dir', "$copy/conf", $Top);
    parse_command_line();
    my $bpc = open_backuppc();
    is($bpc->TopDir(),  $copy,        '--topdir');
    is($bpc->ConfDir(), "$copy/conf", '--config-dir');
    like($bpc->MD52Path('0' x 16, 3), qr{^\Q$copy\E/cpool/}, 'pool');
    is(join(' ', sort(keys(%{$bpc->HostInfoRead()}))), 'alpha damaged empty hidden locked special unfinished', 'hosts');
    rmdir("$copy/pc") or die("Can't remove $copy/pc: $!\n");
    ok(!eval { open_backuppc(); 1 }, 'directory without backups rejected');
    @ARGV = ('--topdir', "$copy/none", $Top);
    local *STDERR;
    open(STDERR, '>', \my $text) or die("Can't redirect STDERR: $!\n");
    ok(!GetOptions('topdir=s' => directory_option(\my $unused)), 'missing directory rejected');
};

done_testing();
