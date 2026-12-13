# tests-for: lib/JawnOS/Domain/TheJawn.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Manager/Part28.pm
# covers:    The House persona: one default character, a bounded block whose core
#            is byte-identical across surfaces, a relation line that changes with
#            who is speaking, a surface register that changes delivery only, a
#            house-wide settings override that never exceeds the cap, and the
#            persona landing after the action prompt's EXACTLY ONE JSON contract.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/TheJawn.pm";
require "$root/lib/JawnOS/Domain/TheJawnMood.pm";
require "$root/perl/help.pl";

# ---------------------------------------------------------------- the defaults
my $defaults = subs::the_jawn_defaults();
is($defaults->{'name'}, 'Jawn', 'the built-in persona is named Jawn');
ok(ref $defaults->{'axes'} eq 'HASH', 'the persona carries a numeric axis set');
ok(ref $defaults->{'charter'} eq 'ARRAY' && @{ $defaults->{'charter'} },
	'the persona carries the non-negotiable charter');
ok(ref $defaults->{'examples'} eq 'ARRAY' && @{ $defaults->{'examples'} },
	'the persona carries at least one example pair');

# ------------------------------------------------------------------ the block
for my $surface (qw(guide associate voice peer wrist)) {
	my $block = subs::the_jawn_block($surface, { relation => 'principal' });
	ok(length $block, "$surface block is non-empty");
	like($block, qr/Jawn/, "$surface block names Jawn");
	cmp_ok(length($block), '<=', 1400, "$surface block is at most 1400 characters");
}

# The core is everything before the relation line and the register line. It is
# byte-identical across surfaces; only the tail differs.
my %core;
for my $surface (qw(guide voice peer)) {
	my $block = subs::the_jawn_block($surface, { relation => 'principal' });
	my @lines = split /\n/, $block, -1;
	pop @lines;   # surface register
	pop @lines;   # relation line
	$core{$surface} = join "\n", @lines;
}
is($core{'guide'}, $core{'voice'}, 'the core is byte-identical for guide and voice');
is($core{'guide'}, $core{'peer'}, 'the core is byte-identical for guide and peer');

my $guide = subs::the_jawn_block('guide', { relation => 'principal' });
my $voice = subs::the_jawn_block('voice', { relation => 'principal' });
isnt($guide, $voice, 'the surface register changes the block');
like($voice, qr/spoken aloud/, 'the voice register says it is spoken');
like($guide, qr/In this voice:/, 'the default block keeps the voice example');

# ------------------------------------------------------------- the relation
is(subs::the_jawn_relation_for({ privilege => 'citizen' }), 'principal',
	'a citizen is the principal');
is(subs::the_jawn_relation_for({ privilege => 'resident' }), 'household',
	'a resident is household');
is(subs::the_jawn_relation_for({ privilege => 'member' }), 'household',
	'a member is household');
is(subs::the_jawn_relation_for({ privilege => 'trusted' }), 'trusted',
	'a trusted privilege is trusted');
is(subs::the_jawn_relation_for({ privilege => 'guest' }), 'guest', 'a guest is a guest');
is(subs::the_jawn_relation_for({ privilege => 'visitor' }), 'guest', 'a visitor is a guest');
is(subs::the_jawn_relation_for({}), 'unknown', 'no signal is unknown');
is(subs::the_jawn_relation_for({ privilege => 'enemy' }), 'enemy', 'an enemy privilege is an enemy');
is(subs::the_jawn_relation_for({ relation => 'dangerous' }), 'enemy', 'dangerous is an enemy');
is(subs::the_jawn_relation_for({ relationship => 'enemy' }), 'enemy', 'the enemy relationship is an enemy');
is(subs::the_jawn_relation_for({ peer_rung => 'enemy' }), 'enemy', 'an enemy peer rung is an enemy');
like(subs::the_jawn_block('guide', { relation => 'enemy' }), qr/reveal nothing/,
	'the enemy line tells the persona to reveal nothing');
is(subs::the_jawn_relation_for({ relation => 'household' }), 'household',
	'an explicit relation wins');
is(subs::the_jawn_relation_for({ peer_rung => 'resident' }), 'household',
	'a resident peer rung is household');
is(subs::the_jawn_relation_for({ peer_rung => 'visitor' }), 'guest',
	'a visitor peer rung is a guest');
is(subs::the_jawn_relation_for({ person => { app => 'someone', privilege => 'resident' } }),
	'household', 'a person row maps through its privilege');
is(subs::the_jawn_relation_for({ person => { app => 'someone', privilege => 'guest' }, self_app => 'someone' }),
	'principal', 'a caller may pass the house self app once for many rows');
is(subs::the_jawn_relation_for({ person => { app => 'someone', privilege => 'guest' }, self_app => 'another' }),
	'guest', 'a different self app leaves the privilege in charge');

my $principal = subs::the_jawn_block('guide', { relation => 'principal' });
my $unknown   = subs::the_jawn_block('guide', { relation => 'unknown' });
like($principal, qr/You are speaking with your principal/, 'the principal relation line is present');
like($principal, qr/principal/, 'the principal line names the principal');
like($unknown, qr/You do not know who is speaking/, 'the unknown relation line admits it');
isnt($principal, $unknown, 'the relation changes the block');

