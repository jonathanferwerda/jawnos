# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideHealth.pm
# covers:    the fast path for health questions: spoken and typed questions
#           about today's feelings and symptoms, a health status, recent
#           feelings listed or searched by words, one named symptom's
#           record and a period's history settle without the model in the
#           watch funnel, the Guide's deterministic rule and its learned
#           fast path. The parser declines feeling logging ("I feel ...")
#           and check-in answers (the Health window's own follow-up),
#           doctor/check-up shapes, sleep/rest shapes, measure shapes
#           (weight, height, steps, body profile), people, travel and
#           agenda shapes, and every log/edit/delete command. Locked
#           behaviour is pinned to the landed private-core contract
#           (GuidePrivate.pm): while the private lock is shut the parser
#           declines even plainly health-shaped questions - the spoken
#           shape then takes the tool's needs_fingerprint interrupt path
#           at the executor (30s episode), never data - and the tool itself
#           answers only the locked speech with needs_fingerprint set;
#           revealed, the same questions settle here with the ephemeral
#           marker, data only when revealed+ephemeral. Fixtures are a
#           temp DB only.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';

my ($fh, $dbfile) = tempfile('jawnos-healthfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table people (app text, name text, status text, uuid text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $DAY = 24 * 60 * 60 * 1000;
my $today_start = int($now / $DAY) * $DAY;

my $reachable = 1;
my $revealed  = 1;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };
local *subs::appointment_private_now = sub { return 0; };

my $feel_n = 0;
sub feel_row {
	my ($fields) = @_;
	$feel_n++;
	my $ts = $fields->{'at'};
	$db->query('insert into appointments (uuid, app, type, timestamp, notes, measures, data, pos, server_time) values (?,?,?,?,?,?,?,?,?)',
		'feel-' . $feel_n, $fields->{'app'}, 'start', $ts, $fields->{'notes'} // '',
		encode_json([{ intensity => "$fields->{'intensity'}", polarity => "$fields->{'polarity'}", ts => "$ts", uuid => 'm' . $feel_n }]),
		encode_json($fields->{'data'}), 'feel', $ts);
}
feel_row({ app => 'tired', at => $today_start + 9 * 3600 * 1000, intensity => 70, polarity => 30,
	notes => 'testing tired words',
	data => { feeling => 'tired', subtype => 'emotional', person => 'testing', source => 'voice' } });
feel_row({ app => 'headache', at => $today_start + 10 * 3600 * 1000, intensity => 55, polarity => 40,
	notes => 'testing headache words',
	data => { feeling => 'headache', kind => 'pain', zone => 'head', symptom => 'headache', subtype => 'physical', person => 'testing', source => 'voice' } });
feel_row({ app => 'calm', at => $today_start - $DAY + 10 * 3600 * 1000, intensity => 40, polarity => 65,
	notes => 'testing calm words',
	data => { feeling => 'calm', subtype => 'emotional', person => 'testing', source => 'voice' } });
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'experiences',
	encode_json([{ zone => 'head', kind => 'pain', severity => 0.6, ts => $today_start + 9 * 3600 * 1000, uuid => 'exp-testing-1', feeling => 'pain' }]),
	'health', $device, 'set-exp-1', $now);

