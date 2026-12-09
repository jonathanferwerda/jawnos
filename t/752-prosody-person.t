# tests-for: lib/JawnOS/Domain/Feel.pm
# covers:    Resolving a voice chip id to a person: a direct paired-device
#            uuid, a chip sighted inside a machine's devices.chip_ids (through
#            the row's uuid, hostname or name), and a paired_devices row whose
#            uuid/agent/name names the chip. An unknown chip has no person and
#            the summary keeps the house-wide window. The chip -> person memo
#            is short enough that a re-pairing to a new person is picked up
#            within a minute, and a miss expires just as fast. Reads no live
#            database.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);

require "$FindBin::Bin/../lib/JawnOS/Domain/Feel.pm";

# The smallest stand-in for Mojo::SQLite::Results that Feel.pm touches.
package FakeResults;
sub new {
	my ($class, $rows) = @_;
	return bless { rows => ref $rows eq 'ARRAY' ? $rows : [] }, $class;
}
sub hashes { return $_[0]{'rows'} }
sub hash { return $_[0]{'rows'}[0] }
package main;

# Call _prosody_log_person with a chip and the stubbed device data. Any table
# the stub is not told about answers no rows, so a stray read cannot touch a
# database. The resolution memo is a process cache; each case here stubs a
# different database for the same chip, so clear it before the call.
sub resolve {
	my ($chip, %stub) = @_;
	my $got;
	{
		no warnings 'redefine';
		%subs::PROSODY_PERSON_MEMO = ();
		local *subs::person_for_device = $stub{'person_for_device'} || sub { return undef };
		local *subs::db_select = $stub{'db_select'} || sub { return FakeResults->new([]) };
		$got = &subs::_prosody_log_person({ chip_id => $chip });
	}
	return $got;
}

# ------------------------------------------- a direct paired-device uuid wins
is(
	resolve('paired-1', person_for_device => sub {
		my ($id) = @_;
		return $id eq 'paired-1' ? { app => 'alice' } : undef;
	}),
	'alice',
	'a chip that is the paired device uuid resolves to its person',
);

# -------------------------------------- a chip sighted in devices.chip_ids
my $devices = FakeResults->new([
	{
		uuid     => 'machine-uuid',
		hostname => 'host-a',
		name     => 'Desk',
		chip_ids => encode_json([ { id => 'watch-chip', name => 'Watch' } ]),
	},
]);
my $devices_db = sub {
	my ($table) = @_;
	return $devices if $table eq 'devices';
	return FakeResults->new([]);
};

is(
	resolve('watch-chip',
		person_for_device => sub {
			my ($id) = @_;
			return $id eq 'machine-uuid' ? { app => 'bob' } : undef;
		},
		db_select => $devices_db,
	),
	'bob',
	'a chip inside a devices row resolves through the row uuid',
);

is(
	resolve('watch-chip',
		person_for_device => sub {
			my ($id) = @_;
			return $id eq 'host-a' ? { app => 'carol' } : undef;
		},
		db_select => $devices_db,
	),
	'carol',
	'and falls through the row uuid to its hostname',
);

# ------------------------- a paired_devices row naming the chip (agent/name)
my $paired_params;
my $paired_db = sub {
	my ($table, $columns, $params) = @_;
	$paired_params = $params if $table eq 'paired_devices';
	return FakeResults->new([ { person_uuid => 'person-1' } ]) if $table eq 'paired_devices';
	return FakeResults->new([ { app => 'dana' } ]) if $table eq 'people';
	return FakeResults->new([]);
};

is(
	resolve('watch-agent-id', db_select => $paired_db),
	'dana',
	'a paired_devices agent/name match maps its person_uuid to the people row',
);
ok(
	$paired_params && ref $paired_params eq 'HASH' && ref $paired_params->{'-or'} eq 'ARRAY',
	'the chip is matched against paired_devices uuid, agent and name',
);

# ------------------------------------------------------ an unknown chip is ''
is(
	resolve('ghost-chip'),
	'',
	'an unknown chip resolves to no person and never dies',
);

{
	my $since = 1_000_000;
	my $json = encode_json([
		{ ts => $since + 1, rms => 0.20, person => 'alice' },
		{ ts => $since + 2, rms => 0.40 },
	]);
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return $json };
	my $house = &subs::health_prosody_summary($since, '');
	is($house->{'n'}, 2, 'with no person the summary still reads the whole house');
}

# ----------------------------------- the log row carries the resolved person
{
	my $dir = tempdir(CLEANUP => 1);
	my %log_store;
	no warnings 'redefine';
	local *subs::runtime_dir = sub { return $dir };
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $log_store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
	};
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$log_store{ $o->{'app'} . '/' . $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return 5000 };
	%subs::PROSODY_PERSON_MEMO = ();
	local *subs::person_for_device = sub {
		my ($id) = @_;
		return $id eq 'machine-uuid' ? { app => 'bob' } : undef;
	};
	local *subs::db_select = $devices_db;

	my $ok = &subs::health_prosody_log(
		{ ok => 1, rms => 0.30, pitch_hz => 120 },
		{ ts => 4999, chip_id => 'watch-chip' },
	);
	is($ok, 1, 'a whole-clip turn is logged');
	my $rows = decode_json($log_store{'health/voice_prosody'});
	is(scalar @{$rows}, 1, 'one row lands');
	is($rows->[0]{'person'}, 'bob', 'the logged row carries the person resolved from devices.chip_ids');
	is($rows->[0]{'chip'}, 'watch-chip', 'and keeps the chip');
}

# ----------------------------- a re-pairing lands after the short memo window
{
	my $now = 2_000_000;
	my %lookup = ('repair-chip' => 'alice');
	no warnings 'redefine';
	local *subs::person_for_device = sub {
		my ($id) = @_;
		return exists $lookup{$id} ? { app => $lookup{$id} } : undef;
	};
	local *subs::db_select = sub { return FakeResults->new([]) };
	%subs::PROSODY_PERSON_MEMO = ();

	is(&subs::_prosody_log_person({ chip_id => 'repair-chip' }, $now), 'alice',
		'the chip resolves to the person it was paired with');

	# Someone hands the chip to a different person.
	$lookup{'repair-chip'} = 'bob';
	$now += 30;
	is(&subs::_prosody_log_person({ chip_id => 'repair-chip' }, $now), 'alice',
		'inside the one-minute window the memo still answers with the old person');

	$now += 31;
	is(&subs::_prosody_log_person({ chip_id => 'repair-chip' }, $now), 'bob',
		'after the window a re-paired chip resolves to the new person');
}

# ------------------------------------ and an unknown chip is forgotten as fast
{
	my $now = 3_000_000;
	my %lookup;
	no warnings 'redefine';
	local *subs::person_for_device = sub {
		my ($id) = @_;
		return exists $lookup{$id} ? { app => $lookup{$id} } : undef;
	};
	local *subs::db_select = sub { return FakeResults->new([]) };
	%subs::PROSODY_PERSON_MEMO = ();

	is(&subs::_prosody_log_person({ chip_id => 'late-chip' }, $now), '',
		'an unknown chip has no person');

	# The device is paired a moment later.
	$lookup{'late-chip'} = 'carol';
	$now += 30;
	is(&subs::_prosody_log_person({ chip_id => 'late-chip' }, $now), '',
		'inside the window the miss is remembered, not rescanned');

	$now += 31;
	is(&subs::_prosody_log_person({ chip_id => 'late-chip' }, $now), 'carol',
		'after the window the newly paired chip resolves');
}

done_testing();
