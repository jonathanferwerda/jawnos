# tests-for: lib/JawnOS/Domain/HealthVocabulary.pm lib/JawnOS/Domain/Feel.pm lib/JawnOS/Controller/manager_health_app.pm public/js/manager/health.js templates/apps/health.html.ep public/js/manager/health_appointments.js perl/help/topics_apps.pl docs/affect-roadmap.md
# covers:    A feeling is filed at the moment its words name, not at the moment
#            the sentence was typed. The onset reader handles a clock time, a day
#            part, a day or weekday and a stated span; the duration reader keeps
#            "for 20 minutes"; the shared writer uses both on the appointment,
#            its measure and the body-map experience; the Health conversation
#            puts its input under the answers and can hide or clear itself; and a
#            front-only symptom turns the body to the front.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/HealthVocabulary.pm";
require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Controller/manager_health_app.pm";
require "$root/lib/JawnOS/Domain/Clock.pm";
local *subs::clock_zone_house = sub { return 'UTC' };

my $NOW = 1797110757000; # 2026-12-12 21:25:57 UTC
my $DAY = 24 * 60 * 60 * 1000;

sub onset { return subs::health_symptom_onset_moment($_[0], $NOW); }
sub lasting { return subs::health_symptom_duration($_[0]); }

# --- the moment the words name ----------------------------------------------
my $m = onset('feeling some digestive issues since this morning, had a sore stomach around 10am for 20 minutes.');
is(ref $m, 'HASH', 'the sentence names a moment');
is($m->{'at'}, ts(2026, 12, 12, 10, 0, 0), 'the clock time wins over the day part');
is($m->{'text'}, 'around 10am', 'and the words are kept');

is(onset('since this morning')->{'at'}, ts(2026, 12, 12, 8, 0, 0), 'this morning is eight');
is(onset('last night')->{'at'}, ts(2026, 12, 11, 22, 0, 0), 'last night is yesterday evening');
is(onset('yesterday')->{'at'}, ts(2026, 12, 11, 21, 25, 0), 'yesterday keeps the clock time');
is(onset('3 days ago')->{'at'}, $NOW - 3 * $DAY, 'a span with ago counts back');
is(onset('for 3 days')->{'at'}, $NOW - 3 * $DAY, 'a stated duration sets the start');
is(onset('since Monday')->{'at'}, ts(2026, 12, 7, 9, 0, 0), 'the most recent weekday');
is(onset('a few weeks')->{'at'}, $NOW - 21 * $DAY, 'a vague bucket still counts back');
is(onset('just now')->{'at'}, $NOW, 'just now is now');
is(onset('around 11pm')->{'at'}, ts(2026, 12, 11, 23, 0, 0), 'a clock time later today is the day before');
is(onset('today at 11pm')->{'at'}, $NOW, 'an explicit today cannot be the future');
is(onset('no time at all'), undef, 'a sentence with no time names none');

# A morning earlier than eight is already here, so it must not file ahead.
my $EARLY = ts(2026, 12, 12, 6, 0, 0);
my $early = subs::health_symptom_onset_moment('this morning', $EARLY);
is($early->{'at'}, $EARLY, 'this morning before eight is now');

# --- the length the words give ----------------------------------------------
is(lasting('for 20 minutes')->{'ms'}, 20 * 60 * 1000, 'for 20 minutes is a length');
is(lasting('lasted about two hours')->{'ms'}, 2 * 60 * 60 * 1000, 'a spelled out length is read');
is(lasting('for a few days')->{'ms'}, 3 * $DAY, 'a few days is three');
is(lasting('sore stomach around 10am'), undef, 'a bare clock time is not a length');

