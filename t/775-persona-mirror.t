# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Loader.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm perl/help/topics_apps.pl
# covers:    The mirror. People pick up the affect of those around them, so the
#            persona reads the person's own week and reflects it in delivery:
#            a low week turns gentler and briefer, a bright one warmer and
#            lighter. Valence comes from the logged feelings (three rows at
#            least); a low week also accepts the voice's flat hint. A short memo
#            keeps a burst to one read. Only the principal gets the note, and it
#            never claims the person's feeling or changes what the persona may
#            do. The note rides after the persona block on both prose seams.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Domain/TheJawn.pm";

# ---------------------------------------------------------------- the pure read

my $mean = subs::_feel_mean_polarity([
	{ polarity => 30 }, { polarity => 35 }, { polarity => 38 },
]);
is($mean->{'n'}, 3, 'the mean counts the rows');
cmp_ok($mean->{'mean'}, '>', 33, 'the mean averages the polarity');
cmp_ok($mean->{'mean'}, '<', 35, 'the mean averages the polarity');
is(subs::_feel_mean_polarity([])->{'mean'}, 50, 'an empty read is neutral');
is(subs::_feel_mean_polarity([ { polarity => 'x' }, {} ])->{'n'}, 0, 'a bad row is skipped');

my $low2 = subs::_health_person_reading_from({ n => 2, mean => 20 }, 0);
is($low2->{'low'}, 0, 'two rows is a moment, not a week');

my $low3 = subs::_health_person_reading_from({ n => 3, mean => 30 }, 0);
is($low3->{'low'}, 1, 'three low rows is a low week');
is($low3->{'high'}, 0, 'a low week is not also bright');

my $high3 = subs::_health_person_reading_from({ n => 3, mean => 65 }, 0);
is($high3->{'high'}, 1, 'three bright rows is a bright week');
is($high3->{'low'}, 0, 'a bright week is not also low');

my $flat = subs::_health_person_reading_from({ n => 3, mean => 50 }, 0);
is($flat->{'low'}, 0, 'a neutral week is not low');
is($flat->{'high'}, 0, 'a neutral week is not high');

my $hint = subs::_health_person_reading_from({ n => 0, mean => 50 }, 1);
is($hint->{'low'}, 1, 'a low voice hint is enough for low');

my $both = subs::_health_person_reading_from({ n => 3, mean => 65 }, 1);
is($both->{'low'}, 1, 'a flat voice wins over bright words');
is($both->{'high'}, 0, 'and the week is not also bright');

my $energy_low = subs::_health_person_reading_from({ n => 3, mean => 50 }, 0, 'low');
is($energy_low->{'energy'}, 'low', 'a low-energy direction rides the reading');
is($energy_low->{'low'}, 0, 'and does not by itself make the valence low');
my $energy_bad = subs::_health_person_reading_from({ n => 3, mean => 50 }, 0, 'sideways');
is($energy_bad->{'energy'}, '', 'an unknown energy direction is dropped');

# ---------------------------------------------------------------- the wrapper

my $now = 1_700_000_000_000;
my $low_rows = [
	{ measures => JSON::PP::encode_json([ { polarity => 30 } ]) },
	{ measures => JSON::PP::encode_json([ { polarity => 35 } ]) },
	{ measures => JSON::PP::encode_json([ { polarity => 38 } ]) },
];
my $high_rows = [
	{ measures => JSON::PP::encode_json([ { polarity => 64 } ]) },
	{ measures => JSON::PP::encode_json([ { polarity => 68 } ]) },
	{ measures => JSON::PP::encode_json([ { polarity => 70 } ]) },
];
{
	no warnings 'redefine';
	%subs::PERSON_READING_MEMO = ();
	local *subs::rightNow = sub { $now };
	local *subs::db_raw = sub { $low_rows };
	local *subs::health_prosody_summary = sub { { low => 0 } };
	is(subs::health_person_reading('jon', $now)->{'low'}, 1, 'three low feelings read low');
}
{
	no warnings 'redefine';
	%subs::PERSON_READING_MEMO = ();
	local *subs::rightNow = sub { $now };
	local *subs::db_raw = sub { $high_rows };
	local *subs::health_prosody_summary = sub { { low => 0 } };
	is(subs::health_person_reading('jon', $now)->{'high'}, 1, 'three bright feelings read bright');
}
{
	no warnings 'redefine';
	my $calls = 0;
	%subs::PERSON_READING_MEMO = ();
	local *subs::db_raw = sub { $calls++; return $low_rows };
	local *subs::health_prosody_summary = sub { { low => 0 } };
	subs::health_person_reading('jon', $now);
	subs::health_person_reading('jon', $now + 1000);
	is($calls, 1, 'the memo keeps a burst to one read');
}
{
	no warnings 'redefine';
	%subs::PERSON_READING_MEMO = ();
	local *subs::rightNow = sub { $now };
	local *subs::db_raw = sub { die "no database\n" };
	my $reading = subs::health_person_reading('jon', $now);
	is($reading->{'low'}, 0, 'a missing database is never low');
	is($reading->{'high'}, 0, 'a missing database is never bright');
}

