#!/usr/bin/perl

# Tests for backuppc-fusefs.pl. The FUSE callbacks are called directly on a set of generated
# sample backups, so neither a mount nor an existing BackupPC server is required.
#
# Usage: prove tests/

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use Errno qw(EACCES EBUSY EIO EMFILE ENODATA ENOENT EROFS ESTALE);
use Fcntl qw(:mode);
use FindBin;
use POSIX qw(strftime);
use Test::More;
use Time::HiRes qw(sleep);

use lib "$FindBin::Bin/lib";

BEGIN {
    plan(skip_all => 'the BackupPC libraries are not available')
      if ( !eval { require SampleBackups; BackupPC::XS->import(':all'); 1 } );
}

# Replacement for the Fuse module, which stores the callbacks instead of mounting.
my %Fuse;
{
    no warnings 'once';
    $INC{'Fuse.pm'} = __FILE__;
    *Fuse::main = sub { %Fuse = @_; return };
}

# The program checks for changes once per second. Advance its clock instead of waiting.
my $Elapsed;
BEGIN {
    $Elapsed = 0;
    *CORE::GLOBAL::time = sub () { return CORE::time() + $Elapsed };    # parsed like time()
}
sub next_check { $Elapsed += 2; return }

# Replace the users of the system, and count the queries.
my %Queries;
BEGIN {
    *CORE::GLOBAL::getpwnam = sub {
        my($name) = @_;
        $Queries{$name}++;
        return $name eq 'known' ? 2001 : undef;
    };
}

my $Top   = SampleBackups::create();
my $Hosts = 'alpha changing damaged empty locked old overlap special unfinished';    # not "hidden"
my $Bpc = SampleBackups::library($Top);

# Return the contents of a file.
sub read_text
{
    my($file) = @_;

    open(my $fh, '<:raw', $file) or die("Can't read $file: $!\n");
    local $/;
    return scalar(<$fh>);
}

# Change the list of hosts, so that the program discards all cached directories.
sub discard_cache
{
    SampleBackups::write_text("$Top/conf/hosts", read_text("$Top/conf/hosts") . "\n");
    next_check();
    return;
}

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
    ''  => {'' => {
        '/'              => SampleBackups::directory(),
        '/boot/firmware' => SampleBackups::directory(
            mode => oct('700'), uid => 0, gid => 5, mtime => 1_500_000_000),
    }},
    '/' => {
        ''      => {%Dir},
        '/etc'  => {
            fstab   => SampleBackups::file("version 1\n"),
            gone    => SampleBackups::file("deleted later\n"),
            empty   => SampleBackups::file(''),
            link    => SampleBackups::symlink_to('/etc/fstab'),
            inner   => SampleBackups::symlink_to('/boot/../boot/firmware/config'),
            sibling => SampleBackups::symlink_to('../boot/kernel'),
            above   => SampleBackups::symlink_to('/../.././etc/fstab'),
            tty     => SampleBackups::device('4,300'),
            one     => {%$Linked},
            two     => {%$Linked},
            'a b%c' => SampleBackups::file("special name\n"),
        },
        '/boot' => {
            kernel   => SampleBackups::file("kernel\n"),
            firmware => SampleBackups::directory(),
        },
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
my $Checksum = SampleBackups::file("wrong checksum\n");
my %Long = map { $_ => SampleBackups::file("$_\n" . SampleBackups::long_text()) }
  qw(intact short corrupt);
my $Acl = "user::rw-\nuser:any:r--:1234\ngroup::r--\nmask::r--\nother::---";
SampleBackups::store($Bpc, 'special', $_, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {
        '' => {
            (map { $_ => SampleBackups::directory() }
                  qw(blank compressed damaged incomplete invalid private)),
            %Long,
            absent => SampleBackups::file('', size => 5),
            acl    => SampleBackups::file("acl\n", xattr => {'user.gtar.%aacl' => $Acl}),
            linked   => SampleBackups::file("$_\n", nlinks => 2, inode => 7),
            lost     => SampleBackups::file('', nlinks => 2, inode => 70_000),
            checksum => $Checksum,
        },
        '/damaged'        => {notes => SampleBackups::file("damaged $_\n")},
        '/invalid'        => {notes => SampleBackups::file("invalid $_\n")},
        '/private'        => {notes => SampleBackups::file("private $_\n")},
        '/incomplete/sub' => {notes => SampleBackups::file("notes\n")},
    },
}) foreach ( 0, 1 );
SampleBackups::store_inode('special', $_, 7, SampleBackups::file("$_\n", nlinks => 2, inode => 7))
  foreach ( 0, 1 );