# --- the parse hangs the time on the observation ----------------------------
# The cleaner reads the worker's real now when no observation carries one, so
# pin it to the test's own moment: a bare "around 10am" is the most recent 10am,
# and without the pin this assertion would mean a different day each day it runs.
my $cleaned;
{
	local *subs::rightNow = sub { return $NOW };
	$cleaned = Manager::_health_feel_clean({ observations => [ {
		feeling => 'stomach_pain', subtype => 'physical', symptom => 'cramp',
		kind => 'pain', zone => 'stomach', intensity => 50, polarity => 20,
		quote => 'sore stomach around 10am for 20 minutes',
	} ] });
}
is(ref $cleaned, 'ARRAY', 'the parse is cleaned');
is($cleaned->[0]{'started_at'}, ts(2026, 12, 12, 10, 0, 0), 'the quote sets the observation moment');
is($cleaned->[0]{'duration_ms'}, 20 * 60 * 1000, 'the quote sets its length');

# --- the writer files it there ----------------------------------------------
{
	no warnings 'redefine';
	my @wrote;
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @wrote, $a; return { uuid => 'feel-onset' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::setting_grabber = sub { return '' };
	local *subs::rightNow = sub { return $NOW };
	local *subs::random_string_creator = sub { return 'r' x ($_[0] || 11) };
	local *subs::unformat_name = sub { my $s = lc($_[0] // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_+|_+$//g; return $s; };
	local *subs::health_person_app = sub { return '' };
	local *subs::health_subject = sub { return '' };
	local *subs::format_name = sub { my $s = lc($_[0] // ''); $s =~ s/_/ /g; $s =~ s/\b(\w)/\U$1/g; return $s; };

	my $r = subs::health_feel_write(undef, {
		feeling => 'stomach pain', subtype => 'physical', kind => 'pain', zone => 'stomach',
		source => 'self', state => 'historical',
		notes => 'had a sore stomach around 10am for 20 minutes',
	});
	ok($r->{'ok'}, 'the feeling writes');
	is($wrote[0]{'type'}, 'start', 'a stated feeling starts a session');
	is($wrote[0]{'timestamp'}, ts(2026, 12, 12, 10, 0, 0), 'the appointment sits at the named moment');
	ok(!defined $wrote[0]{'duration'}, 'the start is not given a length of its own');
	is($wrote[1]{'type'}, 'stop', 'a historical feeling is closed');
	is($wrote[1]{'uuid'}, 'feel-onset', 'the stop names the start');
	is($wrote[1]{'timestamp'}, ts(2026, 12, 12, 10, 20, 0), 'and stops at the end of the stated length');
	my $data = eval { decode_json($wrote[0]{'data'}) } || {};
	is($data->{'duration_text'}, 'for 20 minutes', 'the row keeps the words for the length');
	is($data->{'onset_text'}, 'around 10am', 'the row keeps the words for the moment');
	is($data->{'title'}, 'Stomach Pain', 'the row carries its own name');
	is($data->{'state'}, 'historical', 'the row says it is history');
	is($data->{'historical'}, 1, 'and carries the historical mark');
	my $measure = eval { decode_json($wrote[0]{'measures'}) } || [];
	is($measure->[0]{'ts'}, ts(2026, 12, 12, 10, 0, 0), 'the measure sits at the named moment');
	is($r->{'appointment'}{'timestamp'}, ts(2026, 12, 12, 10, 0, 0), 'the answer reports that moment');
	is($r->{'appointment'}{'type'}, 'stop', 'the answer says the session is closed');
	is($r->{'appointment'}{'duration'}, 20 * 60 * 1000, 'the answer reports the length');

	subs::health_feel_write(undef, {
		feeling => 'happy', subtype => 'emotional', source => 'self',
		notes => 'i have had a few good days',
	});
	is($wrote[2]{'timestamp'}, $NOW, 'an emotional feeling is not backdated by a vague span');
	is($wrote[2]{'type'}, 'start', 'a current feeling starts its session');
	ok(!defined $wrote[2]{'duration'}, 'and takes no episode length');
}

# A current physical feeling starts and stays open.
{
	no warnings 'redefine';
	my @wrote;
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @wrote, $a; return { uuid => 'feel-open' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::rightNow = sub { return $NOW };
	local *subs::random_string_creator = sub { return 'r' x ($_[0] || 11) };
	local *subs::health_person_app = sub { return '' };
	local *subs::health_subject = sub { return '' };
	local *subs::format_name = sub { return 'Sick' };
	my $r = subs::health_feel_write(undef, {
		feeling => 'digestive issues', subtype => 'physical', kind => 'sick', zone => 'abdomen',
		source => 'self', state => 'current', notes => 'digestive issues since this morning',
	});
	ok($r->{'ok'}, 'a current feeling writes');
	is(scalar @wrote, 1, 'a current feeling writes one start, with no stop');
	is($wrote[0]{'type'}, 'start', 'and it is a start');
	is($wrote[0]{'timestamp'}, ts(2026, 12, 12, 8, 0, 0), 'at this morning');
	is($r->{'appointment'}{'type'}, 'start', 'the answer says it is open');
	ok(!$r->{'appointment'}{'historical'}, 'and not historical');
}

# A moment given explicitly is not re-read and cannot sit ahead of now.
{
	no warnings 'redefine';
	my @wrote;
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @wrote, $a; return { uuid => 'feel-explicit' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::rightNow = sub { return $NOW };
	local *subs::random_string_creator = sub { return 'r' x ($_[0] || 11) };
	local *subs::health_person_app = sub { return '' };
	local *subs::health_subject = sub { return '' };
	local *subs::format_name = sub { return 'Feeling' };
	subs::health_feel_write(undef, {
		feeling => 'ache', source => 'self', started_at => ts(2026, 12, 10, 9, 0, 0),
		notes => 'a sore back', onset_text => 'Wednesday',
	});
	is($wrote[0]{'timestamp'}, ts(2026, 12, 10, 9, 0, 0), 'an explicit moment is kept');
}

# --- the conversation sits below its answers and can be hidden or cleared ----
my $template = read_file("$root/templates/apps/health.html.ep");
my $js = read_file("$root/public/js/manager/health.js");
my $appointments_js = read_file("$root/public/js/manager/health_appointments.js");
my $thread_at = index($template, 'id="health_feel_thread"');
my $input_at = index($template, 'id="health_feel_text"');
ok($thread_at >= 0 && $input_at >= 0 && $input_at < $thread_at, 'the prompt sits at the top, the doctor conversation under the figure');
like($template, qr/id="health_feel_hide"/, 'the page offers Hide conversation');
like($template, qr/id="health_feel_clear"/, 'the page offers Clear conversation');
like($js, qr/function healthEnsureViewForZone\b/, 'a new symptom turns the body to its side');
like($js, qr/function healthFeelFollowZones\b/, 'the recorded zone is followed after a write');
like($js, qr/function healthZoneViewSide\b/, 'a zone knows its side');
like($js, qr/st\.healthFeelHidden = true/, 'Clear folds the thread');
like($js, qr/#health_feel_clear/, 'Clear has its handler');
like($js, qr/data-privacy-answer="private"/, 'a new condition offers a private answer');
like($js, qr/function healthFeelPrivacySend\b/, 'and posts the chosen visibility with the description');
like($appointments_js, qr/function healthAppointmentDuration\b/, 'the appointment list shows the length');

# --- the help and the roadmap stay in step ----------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Hide conversation/, 'the help names Hide conversation');
like($help, qr/Clear conversation/, 'the help names Clear conversation');
like($help, qr/Should this stay private\?/, 'the help names the privacy question');
like($help, qr/Keep private/, 'and its answer');
like($help, qr/around 10am/, 'the help says when the time is read');
my $doc = read_file("$root/docs/affect-roadmap.md");
like($doc, qr/health_symptom_onset_moment/, 'the roadmap names the onset reader');
like($doc, qr/Hide\/Clear conversation|Hide conversation/, 'the roadmap names the conversation controls');

done_testing();