# ---------------------------------------------------------- the hard cap
{
	no warnings 'redefine';
	my $huge = JSON::PP::encode_json({
		name => 'J' x 5000,
		self_description => 's' x 5000,
		temperament => 't' x 5000,
		charter => [ 'c' x 5000 ],
		axes => { warmth => 1, directness => 1, humor => 1, formality => 1, verbosity => 1, initiative => 1 },
	});
	local *subs::setting_grabber = sub { return $huge };
	my $block = subs::the_jawn_block('guide', { relation => 'principal' });
	cmp_ok(length($block), '<=', 1400, 'a huge settings override still caps at 1400');
	like($block, qr/You are speaking with your principal/,
		'the relation line survives the hard cap');
}

# A valid override changes only the keys it names; the rest stay default.
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json({ name => 'Jawn Two', axes => { warmth => 0.1 } });
	};
	my $persona = subs::the_jawn_persona({});
	is($persona->{'name'}, 'Jawn Two', 'a valid override retunes the name');
	is($persona->{'axes'}{'warmth'}, 0.1, 'a named axis takes the override');
	is($persona->{'axes'}{'directness'}, 0.7, 'an absent axis keeps its default');
}

# A bad override must never blank the character or die.
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return '{this is not json' };
	is(subs::the_jawn_persona({})->{'name'}, 'Jawn', 'a bad override falls back to the default');
}

# ------------------------------------------------- the action-prompt contract
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return '' };
	my $prompt = help::actions_prompt(undef, 0, '');
	my $contract = index($prompt, 'EXACTLY ONE JSON');
	my $persona  = index($prompt, 'CHARACTER - you are Jawn');
	ok($contract >= 0, 'the action prompt carries the EXACTLY ONE JSON contract');
	ok($persona >= 0, 'the action prompt carries the House persona');
	# The relation may change the persona tail, never the action rules before it.
	my $p1 = help::actions_prompt(undef, 0, '', undef, 'guide', '', 'principal');
	my $p2 = help::actions_prompt(undef, 0, '', undef, 'guide', '', 'unknown');
	my $cut = sub {
		my $x = shift;
		my $i = index($x, 'CHARACTER - you are');
		return $i >= 0 ? substr($x, 0, $i) : $x;
	};
	is($cut->($p1), $cut->($p2), 'the relation changes only the persona tail, never the action rules');
	ok($contract < $persona, 'the persona lands after the action contract and rules');
}

# The charter floor: a persona change (name, axes, charter) may not move the
# action rules or the contract before it, so "personality changes how it speaks,
# never what it may do" is measured, not just promised.
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return '' };
	my $base = help::actions_prompt(undef, 0, '', undef, 'guide', '', 'principal');
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json({
			name => 'Other',
			charter => [ 'Never do the thing.' ],
			axes => { warmth => 0.1, directness => 1, humor => 1, formality => 0, verbosity => 1, initiative => 1 },
		});
	};
	my $tuned = help::actions_prompt(undef, 0, '', undef, 'guide', '', 'principal');
	my $cut_at = sub {
		my $x = shift;
		my $i = index($x, 'CHARACTER - you are');
		return $i >= 0 ? substr($x, 0, $i) : $x;
	};
	is($cut_at->($base), $cut_at->($tuned), 'a persona change never moves the action rules');
	like($tuned, qr/CHARACTER - you are Other/, 'the tuned character is the one in the block');
	like($tuned, qr/Never do the thing/, 'the tuned charter reaches the block');
}

# --------------------------------------------- expressed affect on the prose seams

# The mood words must ride after the persona block on both prose seams, so the
# block itself stays deterministic and the tint is a separate line. An
# unreadable mood adds nothing.
my $help_src = read_file("$root/perl/help.pl");
my ($actions_tail) = $help_src =~ /(the_jawn_block\(\$surface.*?return \$prompt;)/s;
ok(defined $actions_tail, 'the action prompt tail was found');
my $action_block = index($actions_tail // '', 'the_jawn_block');
my $action_words = index($actions_tail // '', 'the_jawn_mood_words');
ok($action_words >= 0, 'the action prompt appends the mood words');
ok($action_block >= 0 && $action_words > $action_block,
	'the action mood words land after the persona block');

my $controller_src = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my ($answer_tail) = $controller_src =~ /(the_jawn_block\('guide'.*?guide_turn_lessons)/s;
ok(defined $answer_tail, 'the plain-answer tail was found');
my $answer_block = index($answer_tail // '', 'the_jawn_block');
my $answer_words = index($answer_tail // '', 'the_jawn_mood_words');
ok($answer_words >= 0, 'the plain-answer prompt appends the mood words');
ok($answer_block >= 0 && $answer_words > $answer_block,
	'the plain-answer mood words land after the persona block');
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return '' };
	local *subs::the_jawn_mood_words = sub { return '' };
	my $prompt = help::actions_prompt(undef, 0, '');
	unlike($prompt, qr/Delivery - your mood/, 'an empty mood line is not appended');
}

done_testing();
