# tests-for: lib/JawnOS/Stage/Driver.pm
# covers:    The first slice of the Stage video driver: a `screen` capability
#            arms the named host's picture on or off in Music's own `mvo` map.
#            The Music setting is localized, so nothing touches a real row.
#            Covers the local screen ('me' and an empty host), a peer host
#            written under every alias the reader checks (uuid, fqdn,
#            hostname and ip), a pre-existing uuid entry being updated, the
#            other mvo keys surviving, a declared quality cap (and its preservation on an
#            off step), a setter that did not write, the named unknown-host
#            refusal, an unreadable screen value, an unknown cap, and a device
#            that does not declare `screen`.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Collection;

use JawnOSTest;
use JawnOS::Stage::Devices ();
use JawnOS::Stage::Driver ();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer db_query db_delete random_string_creator tombstone_writer
);

JawnOS::Stage::Devices::stage_device_list();   # ensure the table
subs::db_query('delete from stage_device');

# ------------------------------------------------------------- the Music map
# `$mvo_raw` is what Music's setting holds; the stub reader and writer keep it
# in memory so every assertion reads the map the driver would have stored.
my $mvo_raw = '';
my @writes;
my $setter_fails = 0;

local *subs::setting_grabber = sub {
	my ($settings) = @_;
	return '' unless ref $settings eq 'HASH'
		&& ($settings->{'app'} // '') eq 'music'
		&& ($settings->{'setting'} // '') eq 'mvo';
	return $mvo_raw;
};

local *subs::setting_setter = sub {
	my ($settings) = @_;
	return undef if $setter_fails;
	push @writes, { %{ $settings || {} } };
	$mvo_raw = $settings->{'value'} if defined $settings->{'value'};
	return { app => $settings->{'app'}, setting => $settings->{'setting'},
		value => $settings->{'value'} };
};

# The peers the driver may resolve a device host against. Music keys the map by
# the row's fqdn, else its ip; the driver also writes the hostname and ip, so a
# row whose address moved is still found.
my @rows = (
	{ uuid => 'uuid-table', hostname => 'table', fqdn => 'table.local',
		ip => '192.0.2.10', connection => 'active' },
	{ uuid => 'uuid-laptop', hostname => 'laptop', fqdn => 'laptop.local',
		ip => '192.0.2.11', connection => 'active' },
);
local *subs::remote_machine_lister = sub {
	return [ map { { %{ $_ } } } @rows ];
};
local *subs::machine_hostname = sub { return 'thisbox' };

sub mvo { return decode_json($mvo_raw) }
sub last_value { return decode_json($writes[-1]{'value'}) }
sub video_step { return JawnOS::Stage::Driver::_video_step(@_) }

# ------------------------------------------------------------------- devices
my $tv = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Polaroid TV',
	room         => 'Table',
	kind         => 'screen',
	driver       => 'video',
	host         => 'Table',
	capabilities => [ 'screen' ],
	state_scope  => 'host',
});
ok($tv->{'ok'}, 'a video screen device saves');
is($tv->{'device'}{'driver'}, 'video', 'on the video driver');
is($tv->{'device'}{'kind'}, 'screen', 'with the screen kind');

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Local Screen',
	room         => 'Den',
	kind         => 'screen',
	driver       => 'video',
	host         => '',
	capabilities => [ 'screen' ],
	state_scope  => 'host',
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Plain Screen',
	room         => 'Den',
	kind         => 'screen',
	driver       => 'video',
	host         => 'Table',
	capabilities => [ 'power' ],
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Capped Screen',
	room         => 'Den',
	kind         => 'screen',
	driver       => 'video',
	host         => '',
	capabilities => [ 'screen', 'cap' ],
});

# ------------------------------------------------------------- local screen on
$mvo_raw = encode_json({ laptop => 'off', me => 'off' });
my $local = JawnOS::Stage::Devices::stage_device_get('local_screen');
my $on = JawnOS::Stage::Driver::stage_apply_step(
	undef, { type => 'device', device => 'local_screen', set => { screen => 'on' } },
	{},
);
ok($on->{'ok'}, 'a local screen step succeeds through the dispatcher');
is($on->{'armed'}, 1, 'it is armed');
is($on->{'applied'}, 0, 'and not claimed as applied');
is($on->{'driver'}, 'video', 'the video driver is named');
is($on->{'capability'}, 'screen', 'the screen capability is named');
is($on->{'value'}, 'on', 'the stored entry is on');
is($on->{'host'}, 'me', 'the empty host is this machine');
is(last_value()->{'me'}, 'on', 'the local key is written on');
is(last_value()->{'laptop'}, 'off', 'and every other key survives');
is(scalar @writes, 1, 'one mvo write was made');
is($writes[0]{'app'}, 'music', 'through the music app');
is($writes[0]{'setting'}, 'mvo', 'and the mvo setting');
like($on->{'speech'}, qr/armed the screen on/i, 'the speech says it was armed');
like($on->{'speech'}, qr/power and input stay with IR/i, 'and leaves power to IR');

# ------------------------------------------------------------------ local off
{ my $result = video_step('device', $local, { set => { screen => 'off' } }, {});
	ok($result->{'ok'}, 'a second local step succeeds');
	is($result->{'value'}, 'off', 'the stored entry is off');
	is(last_value()->{'me'}, 'off', 'the local key is written off');
	is(last_value()->{'laptop'}, 'off', 'the other key still survives');
}

