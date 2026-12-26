# tests-for: scripts/stage_logic.pl
# covers:    The dev-only Datalog specification of Stage's mode/level resolver,
#            now on the shared JawnOS::Domain::Datalog engine. `--check` must
#            agree with lib/JawnOS/Stage/Mode.pm on every golden case,
#            `--explain` must print a proof tree, and a mode with a tone key
#            localized into the role map must resolve and agree with the spec.
#            It is plain Perl: no SWI-Prolog, no runtime dependency.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

use JawnOS::Stage::Mode ();

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/stage_logic.pl";

ok(-f $script, 'scripts/stage_logic.pl exists');

my $check_output = qx{"$^X" "$script" --check 2>&1};
my $check_status = $?;

is($check_status, 0, '--check exits 0')
	or diag($check_output);
like($check_output, qr/all \d+ cases agree with JawnOS::Stage::Mode/,
	'--check reports agreement with the compiled resolver');
like($check_output, qr/^ok\s/m,
	'--check prints one ok line per golden case');
unlike($check_output, qr/\bFAIL\b/,
	'--check prints no disagreeing case');
like($check_output, qr/^ok\s+cinema picture\b/m,
	'--check covers the cinema picture mode');
like($check_output, qr/^ok\s+sports picture\b/m,
	'--check covers the sports picture mode');
like($check_output, qr/^ok\s+game picture\b/m,
	'--check covers the game picture mode');

my $explain_output = qx{"$^X" "$script" --explain 'movie+action+night 25' 2>&1};
my $explain_status = $?;

is($explain_status, 0, '--explain exits 0 for a known case')
	or diag($explain_output);
like($explain_output, qr/final\(25\)/, 'the derivation reaches the capped volume');
like($explain_output, qr/night_cap\(25\)/, 'the derivation names the night cap');
like($explain_output, qr/capped\(25\) <= .*night_cap\(25\).*summed\(38\)/,
	'the cap rule relates the injected numbers, not arithmetic');

# The spec loads as a library so the risk test can drive it directly. It still
# exits normally when run as a script (the `unless caller` guard).
my $loaded = eval { require $script; 1 };
ok($loaded, 'the spec can be loaded as a library') or diag($@);
ok(main->can('stage_logic_outcome'), 'the spec exposes stage_logic_outcome');

# A new tone key is one edit in the role map. Localizing the map proves the
# resolver and the spec both see it, and every declared key has a role.
{
	local $JawnOS::Stage::Mode::MODE_KEY_ROLES{'sparkle'} = 'tone';
	my $definitions = {
		'dinner' => { 'layer' => 'room', 'volume' => 28, 'sparkle' => 2 },
	};
	my $resolver = JawnOS::Stage::Mode::stage_mode_resolve({
		'scene_mode'  => 'dinner',
		'definitions' => $definitions,
	});
	my $spec = main::stage_logic_outcome(
		{ 'scene' => 'dinner', 'definitions' => $definitions }, 20_000, $definitions
	);
	ok($spec->{'ok'}, 'the spec resolves a stored mode with a new tone key');
	is($spec->{'volume'}, $resolver->{'volume'}, 'resolver and spec agree on the volume');
	is($spec->{'mode'}, $resolver->{'mode'}, 'and on the effective mode');
	is($spec->{'trace'}, join('; ', @{ $resolver->{'trace'} || [] }),
		'and on the trace');
	is($resolver->{'values'}{'sparkle'}, 2, 'the resolver passes the new tone key to values');
	ok((grep { $_ eq 'sparkle' } @{ $spec->{'tone_keys'} || [] }),
		'the spec generated the tone fact from the role map');
}

# The picture modes resolve through both the resolver and the spec with their
# video levels (picture preset and motion).
{
	my $resolver = JawnOS::Stage::Mode::stage_mode_resolve({ 'requested' => 'cinema' });
	my $spec = main::stage_logic_outcome({ 'requested' => 'cinema' }, 20_000, {});
	is($spec->{'volume'}, $resolver->{'volume'}, 'resolver and spec agree on the cinema volume');
	is($spec->{'trace'}, join('; ', @{ $resolver->{'trace'} || [] }),
		'and on the cinema trace');
	is($resolver->{'values'}{'picture'}, 'cinema', 'the resolver carries the picture tone');
	is($resolver->{'values'}{'motion'}, 'cinematic', 'the resolver carries the motion tone');
	ok((grep { $_ eq 'picture' } @{ $spec->{'tone_keys'} || [] }),
		'the spec generated the picture tone fact');
	ok((grep { $_ eq 'motion' } @{ $spec->{'tone_keys'} || [] }),
		'the spec generated the motion tone fact');
}

# A role the spec cannot model fails closed instead of being ignored.
{
	local $JawnOS::Stage::Mode::MODE_KEY_ROLES{'sparkle'} = 'loudness';
	my $definitions = {
		'dinner' => { 'layer' => 'room', 'volume' => 28, 'sparkle' => 2 },
	};
	my $out = eval {
		main::stage_logic_outcome({ 'scene' => 'dinner' }, 20_000, $definitions);
	};
	ok(!$out, 'an unmodelled key role fails closed');
	like($@, qr/cannot model/, 'with a clear error naming the role');
}

done_testing();
