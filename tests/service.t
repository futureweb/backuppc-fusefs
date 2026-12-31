#!/usr/bin/perl

# Tests of systemd/backuppc-fusefs.service. A temporary copy of the service mounts generated sample
# backups in a temporary directory. It is run by the systemd instance of the current user, and
# therefore without the setting User. The tests are skipped if this instance is not available.
#
# Usage: prove tests/

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

use lib "$FindBin::Bin/lib";

BEGIN {
    plan(skip_all => 'the BackupPC libraries are not available')
      if ( !eval { require SampleBackups; 1 } );
    plan(skip_all => 'the Perl module Fuse is not available') if ( !eval { require Fuse; 1 } );
    plan(skip_all => '/dev/fuse is not accessible') if ( !-r '/dev/fuse' || !-w _ );
    plan(skip_all => 'systemd is not available for the current user')
      if ( !$ENV{XDG_RUNTIME_DIR} || system('systemctl --user show-environment >/dev/null 2>&1') );
}

my $Script  = abs_path("$FindBin::Bin/../backuppc-fusefs.pl");
my $Source  = "$FindBin::Bin/../systemd/backuppc-fusefs.service";
my $Service = "backuppc-fusefs-test-$$.service";
my $Units   = "$ENV{XDG_RUNTIME_DIR}/systemd/user";
my $Top     = SampleBackups::create();
my $Bpc     = SampleBackups::library($Top);
my $Mount   = tempdir('backuppc-fusefs-mount-XXXXXX', TMPDIR => 1, CLEANUP => 1);

SampleBackups::store($Bpc, 'alpha', 0, {
    ''   => {'' => {home => SampleBackups::directory()}},
    home => {'' => {file => SampleBackups::file("contents\n")}},
});
SampleBackups::backups($Bpc, 'alpha', {num => 0});

sub systemctl { return system('systemctl', '--user', '--quiet', @_) == 0 }

sub property
{
    my($name) = @_;

    chomp(my $value = `systemctl --user show --property=$name $Service`);
    return $value =~ s/^\Q$name\E=//r;
}

sub is_mounted { return SampleBackups::is_mounted($Mount) }
sub wait_until { return SampleBackups::wait_until(@_) }

# Install the service, and change its settings in the same way as "systemctl edit".
sub install_service
{
    open(my $fh, '<', $Source) or die("Can't read $Source: $!\n");
    my $unit = do { local $/; <$fh> };
    $unit =~ s/^User=.*\n//m or die("The service has no setting User\n");
    $unit =~ s/^ExecStart=\K\S+/$Script/m or die("The service has no setting ExecStart\n");

    make_path("$Units/$Service.d");
    SampleBackups::write_text("$Units/$Service", $unit);
    set_options("--topdir $Top --config-dir $Top/conf");
    return;
}

sub set_options
{
    my($options) = @_;

    SampleBackups::write_text("$Units/$Service.d/override.conf",
        "[Service]\nEnvironment=\"MOUNTPOINT=$Mount\"\nEnvironment=\"OPTIONS=$options\"\n");
    systemctl('daemon-reload') or die("Can't load the service\n");
    return;
}

END {
    my $status = $?;
    if ( $Service && -e "$Units/$Service" ) {
        systemctl('stop', $Service);
        remove_tree("$Units/$Service.d");
        unlink("$Units/$Service");
        system("systemctl --user reset-failed $Service 2>/dev/null");
        systemctl('daemon-reload');
    }
    $? = $status;
}

install_service();

subtest 'start and stop' => sub {
    ok(systemctl('start', $Service), 'started');
    ok(is_mounted(),                 'the filesystem is mounted when the start is complete');
    ok(-d "$Mount/latest/alpha",     'the backups are accessible');
    ok(property('MainPID') > 0,      'the process is known to systemd');
    ok(systemctl('stop', $Service),  'stopped');
    ok(!is_mounted(),                'the filesystem is unmounted');
    is(property('Result'), 'success', 'result');
};

subtest 'restart after a crash' => sub {
    ok(systemctl('start', $Service), 'started');
    my $pid = property('MainPID');
    kill('KILL', $pid);
    ok(wait_until(sub { !-d "$Mount/latest" }), 'the filesystem is not accessible');
    ok(wait_until(sub { -d "$Mount/latest/alpha" }), 'the filesystem is mounted again');
    isnt(property('MainPID'), $pid, 'the process is new');
};

subtest 'unmount by the user' => sub {
    # The filesystem can be busy for a moment if another process examines it.
    ok(wait_until(sub { system("fusermount -u '$Mount' 2>/dev/null") == 0 }), 'unmounted');
    ok(wait_until(sub { property('ActiveState') eq 'inactive' }), 'the service has ended');
    is(property('Result'), 'success', 'result');
};

subtest 'mount failure' => sub {
    set_options("--topdir $Top/missing");
    isnt(system("systemctl --user start $Service 2>/dev/null"), 0, 'the start fails');
    ok(!is_mounted(), 'the filesystem is not mounted');
};

done_testing();
