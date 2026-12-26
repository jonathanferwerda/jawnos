# tests-for: lib/JawnOS/Stage/Mode.pm
# covers:    The compiled Stage mode/level table: the closed vocabulary and its
#            layers, the room base plus content offset, the context night cap,
#            the device ceiling, the safety/policy gate (silence, mute, an alarm,
#            a call, the carried padlock fact), stored-mode overrides validated
#            against a closed key vocabulary, and the reasons/trace chain that
#            answers "why is it 25?".

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

use JawnOS::Stage::Mode ();

sub resolve {
	my ($opts) = @_;
	return JawnOS::Stage::Mode::stage_mode_resolve($opts);
}

sub chain {
	my ($result) = @_;
	return join('; ', @{ $result->{'trace'} || [] });
}

# --------------------------------------------------------------- definitions
my $definitions_ref = JawnOS::Stage::Mode::stage_mode_definitions();
is(ref $definitions_ref, 'HASH', 'the definitions are a hash in scalar context');

my %definitions = JawnOS::Stage::Mode::stage_mode_definitions();
is_deeply(
	[ sort keys %definitions ],
	[ sort qw(action cinema dialogue game movie music night party sports) ],
	'the vocabulary is closed to the nine modes',
);

is($definitions{'movie'}{'layer'}, 'room', 'movie is a room mode');
is($definitions{'movie'}{'volume'}, 30, 'movie has a base volume of 30');

is($definitions{'music'}{'layer'}, 'room', 'music is a room mode');
is($definitions{'music'}{'volume'}, 35, 'music has a base volume of 35');

is($definitions{'party'}{'layer'}, 'room', 'party is a room mode');
is($definitions{'party'}{'volume'}, 40, 'party has a base volume of 40');
is($definitions{'party'}{'bass'}, 3, 'party asks for bass 3');

is($definitions{'action'}{'layer'}, 'content', 'action is a content mode');
is($definitions{'action'}{'volume_offset'}, 8, 'action adds 8');
is($definitions{'action'}{'bass'}, 2, 'action asks for bass 2');
is($definitions{'action'}{'drc'}, 'wide', 'action asks for wide dynamic range');

is($definitions{'dialogue'}{'layer'}, 'content', 'dialogue is a content mode');
is($definitions{'dialogue'}{'volume_offset'}, 4, 'dialogue adds 4');
is($definitions{'dialogue'}{'center'}, 4, 'dialogue lifts the center by 4');
is($definitions{'dialogue'}{'drc'}, 'compressed', 'dialogue compresses dynamics');

is($definitions{'cinema'}{'layer'}, 'picture', 'cinema is a picture mode');
is($definitions{'cinema'}{'picture'}, 'cinema', 'cinema selects the cinema picture preset');
is($definitions{'cinema'}{'motion'}, 'cinematic', 'cinema sets cinematic motion');
is($definitions{'sports'}{'layer'}, 'picture', 'sports is a picture mode');
is($definitions{'sports'}{'picture'}, 'sports', 'sports selects the sports picture preset');
is($definitions{'sports'}{'motion'}, 'smooth', 'sports sets smooth motion');
is($definitions{'game'}{'layer'}, 'picture', 'game is a picture mode');
is($definitions{'game'}{'picture'}, 'game', 'game selects the game picture preset');
is($definitions{'game'}{'motion'}, 'immediate', 'game sets immediate motion');

is($definitions{'night'}{'layer'}, 'context', 'night is a context mode');
is($definitions{'night'}{'max_volume'}, 25, 'night caps the level at 25');
is($definitions{'night'}{'drc'}, 'compressed', 'night compresses dynamics');

$definitions_ref->{'movie'}{'volume'} = 999;
my $fresh = JawnOS::Stage::Mode::stage_mode_definitions();
is($fresh->{'movie'}{'volume'}, 30, 'the compiled table is returned as a copy');

# --------------------------------------------------------------- the default
my $result = resolve({});
ok($result->{'ok'}, 'an empty request resolves');
is($result->{'mode'}, 'movie', 'the default scene mode is movie');
is($result->{'volume'}, 30, 'movie resolves to its base volume');
is($result->{'values'}{'volume'}, 30, 'the effective volume is in values');
ok(!$result->{'blocked'}, 'the default is not blocked');
ok(!$result->{'deferred'}, 'the default is not deferred');
is(chain($result), 'base 30', 'the trace names the base');

