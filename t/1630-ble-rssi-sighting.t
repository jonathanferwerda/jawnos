# tests-for: lib/JawnOS/Domain/Ble.pm
# covers:    The scan's RSSI reaches this machine's own chip sighting. A known
#            chip gets rssi/rssi_seen/rssi_samples; a 2 dB move inside a minute
#            is not work; a 3 dB move is; a summary with samples 0 is the cached
#            seed, not a reading; and an unknown chip is never created by a
#            reading alone. Reads no live database.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP qw(encode_json);

require "$FindBin::Bin/../lib/JawnOS/Domain/Ble.pm";

# The smallest stand-in for Mojo::SQLite::Results that Ble.pm touches.
package FakeResults;
sub new {
	my ($class, $rows) = @_;
	return bless { rows => ref $rows eq 'ARRAY' ? $rows : [] }, $class;
}
sub hashes { return $_[0]{'rows'} }
sub hash { return $_[0]{'rows'}[0] }
package main;

my $now = 1_800_000_000_000;
my $row = {
	hostname => 'anchor-a',
	chip_ids => encode_json([
		{ id => 'watch', rssi => -70, rssi_seen => $now - 120_000 },
	]),
};
my $writes = 0;
my $update = sub {
	my ($table, $set) = @_;
	return unless $table eq 'devices';
	$writes++;
	$row->{'chip_ids'} = $set->{'chip_ids'};
};

{
	no warnings 'redefine';
	local *subs::machine_hostname = sub { 'anchor-a' };
	local *subs::rightNow = sub { $now };
	local *subs::db_select = sub { FakeResults->new([$row]) };
	local *subs::db_update = $update;

	my $got = &subs::ble_rssi_record({ chip_id => 'watch', rssi => -47, samples => 4 });
	isa_ok($got, 'HASH', 'a known chip is updated');
	is($got->{'rssi'}, -47, 'with the new median');
	is($got->{'rssi_seen'}, $now, 'and the time it was seen');
	is($got->{'rssi_samples'}, 4, 'and the sample count');
	is($writes, 1, 'one row write');

	&subs::ble_rssi_record({ chip_id => 'watch', rssi => -45, samples => 2 });
	is($writes, 1, 'a 2 dB move inside the window is ignored');

	&subs::ble_rssi_record({ chip_id => 'watch', rssi => -44, samples => 2 });
	is($writes, 2, 'a 3 dB move is recorded');

	&subs::ble_rssi_record({ chip_id => 'watch', rssi => -30, samples => 0 });
	is($writes, 2, 'samples 0 is the seed, not a reading');

	ok(!defined &subs::ble_rssi_record({ chip_id => 'watch', rssi => 0, samples => 3 }),
		'0 is not a reading');
	ok(!defined &subs::ble_rssi_record({ chip_id => 'watch', rssi => 5, samples => 3 }),
		'a positive value is not a reading');
	ok(!defined &subs::ble_rssi_record({ chip_id => 'watch', rssi => -128, samples => 3 }),
		'below -127 is not a reading');
	ok(!defined &subs::ble_rssi_record({ chip_id => 'other', rssi => -50, samples => 3 }),
		'an unknown chip is not created');
	is($writes, 2, 'and writes nothing');
}

# A machine with no devices row has nothing to enrich.
{
	no warnings 'redefine';
	local *subs::machine_hostname = sub { 'anchor-a' };
	local *subs::rightNow = sub { $now };
	local *subs::db_select = sub { FakeResults->new([]) };
	local *subs::db_update = $update;
	ok(!defined &subs::ble_rssi_record({ chip_id => 'watch', rssi => -40, samples => 3 }),
		'a machine without a devices row writes nothing');
}

# A row for a different machine is not this anchor's sighting.
{
	no warnings 'redefine';
	local *subs::machine_hostname = sub { 'anchor-b' };
	local *subs::rightNow = sub { $now };
	local *subs::db_select = sub { FakeResults->new([$row]) };
	local *subs::db_update = $update;
	ok(!defined &subs::ble_rssi_record({ chip_id => 'watch', rssi => -40, samples => 3 }),
		'another machine\'s row is left alone');
}

done_testing();
