package SampleBackups;

# Create a small BackupPC data directory for the tests, by means of the BackupPC libraries.
# No existing backups or configuration are used.

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);

use lib grep { -d } qw(/usr/share/backuppc/lib /usr/share/BackupPC/lib);
use BackupPC::Lib;
use BackupPC::Storage;
use BackupPC::XS qw(:all);

use constant COMPRESS => 3;

my @HOSTS = qw(alpha damaged empty hidden locked special unfinished);

# Create the data directory. Return its path.
sub create
{
    my $top = tempdir('backuppc-fusefs-XXXXXX', TMPDIR => 1, CLEANUP => 1);
    make_path(map { "$top/$_" } qw(conf log pc pool cpool));
    write_text("$top/conf/config.pl", "\$Conf{Language} = 'en';\n\$Conf{PoolV3Enabled} = 0;\n1;\n");
    write_text("$top/conf/hosts", join("\n", 'host dhcp user moreUsers', map { "$_ 0 test" } @HOSTS) . "\n");

    # Write attrib files in the format of current versions of BackupPC, with the digest in the name.
    BackupPC::XS::Attrib::backwardCompat(0, 1);
    return $top;
}

# Return a BackupPC::Lib object for a data directory.
#
# Some packages of BackupPC, such as that of Debian, ignore the directories passed to new(). The
# object would then refer to the BackupPC installation of the system, and the tests would modify
# its data. The storage object is therefore redirected before it reads the configuration, and all
# paths are set and verified before the object is used.
sub library
{
    my($top) = @_;
    my %paths = (TopDir => $top, ConfDir => "$top/conf");

    my($install) = map { s{/lib$}{}r } grep { -f "$_/BackupPC/Lib.pm" } @INC;
    my $new = BackupPC::Storage->can('new');
    no warnings 'redefine';
    local *BackupPC::Storage::new = sub {
        my($class, $defaults) = @_;
        return $new->($class, {%$defaults, %paths});
    };
    my $bpc = BackupPC::Lib->new($top, $install, "$top/conf", 1)
      or die("Can't read the sample configuration\n");
    $bpc->{storage}->setPaths(\%paths);
    @{$bpc}{keys(%paths)} = values(%paths);
    @{$bpc}{qw(PoolDir CPoolDir)} = map { "$top/$_" } qw(pool cpool);
    BackupPC::XS::Lib::ConfInit($top, 31999, 0, 0);

    my $pool = $bpc->MD52Path('0' x 16, COMPRESS);
    foreach my $path ( $bpc->TopDir(), $bpc->ConfDir(), @{$bpc->{storage}}{keys(%paths)}, $pool ) {
        die("The tests must not use $path\n") if ( index("$path/", "$top/") != 0 );
    }
    return $bpc;
}

# Write a plain text file.
sub write_text
{
    my($file, $text) = @_;

    open(my $fh, '>', $file) or die("Can't write $file: $!\n");
    print $fh $text;
    close($fh) or die("Can't write $file: $!\n");
    return;
}

# Return the attributes of a file, after adding its contents to the pool.
sub file
{
    my($contents, %attributes) = @_;
    my $digest = '';

    if ( length($contents) ) {
        my $pool = BackupPC::XS::PoolWrite::new(COMPRESS);
        $pool->write(\$contents);
        (undef, $digest) = $pool->close();
    }
    return {
        type     => BPC_FTYPE_FILE,
        mode     => oct('644'),
        uid      => 1000,
        gid      => 1000,
        size     => length($contents),
        mtime    => 1_600_000_000,
        nlinks   => 0,
        inode    => 0,
        compress => COMPRESS,
        digest   => $digest,
        %attributes,
    };
}

sub directory { return file('', type => BPC_FTYPE_DIR,     mode => oct('755'), @_) }
sub symlink_to { return file($_[0], type => BPC_FTYPE_SYMLINK, mode => oct('777')) }
sub device     { return file($_[0], type => BPC_FTYPE_CHARDEV, mode => oct('660')) }
sub deleted    { return file('', type => BPC_FTYPE_DELETED) }

# Store the directories of a backup: { share => { path => { name => attributes } } }. The share ''
# contains the list of shares.
sub store
{
    my($bpc, $host, $num, $shares) = @_;

    foreach my $share ( keys(%$shares) ) {
        foreach my $path ( keys(%{$shares->{$share}}) ) {
            my $dir = $bpc->TopDir() . "/pc/$host/$num/";
            $dir .= $bpc->fileNameEltMangle($share) . $bpc->fileNameMangle($path);
            make_path($dir);
            my $attrib  = BackupPC::XS::Attrib::new(COMPRESS);
            my $entries = $shares->{$share}{$path};
            $attrib->set($_, $entries->{$_}) foreach ( keys(%$entries) );
            $attrib->write($dir, 'attrib') or die("Can't write the attributes of $dir\n");
        }
    }
    return;
}

# Store the shared attributes of a hardlinked file.
sub store_inode
{
    my($host, $num, $inode, $attributes) = @_;

    my $cache = BackupPC::XS::AttribCache::new($host, $num, '', COMPRESS);
    $cache->setInode($inode, $attributes);
    $cache->flush(1);
    return;
}

# Write the list of backups of a host. Each backup is a hash that overrides the defaults.
sub backups
{
    my($bpc, $host, @backups) = @_;

    make_path($bpc->TopDir() . "/pc/$host");
    $bpc->BackupInfoWrite(
        $host,
        map {
            {
                type      => 'full',
                noFill    => 0,
                level     => 0,
                compress  => COMPRESS,
                mangle    => 1,
                version   => '4.4.0',
                xferMethod => 'rsync',
                startTime => 1_700_000_000 + 86400 * $_->{num},
                endTime   => 1_700_000_100 + 86400 * $_->{num},
                %$_,
            }
        } @backups
    );
    return;
}

1;