# --------------------------------------------------------------- room + content
$result = resolve({ 'scene_mode' => 'movie', 'requested' => 'action' });
ok($result->{'ok'}, 'movie plus action resolves');
is($result->{'mode'}, 'action', 'mode names the requested overlay');
is($result->{'volume'}, 38, 'base 30 + action 8 = 38');
is($result->{'values'}{'volume'}, 38, 'values carries the effective volume');
is($result->{'values'}{'bass'}, 2, 'values carries action bass');
is($result->{'values'}{'drc'}, 'wide', 'values carries action dynamics');
is(chain($result), 'base 30 + action 8 = 38', 'the trace shows the chain');

my ($content) = grep { $_->{'layer'} eq 'content' } @{ $result->{'reasons'} };
ok($content, 'there is a content reason');
is($content->{'source'}, 'action', 'the content reason names action');
is($content->{'value'}, 8, 'the content reason carries the offset');
is($content->{'result'}, 'base 30 + action 8 = 38', 'the content reason is a sentence');

# --------------------------------------------------------------- the night cap
$result = resolve({
	'scene_mode' => 'movie',
	'requested'  => 'action',
	'context'    => { 'late_night' => 1 },
});
is($result->{'volume'}, 25, 'late night caps 38 at 25');
is($result->{'values'}{'volume'}, 25, 'values carries the capped volume');
is($result->{'values'}{'bass'}, 2, 'action bass survives the cap');
is($result->{'values'}{'drc'}, 'compressed', 'context dynamics outrank content dynamics');
is(
	chain($result),
	'base 30 + action 8 = 38; night cap 25 => 25',
	'the trace shows the whole reason chain',
);

my ($night) = grep { $_->{'layer'} eq 'context' && $_->{'source'} eq 'night' } @{ $result->{'reasons'} };
ok($night, 'there is a context/night reason');
is($night->{'value'}, 25, 'the night reason carries the cap');
is($night->{'result'}, 'night cap 25 => 25', 'the night reason is a sentence');

$result = resolve({ 'base_volume' => 10, 'context' => { 'late_night' => 1 } });
is($result->{'volume'}, 10, 'night is a cap, not a floor');
like(chain($result), qr/no change/, 'the trace says the cap did not change the level');

# --------------------------------------------------------------- dialogue
$result = resolve({ 'scene_mode' => 'movie', 'requested' => 'dialogue' });
is($result->{'volume'}, 34, 'base 30 + dialogue 4 = 34');
is($result->{'values'}{'volume'}, 34, 'values carries the dialogue level');
is($result->{'values'}{'center'}, 4, 'values carries the dialogue center lift');
is($result->{'values'}{'drc'}, 'compressed', 'values carries dialogue dynamics');
is(chain($result), 'base 30 + dialogue 4 = 34', 'the trace shows the dialogue chain');

# --------------------------------------------------------------- picture modes
for my $case (
	[ 'cinema', 'cinema', 'cinematic', 'base 30 + cinema 0 = 30' ],
	[ 'sports', 'sports', 'smooth',    'base 30 + sports 0 = 30' ],
	[ 'game',   'game',   'immediate', 'base 30 + game 0 = 30' ],
) {
	my ($mode, $preset, $motion, $trace) = @{$case};
	$result = resolve({ 'scene_mode' => 'movie', 'requested' => $mode });
	ok($result->{'ok'}, "movie plus $mode resolves");
	is($result->{'mode'}, $mode, "$mode names the requested overlay");
	is($result->{'volume'}, 30, "$mode leaves the movie base at 30");
	is($result->{'values'}{'picture'}, $preset, "values carries the $mode picture preset");
	is($result->{'values'}{'motion'}, $motion, "values carries the $mode motion level");
	is(chain($result), $trace, "the trace shows the $mode picture chain");
	my ($picture) = grep { $_->{'layer'} eq 'picture' } @{ $result->{'reasons'} };
	ok($picture, "there is a picture reason for $mode");
	is($picture->{'source'}, $mode, "the picture reason names $mode");
	is($picture->{'result'}, $trace, 'the picture reason is the same sentence');
}

