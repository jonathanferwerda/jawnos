#!/usr/bin/env perl
# table_boot.pl - drive the table's reboot, UEFI/GRUB boot menu and diagnosis
# through the Pico 2 W HID keyboard/mouse (jkeyboard slice 5).
#
#   perl scripts/table_boot.pl --chip <chip> --dry-run
#   perl scripts/table_boot.pl --chip <chip> --marker "j-kernel-install" --reboot \
#       --boot-menu-keys f9 --wait-after-reboot 8
#   perl scripts/table_boot.pl --chip <chip> --boot-menu-keys "f9,down,enter"
#
# The marker is left for the table reporter (scripts/table_report.pl) to carry
# on its next report. The reboot is a HID Ctrl+Alt+Delete chord (systemd's
# ctrl-alt-del.target); the boot-menu keys follow after --wait-after-reboot.
# Every HID action goes through scripts/jkeyboard.pl and the audited
# /manager/embedded/hid route. This script never asks for, stores or sends a
# LUKS passphrase; the owner types any passphrase in the Embedded panel.
#
#   --chip CHIP            Pico board id or name (required unless --dry-run with no HID)
#   --edt TYPE             device type (default microcontroller)
#   --machine NAME         table reporter host for the marker (default table)
#   --marker TEXT          boot/diagnosis marker for the next report (safe chars only)
#   --reboot               send Ctrl+Alt+Delete to reboot the table
#   --boot-menu-keys LIST  comma-separated HID key names to press after reboot
#                          (for example: f9  or  f9,down,enter)
#   --wait-before SEC      wait before the reboot chord (default 1)
#   --wait-after-reboot SEC wait for UEFI/GRUB before menu keys (default 8)
#   --dry-run              print the planned steps and exit
#   --help
use strict;
use warnings;
use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

chdir "$RealBin/.." or die "table_boot: cannot find the jawnos root\n";
my $JSON = JSON::PP->new->canonical->pretty;