# ---------------------------------------------------------------- voice energy (arousal)
{
	my $since = 2_700_000_000_000;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json([
			{ ts => $since + 10, rms => 0.30, person => 'jon' },
			{ ts => $since - 1000, rms => 0.20, person => 'jon' },
		]);
	};
	my $s = subs::health_prosody_summary($since, 'jon');
	is($s->{'energy'}, 'high', 'a louder recent week than the person\'s own baseline reads high energy');
	is($s->{'low'}, 0, 'a loud week is not the low-valence hint');
}
{
	my $since = 2_700_000_000_000;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json([
			{ ts => $since + 10, rms => 0.13, person => 'jon' },
			{ ts => $since - 1000, rms => 0.20, person => 'jon' },
		]);
	};
	my $s = subs::health_prosody_summary($since, 'jon');
	is($s->{'energy'}, 'low', 'a quieter recent week than the person\'s own baseline reads low energy');
	is($s->{'low'}, 0, 'a slightly quiet week is not yet the flat hint');
}

# ---------------------------------------------------------------- the mirror line

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 1, high => 0 } };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/gentle and brief/, 'a low week softens the delivery');
	like($line, qr/never what you may do/, 'the mirror never changes what the persona may do');
	unlike($line, qr/\byou (?:seem|are)\b/i, 'the low line never claims the person\'s feeling');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 0, high => 1 } };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/warmth and energy/, 'a bright week warms the delivery');
	like($line, qr/never comment on their mood/, 'the bright line never comments on the person');
	like($line, qr/never what you may do/, 'the bright line never changes what the persona may do');
	unlike($line, qr/\byou (?:seem|are)\b/i, 'the bright line never claims the person\'s feeling');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 0, high => 0 } };
	is(subs::the_jawn_mirror({ relation => 'principal' }), '', 'a neutral week mirrors nothing');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 1, high => 0 } };
	is(subs::the_jawn_mirror({ relation => 'guest' }), '', 'a guest gets no mirror');
	is(subs::the_jawn_mirror({ relation => 'household' }), '', 'a household member gets no mirror');
	is(subs::the_jawn_mirror({ relation => 'trusted' }), '', 'a peer gets no mirror');
	is(subs::the_jawn_mirror({ relation => 'enemy' }), '', 'an enemy gets no mirror');
}

# ---------------------------------------------------------------- the mirror energy and strength

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 0, high => 0, energy => 'low' } };
	local *subs::setting_grabber = sub { return undef };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/voice energy is low/, 'a low-energy week calms the delivery');
	like($line, qr/never what you may do/, 'the energy line never changes what the persona may do');
	unlike($line, qr/\byou (?:seem|are)\b/i, 'the energy line never claims the person\'s feeling');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 0, high => 0, energy => 'high' } };
	local *subs::setting_grabber = sub { return undef };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/livelier, brisker/, 'a high-energy week lifts the delivery');
	is(subs::the_jawn_mirror({ relation => 'guest' }), '', 'an energy reading still reaches only the principal');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 1, high => 0 } };
	local *subs::setting_grabber = sub { return '0' };
	is(subs::the_jawn_mirror({ relation => 'principal' }), '', 'a mirror strength of 0 turns it off');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 1, high => 0 } };
	local *subs::setting_grabber = sub { return '20' };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/a little low/, 'a light strength softens the note');
	unlike($line, qr/softer openings/, 'a light strength is not the stronger wording');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 1, high => 0 } };
	local *subs::setting_grabber = sub { return '80' };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/softer openings/, 'a strong strength uses the stronger wording');
}

{
	no warnings 'redefine';
	local *subs::health_person_reading = sub { { low => 1, high => 0 } };
	local *subs::setting_grabber = sub { return 'sideways' };
	my $line = subs::the_jawn_mirror({ relation => 'principal' });
	like($line, qr/gentle and brief/, 'an unreadable strength keeps the normal reading');
}

# ---------------------------------------------------------------- the wiring

my $help = read_file("$root/perl/help.pl");
my ($actions_tail) = $help =~ /(the_jawn_block\(\$surface.*?return \$prompt;)/s;
ok(defined $actions_tail, 'the action prompt tail was found');
like($actions_tail, qr/the_jawn_mirror/, 'the action prompt appends the mirror');
ok(index($actions_tail, 'the_jawn_mirror') > index($actions_tail, 'the_jawn_mood_words'),
	'the mirror comes after the mood words');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my ($answer_tail) = $controller =~ /(the_jawn_block\('guide'.*?guide_turn_lessons)/s;
ok(defined $answer_tail, 'the plain-answer tail was found');
like($answer_tail, qr/the_jawn_mirror/, 'the plain-answer prompt appends the mirror');

my $topic = read_file("$root/perl/help/topics_apps.pl");
like($topic, qr/gentler and briefer/, 'the Health topic explains the low direction');
like($topic, qr/warmer/, 'the Health topic explains the bright direction');

my $intel_controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($intel_controller, qr/op eq 'mirror_strength'/, 'the Guide panel saves the mirror strength');
like($intel_controller, qr/guide_mirror_strength =>/, 'and passes it to the page');
my $intel_template = read_file("$root/templates/apps/intelligence/guide.html.ep");
like($intel_template, qr/id="health_guide_mirror_strength"/, 'the Guide panel draws the slider');
my $guide_js = read_file("$root/public/js/manager/guide.js");
like($guide_js, qr/#health_guide_mirror_strength/, 'the script posts the slider');
like($guide_js, qr/op: 'mirror_strength'/, 'as the mirror_strength op');
like($topic, qr/Mood mirroring/, 'the Intelligence topic names the slider');
like($topic, qr/livelier, brisker/, 'the topic says the voice\'s energy mirrors too');

# ---------------------------------------------------------------- loader

unless (defined &subs::provides) { require JawnOS::Domain::Loader }
for my $sub (qw(the_jawn_mirror _the_jawn_mirror_strength health_person_reading _feel_mean_polarity _health_person_reading_from)) {
	ok(subs::provides($sub), "$sub is registered in the domain loader");
}

done_testing();
