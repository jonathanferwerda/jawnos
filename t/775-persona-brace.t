# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Loader.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm perl/help/topics_apps.pl
# covers:    The brace. The person's own week reads low when the voice's energy
#            sits below their baseline or their logged feelings average low over
#            at least three rows; a short memo keeps a burst to one read. The
#            persona turns gentler and briefer only for the principal, and the
#            line is a delivery note, never a claim about the person. The brace
#            rides after the persona block on both prose seams.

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

is(subs::_health_person_low_from({ n => 2, mean => 20 }, 0), 0, 'two rows is a moment, not a week');
is(subs::_health_person_low_from({ n => 3, mean => 30 }, 0), 1, 'three low rows is a low week');
is(subs::_health_person_low_from({ n => 3, mean => 60 }, 0), 0, 'three bright rows is not low');
is(subs::_health_person_low_from({ n => 0, mean => 50 }, 1), 1, 'a low voice hint is enough');

# ---------------------------------------------------------------- the wrapper

my $now = 1_700_000_000_000;
my $low_rows = [
	{ measures => JSON::PP::encode_json([ { polarity => 30 } ]) },
	{ measures => JSON::PP::encode_json([ { polarity => 35 } ]) },
	{ measures => JSON::PP::encode_json([ { polarity => 38 } ]) },
];
{
	no warnings 'redefine';
	%subs::PERSON_LOW_MEMO = ();
	local *subs::rightNow = sub { $now };
	local *subs::db_raw = sub { $low_rows };
	local *subs::health_prosody_summary = sub { { low => 0 } };
	is(subs::health_person_low('jon', $now), 1, 'three low feelings read low');
}

{
	no warnings 'redefine';
	my $calls = 0;
	%subs::PERSON_LOW_MEMO = ();
	local *subs::db_raw = sub { $calls++; return $low_rows };
	local *subs::health_prosody_summary = sub { { low => 0 } };
	subs::health_person_low('jon', $now);
	subs::health_person_low('jon', $now + 1000);
	is($calls, 1, 'the memo keeps a burst to one read');
}

{
	no warnings 'redefine';
	%subs::PERSON_LOW_MEMO = ();
	local *subs::rightNow = sub { $now };
	local *subs::db_raw = sub { die "no database\n" };
	ok(!subs::health_person_low('jon', $now), 'a missing database is never low');
}

# ---------------------------------------------------------------- the brace line

{
	no warnings 'redefine';
	local *subs::health_person_low = sub { 1 };
	my $line = subs::the_jawn_brace({ relation => 'principal' });
	like($line, qr/gentle and brief/, 'the principal gets the brace');
	like($line, qr/never what you may do/, 'the brace never changes what the persona may do');
	unlike($line, qr/\byou (?:seem|are)\b/i, 'the brace never claims the person\'s feeling');
	is(subs::the_jawn_brace({ relation => 'guest' }), '', 'a guest gets no brace');
	is(subs::the_jawn_brace({ relation => 'household' }), '', 'a household member gets no brace');
	is(subs::the_jawn_brace({ relation => 'trusted' }), '', 'a peer gets no brace');
	is(subs::the_jawn_brace({ relation => 'enemy' }), '', 'an enemy gets no brace');
}

{
	no warnings 'redefine';
	local *subs::health_person_low = sub { 0 };
	is(subs::the_jawn_brace({ relation => 'principal' }), '', 'a normal week gets no brace');
}

# ---------------------------------------------------------------- the wiring

my $help = read_file("$root/perl/help.pl");
my ($actions_tail) = $help =~ /(the_jawn_block\(\$surface.*?return \$prompt;)/s;
ok(defined $actions_tail, 'the action prompt tail was found');
like($actions_tail, qr/the_jawn_brace/, 'the action prompt appends the brace');
ok(index($actions_tail, 'the_jawn_brace') > index($actions_tail, 'the_jawn_mood_words'),
	'the brace comes after the mood words');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my ($answer_tail) = $controller =~ /(the_jawn_block\('guide'.*?guide_turn_lessons)/s;
ok(defined $answer_tail, 'the plain-answer tail was found');
like($answer_tail, qr/the_jawn_brace/, 'the plain-answer prompt appends the brace');

my $topic = read_file("$root/perl/help/topics_apps.pl");
like($topic, qr/delivery turns gentler/, 'the Health topic explains the brace');

# ---------------------------------------------------------------- loader

unless (defined &subs::provides) { require JawnOS::Domain::Loader }
for my $sub (qw(the_jawn_brace health_person_low _feel_mean_polarity _health_person_low_from)) {
	ok(subs::provides($sub), "$sub is registered in the domain loader");
}

done_testing();