my %opt = (
	chip => '', edt => 'microcontroller', machine => 'table', marker => '',
	reboot => 0, boot_menu_keys => '', wait_before => 1, wait_after_reboot => 8,
	dry_run => 0, help => 0,
);
GetOptions(
	'chip=s' => \$opt{'chip'},
	'edt=s' => \$opt{'edt'},
	'machine=s' => \$opt{'machine'},
	'marker=s' => \$opt{'marker'},
	'reboot' => \$opt{'reboot'},
	'boot-menu-keys=s' => \$opt{'boot_menu_keys'},
	'wait-before=i' => \$opt{'wait_before'},
	'wait-after-reboot=i' => \$opt{'wait_after_reboot'},
	'dry-run' => \$opt{'dry_run'},
	'help|h' => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

sub usage {
	my ($code) = @_;
	print <<'USAGE';
usage: perl scripts/table_boot.pl --chip CHIP [options]

  --chip CHIP            Pico board id or name
  --edt TYPE             device type (default microcontroller)
  --machine NAME         table reporter host for the marker (default table)
  --marker TEXT          boot/diagnosis marker for the next report
  --reboot               send Ctrl+Alt+Delete to reboot the table
  --boot-menu-keys LIST  comma-separated key names after reboot (f9, down, enter)
  --wait-before SEC      seconds before the reboot chord (default 1)
  --wait-after-reboot SEC seconds before the menu keys (default 8)
  --dry-run              print the planned steps and exit
USAGE
	exit $code;
}

my $chip = $opt{'chip'} // '';
die "table_boot: --chip is required (see perl scripts/jkeyboard.pl boards)\n"
	unless length $chip && $chip =~ /\A[A-Za-z0-9_-]{4,64}\z/;
my $edt = $opt{'edt'} // 'microcontroller';
die "table_boot: bad --edt\n" unless $edt =~ /\A[a-z]{3,24}\z/;
my $machine = $opt{'machine'} // 'table';
die "table_boot: bad --machine\n" unless $machine =~ /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/;

my $marker = $opt{'marker'} // '';
$marker =~ s/^\s+|\s+$//g;
if (length $marker) {
	die "table_boot: marker must be 1-120 safe characters\n"
		unless length($marker) <= 120 && $marker =~ /\A[A-Za-z0-9 _.,:\/+()-]+\z/;
}
my @menu_keys;
if (length($opt{'boot_menu_keys'} // '')) {
	@menu_keys = split /,/, $opt{'boot_menu_keys'}, -1;
	die "table_boot: at most 12 boot-menu keys\n" if @menu_keys > 12;
	foreach my $k (@menu_keys) {
		$k =~ s/^\s+|\s+$//g;
		die "table_boot: bad boot-menu key '$k'\n" unless $k =~ /\A[A-Za-z0-9_+\-]{1,24}\z/;
	}
	die "table_boot: an empty boot-menu key list\n" unless @menu_keys;
}
$opt{'wait_before'} = 0 if $opt{'wait_before'} < 0;
$opt{'wait_before'} = 300 if $opt{'wait_before'} > 300;
$opt{'wait_after_reboot'} = 0 if $opt{'wait_after_reboot'} < 0;
$opt{'wait_after_reboot'} = 300 if $opt{'wait_after_reboot'} > 300;

my @steps;
sub plan_step {
	my ($label, $argv) = @_;
	push @steps, { step => $label, argv => $argv };
}

plan_step('marker', [
	'perl', 'scripts/remote_machine.pl', 'ssh', $machine, '--',
	'perl "$HOME/.local/bin/jawnos-table-report.pl" --marker "' . $marker . '"',
]) if length $marker;
plan_step('reboot', [
	'perl', 'scripts/jkeyboard.pl', '--chip', $chip, '--edt', $edt, 'combo', 'ctrl+alt+delete',
]) if $opt{'reboot'};
if (@menu_keys) {
	plan_step('wait_after_reboot', [ 'sleep', $opt{'wait_after_reboot'} ]);
	foreach my $k (@menu_keys) {
		plan_step('boot_menu_key', [ 'perl', 'scripts/jkeyboard.pl', '--chip', $chip, '--edt', $edt, 'key', $k ]);
	}
}

if ($opt{'dry_run'}) {
	print $JSON->encode({ ok => 1, dry_run => 1, chip => $chip, edt => $edt, marker => $marker, steps => \@steps }), "\n";
	exit 0;
}
die "table_boot: nothing to do (give --marker, --reboot or --boot-menu-keys)\n" unless @steps;

my @results;
my $failed = 0;
foreach my $step (@steps) {
	my $argv = $step->{'argv'};
	my $label = $step->{'step'};
	if ($argv->[0] eq 'sleep') {
		sleep($argv->[1]);
		push @results, { step => $label, ok => 1, seconds => $argv->[1] };
		next;
	}
	if ($label eq 'marker') {
		my $cmd = $argv->[-1];
		my $rc = system('perl', 'scripts/remote_machine.pl', 'ssh', $machine, '--', $cmd);
		my $ok = ($rc == 0) ? 1 : 0;
		push @results, { step => $label, ok => $ok, machine => $machine };
		$failed++ unless $ok;
		next;
	}
	my @run = @{$argv};
	# jkeyboard.pl reads JSON from stdout and returns non-zero when refused.
	my $out = '';
	my $pid = open(my $fh, '-|');
	if (!defined $pid) {
		push @results, { step => $label, ok => 0, error => 'fork_failed' };
		$failed++;
		next;
	}
	if ($pid == 0) {
		exec(@run) or exit 127;
	}
	local $/;
	$out = <$fh> // '';
	close $fh;
	my $rc = $? >> 8;
	my $data = eval { $JSON->decode($out) };
	my $ok = ($rc == 0 && ref $data eq 'HASH' && ($data->{'ok'} // 1)) ? 1 : 0;
	push @results, {
		step => $label,
		ok => $ok,
		key => ($label eq 'boot_menu_key' ? $argv->[-1] : undef),
		error => ($ok ? undef : ($data && $data->{'error'} ? $data->{'error'} : "exit $rc")),
	};
	$failed++ unless $ok;
}

print $JSON->encode({ ok => ($failed ? 0 : 1), chip => $chip, edt => $edt, marker => $marker, results => \@results }), "\n";
exit($failed ? 1 : 0);
