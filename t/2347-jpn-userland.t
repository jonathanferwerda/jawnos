#!/usr/bin/perl
# tests-for: lib/JawnOS/Platform/Process.pm lib/JawnOS/Domain/Process.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc.pm public/js/manager/monitor.js templates/monitor/monitor.html.ep perl/help/topics_mail.pl docs/j-kernel.md
# covers:    J parallel slice 9b: the shared JPN 0-99 band table, weight/nice/
#            cgroup formulas and touch lease/decay policy in Platform::Process,
#            the Domain mapping and Loader entries, and the Process Monitor
#            payload, template, JS and help topic consuming the one policy.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Platform/Process.pm";
require "$root/lib/JawnOS/Domain/Process.pm";

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $policy = JawnOS::Platform::Process::jpn_policy();
is($policy->{'min'}, 0, 'JPN starts at 0');
is($policy->{'max'}, 99, 'JPN ends at 99');
my @bands = @{ $policy->{'bands'} || [] };
is(scalar(@bands), 7, 'seven JPN bands');
my @expected = (
	[ 'rt', 0, 9, 'Real-time' ],
	[ 'touch', 10, 19, 'User touch' ],
	[ 'visible', 20, 39, 'Visible' ],
	[ 'agents', 40, 59, 'Agents' ],
	[ 'batch', 60, 74, 'Batch' ],
	[ 'deferred', 75, 84, 'Deferred' ],
	[ 'idle', 85, 99, 'Idle' ],
);
my $cursor = 0;
for my $i ( 0 .. $#expected ) {
	my ($name, $start, $end, $label) = @{ $expected[$i] };
	is($bands[$i]{'name'}, $name, "band $i is $name");
	is($bands[$i]{'start'}, $start, "$name starts at $start");
	is($bands[$i]{'end'}, $end, "$name ends at $end");
	is($bands[$i]{'label'}, $label, "$name label is $label");
	is($start, $cursor, "$name starts where the previous band ended");
	$cursor = $end + 1;
}
is($cursor, 100, 'bands cover 0..99 with no gap');
ok(!JawnOS::Platform::Process::jpn_valid(-1), 'negative JPN refused');
ok(JawnOS::Platform::Process::jpn_valid(0) && JawnOS::Platform::Process::jpn_valid(99), '0 and 99 are valid');
ok(!JawnOS::Platform::Process::jpn_valid(100), '100 refused');
is(JawnOS::Platform::Process::jpn_band_name(9), 'rt', '9 is Real-time');
is(JawnOS::Platform::Process::jpn_band_name(10), 'touch', '10 is User touch');
is(JawnOS::Platform::Process::jpn_band_name(19), 'touch', '19 is User touch');
is(JawnOS::Platform::Process::jpn_band_name(20), 'visible', '20 is Visible');
is(JawnOS::Platform::Process::jpn_band_name(99), 'idle', '99 is Idle');
is(JawnOS::Platform::Process::jpn_class_base('touch'), 15, 'touch class base JPN is in 10-19');
is(JawnOS::Platform::Process::jpn_class_base('rt'), 5, 'rt class base JPN is in 0-9');

# Weight formula: grade 0 gets the band base weight, the last grade half.
my %weight = (
	0 => 8192, 9 => 4096, 10 => 4096, 19 => 2048, 20 => 2048, 39 => 1024,
	40 => 1024, 59 => 512, 60 => 512, 74 => 256, 75 => 256, 84 => 128,
	85 => 128, 99 => 64,
);
for my $jpn ( sort { $a <=> $b } keys %weight ) {
	is(JawnOS::Platform::Process::jpn_band_weight($jpn), $weight{$jpn}, "weight for JPN $jpn is $weight{$jpn}");
}
is(JawnOS::Platform::Process::jpn_band_weight(5), 8192 - int(8192 * 5 / 18), 'weight formula lowers by grade inside a band');
is(JawnOS::Platform::Process::jpn_nice(0), -20, 'JPN 0 maps to nice -20');
is(JawnOS::Platform::Process::jpn_nice(99), 19, 'JPN 99 maps to nice 19');
is(JawnOS::Platform::Process::jpn_nice(50), -1, 'JPN 50 maps to nice -1');
my $monotonic = 1;
for my $jpn ( 0 .. 98 ) {
	$monotonic = 0 if JawnOS::Platform::Process::jpn_band_weight($jpn) < JawnOS::Platform::Process::jpn_band_weight($jpn + 1);
	$monotonic = 0 if JawnOS::Platform::Process::jpn_nice($jpn) > JawnOS::Platform::Process::jpn_nice($jpn + 1);
}
ok($monotonic, 'weight is non-increasing and nice non-decreasing across 0..99');
is(JawnOS::Platform::Process::jpn_cgroup_weight(30), JawnOS::Platform::Process::jpn_band_weight(30), 'cgroup weight is the band weight');