# --------------------------------------------------------------- a peer host
# The house mvo map can already carry the peer's uuid from Music's own writer;
# the reader checks uuid first, so a write to the address keys alone would be
# shadowed by the old value. Every alias must receive the new entry.
$mvo_raw = encode_json({
	me => 'off', 'uuid-table' => 'off', 'someone.else' => 'on',
});
my $peer = video_step('device', $tv->{'device'}, { set => { screen => 'on' } }, {});
ok($peer->{'ok'}, 'a peer host step succeeds');
is($peer->{'host'}, 'table.local', 'the fqdn is the reported host');
is($peer->{'value'}, 'on', 'the stored entry is on');
my $peer_map = last_value();
is($peer_map->{'uuid-table'}, 'on', 'the pre-existing uuid entry is updated');
is($peer_map->{'table.local'}, 'on', 'the fqdn key is written');
is($peer_map->{'table'}, 'on', 'the hostname key is written too');
is($peer_map->{'192.0.2.10'}, 'on', 'and the ip key');
is($peer_map->{'me'}, 'off', 'the local key survives');
is($peer_map->{'someone.else'}, 'on', 'and an unrelated key survives');
is_deeply($peer->{'keys'}, [ 'uuid-table', 'table.local', '192.0.2.10', 'table' ],
	'the result names every key it wrote');
# The reader's first alias is the uuid; what it reads back must be the new
# value, not the old 'off' the row held before this step.
my ($first_alias) = grep { defined $peer_map->{$_} }
	('uuid-table', 'table.local', '192.0.2.10', 'table');
is($first_alias, 'uuid-table', 'the reader checks the uuid first');
is($peer_map->{$first_alias}, $peer->{'value'}, 'and reads back the new entry');

# The host may name this machine, which is the local 'me' screen.
$mvo_raw = '';
my $here = video_step('device', { %{ $tv->{'device'} }, host => 'thisbox' },
	{ set => { screen => 'on' } }, {});
ok($here->{'ok'}, 'a host naming this machine succeeds');
is($here->{'host'}, 'me', 'and is the local screen');
is(last_value()->{'me'}, 'on', 'written under me');

# ------------------------------------------------------------- a quality cap
my $capped = JawnOS::Stage::Devices::stage_device_get('capped_screen');
$mvo_raw = encode_json({ me => { on => 1, cap => 'high' } });
my $cap_on = video_step('device', $capped, { set => { screen => 'on', cap => 'low' } }, {});
ok($cap_on->{'ok'}, 'a declared cap step succeeds');
is($cap_on->{'cap'}, 'low', 'the cap is named');
is_deeply($cap_on->{'value'}, { on => 1, cap => 'low' },
	'the stored entry carries the cap');
is_deeply(last_value()->{'me'}, { on => 1, cap => 'low' },
	'and the map holds the object form');

my $cap_off = video_step('device', $capped, { set => { screen => 'off' } }, {});
ok($cap_off->{'ok'}, 'turning the capped screen off succeeds');
is_deeply($cap_off->{'value'}, { on => 0, cap => 'low' },
	'and keeps the cap the screen had');
is_deeply(last_value()->{'me'}, { on => 0, cap => 'low' },
	'so the map keeps its quality choice');

# ------------------------------------------------------- named refusals
{
	my $unknown = video_step('device', { %{ $tv->{'device'} }, host => 'Nope' },
		{ set => { screen => 'on' } }, {});
	is($unknown->{'ok'}, 0, 'a host no machine carries is refused');
	like($unknown->{'error'}, qr/names host 'Nope', which is not in remote_machines/,
		'and names the host and the registry');
	ok(!$unknown->{'unsupported'}, 'without calling it unsupported');
}
{
	my $plain = JawnOS::Stage::Devices::stage_device_get('plain_screen');
	my $undeclared = video_step('device', $plain, { set => { screen => 'on' } }, {});
	is($undeclared->{'ok'}, 0, 'a device without the screen capability is refused');
	like($undeclared->{'error'}, qr/does not declare capability 'screen'/,
		'with the existing capability wording');
}
{
	my $bad = video_step('device', $tv->{'device'}, { set => { screen => 'maybe' } }, {});
	is($bad->{'ok'}, 0, 'an unreadable screen value is refused');
	like($bad->{'error'}, qr/needs on or off for capability 'screen'/, 'and says the spellings');
}
{
	my $bad_cap = video_step('device', $capped, { set => { cap => 'ultra' } }, {});
	is($bad_cap->{'ok'}, 0, 'an unknown quality cap is refused');
	like($bad_cap->{'error'}, qr/needs auto, high, medium, low or lowest/, 'and names the ladder');
}
{
	my $missing = video_step('device', $tv->{'device'}, { set => {} }, {});
	is($missing->{'ok'}, 0, 'a step with no capability is refused');
	like($missing->{'error'}, qr/names no capability/, 'and says so');
}
{
	$mvo_raw = encode_json({ me => 'on' });
	$setter_fails = 1;
	my $not_written = video_step('device', $local, { set => { screen => 'off' } }, {});
	$setter_fails = 0;
	is($not_written->{'ok'}, 0, 'a setter that did not write is a failure');
	like($not_written->{'error'}, qr/mvo setting was not written/, 'and says what did not happen');
	is(mvo()->{'me'}, 'on', 'while the map is left alone');
}

# The running domain lister answers a Mojo::Collection (a blessed arrayref)
# for a whole list; `ref eq 'ARRAY'` is false for it. A live screen step must
# still resolve its peer host from that shape.
{
	local *subs::remote_machine_lister = sub {
		return Mojo::Collection->new(map { { %{ $_ } } } @rows);
	};
	$mvo_raw = encode_json({ me => 'off' });
	my $collection = video_step('device', $tv->{'device'}, { set => { screen => 'on' } }, {});
	ok($collection->{'ok'}, 'a peer host resolves from a Mojo::Collection');
	is($collection->{'armed'}, 1, 'and the screen is armed');
	is(last_value()->{'table.local'}, 'on', 'the peer key is written');
}

done_testing();
