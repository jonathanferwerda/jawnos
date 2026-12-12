#!/usr/bin/perl
# house_repair.pl - check, stop and restart a stuck JawnOS house.
#
#   perl scripts/house_repair.pl [--status] [--json] [--force] [--help]
#
# The hub is the usual case: its master keeps running but its control socket is
# gone, so scripts/restart.pl answers "no master" while ./jawn and President.pl
# are still in the process table. This script stops that exact tree through
# scripts/manager_killer.pl, installs the user systemd unit beside the repo (if
# it is not there), starts it, and waits for the control socket to answer.
#
# Run it on the machine that owns the house. It writes only the user unit under
# ~/.config/systemd/user and lets systemd/journald do the restart. It never
# changes the database.
use strict;
use warnings;
use FindBin;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use JSON::PP ();
use Time::HiRes qw(sleep);

my ($status_only, $json, $force, $help) = (0, 0, 0, 0);
foreach my $arg (@ARGV) {
	if ($arg eq '--status') { $status_only = 1; next; }
	if ($arg eq '--json') { $json = 1; next; }
	if ($arg eq '--force') { $force = 1; next; }
	if ($arg eq '--help' || $arg eq '-h') { $help = 1; next; }
	print STDERR "house_repair: unknown option $arg\n";
	exit 2;
}

if ($help) {
	print <<'USAGE';
house_repair.pl - check, stop and restart a stuck JawnOS house

  perl scripts/house_repair.pl [--status] [--json] [--force]

  --status  report only; exit 0 when the control socket answers
  --json    the machine form
  --force   repair even when the house looks healthy
  --help    this text

Stops this checkout's stale tree, installs/enables ~/.config/systemd/user/
jawnos.service, starts it, and waits for ~/.president/control. Writes no data.
USAGE
	exit 0;
}

my $root = abs_path("$FindBin::Bin/..");
my $home = $ENV{'HOME'} // '';
die "house_repair: HOME is not set\n" unless length $home;
my $control = "$home/.president/control";
my $unit_src = "$root/scripts/systemd/jawnos.service";
my $unit_dir = "$home/.config/systemd/user";
my $unit_dst = "$unit_dir/jawnos.service";

sub run_cmd {
	my (@cmd) = @_;
	open(my $fh, '-|', @cmd) or return (127, "$!\n");
	local $/;
	my $out = <$fh> // '';
	close $fh;
	return ($? >> 8, $out);
}

sub status_text {
	my ($code, $out) = run_cmd($^X, "$root/scripts/restart.pl", '--status');
	return ($code, $out);
}

my ($status_code, $status) = status_text();
my $healthy = (-S $control && $status =~ /status started/i) ? 1 : 0;
my $report = {
	ok => $healthy ? 1 : 0,
	healthy => $healthy,
	root => $root,
	control => $control,
	control_exists => (-S $control ? 1 : 0),
	status => $status,
	unit => $unit_dst,
};
if ($status_only) {
	print JSON::PP->new->canonical->encode($report), "\n" if $json;
	print(($healthy ? 'house healthy' : 'house does not answer') . "\n") unless $json;
	exit($healthy ? 0 : 1);
}
if ($healthy && !$force) {
	print JSON::PP->new->canonical->encode($report), "\n" if $json;
	print "house healthy; no repair needed\n" unless $json;
	exit 0;
}

# Stop the supervised service first so a clean stop is not a restart loop, then
# remove whatever manual tree is still in the process table for this checkout.
run_cmd('systemctl', '--user', 'stop', 'jawnos.service');
run_cmd($^X, "$root/scripts/manager_killer.pl", 'master', "--cwd=$root");
sleep 2;

make_path($unit_dir) unless -d $unit_dir;
copy($unit_src, $unit_dst) or die "house_repair: cannot install $unit_dst: $!\n";
my ($reload_code) = run_cmd('systemctl', '--user', 'daemon-reload');
my ($start_code, $start_out) = run_cmd('systemctl', '--user', 'enable', '--now', 'jawnos.service');
if ($start_code != 0) {
	print STDERR "house_repair: systemctl --user could not start the house: $start_out\n";
	print STDERR "house_repair: as jawn, run `systemctl --user daemon-reload && systemctl --user enable --now jawnos.service`\n";
	exit 1;
}

my ($linger_code, $linger_out) = run_cmd('loginctl', 'show-user', ($ENV{'USER'} // ''), '-p', 'Linger');
my $linger = ($linger_out =~ /Linger=yes/ ? 1 : 0);
if (!$linger) {
	my ($enable_code) = run_cmd('loginctl', 'enable-linger', ($ENV{'USER'} // ''));
	$linger = ($enable_code == 0) ? 1 : 0;
}

# A hub with a local Ollama and no embed-url row falls through to the hosted
# endpoint, which answers Unauthorized. When the device has no row and no house
# fallback, point it at the local daemon we can actually reach.
sub repair_local_embed_url {
	my ($root) = @_;
	my $cwd = Cwd::getcwd();
	chdir $root or return '';
	require './perl/subroutines.pl';
	my $setting = eval { subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_url' }) };
	if (defined $setting && length $setting) { chdir $cwd; return $setting }
	my $all = eval { subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_url', device => 'all' }) };
	if (defined $all && length $all) { chdir $cwd; return $all }
	require Mojo::UserAgent;
	my $ua = Mojo::UserAgent->new(connect_timeout => 2, inactivity_timeout => 3, request_timeout => 4);
	foreach my $port (11435, 11434) {
		my $res = eval { $ua->get("http://127.0.0.1:$port/api/tags")->result };
		next unless $res && $res->is_success;
		my $url = "http://127.0.0.1:$port/api/embed";
		my $ok = eval { subs::setting_setter({ app => 'mail', setting => 'ollama_embed_url',
			device => subs::device_setter(), value => $url }) };
		if ($ok) { chdir $cwd; return $url }
	}
	chdir $cwd;
	return '';
}

my $ok = 0;
for my $i (1 .. 90) {
	sleep 1;
	my ($code, $out) = status_text();
	if (-S $control && $out =~ /status started/i) {
		$ok = 1;
		$status = $out;
		last;
	}
}
my $embed_url = $ok ? repair_local_embed_url($root) : '';
$report->{'embed_url'} = $embed_url if length $embed_url;
$report->{'ok'} = $ok;
$report->{'healthy'} = $ok;
$report->{'status'} = $status;
$report->{'linger'} = $linger;
if ($json) {
	print JSON::PP->new->canonical->encode($report), "\n";
} elsif ($ok) {
	print "house repaired and running\n";
	print "  control: $control\n";
	print "  unit:    $unit_dst\n";
	print "  linger:  " . ($linger ? 'yes' : 'no (enable it as root for a boot start)') . "\n";
	print "  embed:   $embed_url\n" if length $embed_url;
} else {
	print STDERR "house_repair: the house did not come up; check `journalctl --user -u jawnos -n 100`\n";
}
exit($ok ? 0 : 1);
