#!/usr/bin/perl

# Tests for backuppc-fusefs.pl. The FUSE callbacks are called directly on a set of generated
# sample backups, so neither a mount nor an existing BackupPC server is required.
#
# Usage: prove tests/

use strict;
use warnings;

use Errno qw(EIO EMFILE ENOENT EROFS ESTALE);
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
            one     => {%$Linked, digest => ''},    # stored with the inode only
            two     => {%$Linked, digest => ''},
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

#------------------------------------------------------------------------------------------
# Load the program with the sample data
#------------------------------------------------------------------------------------------

{
    no warnings 'redefine';
    local *BackupPC::Lib::new = sub { return $Bpc };
    local @ARGV = ('-f', '-m', '750', '-o', 'rw,no_default_permissions', $Top);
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
    is(names('/all'), 'alpha damaged empty unfinished', 'hosts');
    my @names = (0 .. 4, 'latest', 'oldest', map { date($_) } 0 .. 4);
    is(names('/all/alpha'), join(' ', sort(@names)), 'backups');
    is(names('/all/empty'), '', 'host without backups');
    is(attributes('/all')->{mode}, S_IFDIR | oct('750'), 'option --mode');
    is(attributes('/all/none')->{error}, -ENOENT(), 'unknown host');
};

subtest 'latest and oldest' => sub {
    is(names('/latest'), 'alpha damaged',          'only hosts with a completed backup');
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
    is(contents("$etc/a b%c"), "special name\n",    'special characters in a name');
    is(target("$etc/link"),    '/etc/fstab',        'symlink');
    is(attributes("$etc/tty")->{rdev}, (4 << 8) | 0x2C | (0x100 << 12), 'device number');
    is(attributes("$etc/none")->{error}, -ENOENT(), 'missing file');
};

subtest 'open files' => sub {
    # The usual limit is 1024 file descriptors.
    my $limited = POSIX::sysconf(POSIX::_SC_OPEN_MAX()) <= 2000;
    my @handles;
    my $status = 0;
    while ( !$status && @handles < 2000 ) {
        ($status, my $handle) = $Fuse{open}->('/all/alpha/0/etc/fstab', 0, {});
        push(@handles, $handle) if ( !$status );
    }
    is($status, $limited ? -EMFILE() : 0, 'number of open files is limited');
    ok(opendir(my $dh, $Top), 'file descriptors remain for directories');
    $Fuse{release}->('/all/alpha/0/etc/fstab', 0, $_) foreach ( @handles );
    is(contents('/all/alpha/0/etc/fstab'), "version 1\n", 'files can be opened again');
};

subtest 'hardlinks' => sub {
    my($one, $two) = map { attributes("/all/alpha/0/etc/$_") } qw(one two);
    is($one->{nlink}, 2,             'link count');
    is($one->{inode}, $two->{inode}, 'same inode number');
    isnt($one->{inode}, attributes('/all/alpha/0/etc/fstab')->{inode}, 'different from other files');
    is(contents('/all/alpha/0/etc/two'), "linked\n", 'contents');

    # The cache of the BackupPC libraries can write to the pool.
    no warnings 'redefine';
    local *BackupPC::XS::AttribCache::new = sub { die("not read-only\n") };
    my $view = BackupPC::View->new($Bpc, 'alpha', [$Bpc->BackupInfoRead('alpha')]);
    is($view->hardLinkGet({name => 'one', inode => 7}, 0)->{size}, 7, 'attributes are read without a cache');
};