$result = resolve({
	'scene_mode' => 'movie',
	'requested'  => 'cinema',
	'context'    => { 'late_night' => 1 },
});
is($result->{'volume'}, 25, 'the night cap still caps a picture mode');
is($result->{'values'}{'picture'}, 'cinema', 'the cinema picture survives the cap');
is($result->{'values'}{'motion'}, 'cinematic', 'the cinema motion survives the cap');
is(chain($result), 'base 30 + cinema 0 = 30; night cap 25 => 25', 'the trace shows the capped picture chain');

# --------------------------------------------------------------- party
$result = resolve({ 'scene_mode' => 'party', 'context' => { 'late_night' => 1 } });
is($result->{'mode'}, 'party', 'party is the effective mode with no content overlay');
is($result->{'volume'}, 25, 'party 40 is capped at 25 at night');
is($result->{'values'}{'bass'}, 3, 'party bass survives the night cap');
is($result->{'values'}{'drc'}, 'compressed', 'night adds compressed dynamics');
is(chain($result), 'base 40; night cap 25 => 25', 'the trace names the capped base');

# --------------------------------------------------------------- policy gate
$result = resolve({
	'scene_mode' => 'movie',
	'requested'  => 'action',
	'context'    => { 'silence' => 1 },
});
ok($result->{'ok'}, 'a silence veto is a resolved answer, not an error');
ok($result->{'blocked'}, 'context silence blocks the request');
ok(!$result->{'deferred'}, 'a silence veto is not a deferral');
ok(!defined $result->{'volume'}, 'a blocked request has no volume');
ok(!defined $result->{'values'}{'volume'}, 'values has no volume when blocked');
is($result->{'reasons'}[0]{'layer'}, 'safety', 'silence is a safety reason');
is($result->{'reasons'}[0]{'source'}, 'silence', 'the reason names silence');
like(chain($result), qr/silenced.*blocked/, 'the trace explains the veto');

$result = resolve({ 'house_level' => 'silence' });
ok($result->{'blocked'}, 'the house silence level blocks media');
ok(!defined $result->{'volume'}, 'house silence has no volume');
is($result->{'reasons'}[0]{'source'}, 'house_level', 'the reason names the house level');

$result = resolve({ 'house_level' => 'mute' });
ok($result->{'blocked'}, 'the house mute level blocks media');
ok(!defined $result->{'volume'}, 'house mute has no volume');
like(chain($result), qr/mute.*media blocked/, 'the trace explains the mute');

$result = resolve({ 'requested' => 'action', 'context' => { 'call_active' => 1 } });
ok($result->{'ok'}, 'a call deferral is a resolved answer');
ok(!$result->{'blocked'}, 'a call defers rather than blocks');
ok($result->{'deferred'}, 'a call marks the request deferred');
ok(!defined $result->{'volume'}, 'a deferred request writes no volume');
ok(!defined $result->{'values'}{'volume'}, 'values has no volume when deferred');
is($result->{'reasons'}[0]{'layer'}, 'policy', 'a call is a policy reason');
is($result->{'reasons'}[0]{'source'}, 'call_active', 'the reason names the call');
like(chain($result), qr/deferred/, 'the trace explains the deferral');

# --------------------------------------------------------------- closed vocabulary
$result = resolve({ 'scene_mode' => 'disco' });
ok(!$result->{'ok'}, 'an unknown scene mode is an error');
like($result->{'error'}, qr/unknown mode 'disco'/, 'the error names the unknown scene mode');
ok(!defined $result->{'volume'}, 'an unknown scene mode has no volume');

$result = resolve({ 'scene_mode' => 'action' });
ok(!$result->{'ok'}, 'a content mode cannot be the scene base');
like($result->{'error'}, qr/mode 'action' is not a room mode/, 'the action error names the layer rule');
unlike($result->{'error'}, qr/has no base volume/, 'the action error is not the generic base-volume message');
ok(!defined $result->{'volume'}, 'a bad action scene has no volume');

