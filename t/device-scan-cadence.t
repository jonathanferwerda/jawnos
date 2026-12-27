#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Device.pm perl/jobs.pl lib/JawnOS/Domain/Loader.pm
# covers:    The scheduled device scan cadence: the `devices` app setting
#            `scan_cadence` in minutes (default 30, 0/off disables), the due
#            rule against the remembered `scan_last` setting, and the tick that
#            runs the full scan (the same `device_lister(..., 'scan')` path the
#            Scan button uses, so the subnet sweep runs and locked, mesh and
#            purposeful devices are kept) when due, recording the sweep time.
#            Also pins that the background 'device mdns sync' job calls the tick.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Device.pm');

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer db_query db_insert db_update db_delete
	random_string_creator tombstone_writer
);

local *subs::signatorial_designer = sub { return 'device-scan-cadence-machine' };

sub set_cadence {
	my ($value) = @_;
	&subs::setting_setter({ app => 'devices', setting => 'scan_cadence', value => $value });
}

sub set_last {
	my ($value) = @_;
	&subs::setting_setter({ app => 'devices', setting => 'scan_last', value => $value });
}

my $now = 1_800_000_000_000;

# ------------------------------------------------------------- the cadence
set_cadence('');
set_last('');
is(subs::device_scan_cadence_minutes(), 30, 'an unset scan cadence defaults to 30 minutes');

set_cadence('15');
is(subs::device_scan_cadence_minutes(), 15, 'a numeric scan cadence is read in minutes');

set_cadence('off');
is(subs::device_scan_cadence_minutes(), 0, 'off turns the cadence off');

set_cadence('0');
is(subs::device_scan_cadence_minutes(), 0, 'zero turns the cadence off');

set_cadence('soon');
is(subs::device_scan_cadence_minutes(), 30, 'an unreadable cadence falls back to 30 minutes');

ok(subs::device_scan_cadence_due($now, 0, 15), 'a machine that never scanned is due');
ok(!subs::device_scan_cadence_due($now, $now - 10 * 60000, 15), 'ten minutes after a sweep is not due at 15');
ok(subs::device_scan_cadence_due($now, $now - 15 * 60000, 15), 'fifteen minutes after a sweep is due');
ok(!subs::device_scan_cadence_due($now, $now - 60000, 0), 'a zero cadence is never due');

# ----------------------------------------------------------------- the tick
set_cadence('off');
set_last('');
{
	my @scanned;
	my $off = subs::device_scan_cadence_tick($now, { scan => sub { push @scanned, @_ } });
	ok($off->{'ok'}, 'the tick answers ok with the cadence off');
	is($off->{'ran'}, 0, 'and does not scan');
	like($off->{'reason'} // '', qr/cadence is off/, 'naming the off cadence');
	is(scalar @scanned, 0, 'the scan was not called');
}

set_cadence('15');
set_last('');
{
	my @scanned;
	my $first = subs::device_scan_cadence_tick($now, { scan => sub { push @scanned, @_ } });
	ok($first->{'ok'}, 'a first tick answers ok');
	is($first->{'ran'}, 1, 'and runs the scan');
	is($first->{'at'}, $now, 'at the tick moment');
	is(scalar @scanned, 1, 'the scan ran once');
	is($scanned[0], $now, 'with the tick moment');
	my $recorded = &subs::setting_grabber({ app => 'devices', setting => 'scan_last' });
	is($recorded, $now, 'the sweep time is remembered');

	@scanned = ();
	my $early = subs::device_scan_cadence_tick($now + 10 * 60000, { scan => sub { push @scanned, @_ } });
	ok($early->{'ok'}, 'an early tick answers ok');
	is($early->{'ran'}, 0, 'and does not scan');
	like($early->{'reason'} // '', qr/not due/, 'naming the cadence');
	is(scalar @scanned, 0, 'the scan was not called early');

	my $later = subs::device_scan_cadence_tick($now + 15 * 60000, { scan => sub { push @scanned, @_ } });
	ok($later->{'ok'}, 'a tick at the cadence answers ok');
	is($later->{'ran'}, 1, 'and runs the scan again');
	is(scalar @scanned, 1, 'once more');
}

set_cadence('5');
set_last('');
{
	my @listed;
	local *subs::device_lister = sub {
		push @listed, [ @_ ];
		return [];
	};
	my $scheduled = subs::device_scan_cadence_tick($now);
	ok($scheduled->{'ok'}, 'the default tick runs the full scan');
	is($scheduled->{'ran'}, 1, 'as a scheduled scan');
	is(scalar @listed, 1, 'calling the device lister once');
	is($listed[0][1], 'scan', 'with the full scan load type (the subnet sweep path)');
}

set_cadence('5');
set_last('');
{
	my $failed = subs::device_scan_cadence_tick($now, { scan => sub { die "network gone\n" } });
	ok(!$failed->{'ok'}, 'a failed scan answers not ok');
	is($failed->{'ran'}, 0, 'and does not count as run');
	like($failed->{'error'} // '', qr/scheduled scan failed: network gone/, 'naming the failure');
	is(&subs::setting_grabber({ app => 'devices', setting => 'scan_last' }), '',
		'a failed scan does not advance the remembered sweep time');
}

# ------------------------------------------------------------ the job entry
{
	open(my $fh, '<', root() . '/perl/jobs.pl') or die "open jobs.pl: $!";
	local $/;
	my $jobs = <$fh>;
	close $fh;
	my ($block) = $jobs =~ /(sub job_device_mdns_sync \{.*?\n\})/s;
	ok($block, 'the device mdns sync job is in jobs.pl');
	like($block // '', qr/device_mdns_sync\(\)/, 'and runs the mdns sync');
	like($block // '', qr/device_scan_cadence_tick\(\)/, 'and the scheduled scan cadence tick');
	like($jobs, qr/'device mdns sync' => \\&job_device_mdns_sync/, 'with the job registered on its tick');
}

done_testing();
