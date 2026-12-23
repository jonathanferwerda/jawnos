# tests-for: scripts/engine_clock_bridge.pl engine/crates/jawn-ui/examples/clock.rs engine/crates/jawn-ui/src/wayland.rs
# covers:    the Manager-side live Clock bridge streams the raw clock state one
#            line at a time, re-reads on a clock.refresh action and exits when
#            stdin closes; the Clock example can drive it and the Wayland host
#            waits on the bridge descriptor without a wakeup timer.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use File::Slurp qw(read_file write_file);
use IO::Select ();
use IPC::Open2 qw(open2);
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/engine_clock_bridge.pl";
my $clock = read_file("$root/engine/crates/jawn-ui/examples/clock.rs");
my $wayland = read_file("$root/engine/crates/jawn-ui/src/wayland.rs");

ok(-f $script, 'the clock bridge script exists');
like(read_file($script), qr/IO::Select/,
	'the bridge waits on stdin with IO::Select');
like($clock, qr/--bridge-command/,
	'the Clock example accepts a live bridge command');
like($wayland, qr/fn pump_with_fd/,
	'the Wayland host waits on the bridge descriptor');
like($wayland, qr/fn poll_extra/, 'with a two-fd poll helper');

my $compile = `'$^X' -c '$script' 2>&1`;
is($? >> 8, 0, 'the bridge script compiles') or diag($compile);

my $json = JSON::PP->new->canonical;
my $dir = tempdir(CLEANUP => 1);
my $state_file = "$dir/state.json";
write_file($state_file,
	$json->encode({ now => 1000, alarms => [], timers => [] }) . "\n");
my $state_cmd = "cat '$state_file'";

my $once = `'$^X' '$script' --state-command "$state_cmd" --once 2>&1`;
is($? >> 8, 0, '--once exits 0');
my $decoded = eval { $json->decode($once) };
ok(ref($decoded) eq 'HASH' && ($decoded->{now} || 0) == 1000,
	'--once emits the raw clock state line');

my ($reader, $writer);
my $pid = open2($reader, $writer, $^X, $script,
	'--state-command', $state_cmd, '--interval-ms', 5000);
my $select = IO::Select->new($reader);

sub read_line {
	my ($timeout) = @_;
	return undef unless $select->can_read($timeout);
	my $line = <$reader>;
	return undef if !defined $line;
	chomp $line;
	return $line;
}

my $first = read_line(5);
ok(defined $first, 'the bridge emits a state line on start');
my $first_state = defined $first ? eval { $json->decode($first) } : undef;
is(ref($first_state) eq 'HASH' ? $first_state->{now} : undef, 1000,
	'and the first line is the initial state');

write_file($state_file,
	$json->encode({ now => 2000, alarms => [], timers => [] }) . "\n");
my $refresh = '{"type":"action","revision":1,"kind":"press","target":"refresh","value":"clock.refresh"}';
print $writer $refresh, "\n";
$writer->flush();
my $second = read_line(5);
ok(defined $second, 'a clock.refresh action emits a fresh state line');
my $second_state = defined $second ? eval { $json->decode($second) } : undef;
is(ref($second_state) eq 'HASH' ? $second_state->{now} : undef, 2000,
	'and the line carries the re-read state');

close $writer;
waitpid($pid, 0);
is($? >> 8, 0, 'closing stdin ends the bridge cleanly');

done_testing();