# Touch lease raise and decay.
is(JawnOS::Platform::Process::jpn_touch_raise(30), 13, 'visible base 30 is raised to touch JPN 13');
is(JawnOS::Platform::Process::jpn_touch_raise(68), 16, 'batch base 68 is raised to touch JPN 16');
is(JawnOS::Platform::Process::jpn_touch_raise(5), 5, 'real-time stays real-time');
my $leased = JawnOS::Platform::Process::jpn_touch_lease_state(30, 1_000, 2_000);
is($leased->{'state'}, 'leased', 'inside the lease the state is leased');
is($leased->{'jpn'}, 13, 'leased process is in the User touch band (10-19)');
is($leased->{'band'}, 'touch', 'leased band is touch');
is($leased->{'remaining_ms'}, 1_000, 'lease remaining is the deadline minus now');
my $decay = JawnOS::Platform::Process::jpn_touch_lease_state(30, 2_500, 2_000);
is($decay->{'state'}, 'decaying', 'after the deadline the lease decays');
is($decay->{'jpn'}, 13 + int((30 - 13) * 500 / 1000), 'decay is linear back toward the base JPN');
is($decay->{'band'}, 'visible', 'a half-decayed process is back in its base band when the JPN reaches it');
my $back = JawnOS::Platform::Process::jpn_touch_lease_state(30, 3_000, 2_000);
is($back->{'state'}, 'base', 'after the decay window the process is back at its base band');
is($back->{'jpn'}, 30, 'base JPN restored');
is($back->{'remaining_ms'}, 0, 'no remaining lease at base');
my $none = JawnOS::Platform::Process::jpn_touch_lease_state(30, 3_000, undef);
is($none->{'state'}, 'base', 'no lease is base');
is($none->{'jpn'}, 30, 'no lease keeps the base JPN');