$result = resolve({ 'scene_mode' => 'night' });
ok(!$result->{'ok'}, 'a context mode cannot be the scene base');
like($result->{'error'}, qr/mode 'night' is not a room mode/, 'the night error names the layer rule');
unlike($result->{'error'}, qr/has no base volume/, 'the night error is not the generic base-volume message');
ok(!defined $result->{'volume'}, 'a bad night scene has no volume');

$result = resolve({ 'requested' => 'loud' });
ok(!$result->{'ok'}, 'an unknown requested mode is an error');
like($result->{'error'}, qr/unknown mode 'loud'/, 'the error names the unknown requested mode');

$result = resolve({ 'scene_mode' => 'cinema' });
ok(!$result->{'ok'}, 'a picture mode cannot be the scene base');
like($result->{'error'}, qr/mode 'cinema' is not a room mode/, 'the cinema error names the layer rule');

$result = resolve({ 'requested' => 'night' });
ok(!$result->{'ok'}, 'a known mode on the wrong layer is an error');
like($result->{'error'}, qr/not a content or picture mode/, 'the error says night is not a content or picture mode');

$result = resolve({ 'house_level' => 'loud' });
ok(!$result->{'ok'}, 'an unknown house level is an error');
like($result->{'error'}, qr/unknown house level/, 'the error names the house level');

# --------------------------------------------------------------- the device cap
$result = resolve({ 'scene_mode' => 'movie', 'requested' => 'action', 'device_max' => 35 });
is($result->{'volume'}, 35, 'the device ceiling caps 38 at 35');
is($result->{'values'}{'volume'}, 35, 'values carries the device-capped volume');
is(chain($result), 'base 30 + action 8 = 38; device cap 35 => 35', 'the trace shows the device cap');

my ($device) = grep { $_->{'layer'} eq 'device' } @{ $result->{'reasons'} };
ok($device, 'there is a device reason');
is($device->{'value'}, 35, 'the device reason carries the ceiling');

$result = resolve({ 'scene_mode' => 'movie', 'requested' => 'action', 'device_max' => 50 });
is($result->{'volume'}, 38, 'a ceiling above the request changes nothing');

# --------------------------------------------------------------- base override
$result = resolve({ 'scene_mode' => 'movie', 'requested' => 'action', 'base_volume' => 22 });
is($result->{'volume'}, 30, 'base_volume 22 + action 8 = 30');
is($result->{'values'}{'volume'}, 30, 'values carries the overridden base result');
is(chain($result), 'base 22 + action 8 = 30', 'the trace uses the override');

$result = resolve({ 'base_volume' => 12 });
is($result->{'volume'}, 12, 'base_volume replaces the room base');
is(chain($result), 'base 12', 'the trace names the override');

# --------------------------------------------------------------- layer discipline
for my $name (sort keys %definitions) {
	ok(defined $definitions{$name}{'layer'}, "$name declares its layer");
}

for my $scene (qw(movie music party)) {
	$result = resolve({ 'scene_mode' => $scene, 'requested' => 'action' });
	cmp_ok(
		$result->{'volume'}, '>', $definitions{'night'}{'max_volume'},
		"$scene + action would exceed the night cap without context",
	);

	$result = resolve({
		'scene_mode' => $scene,
		'requested'  => 'action',
		'context'    => { 'late_night' => 1 },
	});
	is($result->{'volume'}, $definitions{'night'}{'max_volume'}, "$scene + action is held to the night cap");
	is($result->{'values'}{'volume'}, $definitions{'night'}{'max_volume'}, "$scene values are held to the night cap");
}

# --------------------------------------------------------------- allowed levels
for my $level (qw(sound quiet passive)) {
	$result = resolve({ 'house_level' => $level, 'requested' => 'action' });
	ok($result->{'ok'}, "house level $level resolves");
	ok(!$result->{'blocked'}, "house level $level does not block");
	is($result->{'volume'}, 38, "house level $level leaves the request alone");
}

$result = resolve({ 'requested' => 'action', 'context' => { 'guests' => 1 } });
is($result->{'volume'}, 38, 'a guest context is accepted and has no numeric rule yet');
ok(!$result->{'blocked'}, 'a guest context does not block the request');