subtest 'versions' => sub {
    is(names('/versions'), 'alpha damaged empty unfinished', 'hosts');
    is(names('/versions/alpha'),         'boot etc home',          'names of all backups');
    is(names('/versions/alpha/home/notes'), join(' ', map { date($_) } 1, 3, 4), 'changes only');
    is(target('/versions/alpha/home/notes/' . date(3)), '../../../../all/alpha/3/home/notes', 'target');
    is(names('/versions/alpha/etc/gone'), date(0), 'deleted file');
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

subtest 'errors' => sub {
    my $kernel = SampleBackups::file("kernel\n");
    unlink($Bpc->MD52Path($kernel->{digest}, $kernel->{compress}))
      or die("Can't remove the pool file: $!\n");
    is(contents('/all/alpha/0/boot/kernel'), 'error ' . -EIO(), 'missing pool file');
    is(contents('/all/alpha/0/etc/fstab'), "version 1\n", 'other files remain accessible');

    # Replace pool files by shorter ones, and remove the attributes of a directory.
    my $gone = SampleBackups::file("deleted later\n");
    my $file = $Bpc->MD52Path($gone->{digest}, $gone->{compress});
    my $zio  = BackupPC::XS::FileZIO::open("$file.new", 1, $gone->{compress});
    $zio->write(\"deleted");
    $zio->close();
    rename("$file.new", $file) or die("Can't replace $file: $!\n");
    is(contents('/all/alpha/0/etc/gone'), -EIO(), 'truncated pool file');

    # Change the last byte of a compressed file, which belongs to its checksum.
    $file = $Bpc->MD52Path($Linked->{digest}, $Linked->{compress});
    chmod(oct('644'), $file);
    open(my $fh, '+<:raw', $file) or die("Can't write $file: $!\n");
    seek($fh, -1, 2);
    read($fh, my $byte, 1);
    seek($fh, -1, 2);
    print $fh chr(ord($byte) ^ 1);
    close($fh);
    is(contents('/all/alpha/0/etc/one'), -EIO(), 'pool file with a wrong checksum');

    my $home = "$Top/pc/alpha/1/" . $Bpc->fileNameEltMangle('home');
    my $attrib = BackupPC::XS::Attrib::new(SampleBackups::COMPRESS());
    $attrib->read($home, 'attrib');
    unlink($Bpc->MD52Path($attrib->digest(), SampleBackups::COMPRESS()))
      or die("Can't remove the attributes of $home: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @Backups);    # discard cached directories
    sleep(2);
    is(names('/all/alpha/1/home'), 'error ' . -EIO(), 'damaged directory');
    is(names('/all/alpha/1/home'), 'error ' . -EIO(), 'damaged directory, second request');

    # The pool file with the attributes has the contents of another one.
    SampleBackups::store($Bpc, 'alpha', 1, {home => {'' => {other => SampleBackups::file("other\n")}}});
    $attrib->read($home, 'attrib');
    $file = $Bpc->MD52Path($attrib->digest(), SampleBackups::COMPRESS());
    unlink($file);
    $attrib->read("$Top/pc/alpha/3/" . $Bpc->fileNameEltMangle('home'), 'attrib');
    link($Bpc->MD52Path($attrib->digest(), SampleBackups::COMPRESS()), $file) or die("Can't create $file: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @Backups);
    sleep(2);
    is(names('/all/alpha/1/home'), 'error ' . -EIO(), 'attributes with a wrong checksum');
    like(names('/versions/alpha/home'), qr/notes/, 'versions in other backups remain accessible');

    # The differences of an incremental backup are damaged.
    $attrib->read("$Top/pc/alpha/2/" . $Bpc->fileNameEltMangle('home'), 'attrib');
    unlink($Bpc->MD52Path($attrib->digest(), SampleBackups::COMPRESS()))
      or die("Can't remove the attributes: $!\n");
    SampleBackups::backups($Bpc, 'alpha', @Backups);
    sleep(2);
    is(names('/all/alpha/2/home'), 'error ' . -EIO(), 'damaged incremental backup');
    is(names('/all/alpha/3/home'), 'new notes',       'backup on which it is based');

  SKIP: {
        skip('root can read all files', 3) if ( $> == 0 );
        SampleBackups::backups($Bpc, $_, @Backups) foreach ( qw(alpha unfinished) );
        chmod(0, "$Top/pc/alpha/3/fhome", "$Top/pc/unfinished/backups") == 2
          or die("Can't change the permissions: $!\n");
        sleep(2);
        is(names('/all/alpha/3/home'), 'error ' . -EIO(), 'directory without read permission');
        is(names('/all/unfinished'), 'error ' . -EIO(), 'list of backups without read permission');
        like(names('/latest'), qr/alpha/, 'other hosts remain accessible');
    }
    is(scalar($Fuse{mkdir}->('/x', 0)), -EROFS(), 'modifications rejected');
};

done_testing();