# ------------------------------------------------------------ handled, spoken
my @health_questions = (
	[ 'How am I feeling today?', qr/^Today: today: headache/, 'today' ],
	[ 'How do I feel today?', qr/^Today: today: headache/, 'today' ],
	[ 'What did I feel today?', qr/^Today: today: headache/, 'today' ],
	[ 'What symptoms do I have today?', qr/^Today: today: headache/, 'today' ],
	[ 'Show my health status.', qr/^Health: 2 feelings today/, 'status' ],
	[ 'How is my health?', qr/^Health: 2 feelings today/, 'status' ],
	[ "What's my health summary?", qr/^Health: 2 feelings today/, 'status' ],
	[ 'How am I feeling?', qr/^Health: 2 feelings today/, 'status' ],
	[ 'List my recent feelings.', qr/^Feelings \(3\):/, 'feelings' ],
	[ 'Search my feelings for tired.', qr/^Feelings matching tired \(1\):/, 'feelings' ],
	[ 'Find feelings about calm.', qr/^Feelings matching calm \(1\):/, 'feelings' ],
	[ 'How has my headache been?', qr/^Headache:/, 'symptom' ],
	[ 'Tell me about my back pain.', qr/^No record of back pain/, 'symptom' ],
	[ 'How have my feelings been this week?', qr/^In the last 7 days: 3 feelings/, 'history' ],
);
foreach my $case (@health_questions) {
	my ($text, $expect, $mode) = @{$case};
	my $r = eval { &subs::voice_funnel_health_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'health', "health fast path handles: $text");
	is($r->{'mode'} // '', $mode, "in mode $mode: $text");
	is($r->{'ephemeral'} // 0, 1, "ephemeral while revealed: $text");
	like($r->{'speech'} // '', $expect, "health fast path answers: $text");
}

# ------------------------------------------------------------ params, parsed
{
	my $p = &subs::_voice_funnel_health_params('How am I feeling today?', {});
	is($p->{'mode'} // '', 'today', 'feeling today settles today mode');
	$p = &subs::_voice_funnel_health_params('Show my health status.', {});
	is($p->{'mode'} // '', 'status', 'a health status settles status mode');
	$p = &subs::_voice_funnel_health_params('Search my feelings for tired.', {});
	is($p->{'mode'} // '', 'feelings', 'a feelings search settles feelings mode');
	is($p->{'q'} // '', 'tired', 'for the searched words');
	$p = &subs::_voice_funnel_health_params('List my recent feelings.', {});
	is($p->{'mode'} // '', 'feelings', 'recent feelings settle feelings mode');
	ok(!exists $p->{'q'}, 'with no words named');
	$p = &subs::_voice_funnel_health_params('How has my headache been?', {});
	is($p->{'mode'} // '', 'symptom', 'one named symptom settles symptom mode');
	is($p->{'q'} // '', 'headache', 'for the named symptom');
	$p = &subs::_voice_funnel_health_params('How have my feelings been this week?', {});
	is($p->{'mode'} // '', 'history', 'this week settles history mode');
}

# ------------------------------------------------------------ declines
foreach my $text (
	# feeling logging stays with the Health window's own feel follow-up
	'I feel tired.',
	"I'm feeling anxious.",
	'I feel a headache coming on.',
	'Log my feeling as tired.',
	'Record a symptom for me.',
	'Please add a feeling.',
	# check-in answers stay in the Health window too
	'Still there.',
	'A little better.',
	"It's back.",
	# doctor and pillow casts keep their own spoken shapes
	'Show my doctor check-up.',
	'What did the doctor say?',
	'How did I sleep last night?',
	'Should I rest today?',
	'Do I need a nap?',
	# measure shapes keep the measure tool's spoken shapes
	'What is my weight?',
	'How tall am I?',
	'How many steps did I take?',
	'Show my body profile.',
	'What are my body measurements?',
	# people, travel and the agenda stay with their panels
	'Who is testing?',
	'Show my people roster.',
	'Whose birthday is next?',
	'Where did I go on my trip?',
	"What's on today?",
	'What is my next appointment?',
	'Show my calendar.',
	# every command declines: no health write is invented
	'Delete my tired feeling.',
	'Edit my symptom record.',
	'Remove the headache feeling.',
	'Update my feeling.',
	# other panels
	'What is the weather?',
	'Show my latest photos.',
	'What music is playing?',
	'Show my notes.',
	# no health shape at all
	'What is happening?',
	'How much space do I have?',
) {
	my $params = eval { &subs::_voice_funnel_health_params($text, { chip_id => $device }) };
	ok(!$params, "the health fast path declines: $text");
	my $r = eval { &subs::voice_funnel_health_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "the health answer declines: $text");
}

# ------------------------------------------------------------ seams with the neighbouring parsers
{
	my $p = eval { &subs::_voice_funnel_people_params('How am I feeling today?', {}) };
	ok(!$p, 'the people parser declines the feeling shape');
	$p = eval { &subs::_voice_funnel_health_params('Show my people roster.', { chip_id => $device }) };
	ok(!$p, 'the health parser declines the people shape');
	$p = eval { &subs::_voice_funnel_health_params('Who is testing?', { chip_id => $device }) };
	ok(!$p, 'the health parser declines the who-is shape');
	$p = eval { &subs::_voice_funnel_appointments_params('Show my health status.', {}) };
	ok(!$p, 'the appointments parser declines the health status shape');
	$p = eval { &subs::_voice_funnel_health_params('What is my next appointment?', { chip_id => $device }) };
	ok(!$p, 'the health parser declines the agenda shape');
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('How am I feeling today?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'health', 'the chain hands the feeling question to health');
}
{
	my $r = eval { &subs::voice_funnel_fast('Show my health status.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'health', 'the chain hands the status question to health');
}
{
	my $r = eval { &subs::voice_funnel_fast('Search my feelings for tired.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'health', 'the chain hands the feelings search to health');
}
foreach my $text (
	'I feel tired.',
	'Delete my tired feeling.',
	'What is my weight?',
	'How did I sleep last night?',
	'Show my doctor check-up.',
	"What's on today?",
) {
	my $r = eval { &subs::voice_funnel_fast($text, { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'health', "the chain leaves it alone: $text");
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How am I feeling today?' }) };
	is($rule->{'action'} // '', 'health_query', 'the Guide rule routes the feeling question');
	is($rule->{'params'}->{'mode'} // '', 'today', 'as today');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Show my health status.' }) };
	is($rule->{'action'} // '', 'health_query', 'the Guide rule routes the status question');
	is($rule->{'params'}->{'mode'} // '', 'status', 'as status');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Search my feelings for tired.' }) };
	is($rule->{'action'} // '', 'health_query', 'the Guide rule routes the search question');
	is($rule->{'params'}->{'q'} // '', 'tired', 'for the searched words');
}
foreach my $text (
	'I feel tired.',
	'Log my feeling as tired.',
	'Delete my tired feeling.',
	'Edit my symptom record.',
	'How did I sleep last night?',
	'Show my doctor check-up.',
	'What is my weight?',
	'Show my body profile.',
	'Update my feeling.',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'health_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path (extractor)
{
	my $p = eval { &subs::_guide_fast_params('health_query', 'How am I feeling today?', {}) };
	is($p->{'mode'} // '', 'today', 'the learned extractor settles the feeling question');
	$p = eval { &subs::_guide_fast_params('health_query', 'Delete my tired feeling.', {}) };
	ok(!$p, 'the learned extractor declines a command');
	$p = eval { &subs::_guide_fast_params('health_query', 'I feel tired.', {}) };
	ok(!$p, 'the learned extractor declines logging');
}
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-health-1', ?, 'act', 'how am i feeling today', 'Today: tired.', 'health_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-health-2', ?, 'act', 'show my health status', 'Health: 2 feelings today.', 'health_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How am I feeling today?' }) };
	is($fast->{'action'} // '', 'health_query', 'a labelled feeling turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'today', 'with the mode the extractor settled');
}

# ------------------------------------------------------------ locked: the fast path declines to the tool/model
foreach my $combo (
	[0, 0, 'unreachable and not revealed'],
	[1, 0, 'reachable but not revealed'],
	[0, 1, 'revealed but not reachable'],
) {
	my ($reach, $rev, $label) = @{$combo};
	$reachable = $reach;
	$revealed  = $rev;
	foreach my $text (
		'How am I feeling today?',
		'Show my health status.',
		'Search my feelings for tired.',
		'How has my headache been?',
		'List my recent feelings.',
	) {
		my $params = eval { &subs::_voice_funnel_health_params($text, { chip_id => $device }) };
		ok(!$params, "locked ($label) the parser declines: $text");
		my $r = eval { &subs::voice_funnel_health_answer($text, { chip_id => $device }) };
		ok(!$r || !$r->{'handled'}, "locked ($label) the answer declines: $text");
	}
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How am I feeling today?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'health_query', "locked ($label) the Guide rule leaves the feeling question to the tool/model");
	my $p = eval { &subs::_guide_fast_params('health_query', 'How am I feeling today?', {}) };
	ok(!$p, "locked ($label) the learned extractor declines too");
	my $direct = &subs::guide_health_answer({ mode => 'today' });
	like($direct->{'speech'} // '', qr/^Health is locked\. Unlock it with your fingerprint/, "locked ($label) the tool itself answers only the locked speech");
	is($direct->{'needs_fingerprint'} // 0, 1, "locked ($label) with the fingerprint marker");
	ok(!($direct->{'ephemeral'} // 0), "locked ($label) with no ephemeral data marker");
}
$reachable = 1;
$revealed  = 1;
{
	my $r = eval { &subs::voice_funnel_health_answer('How am I feeling today?', { chip_id => $device }) };
	ok($r && $r->{'handled'}, 'revealed again, the fast path handles the feeling question');
	is($r->{'ephemeral'} // 0, 1, 'and carries the ephemeral marker');
}

done_testing();