# An empty attrib file of an earlier version of BackupPC, without and with compression
mkdir("$Data/1/fhome/f$_") or die("Can't create $_: $!\n") foreach ( qw(blank compressed) );
SampleBackups::write_text("$Data/1/fhome/fblank/attrib", '');
{
    my $file = "$Data/1/fhome/fcompressed/attrib";
    my $zio  = BackupPC::XS::FileZIO::open($file, 1, SampleBackups::COMPRESS);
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

# Replace the attributes of directory "invalid" in backup 1 by data that cannot be decompressed.
{
    my($attrib) = glob("$Data/1/fhome/finvalid/attrib*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    my $file = $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS);
    unlink($file) or die("Can't remove $file: $!\n");
    SampleBackups::write_text($file, "\xFF" x 100);
}
SampleBackups::damage_checksum(SampleBackups::pool_file($Bpc, $Checksum));

# Damage two files in the pool: the first ends early, and the second has invalid data in the middle.
{
    my($short, $corrupt) = map { SampleBackups::pool_file($Bpc, $Long{$_}) } qw(short corrupt);
    chmod(oct('644'), $short, $corrupt) == 2
      or die("Can't change the mode of the pool files: $!\n");
    truncate($short, int((-s $short) / 2)) or die("Can't truncate $short: $!\n");
    open(my $fh, '+<', $corrupt) or die("Can't change $corrupt: $!\n");
    seek($fh, int((-s $corrupt) / 2), 0);
    print $fh "\xFF" x 4096;
    close($fh) or die("Can't change $corrupt: $!\n");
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

# Host "changing": its backup is replaced and removed by a test.
SampleBackups::store($Bpc, 'changing', 0, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => {notes => $Long{intact}}},
});
SampleBackups::backups($Bpc, 'changing', {num => 0});

# Host "overlap": two shares whose names correspond to the same path.
SampleBackups::store($Bpc, 'overlap', 0, {
    ''      => {'' => {map { $_ => SampleBackups::directory() } qw(home /home)}},
    '/home' => {'' => {both => SampleBackups::file("first\n"),  one => SampleBackups::file("1\n")}},
    'home'  => {'' => {both => SampleBackups::file("second\n"), two => SampleBackups::file("2\n")}},
});
SampleBackups::backups($Bpc, 'overlap', {num => 0});

# Host "old": a full and an incremental backup in the format of BackupPC 3. The contents of a
# hardlink are the path of its target within the share.
SampleBackups::store_v3($Bpc, 'old', 0, '/', {
    ''     => {etc => {type => BPC_FTYPE_DIR}},
    '/etc' => {
        fstab  => {data => "old\n"},
        link   => {type => BPC_FTYPE_SYMLINK, data => 'fstab'},
        hard   => {type => BPC_FTYPE_HARDLINK, data => 'etc/fstab'},
        dot    => {type => BPC_FTYPE_HARDLINK, data => './etc/fstab'},
        broken => {type => BPC_FTYPE_HARDLINK, data => 'etc/none'},
        loop   => {type => BPC_FTYPE_HARDLINK, data => 'etc/loop'},
    },
});
SampleBackups::store_v3($Bpc, 'old', 1, '/', {
    ''     => {etc => {type => BPC_FTYPE_DIR}},
    '/etc' => {fstab => {data => "changed\n"}},
});
SampleBackups::backups(
    $Bpc, 'old',
    {num => 0, version => '3.3.2'}, {num => 1, version => '3.3.2', type => 'incr', level => 1},
);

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

# Open a file. If the program requests a refresh of the attributes, request them and repeat the
# operation, as the kernel does.
sub open_file
{
    my($path) = @_;

    my @result = $Fuse{open}->($path, 0, {});
    return @result if ( $result[0] != -ESTALE() );
    attributes($path);
    return $Fuse{open}->($path, 0, {});
}

sub contents
{
    my($path, $size, $offset) = @_;

    my($status, $handle) = open_file($path);
    return "error $status" if ( $status );
    my $data = $Fuse{read}->($path, $size || 4096, $offset || 0, $handle);
    $Fuse{release}->($path, 0, $handle);
    return $data;
}

# Read a file in blocks, as the kernel does. Return the number of bytes or the first error.
sub read_all
{
    my($path) = @_;
    my($status, $handle) = open_file($path);
    return "error $status" if ( $status );
    my $data = '';
    while ( length($data) < attributes($path)->{size} ) {
        my $block = $Fuse{read}->($path, 131072, length($data), $handle);
        return "error $block" if ( $block =~ /^-\d+\z/ );
        $data .= $block;
        last if ( length($block) < 131072 );
    }
    $Fuse{release}->($path, 0, $handle);
    return length($data);
}

# Return the messages that the program logs while it executes a function.
sub messages
{
    my($function) = @_;
    my $text = '';
    local *STDERR;
    open(STDERR, '>', \$text) or die("Can't redirect STDERR: $!\n");
    $function->();
    return $text;
}

sub target { return scalar($Fuse{readlink}->($_[0])) }

sub date { return strftime('%Y-%m-%dT%H:%M:%S', localtime(1_700_000_000 + 86400 * $_[0])) }

#------------------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------------------

subtest 'mount options' => sub {
    my %options = map { $_ => 1 } split(/,/, $Fuse{mountopts});
    ok($options{ro} && !$options{rw}, 'always read-only');
    add_mount_options('rw,nofail');
    unlike(mount_options(), qr/(^|,)(rw|nofail)(,|$)/, 'options of /etc/fstab ignored');
    add_mount_options('dev,suid');    # as added by mount.fuse
    unlike(mount_options(), qr/(^|,)(dev|suid)(,|$)/, 'no privileges through setuid or device files');
    like(mount_options(), qr/(^|,)nodev,(.*,)?nosuid(,|$)/, 'disabled explicitly');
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

subtest 'symlinks' => sub {
    my $etc = '/all/alpha/0/etc';
    is(target("$etc/inner"), '/boot/../boot/firmware/config', 'unchanged by default');
    local @ARGV = ('--correct-links', $Top);
    parse_command_line();
    is(target("$etc/inner"), "$Top/all/alpha/0/boot/../boot/firmware/config",
        'corrected, in another share');
    is(target("$etc/above"), "$Top/all/alpha/0/etc/fstab", 'target above the root directory');
    is(target("$etc/sibling"),     '../boot/kernel', 'relative symlink unchanged');
    is(target('/latest/alpha'),    '../all/alpha/3', 'virtual symlink unchanged');
    @ARGV = ('--no-correct-links', $Top);
    parse_command_line();
};

subtest 'layout' => sub {
    is(names('/'),    'all latest oldest versions versions-metadata', 'top level');
    is(names('/all'), $Hosts, 'hosts without the excluded host');
    my @names = (0 .. 4, 'latest', 'oldest', map { date($_) } 0 .. 4);
    is(names('/all/alpha'), join(' ', sort(@names)), 'backups');
    is(names('/all/empty'), '', 'host without backups');
    is(attributes('/all')->{mode}, S_IFDIR | oct('750'), 'option --mode');
    is(attributes('/all/none')->{error}, -ENOENT(), 'unknown host');
    is(attributes('/all/hidden/0')->{error}, -ENOENT(), 'excluded host');
};

subtest 'latest and oldest' => sub {
    is(names('/latest'), 'alpha changing damaged locked old overlap special',
        'only hosts with a completed backup');
    is(target('/latest/alpha'), '../all/alpha/3', 'partial backup skipped');
    is(target('/oldest/alpha'), '../all/alpha/0', 'oldest');
    is(target('/all/alpha/latest'), '3', 'latest in the host directory');
    is(names('/all/unfinished'), join(' ', sort(0, date(0))),
        'no symlinks without a completed backup');
    is(attributes('/all/alpha')->{mtime}, 1_700_000_000 + 86400 * 3, 'time of the host directory');
};

subtest 'shares' => sub {
    is(names("/all/alpha/$_->[0]"), $_->[1], "backup $_->[0]")
      foreach ( [0, 'boot etc'], [1, 'home'], [2, 'home'], [3, 'home'], [0, 'boot etc'] );
    is(names('/all/alpha/0/boot'), 'firmware kernel', 'share inside another share');
    is(contents('/all/alpha/0/boot/firmware/config'), "firmware\n", 'file in the inner share');
    my $firmware = attributes('/all/alpha/0/boot/firmware');
    is($firmware->{mode},  S_IFDIR | oct('700'), 'permissions of a share');
    is($firmware->{uid},   0,                    'owner of a share');
    is($firmware->{mtime}, 1_500_000_000,        'modification time of a share');
};

subtest 'shares at the same location' => sub {
    my $home = '/all/overlap/0/home';
    is(names($home),            'both both_ one two', 'files of both shares');
    is(contents("$home/both"),  "first\n",            'conflicting name, first share');
    is(contents("$home/both_"), "second\n",           'conflicting name, second share');
};

subtest 'incremental backup' => sub {
    is(names('/all/alpha/2/home'),          'notes', 'file added later is absent');
    is(contents('/all/alpha/2/home/notes'), "one\n", 'earlier contents');
    is(names('/all/alpha/3/home'),          'new notes', 'filled backup');
};

subtest 'files' => sub {
    my $etc = '/all/alpha/0/etc';
    is(names($etc), 'a b%c above empty fstab gone inner link one sibling tty two', 'names');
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
    isnt($one->{inode}, attributes('/all/alpha/0/etc/fstab')->{inode},
        'different from other files');
    is(contents('/all/alpha/0/etc/two'), "linked\n", 'contents');
    my($old, $new) = map { attributes("/all/special/$_/home/linked") } 0, 1;
    isnt($old->{inode}, $new->{inode}, 'different backups with the same stored inode number');

    foreach my $num ( 0, 1 ) {
        my $text = messages(sub {
            is(contents("/all/special/$num/home/lost"), 'error ' . -EIO(), 'missing attributes');
        });
        like($text, qr/attributes of this hardlinked file are missing/, 'message');
    }
};

subtest 'BackupPC 3' => sub {
    my $etc = '/all/old/0/etc';
    is(names($etc), 'broken dot fstab hard link loop', 'full backup');
    is(names('/all/old/1/etc'), 'broken dot fstab hard link loop', 'incremental backup');
    is(contents("$etc/fstab"), "old\n", 'contents');
    is(contents('/all/old/1/etc/fstab'), "changed\n", 'changed contents');
    is(target("$etc/link"), 'fstab', 'symlink');

    my($hard) = grep { ref($_) && $_->[1] eq 'hard' } $Fuse{readdir}->($etc, 0);
    my $found = attributes("$etc/hard");
    is($hard->[2][2],     0,                         'hardlink listed with an unknown type');
    is($found->{mode},    S_IFREG | oct('644'),      'type and permissions of the target');
    is($found->{size},    4,                         'size of the target');
    is($hard->[2][1],     $found->{inode},           'consistent inode number');
    is(contents("$etc/hard"), "old\n",               'contents of the target');
    is(contents("$etc/dot"), "old\n",                'target that starts with a dot');
    is(contents('/all/old/1/etc/hard'), "changed\n", 'target in the incremental backup');
    my $text = messages(sub {
        is(attributes("$etc/broken")->{error}, -EIO(), 'hardlink without a target');
    });
    like($text, qr{/etc/broken: the target of the hardlink is missing: /etc/none}, 'message');
    like(messages(sub { is(attributes("$etc/loop")->{error}, -EIO(), 'circular hardlink') }),
        qr{/etc/loop: the target of the hardlink is another hardlink}, 'message');
};

subtest 'versions' => sub {
    is(names('/versions'), $Hosts, 'hosts');
    is(names('/versions/alpha'),         'boot etc home',          'names of all backups');
    is(names('/versions/alpha/home/notes'), join(' ', map { date($_) } 1, 3, 4), 'changes only');
    is(target('/versions/alpha/home/notes/' . date(3)), '../../../../all/alpha/3/home/notes',
        'target');
    is(names('/versions/alpha/etc/gone'), date(0), 'deleted file');
};

subtest 'versions of metadata' => sub {
    my $acl = sub {
        my($mask) = @_;    # as stored by rsync, which transfers the mask of one file for several
        return {'user.rsync.%aacl' => pack('V*', 0x80, 4, $mask, 0x80, 2001, 0x80000007)};
    };
    my $file = sub { return SampleBackups::file(@_) };
    my @steps = (    # contents of directory "home"
        {file => $file->("a\n"),                      sub => ['755'], acl => $acl->(5)},
        {file => $file->("b\n", mtime => 5),          sub => ['755'], acl => $acl->(7)},
        {file => $file->("b\n", mode => oct('600')),  sub => ['700'], acl => $acl->(7)},
        {file => $file->("b\n", mode => oct('600'), uid => 5), sub => ['700'], acl => undef},
        {file => $file->("b\n", mode => oct('600'), uid => 5, xattr => {'user.x' => 1}),
            sub => ['700'], acl => undef},
    );
    foreach my $num ( 0 .. $#steps ) {
        my $step = $steps[$num];
        SampleBackups::store($Bpc, 'metadata', $num, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {
                ''     => {
                    file  => $step->{file},
                    acl   => SampleBackups::file("acl\n", xattr => $step->{acl} || {}),
                    sub   => SampleBackups::directory(mode => oct($step->{sub}[0]), mtime => $num),
                },
                '/sub' => {same => SampleBackups::file("$num\n")},
            },
        });
    }
    SampleBackups::backups($Bpc, 'metadata', map { {num => $_} } 0 .. $#steps);
    SampleBackups::write_text("$Top/conf/hosts", read_text("$Top/conf/hosts") . "metadata 0 a\n");
    next_check();

    my $home  = '/versions-metadata/metadata/home';
    my $dates = sub { return join(' ', map { date($_) } @_) };
    is(names("$home/file"),     $dates->(0, 2, 3, 4),     'permissions, owner and others');
    is(names("$home/acl"),      $dates->(0, 3),           'ACL removed, stored mask ignored');
    is(names("$home/sub"),      $dates->(0, 2) . ' same', 'directory and its contents');
    is(names("$home/sub/same"), $dates->(0),              'change of contents only');
    is(names('/versions-metadata/metadata'), 'home',  'no versions of the root of a host');
    is(target("$home/file/" . date(2)), '../../../../all/metadata/2/home/file', 'target');
    is(attributes("$home/sub")->{mode}, S_IFDIR | oct('700'), 'permissions of a private directory');
    is(names('/versions/metadata/home/file'), $dates->(0, 1), 'versions of the contents');
    is(names('/versions/metadata/home/sub'),  'same',         'without those of directories');
};

subtest 'permissions in /versions' => sub {
    my $firmware = attributes('/versions/alpha/boot/firmware');
    is($firmware->{mode}, S_IFDIR | oct('700'), 'private directory');
    is($firmware->{uid},  0,                    'owner');

    my $directory = sub {
        my($mode, $uid, $gid, %extra) = @_;
        return SampleBackups::directory(mode => oct($mode), uid => $uid, gid => $gid, %extra);
    };
    my $version = {};
    foreach my $step (
        ['755', 1, 1, '755', 'first backup'],
        ['750', 1, 1, '750', 'restricted later'],
        ['755', 1, 1, '750', 'restriction retained'],
        ['755', 1, 2, '700', 'other group'],
        ['755', 2, 2, '0',   'other owner'],
    ) {
        my($mode, $uid, $gid, $expected, $name) = @$step;
        restrict_access($version, $directory->($mode, $uid, $gid));
        is(sprintf('%o', $version->{mode}), $expected, $name);
        is("$version->{uid} $version->{gid}", "$uid $gid", 'owner of the latest backup');
    }
    my $acl = {'user.rsync.%aacl' => pack('V*', 0x80, 0, 5, 0x80, 2001, 0x80000005)};
    restrict_access($version = {}, $directory->('750', 1, 1, xattr => $acl));
    is(sprintf('%o', $version->{mode}), '700', 'the mask of an ACL does not apply to the group');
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
    next_check();
    is(target('/latest/alpha'), '../all/alpha/4', 'completed backup becomes the latest');
    is(contents('/all/alpha/4/home/notes'), "four\n", 'contents of the new backup');
};

subtest 'backup replaced and removed during use' => sub {
    my $notes = '/all/changing/0/home/notes';
    my $text  = "intact\n" . SampleBackups::long_text();
    my(undef, $handle) = $Fuse{open}->($notes, 0, {});
    is($Fuse{read}->($notes, 6, 0, $handle), 'intact', 'file opened');

    unlink(glob("$Top/pc/changing/0/fhome/attrib*")) or die("Can't remove the list of files: $!\n");
    SampleBackups::store($Bpc, 'changing', 0, {
        home => {'' => {notes => SampleBackups::file("replaced\n")}},
    });
    SampleBackups::backups($Bpc, 'changing', {num => 0, startTime => 1_700_000_500});
    next_check();
    ok(contents($notes) eq "replaced\n", 'new contents');
    is($Fuse{read}->($notes, 100, 500_000, $handle), substr($text, 500_000, 100),
        'open file unchanged');

    SampleBackups::backups($Bpc, 'changing');
    next_check();
    is(attributes($notes)->{error}, -ENOENT(), 'removed backup');
    is(names('/all/changing'),      '',        'host without backups');
    unlike(names('/latest'), qr/changing/, 'no latest backup');
    is($Fuse{read}->($notes, 100, 600_000, $handle), substr($text, 600_000, 100),
        'open file still readable');
    $Fuse{release}->($notes, 0, $handle);
};

# Execute a function when the program calls another function for the first time.
sub during
{
    my($name, $change, $request) = @_;
    my $original = main->can($name);
    my $is_done;
    no strict 'refs';
    no warnings 'redefine';
    local *{"main::$name"} = sub {
        my @result = $original->(@_);
        $change->() if ( !$is_done++ );
        return wantarray ? @result : $result[-1];
    };
    return $request->();
}

subtest 'changes during a request' => sub {
    my @list = (@Backups[0 .. 2], {num => 3}, {num => 4});
    SampleBackups::backups($Bpc, 'alpha', @list);
    next_check();

    # Backup 3 becomes a set of differences from backup 4, and does not contain "notes" anymore.
    my($attrib) = glob("$Top/pc/alpha/3/fhome/attrib*");
    my $differences = sub {
        rename($attrib, "$Top/keep") or die("Can't rename $attrib: $!\n");
        my %files = (new => SampleBackups::file("new\n"));
        SampleBackups::store($Bpc, 'alpha', 3, {home => {'' => \%files}});
        SampleBackups::backups(
            $Bpc, 'alpha', @list[0 .. 2], {num => 3, noFill => 1, type => 'incr'}, $list[4]);
    };
    my $names = during('load_backup', $differences, sub { names('/all/alpha/3/home') });
    is($names, 'new notes', 'differences combined with the next backup');

    unlink(glob("$Top/pc/alpha/3/fhome/attrib*[0-9a-f]"))
      or die("Can't remove the differences: $!\n");
    rename("$Top/keep", $attrib) or die("Can't restore $attrib: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @list[0 .. 3]);
    next_check();
    $names = during('virtual_link', sub { SampleBackups::backups($Bpc, 'alpha', @list) },
        sub { names('/versions/alpha/home/notes') });
    is($names, join(' ', map { date($_) } 1, 3, 4), 'versions of a file');
};

subtest 'list of backups is replaced' => sub {
    my $list = "$Top/pc/alpha/backups";
    rename($list, "$list.old") or die("Can't rename $list: $!\n");
    next_check();
    my $child = fork() // die("Can't fork: $!\n");
    if ( !$child ) {
        select(undef, undef, undef, 0.3);
        rename("$list.old", $list);
        POSIX::_exit(0);
    }
    like(names('/all/alpha'), qr/^0 1 /, 'the program waits for the new list');
    waitpid($child, 0);
};

subtest 'backup is renamed' => sub {
    my $pc = "$Top/pc/alpha";
    rename("$pc/4", "$pc/5") && mkdir("$pc/4") or die("Can't rename backup 4: $!\n");
    discard_cache();
    my $text = messages(sub {
        is(names('/all/alpha/4'), 'error ' . -EIO(), 'not displayed as empty');
    });
    like($text, qr/backup 4 of alpha is being renamed/, 'message');
    rmdir("$pc/4") && rename("$pc/5", "$pc/4") or die("Can't restore backup 4: $!\n");
    is(names('/all/alpha/4/home'), 'notes', 'accessible again');
};

subtest 'refreshed attributes' => sub {
    my $home  = '/all/alpha/4/home';
    my $store = sub {
        my($text) = @_;
        unlink(glob("$Top/pc/alpha/4/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
        my %others = map { $_ => SampleBackups::file("$_\n") } 1 .. 1200;
        SampleBackups::store($Bpc, 'alpha', 4,
            {home => {'' => {notes => SampleBackups::file($text), %others}}});
        SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3], {num => 4, endTime => length($text)});
        next_check();
    };
    my $status = sub {
        my($name) = @_;
        my($status, $handle) = $Fuse{open}->("$home/$name", 0, {});
        $Fuse{release}->("$home/$name", 0, $handle) if ( !$status );
        return $status;
    };
    $store->("changed\n");
    is($status->('notes'), -ESTALE(), 'changed backup');
    is(scalar(grep { $status->($_) != -ESTALE() } 1 .. 1200), 0, 'many other files are opened');
    attributes("$home/notes");
    is($status->('notes'), 0, 'second attempt');
    is($status->('notes'), 0, 'opened again');
    $store->("changed again\n");
    is($status->('notes'), -ESTALE(), 'changed again within a short time');
    is((open_file('/all/alpha/0/etc/fstab'))[0], 0, 'unchanged backup');
    $Elapsed += 301;
    is($status->('notes'), 0, 'attributes have expired');
    unlink(glob("$Top/pc/alpha/4/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    SampleBackups::store($Bpc, 'alpha', 4, {home => {'' => {notes => SampleBackups::file("four\n")}}});
    SampleBackups::backups($Bpc, 'alpha', @Backups[0 .. 3], {num => 4});
    next_check();
};

# BackupPC changes the stored attributes while the program reads them.
subtest 'attributes replaced while they are read' => sub {
    my $home   = "$Top/pc/changing/7/fhome";
    my $digest = \&BackupPC::XS::FileDigest::digest;
    my $notes  = sub { return {'' => {$_[0] => SampleBackups::file("replaced\n")}} };
    SampleBackups::store($Bpc, 'changing', 7,
        {'' => {'' => {home => SampleBackups::directory()}}, home => $notes->('before')});
    SampleBackups::backups($Bpc, 'changing', {num => 7});
    next_check();
    names('/all/changing/7');
    my($attrib) = glob("$home/attrib*");
    {
        no warnings 'redefine';
        local *BackupPC::XS::FileDigest::digest = sub {
            my @result = $digest->(@_);
            if ( -e $attrib ) {
                unlink($attrib) or die("Can't remove $attrib: $!\n");
                SampleBackups::store($Bpc, 'changing', 7, {home => $notes->('after')});
            }
            return wantarray ? @result : $result[0];
        };
        is(names('/all/changing/7/home'), 'after', 'read again');
    }
    unlink(glob("$home/attrib*")) or die("Can't remove the attributes: $!\n");
    SampleBackups::store($Bpc, 'changing', 7, {home => $notes->('before')});
    discard_cache();
    is(names('/all/changing/7/home'), 'before', 'the replaced attributes were not cached as empty');

    # The library creates an empty file before it renames it.
    foreach my $id ( 1 .. 50 ) {
        SampleBackups::write_text("$home/attrib.$id", '');
        SampleBackups::write_text("$home/temporary",  '');
        rename("$home/temporary", "$home/attrib.0$id");
    }
    my($file) = find_attrib($home, 'attrib');
    is("$home/$file", $attrib, 'temporary files are ignored');
    SampleBackups::backups($Bpc, 'changing');
    next_check();
};

# Return the entries of the directory "home" of backup $num of host "flux" or the error, followed by the
# contents of the file "notes".
sub flux
{
    my($num) = @_;
    my $home = "/all/flux/$num/home";
    return names($home) . ', ' . contents("$home/notes");
}

subtest 'directories that BackupPC is changing' => sub {
    my $busy = 'error ' . -EBUSY();
    my $busy_file = sub { return attributes("/all/flux/$_[0]/home/notes")->{error} // 0 };
    my $store = sub {
        my($num, $files, @other) = @_;
        unlink(glob("$Top/pc/flux/$num/fhome/attrib*"));
        SampleBackups::store($Bpc, 'flux', $num, {home => {'' => $files, @other}});
    };
    my $sub  = SampleBackups::directory();
    my $file = \&SampleBackups::file;
    my $list = sub {
        sleep(0.05);    # the list has to be newer than the attributes
        SampleBackups::backups($Bpc, 'flux', @_);
        sleep(0.05);
        next_check();
    };
    my @incr = (type => 'incr', noFill => 1, level => 1);
    SampleBackups::write_text("$Top/conf/hosts", read_text("$Top/conf/hosts") . "flux 0 test\n");

    # A backup in progress: backup 1 contains the previous attributes of the changed directory last.
    SampleBackups::store($Bpc, 'flux', 1, {'' => {'' => {home => $sub}}});
    $store->(1, {notes => $file->("1\n"), sub => $sub}, '/sub' => {inner => $file->("inner\n")});
    mkdir("$Top/pc/flux/0") or die("Can't create backup 0: $!\n");
    $list->({num => 0, @incr}, {num => 1, type => 'active', startTime => CORE::time()});
    is(flux(0), "notes sub, 1\n", 'nothing has changed yet');
    $store->(1, {notes => $file->("2\n"), sub => $sub});
    discard_cache();
    like(messages(sub { is(names('/all/flux/0/home'), $busy, 'changed directory') }),
        qr/BackupPC is changing backup 0 of flux/, 'message');
    is($busy_file->(0), -EBUSY(), 'changed file');
    is(names('/all/flux/0/home/sub'), 'inner', 'subdirectory');
    is(flux(1), "notes sub, 2\n", 'backup in progress');
    is(names('/versions/flux/home'), '', 'not included in /versions');
    sleep(0.05);
    $store->(0, {notes => $file->("1\n")});
    $Elapsed += 11;
    is(flux(0), "notes sub, 1\n", 'the previous attributes are available');
    is(names('/versions/flux/home/notes'), date(0), 'included in /versions');

    # Both attributes are written while the program reads them.
    unlink(glob("$Top/pc/flux/0/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    $store->(1, {notes => $file->("1\n"), sub => $sub});
    $list->({num => 0, @incr}, {num => 1, type => 'active', startTime => CORE::time()});
    $store->(1, {notes => $file->("2\n"), sub => $sub});
    sleep(0.05);
    discard_cache();
    names('/all/flux/0');
    is(during('read_chain', sub { $store->(0, {notes => $file->("1\n")}) }, sub { flux(0) }),
        "notes sub, 1\n", 'the attributes are read again');

    # Backup 1 is deleted, and its attributes are added to backup 0.
    $store->(2, {notes => $file->("3\n"), sub => $sub});
    SampleBackups::store($Bpc, 'flux', 2, {'' => {'' => {home => $sub}}});
    unlink(glob("$Top/pc/flux/0/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    $store->(1, {notes => $file->("2\n")});
    $list->({num => 0, @incr}, {num => 1, @incr}, {num => 2});
    is(flux($_), "notes sub, 2\n", "backup $_ before the removal") foreach ( 0, 1 );
    mkdir("$Top/pc/flux/0/refCnt") or die("Can't create a directory: $!\n");
    SampleBackups::write_text("$Top/pc/flux/0/refCnt/needFsck.del", '');
    sleep(0.05);
    discard_cache();
    is(flux(0), "notes sub, 2\n", 'this directory has not been processed yet');
    unlink(glob("$Top/pc/flux/1/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    discard_cache();
    is(names("/all/flux/$_/home"), $busy, "backup $_ while the attributes are moved")
      foreach ( 0, 1 );
    $store->(0, {notes => $file->("2\n")});
    $Elapsed += 11;
    is(flux(0), "notes sub, 2\n", 'the attributes have been moved');
    unlink("$Top/pc/flux/0/refCnt/needFsck.del") or die("Can't remove a file: $!\n");
    $list->({num => 0, @incr}, {num => 2});
    is(flux(0), "notes sub, 2\n", 'the backup has been removed');

    # The list contains a backup that does not exist, or the last backup is incomplete.
    $list->({num => 0, @incr}, {num => 1, @incr}, {num => 2});
    rename("$Top/pc/flux/1", "$Top/pc/flux/moved") or die("Can't rename backup 1: $!\n");
    $list->({num => 0, @incr}, {num => 1, @incr}, {num => 2, endTime => 1});
    like(messages(sub { is(names('/all/flux/0/home'), 'error ' . -EIO(), 'missing backup') }),
        qr{flux/1 does not exist}, 'message');
    $list->({num => 0, @incr}, {num => 2, @incr});
    is(names('/all/flux/0/home'), 'error ' . -EIO(), 'the last backup consists of differences');
};

subtest 'directory deleted during a backup' => sub {
    my $dir  = SampleBackups::directory();
    my $file = \&SampleBackups::file;
    SampleBackups::store($Bpc, 'flux', 21, {
        ''   => {'' => {home => $dir}},
        home => {'' => {sub => $dir}, '/sub' => {one => $file->("1\n"), two => $file->("2\n")}},
    });
    mkdir("$Top/pc/flux/20") or die("Can't create backup 20: $!\n");
    sleep(0.05);
    SampleBackups::backups($Bpc, 'flux', {num => 20, type => 'incr', noFill => 1},
        {num => 21, type => 'active', startTime => CORE::time()});
    sleep(0.05);
    next_check();
    is(names('/all/flux/20/home/sub'), 'one two', 'before the removal');

    # Only a part of the previous attributes has been written.
    unlink(glob("$Top/pc/flux/21/fhome/{,fsub/}attrib*")) == 2 && rmdir("$Top/pc/flux/21/fhome/fsub")
      or die("Can't remove the directory: $!\n");
    SampleBackups::store($Bpc, 'flux', 20,
        {home => {'' => {sub => $dir}, '/sub' => {two => $file->("2\n")}}});
    discard_cache();
    is(names('/all/flux/20/home/sub'), 'error ' . -EBUSY(), 'incomplete attributes');

    SampleBackups::store($Bpc, 'flux', 20,
        {home => {'/sub' => {one => $file->("1\n"), two => $file->("2\n")}}});
    SampleBackups::backups($Bpc, 'flux',
        {num => 20, type => 'incr', noFill => 1}, {num => 21, type => 'incr'});
    next_check();
    is(names('/all/flux/20/home/sub'), 'one two', 'the backup is complete');

    # BackupPC creates temporary files in this directory when it restores files.
    sleep(0.05);
    mkdir("$Top/pc/flux/20/temporary") or die("Can't create a directory: $!\n");
    discard_cache();
    is(names('/all/flux/20'), 'home', 'a change of the top directory has no effect');
};

subtest 'hardlinks in a backup in progress' => sub {
    my %link  = (nlinks => 2, inode => 7);
    my $entry = SampleBackups::file('', %link);
    SampleBackups::store($Bpc, 'flux', 9,
        {'' => {'' => {home => SampleBackups::directory()}}, home => {'' => {one => $entry}}});
    SampleBackups::store_inode('flux', 9, 7, SampleBackups::file("old\n", %link));
    mkdir("$Top/pc/flux/8") or die("Can't create backup 8: $!\n");
    sleep(0.05);
    SampleBackups::backups($Bpc, 'flux',
        {num => 8, type => 'incr', noFill => 1},
        {num => 9, type => 'active', startTime => CORE::time()});
    sleep(0.05);
    next_check();
    is(contents('/all/flux/8/home/one'), "old\n", 'unchanged');
    SampleBackups::store_inode('flux', 9, 7, SampleBackups::file("new\n", %link));
    discard_cache();
    is(attributes('/all/flux/8/home/one')->{error}, -EBUSY(), 'changed');
    is(names('/all/flux/8/home'), 'one', 'the directory is not affected');
    sleep(0.05);
    SampleBackups::store_inode('flux', 8, 7, SampleBackups::file("old\n", %link));
    $Elapsed += 11;
    is(contents('/all/flux/8/home/one'), "old\n", 'the previous attributes are available');
    is(contents('/all/flux/9/home/one'), "new\n", 'backup in progress');
};

subtest 'copy of the latest backup' => sub {
    my %copy = (startTime => 1_700_000_000, endTime => 1_700_000_100);
    SampleBackups::backups($Bpc, 'flux', {num => 9}, {num => 10, startTime => $copy{startTime}});
    next_check();
    is(target('/latest/flux'), '../all/flux/10', 'two backups');
    SampleBackups::backups($Bpc, 'flux', {num => 9, %copy}, {num => 10, %copy});
    next_check();
    is(target('/latest/flux'), '../all/flux/9', 'the copy made for the next backup is skipped');
};

subtest 'unreadable list of hosts' => sub {
    plan(skip_all => 'root can read all files') if ( $> == 0 );
    my $hosts = "$Top/conf/hosts";
    chmod(0, $hosts) or die("Can't change the mode of $hosts: $!\n");
    next_check();
    like(messages(sub { is(names('/all'), 'error ' . -EIO(), 'not displayed as empty') }),
        qr/can't read the list of hosts/, 'message');
    chmod(oct('644'), $hosts) or die("Can't restore the mode of $hosts: $!\n");
    next_check();
    like(names('/all'), qr/^alpha /, 'accessible again');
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
    sleep(1);    # the time of a change has a resolution of one second
    {
        local *STDERR;
        open(STDERR, '>', \$text) or die("Can't redirect STDERR: $!\n");
        foreach my $locked ( $list, "$Top/pc/locked" ) {
            my $mode = (stat($locked))[2] & oct('7777');
            chmod(0, $locked) or die("Can't change the mode of $locked: $!\n");
            next_check();
            is(names("/$_/locked"), $denied, "/$_, no access to $locked")
              foreach ( qw(all versions) );
            is(attributes('/all/locked/0')->{error}, -EACCES(), 'backup');
            ok(attributes('/all/locked')->{mode}, 'the host itself is displayed');
            unlike(names('/latest'), qr/locked/, 'no latest backup');
            like(names('/latest'),   qr/alpha/,  'other hosts remain accessible');
            chmod($mode, $locked) or die("Can't restore the mode of $locked: $!\n");
            next_check();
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
    is(contents('/all/alpha/0/boot/kernel'), 'error ' . -EIO(), 'missing pool file');
    is(contents('/all/alpha/0/etc/fstab'), "version 1\n", 'other files remain accessible');
    is(scalar($Fuse{mkdir}->('/x', 0)), -EROFS(), 'modifications rejected');
};

subtest 'backups with the same start time' => sub {
    my $date = strftime('%Y-%m-%dT%H:%M:%S', localtime($Start));
    my @names = sort(0, 1, 'latest', 'oldest', $date, "${date}_");
    is(names('/all/special'), "@names", 'names');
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
    is(names("$home/incomplete/sub"), 'error ' . -ESTALE(), 'directory below it');
    is(contents("$home/absent"), 'error ' . -EIO(), 'file without stored contents');
    is(contents('/all/special/0/home/absent'), 'error ' . -EIO(),
        'the same in an incremental backup');
};

subtest 'damaged contents' => sub {
    my $home = '/all/special/1/home';
    is(read_all("$home/intact"), $Long{intact}{size}, 'intact file');
    my $text = messages(sub {
        is(read_all("$home/$_"), 'error ' . -EIO(), "$_ file") foreach ( qw(short corrupt) );
        is(contents("$home/$_", 10, $Long{$_}{size} - 10), -EIO(), "$_ file, read at the end")
          foreach ( qw(short corrupt) );
        is(contents("$home/checksum"), -EIO(), 'wrong checksum');
        is(names("/all/special/$_/home/invalid"), 'error ' . -EIO(),
            "invalid list of files, backup $_")
          foreach ( 0, 1 );
    });
    like($text, qr{\Q$home/$_\E}, "message, $_ file") foreach ( qw(short corrupt) );
    is(contents("$home/intact", 10, $Long{intact}{size}), '', 'read at the end of an intact file');

    # Damaged data can be decompressed to a longer sequence of wrong bytes.
    SampleBackups::store($Bpc, 'special', 1, {home => {'/blank' => {
        longer => SampleBackups::file("longer than recorded\n", size => 6),
        link   => SampleBackups::file('x' x 65537, type => BPC_FTYPE_SYMLINK, size => 65536),
        cut    => SampleBackups::file('tar', type => BPC_FTYPE_SYMLINK, size => 6),
        zero   => SampleBackups::file("not empty\n", size => 0),
        late   => SampleBackups::file("late\n", mtime => 2**32 + 7),
    }}});
    unlink("$Data/1/fhome/fblank/attrib") or die("Can't remove the attributes: $!\n");
    discard_cache();
    messages(sub {
        is(contents("$home/blank/longer"), -EIO(), 'contents longer than the recorded size');
        is(contents("$home/blank/longer", 6), -EIO(), 'the same, read up to the recorded size');
        is(target("$home/blank/$_"), -EIO(), "target of a symlink ($_)") foreach ( qw(link cut) );
        is(contents("$home/blank/zero"), 'error ' . -EIO(), 'empty file with contents');
    });
    is_deeply(attributes("$home/blank/late")->{mtime}, [2**32 + 7, 0], 'time after January 2038');
    unlink(glob("$Data/1/fhome/fblank/attrib*")) or die("Can't remove the attributes: $!\n");
    SampleBackups::write_text("$Data/1/fhome/fblank/attrib", '');
    discard_cache();
};

subtest 'unreadable directories' => sub {
    plan(skip_all => 'root can read all files') if ( $> == 0 );
    foreach my $case ( ['special/1', '/fhome/fprivate', '/home/private'],
                       ['special/0', '/fhome/fprivate', '/home/private'],
                       ['alpha/1',   '',                ''],
                       ['old/0',     '/f%2f/fetc',      '/etc'],
                       ['old/1',     '/f%2f/fetc',      '/etc'] ) {
        my($backup, $stored, $path) = @$case;
        my $dir = "$Top/pc/$backup$stored";
        # Discard the cached directories.
        discard_cache();
        my $mode = (stat($dir))[2] & oct('7777');
        chmod(0, $dir) or die("Can't change the mode of $dir: $!\n");
        my $text = messages(sub {
            foreach my $attempt ( 1, 2 ) {
                is(names("/all/$backup$path"), 'error ' . -EIO(),
                    "/all/$backup$path, attempt $attempt");
            }
        });
        like($text, qr{can't read .*\Q$backup\E}, 'message');
        chmod($mode, $dir) or die("Can't restore the mode of $dir: $!\n");
        like(names("/all/$backup$path"), qr/notes|home|fstab/, 'accessible again');
    }
};

subtest 'backups are not modified' => sub {
    foreach my $name ( qw(blank compressed) ) {
        is(names("/all/special/$_/home/$name"), '', "empty attrib file, $name, backup $_")
          foreach ( 0, 1 );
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
    is($md5->('/all/special/1/home/lost'), -ENODATA(), 'hardlink whose attributes are missing');
    my $entry = SampleBackups::file("x\n", xattr => {
        'user.backuppc.md5' => 'original', 'security.selinux' => 'label',
    });
    SampleBackups::store($Bpc, 'flux', 9, {home => {'/files' => {x => $entry}}});
    unlink(glob("$Top/pc/flux/9/fhome/attrib*")) or die("Can't remove the attributes: $!\n");
    SampleBackups::store($Bpc, 'flux', 9, {home => {'' => {files => SampleBackups::directory()}}});
    SampleBackups::backups($Bpc, 'flux', {num => 9});
    next_check();
    is($md5->('/all/flux/9/home/files/x'), 'original', 'stored attribute with the same name');
    my @names = $Fuse{listxattr}->('/all/flux/9/home/files/x');
    is_deeply(\@names, [has_selinux() ? () : 'security.selinux', 'user.backuppc.md5', 0],
        'SELinux label only listed if the kernel does not replace it');

    is_deeply([$Fuse{listxattr}->('/all/special/1/home/acl')], ['system.posix_acl_access', 0],
        'converted ACL listed instead of the stored one');
    my $acl = $Fuse{getxattr}->('/all/special/1/home/acl', 'system.posix_acl_access');
    is_deeply(
        [unpack('V (vvV)*', $acl)],
        [2, 1, 6, 0xFFFFFFFF, 2, 4, 1234, 4, 4, 0xFFFFFFFF, 16, 4, 0xFFFFFFFF, 32, 0, 0xFFFFFFFF],
        'ACL of a tar backup with a numeric ID',
    );
    is($Fuse{getxattr}->('/all/special/1/home/acl', 'user.gtar.%aacl'), -ENODATA(),
        'stored ACL unavailable under a name that is not listed');
};

# The BackupPC library can crash when it reads damaged attributes. The program must detect the
# damage before. Each case is executed in a separate process.
subtest 'damaged attributes' => sub {
    my %files = map { ("file $_" => SampleBackups::file("$_\n")) } 1 .. 40;
    SampleBackups::store($Bpc, 'special', 1, {fragile => {'' => \%files}});
    my $state = host_state('special');
    my($backup) = grep { $_->{num} == 1 } @{$state->{backups}};
    my($attrib) = glob("$Data/1/ffragile/attrib_*");
    my($digest) = $attrib =~ /_([0-9a-f]+)$/ or die("Unexpected format of $attrib\n");
    my $file = $Bpc->MD52Path(pack('H*', $digest), SampleBackups::COMPRESS);
    my $good = read_text($file);
    chmod(oct('644'), $file) or die("Can't change the mode of $file: $!\n");

    my %results;
    for ( my $i = 0 ; $i < length($good) ; $i += 7 ) {
        my $bad = $good;
        substr($bad, $i, 1) ^= chr(1 << ($i % 8));
        SampleBackups::write_text($file, $bad);
        my $child = fork() // die("Can't fork: $!\n");
        if ( !$child ) {
            open(STDERR, '>', '/dev/null');
            POSIX::_exit(eval { read_attributes($backup, 'ffragile') } ? 1 : 0);
        }
        waitpid($child, 0);
        $results{$?}++;
    }
    SampleBackups::write_text($file, $good);
    is_deeply([grep { $_ & 127 } keys(%results)], [], 'no crash');

    # A few bits of compressed data, for example in the header, do not affect the contents.
    cmp_ok($results{0}, '>', 20 * ($results{256} || 0), 'damage detected');
    is(keys(%{read_attributes($backup, 'ffragile')->{entries}}), 40, 'undamaged attributes');
};

subtest 'position after a read error' => sub {
    my $path = '/all/special/1/home/corrupt';
    my $size = $Long{corrupt}{size};
    messages(sub {
        my($status, $handle) = open_file($path);
        is($Fuse{read}->($path, $size, 0, $handle), -EIO(), 'error');
        is($handle->{position}, 0, 'the next read starts at the beginning');
        is($Fuse{read}->($path, 8, 0, $handle), "corrupt\n", 'the intact part can be read');
        $Fuse{release}->($path, 0, $handle);
    });
};

subtest 'backup in progress' => sub {
    my $store = sub {
        my(@names) = @_;
        unlink(glob("$Top/pc/unfinished/1/fhome/attrib*"));
        SampleBackups::store($Bpc, 'unfinished', 1, {
            ''   => {'' => {home => SampleBackups::directory()}},
            home => {'' => {map { $_ => SampleBackups::file("$_\n") } @names}},
        });
    };
    $store->('one');
    SampleBackups::backups(
        $Bpc, 'unfinished', {num => 0, type => 'partial'}, {num => 1, type => 'active'});
    next_check();
    is(names('/all/unfinished/1/home'), 'one', 'first files');
    $store->('one', 'two');
    next_check();
    is(names('/all/unfinished/1/home'), 'one', 'cached');
    $Elapsed += 10;
    is(names('/all/unfinished/1/home'), 'one two', 'reloaded after some time');
};

subtest 'shared entries' => sub {
    my $list = sub { return get_directory("/all/shared/$_[0]/home")->{entries} };
    my $home = {''   => {'' => {home => SampleBackups::directory()}}};
    SampleBackups::store($Bpc, 'shared', $_, $home) foreach ( 0 .. 3 );
    SampleBackups::store($Bpc, 'shared', 3, {home => {'' => {one => SampleBackups::file("3\n")}}});
    SampleBackups::store($Bpc, 'shared', 1, {home => {'' => {two => SampleBackups::file("1\n")}}});
    my @incremental = (noFill => 1, type => 'incr');
    SampleBackups::backups(
        $Bpc, 'shared', (map { {num => $_, @incremental} } 0 .. 2), {num => 3});
    SampleBackups::write_text("$Top/conf/hosts", read_text("$Top/conf/hosts") . "shared 0 test\n");
    next_check();
    is(names("/all/shared/$_/home"), $_ < 2 ? 'one two' : 'one', "backup $_") foreach ( 0 .. 3 );
    is($list->(2), $list->(3), 'identical directories share their entries');
    is(get_directory('/all/shared/2/home')->{size}, 1, 'shared entries are counted once');
    is(names('/versions/shared/home/one'), date(0), 'versions of an unchanged file');
    is(names('/versions/shared/home'), 'one two', 'names of all backups');
};

subtest 'encoded names' => sub {
    foreach my $case ( ['', ''], ['/', ''], ['home', '/a/b'], ['/x%y', "/50%/two\nlines/\r/f"] ) {
        my($share, $path) = @$case;
        is(stored_location($share, $path),
            $Bpc->fileNameEltMangle($share) . $Bpc->fileNameMangle($path), 'same as BackupPC');
    }
};

subtest 'ACL masks' => sub {
    # The ACL "user::rw-,user:2001:rwx,group::r--,other::---". Rsync stores the mask of one file for
    # several files.
    my $stored = pack('V*', 0x80, 4, 5, 0x80, 2001, 0x80000007);
    my $no_id  = 0xFFFFFFFF;
    foreach my $mask ( 5, 7 ) {
        my $entry = {mode => oct('600') | $mask << 3, xattr => {'user.rsync.%aacl' => $stored}};
        my(undef, @acl) = unpack('V (vvV)*', kernel_acls($entry)->{'system.posix_acl_access'});
        is_deeply(
            \@acl,
            [1, 6, $no_id, 2, 7, 2001, 4, 4, $no_id, 16, $mask, $no_id, 32, 0, $no_id],
            "mask $mask",
        );
    }
    my $setgid = kernel_acls({mode => oct('2600'), xattr => {'user.rsync.%aacl' => $stored}});
    my @tags   = unpack('V (vvV)*', $setgid->{'system.posix_acl_access'});
    is("@tags[10, 11]", '16 0', 'mask of a file with the setgid bit and without group permissions');
    my $default = pack('V*', 7, 5, 4, 0, 2001, 0x80000007);
    my $acls    = kernel_acls({mode => oct('777'), xattr => {'user.rsync.%dacl' => $default}});
    my(undef, @acl) = unpack('V (vvV)*', $acls->{'system.posix_acl_default'});
    is($acl[10], 4, 'mask of a default ACL');
};

subtest 'names in ACLs' => sub {
    my $text = "user::rw-\nuser:known:r--\nuser:unknown:r--\ngroup::r--\nother::---";
    foreach my $attempt ( 1, 2 ) {
        my @ids = map { $_->[0] == 2 ? $_->[2] : () } acl_from_text($text);
        is("@ids", '2001', "ID of the user, unknown user left out, attempt $attempt");
    }
    is_deeply([@Queries{qw(known unknown)}], [1, 1], 'each name is looked up once');
};

subtest 'number of open files' => sub {
    my $fstab = '/all/alpha/0/etc/fstab';
    my $limit = POSIX::sysconf(POSIX::_SC_OPEN_MAX());
    plan(skip_all => 'the limit is too high for a test') if ( $limit > 5000 );
    my($status, @handles);
    while ( @handles <= $limit ) {
        ($status, my $handle) = open_file($fstab);
        last if ( $status );
        push(@handles, $handle);
    }
    is($status, -EMFILE(), 'limited');
    is(names('/all/overlap/0/home'), 'both both_ one two', 'directories remain accessible');
    $Fuse{release}->($fstab, 0, $_) foreach ( @handles );
    is(contents($fstab), "version 1\n", 'files can be opened again');
};

subtest 'pool is not modified' => sub {
    no warnings 'redefine';
    local *BackupPC::XS::AttribCache::new = sub { die("the cache for writing is used\n") };
    discard_cache();
    foreach my $path ( '/all/alpha/0/etc/one', map { "/all/special/$_/home/linked" } 0, 1 ) {
        is(attributes($path)->{nlink}, 2, "attributes of a hardlinked file, $path");
    }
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
    my @selected = grep { is_selected($_) } qw(al alp alpha beta empt empty hidden);
    is("@selected", 'alp alpha empty',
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
    my @hosts = sort(grep { $_ ne 'hidden' } keys(%{$bpc->HostInfoRead()}));
    is("@hosts", $Hosts, 'hosts');
    rmdir("$copy/pc") or die("Can't remove $copy/pc: $!\n");
    ok(!eval { open_backuppc(); 1 }, 'directory without backups rejected');
    @ARGV = ('--topdir', "$copy/none", $Top);
    local *STDERR;
    open(STDERR, '>', \my $text) or die("Can't redirect STDERR: $!\n");
    ok(!GetOptions('topdir=s' => directory_option(\my $unused)), 'missing directory rejected');
};

done_testing();
