#!/usr/bin/perl
# tests-for: lib/JawnOS/Log.pm lib/JawnOS/Manager.pm jawn perl/President.pl perl/subroutines.pl perl/Websocket.pl perl/hooks.pl perl/Alarm.pl perl/Music.pl perl/Reception.pl perl/Sco.pl perl/teletype.pl perl/watch.pl
# covers:    The tree's loggers use JawnOS::Log, whose append takes the log file's
#            flock non-blocking (LOCK_NB). Mojo::Log::append waited on a blocking
#            LOCK_EX shared by every worker and the master: one worker stuck in a
#            write wedged them all and the Manager stopped accepting connections
#            (dev :3001 backed up 2500 connections and the laptop's Claims panel
#            timed out at 30s on 2027-01-01). A held lock must not block an append.

use strict;
use warnings;

use Fcntl qw(:flock);
use File::Temp qw(tempfile);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

use lib "$FindBin::Bin/../lib";
use JawnOS::Log;

ok(JawnOS::Log->isa('Mojo::Log'), 'JawnOS::Log extends Mojo::Log');

my ($fh, $path) = tempfile(UNLINK => 1);
close $fh;

my $log = JawnOS::Log->new(path => $path, level => 'debug');
$log->info('plain line');
{
	open(my $r, '<:raw', $path) or die $!;
	local $/;
	my $body = <$r>;
	close $r;
	like($body, qr/plain line/, 'a log line is appended');
}

# Another process (a stuck worker) holds LOCK_EX on the log file: append must
# still return immediately and write the line rather than wait on the lock.
open(my $holder, '>>', $path) or die $!;
ok(flock($holder, LOCK_EX | LOCK_NB), 'the test holds the log file lock');

my $ok = eval {
	local $SIG{ALRM} = sub { die "blocked on the log lock\n" };
	alarm(5);
	$log->warn('while locked');
	alarm(0);
	1;
};
alarm(0);
my $died = $@;
ok($ok, 'append does not block while another process holds the lock') or diag($died);

{
	open(my $r, '<:raw', $path) or die $!;
	local $/;
	my $body = <$r>;
	close $r;
	like($body, qr/while locked/, 'the line is appended even while the lock is held');
}
flock($holder, LOCK_UN);
close $holder;

# The tree's construction sites use JawnOS::Log, never a blocking Mojo::Log.
my $root = "$FindBin::Bin/..";
my @sites = qw(
	lib/JawnOS/Manager.pm
	perl/President.pl
	perl/subroutines.pl
	perl/Websocket.pl
	perl/hooks.pl
	perl/Alarm.pl
	perl/Music.pl
	perl/Reception.pl
	perl/Sco.pl
	perl/teletype.pl
	perl/watch.pl
);
for my $rel (@sites) {
	my $src = read_file("$root/$rel");
	like($src, qr/JawnOS::Log->new\(/, "$rel constructs JawnOS::Log");
	unlike($src, qr/Mojo::Log->new\(/, "$rel has no blocking Mojo::Log->new");
}
my $jawn = read_file("$root/jawn");
like($jawn, qr/JawnOS::Log->new\(/, 'jawn constructs JawnOS::Log');
unlike($jawn, qr/Mojo::Log->new\(/, 'jawn has no blocking Mojo::Log->new');

done_testing();