# Domain classification and annotation.
is(subs::process_jpn_class_for('/usr/bin/jawn-audio'), 'rt', 'audio process is real-time');
is(subs::process_jpn_class_for('/usr/bin/jawnos-desktop'), 'visible', 'desktop process is visible');
is(subs::process_jpn_class_for('/usr/bin/Manager.pl'), 'visible', 'Manager worker is visible');
is(subs::process_jpn_class_for('/usr/bin/perl coding_agent.pl'), 'agents', 'coding agent is agents');
is(subs::process_jpn_class_for('/usr/bin/sync_worker'), 'batch', 'sync worker is batch');
is(subs::process_jpn_class_for('/usr/bin/index maintenance'), 'deferred', 'maintenance is deferred');
is(subs::process_jpn_class_for('kworker/0:1'), 'idle', 'kworker is idle');
is(subs::process_jpn_class_for('random-tool'), 'batch', 'unknown process defaults to batch');
my $now = 10_000;
my $annotated = subs::process_jpn_annotate(
	[
		{ p => 100, n => '/usr/bin/jawnos-desktop' },
		{ p => 101, n => '/usr/bin/sync_worker' },
		{ p => 102, n => '/usr/bin/jawn-audio' },
	],
	{ now_ms => $now, leases => { 100 => $now + 750 } },
);
my @ap = @{ $annotated->{'procs'} || [] };
is(scalar(@ap), 3, 'annotate keeps every process');
is($ap[0]{'base_jpn'}, 30, 'desktop base JPN is 30');
is($ap[0]{'jpn'}, 13, 'leased desktop is raised to touch 13');
is($ap[0]{'band'}, 'touch', 'leased desktop band is touch');
is($ap[0]{'lease_state'}, 'leased', 'leased desktop state is leased');
is($ap[0]{'lease_remaining_ms'}, 750, 'leased desktop remaining is 750 ms');
is($ap[0]{'weight'}, JawnOS::Platform::Process::jpn_band_weight(13), 'leased desktop weight is the touch JPN weight');
is($ap[1]{'band'}, 'batch', 'sync worker is batch');
is($ap[1]{'lease_state'}, 'base', 'unleased worker is base');
is($ap[2]{'jpn_class'}, 'rt', 'jawn-audio class is rt');
my ($touch_band) = grep { $_->{'name'} eq 'touch' } @{ $annotated->{'bands'} || [] };
is($touch_band->{'procs'}, 1, 'band summary counts the leased process');
ok($touch_band->{'weight_sum'} > 0, 'band summary sums the band weights');
is($annotated->{'touch_lease_ms'}, 1_500, 'annotate reports the shared touch lease length');
is($annotated->{'decay_ms'}, 1_000, 'annotate reports the shared decay window');
my $leases = {};
subs::process_jpn_lease_record($leases, 55, $now + 500);
is($leases->{55}, $now + 500, 'lease grant is recorded');
subs::process_jpn_lease_record($leases, 55, 0);
ok(!exists $leases->{55}, 'lease clear removes the record');

# Surface pins: the loaders and UI consume the one shared table.
my $loader = slurp("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/process_jpn_policy process_jpn_class_for process_jpn_for process_jpn_annotate process_jpn_lease_record/, 'Loader maps the JPN domain subs');
my $controller = slurp("$root/lib/JawnOS/Controller/manager_misc.pm");
like($controller, qr/process_jpn_annotate/, 'Process Monitor data annotates processes with the JPN mapping');
like($controller, qr/jpn => \$jpn_payload/, 'Process Monitor data carries the JPN band payload');
like($controller, qr/jpn_touch_leases/, 'touch leases are read from the process_monitor app setting');
unlike($controller, qr/\b(?:8192|4096|2048)\b/, 'controller does not duplicate the band weights');
my $js = slurp("$root/public/js/manager/monitor.js");
like($js, qr/function monitorRenderJpn/, 'Process Monitor renders the per-band weighted load');
like($js, qr/#monitor_jpn/, 'the weighted load line is filled from the server payload');
like($js, qr/lease_state === 'leased'/, 'the row shows the touch lease state');
like($js, qr/lease_state === 'decaying'/, 'the row shows the decay state');
like($js, qr/band_label/, 'the row shows the band label from the payload');
unlike($js, qr/\b(?:8192|4096|2048)\b/, 'JavaScript does not duplicate the band weights');
my $tpl = slurp("$root/templates/monitor/monitor.html.ep");
like($tpl, qr/id="monitor_jpn"/, 'the template carries the JPN weighted load element');
like($tpl, qr/data-key="jpn"[^\n]*>BAND</, 'the template carries the sortable BAND column');
like($tpl, qr/colspan="6"/, 'the table row spans the new BAND column');
my $help = slurp("$root/perl/help/topics_mail.pl");
like($help, qr/Real-time 0-9.*User touch 10-19/s, 'help topic describes the JPN bands');
like($help, qr/JPN weighted load/, 'help topic describes the weighted load line');
like($help, qr/touch lease raises/, 'help topic describes the touch lease');
like($help, qr/Sort by J priority band/, 'help lists the BAND sort control');
my $doc = slurp("$root/docs/j-kernel.md");
like($doc, qr/Parallel slice.*JPN priority band userland mapping \(9b\)/s, 'the kernel roadmap records the userland JPN mapping slice');
like($doc, qr/JPN 0-99/, 'the doc records the JPN range');
like($doc, qr/touch[ -]lease/i, 'the doc records the touch lease');

done_testing();