# --------------------------------------------------------------- live facts
$result = resolve({ 'requested' => 'action' });
is_deeply(
	$result->{'facts'},
	{
		silence        => 0,
		house_level    => 'sound',
		call_active    => 0,
		alarm_active   => 0,
		padlock_locked => 0,
	},
	'every answer carries the policy facts it saw, quiet by default',
);

$result = resolve({ 'requested' => 'action', 'context' => { 'alarm_active' => 1 } });
ok($result->{'ok'}, 'an alarm veto is a resolved answer, not an error');
ok($result->{'blocked'}, 'a ringing alarm blocks media');
ok(!$result->{'deferred'}, 'an alarm blocks rather than defers');
ok(!defined $result->{'volume'}, 'an alarm-blocked request has no volume');
is($result->{'reasons'}[0]{'layer'}, 'safety', 'an alarm is a safety reason');
is($result->{'reasons'}[0]{'source'}, 'alarm_active', 'the reason names the alarm');
like(chain($result), qr/alarm active.*blocked/, 'the trace explains the alarm veto');
is($result->{'facts'}{'alarm_active'}, 1, 'the alarm fact is carried');

$result = resolve({ 'requested' => 'action', 'context' => { 'padlock_locked' => 1 } });
ok($result->{'ok'}, 'a locked padlock still resolves media');
ok(!$result->{'blocked'}, 'the padlock does not block media by itself');
ok(!$result->{'deferred'}, 'the padlock does not defer media');
is($result->{'volume'}, 38, 'the media level is unaffected by the padlock');
is($result->{'facts'}{'padlock_locked'}, 1, 'the padlock is carried as a fact');
my ($padlock) = grep { ($_->{'source'} // '') eq 'padlock_locked' } @{ $result->{'reasons'} };
ok($padlock, 'and as a reason');
like($padlock->{'result'}, qr/door\/lock steps vetoed/, 'naming what it will veto later');
is(
	chain($result),
	'padlock locked; media unaffected; base 30 + action 8 = 38',
	'the trace records the padlock before the base and keeps the media level',
);

# --------------------------------------------------------------- stored modes
$result = resolve({
	'definitions' => { 'movie' => { 'layer' => 'room', 'volume' => 42 } },
});
is($result->{'volume'}, 42, 'a stored mode overrides the compiled room base');
ok(!$result->{'definition_errors'}, 'a valid stored mode reports no error');

$result = resolve({
	'definitions' => {
		'movie' => {
			'name' => 'movie', 'layer' => 'room', 'volume' => 42,
			'version' => 3, 'updated' => 123456,
		},
	},
});
is($result->{'volume'}, 42, 'store metadata on a definition is ignored, not rejected');
ok(!$result->{'definition_errors'}, 'and the entry is accepted');

$result = resolve({
	'scene_mode'  => 'movie',
	'requested'   => 'action',
	'definitions' => { 'action' => { 'layer' => 'content', 'volume_offset' => 2 } },
});
is($result->{'volume'}, 32, 'a stored content mode overrides the compiled offset');
is($result->{'mode'}, 'action', 'and keeps its name as the effective mode');

$result = resolve({
	'definitions' => { 'movie' => { 'layer' => 'bogus', 'volume' => 99 } },
});
ok($result->{'ok'}, 'an invalid stored mode does not crash the resolver');
is($result->{'volume'}, 30, 'and the compiled definition still answers');
ok(ref $result->{'definition_errors'} eq 'ARRAY', 'the invalid entry is reported');
is($result->{'definition_errors'}[0]{'name'}, 'movie', 'with the mode name');
like($result->{'definition_errors'}[0]{'error'}, qr/unknown layer 'bogus'/, 'and the reason');

$result = resolve({
	'definitions' => { 'movie' => { 'layer' => 'room', 'volume' => 30, 'treble' => 2 } },
});
is($result->{'volume'}, 30, 'an unknown definition key falls back to the compiled mode');
like($result->{'definition_errors'}[0]{'error'}, qr/unknown definition key 'treble'/,
	'and the closed key vocabulary is why');

$result = resolve({ 'definitions' => { 'movie' => 'loud' } });
is($result->{'volume'}, 30, 'a definition that is not an object is ignored');
like($result->{'definition_errors'}[0]{'error'}, qr/definition must be an object/, 'with a reason');

$result = resolve({
	'definitions' => { 'dinner' => { 'layer' => 'room', 'volume' => 28 } },
	'scene_mode'  => 'dinner',
});
is($result->{'volume'}, 28, 'a valid new stored room mode can be the scene base');

# A stored night mode keeps its cap and still yields to the safety gate.
$result = resolve({
	'definitions' => { 'night' => { 'layer' => 'context', 'max_volume' => 18 } },
	'context'     => { 'late_night' => 1 },
});
is($result->{'volume'}, 18, 'a stored context mode can tighten the cap');

$result = resolve({
	'definitions' => { 'night' => { 'layer' => 'context', 'max_volume' => 18 } },
	'context'     => { 'late_night' => 1, 'silence' => 1 },
});
ok($result->{'blocked'}, 'a stored mode never outranks the safety gate');
ok(!defined $result->{'volume'}, 'and the blocked answer has no volume');

# A definition error still travels with a policy stop.
$result = resolve({
	'definitions' => { 'movie' => { 'layer' => 'bogus' } },
	'context'     => { 'silence' => 1 },
});
ok($result->{'blocked'}, 'the policy gate still answers');
is($result->{'definition_errors'}[0]{'name'}, 'movie', 'with the stored-mode error attached');

# --------------------------------------------------------------- the public catalogue
{
	my ($catalogue, $catalogue_errors) = JawnOS::Stage::Mode::stage_mode_catalogue({
		'movie'  => { 'layer' => 'room', 'volume' => 31 },
		'broken' => { 'layer' => 'nope' },
	});
	is($catalogue->{'movie'}{'volume'}, 31, 'the public catalogue applies a valid stored mode');
	is($catalogue->{'music'}{'volume'}, 35, 'and keeps the compiled modes');
	is(scalar @{ $catalogue_errors }, 1, 'an invalid stored mode is reported');
	is($catalogue_errors->[0]{'name'}, 'broken', 'by name');
}

# --------------------------------------------------------------- role map
my @declared_keys = JawnOS::Stage::Mode::stage_mode_keys();
ok(@declared_keys, 'the role map declares mode-definition keys');
my $role_map = JawnOS::Stage::Mode::stage_mode_key_roles();
is_deeply(
	[ sort keys %{$role_map} ],
	[ sort @declared_keys ],
	'stage_mode_key_roles lists exactly stage_mode_keys',
);
for my $key (@declared_keys) {
	like(
		JawnOS::Stage::Mode::stage_mode_key_role($key) // '',
		qr/^(?:layer|volume|offset|cap|tone)$/,
		"declared key '$key' has a modelled role",
	);
}
for my $name (sort keys %definitions) {
	for my $key (sort keys %{ $definitions{$name} }) {
		ok(JawnOS::Stage::Mode::stage_mode_key_role($key),
			"$name uses a key ('$key') the role map declares");
	}
}
is(JawnOS::Stage::Mode::stage_mode_key_role('treble'), undef,
	'an undeclared key has no role');

# A new tone key is one edit in the role map: it validates, reaches values and
# reaches the Datalog spec (t/743). Localizing the map proves the single edit
# without widening the shipped vocabulary.
{
	local $JawnOS::Stage::Mode::MODE_KEY_ROLES{'sparkle'} = 'tone';
	$result = resolve({
		'definitions' => { 'movie' => { 'layer' => 'room', 'volume' => 30, 'sparkle' => 2 } },
	});
	ok(!$result->{'definition_errors'}, 'a tone key declared once is accepted');
	is($result->{'volume'}, 30, 'and the stored room base still resolves');
	is($result->{'values'}{'sparkle'}, 2, 'and the new tone key reaches values');
}
$result = resolve({
	'definitions' => { 'movie' => { 'layer' => 'room', 'volume' => 30, 'sparkle' => 2 } },
});
like(
	$result->{'definition_errors'}[0]{'error'},
	qr/unknown definition key 'sparkle'/,
	'a tone key outside the role map stays rejected',
);

done_testing();
