# tests-for: lib/JawnOS/Domain/GuideHealth.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Health answers as the Health app shows them: a status line
#           (today's feelings, current symptoms, recurring patterns, rest),
#           today's feelings and symptoms, recent feelings listed or searched
#           by words, one symptom's record, a period's history counts with
#           recurring patterns, the rest suggestion, the recorded body
#           profile fields and counts. Health is fingerprint-gated: with the
#           private lock shut (unreachable, or not revealed) every mode
#           returns only the locked speech with needs_fingerprint set and
#           reads no feeling, symptom or profile source at all (counting
#           stubs prove it); revealed, the same modes answer with ephemeral
#           set for the private core (GuidePrivate.pm, landed v0.1.5783:
#           health_query is registered in %PRIVATE_VERB, so a locked spoken
#           shape takes the needs_fingerprint interrupt path at the executor
#           and data answers only when revealed+ephemeral). The controller
#           passes both markers through to the JSON exactly as the folders
#           controller (action_37746) does post-core, and requires no panel
#           unlock token of its own. No health write is staged by this
#           tool: the health app_actions are search (read) and feel (the
#           logging write that stays with the Health window), log/edit/delete
#           shapes are refused, and no write helper is called. Fixtures are
#           a temp DB with sanctioned fixture identities only; the live
#           house DB is never read.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-healthq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table people (app text, name text, status text, uuid text)');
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

my $now = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };
my $DAY = 24 * 60 * 60 * 1000;
my $today_start = int($now / $DAY) * $DAY;

my $device = &subs::device_setter();
my $set_n = 0;
sub setting {
	my ($app, $setting_name, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting_name, $value, $app, $device, 'set-' . $set_n, $now);
}
setting('misc', 'clock_timezone', 'UTC');

# ------------------------------------------------------------ the private gate, toggled per block
my $reachable = 1;
my $revealed  = 1;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };
local *subs::appointment_private_now = sub {
	my ($row) = @_;
	return (ref $row eq 'HASH' && ($row->{'app'} // '') eq 'testing_secret') ? 1 : 0;
};

# ------------------------------------------------------------ fixture feelings (pos=feel rows)
my $feel_n = 0;
sub feel_row {
	my ($fields) = @_;
	$feel_n++;
	my $ts = $fields->{'at'};
	$db->query('insert into appointments (uuid, app, type, timestamp, notes, measures, data, pos, server_time) values (?,?,?,?,?,?,?,?,?)',
		'feel-' . $feel_n,
		$fields->{'app'},
		'start',
		$ts,
		$fields->{'notes'} // '',
		encode_json([{ intensity => "$fields->{'intensity'}", polarity => "$fields->{'polarity'}", ts => "$ts", uuid => 'm' . $feel_n }]),
		encode_json($fields->{'data'}),
		'feel',
		$ts,
	);
}
# today (2026-11-07): the other person's tired is newest, then headache, tired, secret.
feel_row({ app => 'tired', at => $today_start + 11 * 3600 * 1000, intensity => 60, polarity => 35,
	notes => 'testing tired words',
	data => { feeling => 'tired', subtype => 'emotional', person => 'testings', source => 'voice' } });
feel_row({ app => 'headache', at => $today_start + 10 * 3600 * 1000, intensity => 55, polarity => 40,
	notes => 'testing headache words',
	data => { feeling => 'headache', kind => 'pain', zone => 'head', symptom => 'headache', subtype => 'physical', person => 'testing', source => 'voice' } });
feel_row({ app => 'tired', at => $today_start + 9 * 3600 * 1000, intensity => 70, polarity => 30,
	notes => 'testing tired words',
	data => { feeling => 'tired', subtype => 'emotional', person => 'testing', source => 'voice' } });
feel_row({ app => 'testing_secret', at => $today_start + 8 * 3600 * 1000, intensity => 80, polarity => 20,
	notes => 'unrevealed fixture words',
	data => { feeling => 'testing_secret_word', subtype => 'emotional', person => 'testing', source => 'voice' } });
feel_row({ app => 'calm', at => $today_start - $DAY + 10 * 3600 * 1000, intensity => 40, polarity => 65,
	notes => 'testing calm words',
	data => { feeling => 'calm', subtype => 'emotional', person => 'testing', source => 'voice' } });
feel_row({ app => 'tired', at => $today_start - 3 * $DAY + 10 * 3600 * 1000, intensity => 62, polarity => 38,
	notes => 'testing tired words',
	data => { feeling => 'tired', subtype => 'emotional', person => 'testing', source => 'voice' } });
feel_row({ app => 'anxious', at => $today_start - 10 * $DAY + 10 * 3600 * 1000, intensity => 65, polarity => 25,
	notes => 'testing anxious words',
	data => { feeling => 'anxious', subtype => 'emotional', person => 'testing', source => 'voice' } });

# ------------------------------------------------------------ fixture body-map experiences
setting('health', 'experiences', encode_json([
	{ zone => 'head', kind => 'pain', severity => 0.6, ts => $today_start + 9 * 3600 * 1000, uuid => 'exp-testing-1', feeling => 'pain' },
	{ zone => 'head', kind => 'pain', severity => 0.5, ts => $today_start - $DAY + 9 * 3600 * 1000, uuid => 'exp-testing-2', feeling => 'pain' },
	{ zone => 'head', kind => 'pain', severity => 0.7, ts => $today_start - 2 * $DAY + 9 * 3600 * 1000, uuid => 'exp-testing-3', feeling => 'pain' },
	{ zone => 'head', kind => 'headache', severity => 0.4, ts => $today_start - $DAY + 8 * 3600 * 1000, uuid => 'exp-testing-4', feeling => 'headache', historical => 1 },
]));

# ------------------------------------------------------------ fixture body profile (manual fields only)
setting('health', 'body', encode_json({
	values => { sex => 'female', age => 41, height_cm => 168, weight_kg => 62 },
	units => {},
}));

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads;
sub reads {
	my ($expect, $count, $make) = @_;
	for my $i (1 .. $count) {
		push @reads, [ 'read statement ' . (scalar @reads + 1) . '.', $make->($i), $expect ];
	}
}

# status / now: today's feelings, current symptoms, the recurring pattern
reads(qr/^Health: 4 feelings today \(tired, headache, testing secret word\); 3 current symptoms \(pain at the head, pain at the head, pain at the head\); 1 recurring pattern this week\.$/, 3, sub { return qa({}); });
reads(qr/^Health: 4 feelings today/, 2, sub { return qa({ mode => 'status' }); });
reads(qr/3 current symptoms/, 2, sub { return qa({ mode => 'summary' }); });
reads(qr/1 recurring pattern this week/, 2, sub { return qa({ mode => 'now' }); });
reads(qr/^Health: 4 feelings today/, 2, sub { return qa({ mode => 'overview' }); });
reads(qr/^Health: 4 feelings today/, 1, sub { return qa({ mode => ' STATUS ' }); });
# today
reads(qr/^Today: today: tired \(intensity 60\); today: headache at the head \(intensity 55\); today: tired \(intensity 70\); today: testing secret word \(intensity 80\)/, 3, sub { return qa({ mode => 'today' }); });
reads(qr/pain at the head/, 2, sub { return qa({ mode => 'today' }); });
reads(qr/^Today: today: tired/, 2, sub { return qa({ mode => 'day' }); });
# recent feelings, searched by words, narrowed by person
reads(qr/^Feelings \(7\): today: tired \(intensity 60\); today: headache at the head/, 3, sub { return qa({ mode => 'feelings' }); });
reads(qr/^Feelings \(7\): .*yesterday: calm \(intensity 40\)/, 2, sub { return qa({ mode => 'list' }); });
reads(qr/^Feelings \(7\): .*and 5 more\.$/, 1, sub { return qa({ mode => 'feelings', count => 2 }); });
reads(qr/^Feelings matching tired \(3\):/, 3, sub { return qa({ mode => 'search', q => 'tired' }); });
reads(qr/^Feelings matching headache pain \(1\): today: headache/, 2, sub { return qa({ mode => 'feelings', search => 'headache pain' }); });
reads(qr/^No feelings match zzznope\.$/, 3, sub { return qa({ mode => 'feelings', q => 'zzznope' }); });
reads(qr/^Feelings \(6\):/, 2, sub { return qa({ mode => 'feelings', person => 'testing' }); });
reads(qr/^Feelings \(1\): today: tired/, 2, sub { return qa({ mode => 'recent', person => 'testings' }); });
reads(qr/^Feelings matching calm \(1\): yesterday: calm/, 2, sub { return qa({ mode => 'feelings', q => 'calm' }); });
reads(qr/^Feelings matching testing tired \(3\):/, 2, sub { return qa({ mode => 'feelings', q => 'testing tired' }); });
# one symptom / kind / zone
reads(qr/^Headache: 1 symptom record; 1 feeling\. Latest: headache at the head; today: headache at the head \(intensity 55\)\./, 3, sub { return qa({ mode => 'symptom', symptom => 'headache' }); });
reads(qr/^Pain: 3 symptom records; 1 feeling\./, 3, sub { return qa({ mode => 'symptom', kind => 'pain' }); });
reads(qr/^Head: 4 symptom records; 1 feeling\./, 2, sub { return qa({ mode => 'one', zone => 'head' }); });
reads(qr/^No record of zzznope in your health record\.$/, 2, sub { return qa({ mode => 'symptom', q => 'zzznope' }); });
reads(qr/^Name a symptom, a body part or a feeling\.$/, 2, sub { return qa({ mode => 'symptom' }); });
reads(qr/^Tired: 3 feelings\./, 1, sub { return qa({ mode => 'single', symptom => 'tired' }); });
reads(qr/^Pain: 3 symptom records/, 1, sub { return qa({ mode => 'symptom', symptom => ' Pain ' }); });
# history: period counts, top feelings, recurring patterns
reads(qr/^In the last 7 days: 6 feelings \(tired 3,/, 3, sub { return qa({ mode => 'history' }); });
reads(qr/4 symptom records/, 2, sub { return qa({ mode => 'week' }); });
reads(qr/recurring pain at the head three times in 72 hours/, 3, sub { return qa({ mode => 'history', period => 'this week' }); });
reads(qr/^In the last 1 day: 4 feelings/, 2, sub { return qa({ mode => 'history', period => 'today' }); });
reads(qr/^In the last 30 days: 7 feelings/, 2, sub { return qa({ mode => 'trend', days => 30 }); });
reads(qr/^In the last 14 days: 7 feelings/, 2, sub { return qa({ mode => 'history', period => '2 weeks' }); });
reads(qr/^In the last 7 days: 6 feelings/, 1, sub { return qa({ mode => 'history', period => '7 days' }); });
# rest: nothing suggested in this fixture week (the positive read is below)
reads(qr/^No rest is suggested for this week in your health record\.$/, 3, sub { return qa({ mode => 'rest' }); });
reads(qr/^No rest is suggested/, 1, sub { return qa({ mode => 'suggest_rest' }); });
# profile: only fields actually recorded, never the panel defaults
reads(qr/^Body profile: sex female; age 41; height 168 cm; weight 62 kg\.$/, 3, sub { return qa({ mode => 'profile' }); });
reads(qr/^Body profile: sex female/, 2, sub { return qa({ mode => 'body' }); });
reads(qr/^Body profile: sex female; age 41; height 168 cm; weight 62 kg\.$/, 1, sub { return qa({ mode => 'measures' }); });
# counts
reads(qr/^7 feelings in the last 90 days \(4 today\); 3 current symptoms on your record; 1 recurring pattern this week\.$/, 3, sub { return qa({ mode => 'counts' }); });
reads(qr/^6 feelings in the last 7 days \(4 today\)/, 2, sub { return qa({ mode => 'count', days => 7 }); });
reads(qr/^4 feelings in the last 1 day \(4 today\)/, 1, sub { return qa({ mode => 'counts', period => 'today' }); });
# more shapes: aliases, case and clamps settle the same way
reads(qr/^Feelings \(7\): today: tired/, 2, sub { return qa({ mode => 'feelings', count => 99 }); });
reads(qr/matching Tired \(3\)/, 1, sub { return qa({ mode => 'feelings', q => 'Tired' }); });
reads(qr/^No feelings are recorded\.$/, 2, sub { return qa({ mode => 'feelings', person => 'zzznope' }); });
reads(qr/^Feelings matching anxious \(1\): 2026-10-28: anxious/, 2, sub { return qa({ mode => 'find', q => 'anxious' }); });
reads(qr/^Calm: 1 feeling\. Latest: yesterday: calm \(intensity 40\)\./, 2, sub { return qa({ mode => 'symptom', symptom => 'calm' }); });
reads(qr/^Testing Secret Word: 1 feeling\./, 1, sub { return qa({ mode => 'symptom', symptom => 'testing_secret_word' }); });
reads(qr/^Head: 4 symptom records/, 1, sub { return qa({ mode => 'symptom', zone => 'HEAD' }); });
reads(qr/^In the last 1 day: 4 feelings \(tired 2,/, 1, sub { return qa({ mode => 'history', days => 1 }); });
reads(qr/^In the last 7 days: 6 feelings/, 1, sub { return qa({ mode => 'history', period => 'last week' }); });
reads(qr/^6 feelings in the last 7 days/, 1, sub { return qa({ mode => 'counts', period => 'this week' }); });
reads(qr/^7 feelings in the last 90 days/, 1, sub { return qa({ mode => 'counts', days => 999 }); });
reads(qr/^Body profile: sex female/, 1, sub { return qa({ mode => 'body_profile' }); });
reads(qr/^No rest is suggested/, 1, sub { return qa({ mode => 'sleep_rest' }); });
# edges
reads(qr/could not read that health question/, 2, sub { return qa({ mode => 'teleport' }); });

foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_health_answer($args);
	my $expect_refused = ($expect =~ /could not read that health/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
	ok($r && ($r->{'ephemeral'} // 0) == ($expect_refused ? 0 : 1), "$question (ephemeral marker exactly as revealed)");
}

# the private fixture row is present only because the grant is open, and the
# revealed answer that carries it is ephemeral
{
	my $r = &subs::guide_health_answer(qa({ mode => 'feelings', q => 'secret' }));
	like($r->{'speech'} // '', qr/testing secret word/, 'revealed, the private fixture feeling is read');
	is($r->{'ephemeral'} // 0, 1, 'and that answer is marked ephemeral');
}

# rest suggested: the derivation's own fact, stubbed at its seam
my $extra_statements = 0;
{
	local *subs::health_logic_derive = sub {
		return { ok => 1, flat => [], recur => [], recur_symptom => [],
			suggest_rest => [[ 'suggest_rest', 'testing', '2026-11-08' ]] };
	};
	my $r = &subs::guide_health_answer(qa({ mode => 'rest' }));
	like($r->{'speech'} // '', qr/^Rest is suggested on 2026-11-08\.$/, 'a suggested rest day is named');
	$extra_statements++;
	$r = &subs::guide_health_answer(qa({ mode => 'status' }));
	like($r->{'speech'} // '', qr/rest suggested on 2026-11-08/, 'and the status line carries it');
	$extra_statements++;
}

# profile fallback: with no manual body fields deleted above is not possible
# here without disturbing the reads, so the Me measures shape is exercised
# after deleting the manual row, last among the profile reads
{
	$db->query("delete from settings where app = 'health' and setting = 'body'");
	setting('testing', 'app_measures', encode_json({
		height => { value => 172, unit => 'cm' },
		weight => { value => 70, unit => 'kg' },
	}));
	local *subs::voice_funnel_self_app = sub { 'testing' };
	my $r = &subs::guide_health_answer(qa({ mode => 'profile' }));
	like($r->{'speech'} // '', qr/^Body profile: height 172 cm; weight 70 kg\.$/, 'with no manual fields, the Me measures are the profile');
	$extra_statements++;
	$db->query("delete from settings where app = 'testing' and setting = 'app_measures'");
	$r = &subs::guide_health_answer(qa({ mode => 'profile' }));
	like($r->{'speech'} // '', qr/^No body profile is recorded\.$/, 'with neither source, no profile is invented');
	$extra_statements++;
}

# ------------------------------------------------------------ locked: the same modes, no source read at all
my @locked_modes = (
	qa({ mode => 'status' }),
	qa({ mode => 'today' }),
	qa({ mode => 'feelings' }),
	qa({ mode => 'feelings', q => 'tired' }),
	qa({ mode => 'symptom', symptom => 'pain' }),
	qa({ mode => 'history' }),
	qa({ mode => 'rest' }),
	qa({ mode => 'profile' }),
	qa({ mode => 'counts' }),
	qa({ mode => 'teleport' }),
);
my $source_calls = 0;
{
	# Counting stubs at every health source seam: if the locked answer read
	# any fixture row, a counter would move (db_raw would also die loudly).
	local *subs::_feel_experiences = sub { $source_calls++; return []; };
	local *subs::health_logic_derive = sub { $source_calls++; return { ok => 1 }; };
	local *subs::db_raw = sub { $source_calls++; die "fixture rows must not be read while locked\n"; };
	local *subs::setting_grabber = sub { $source_calls++; return '{}'; };
	local *subs::voice_funnel_self_app = sub { $source_calls++; return 'testing'; };
	foreach my $combo (
		[0, 0, 'unreachable and not revealed'],
		[1, 0, 'reachable but not revealed'],
		[0, 1, 'revealed but not reachable'],
	) {
		my ($reach, $rev, $label) = @{$combo};
		$reachable = $reach;
		$revealed  = $rev;
		foreach my $args (@locked_modes) {
			my $mode = $args->{'mode'} || '(status)';
			my $r = &subs::guide_health_answer($args);
			ok($r && $r->{'ok'}, "locked ($label) still answers ok for mode $mode");
			is($r->{'needs_fingerprint'} // 0, 1, "locked ($label) asks for the fingerprint for mode $mode");
			ok(!($r->{'ephemeral'} // 0), "locked ($label) carries no ephemeral data marker for mode $mode");
			like($r->{'speech'} // '', qr/^Health is locked\. Unlock it with your fingerprint first/, "locked ($label) names the fingerprint unlock for mode $mode");
			unlike($r->{'speech'} // '', qr/tired|headache|testing secret|pain at the head|168|Body profile|recurring/, "locked ($label) leaks no feeling, symptom or profile data for mode $mode");
		}
	}
	is($source_calls, 0, 'no health source was read at all while locked');
}
$reachable = 1;
$revealed  = 1;
{
	my $r = &subs::guide_health_answer(qa({ mode => 'today' }));
	like($r->{'speech'} // '', qr/^Today: today: tired/, 'revealed again, today answers with its data');
	is($r->{'ephemeral'} // 0, 1, 'and carries the ephemeral marker');
}

# ------------------------------------------------------------ commands: no health write is invented or called
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}
{
	require './perl/gb/09_voice_actions_house.pl';
	my @health_actions = grep { ($_->{'app'} // '') eq 'health' } @gb::app_actions;
	is(scalar @health_actions, 3, 'exactly three health app actions are declared (search, feel and the Health Connect read)');
	my %by_do = map { ($_->{'do'} // '') => $_ } @health_actions;
	ok($by_do{'search'}, 'the staged health search action is declared');
	is($by_do{'search'}->{'kind'} // '', 'read', 'the search action is a read');
	ok(!length($by_do{'search'}->{'confirm'} // ''), 'the search action stages no write confirmation');
	command('staged read search');
	ok($by_do{'feel'}, 'the staged health feel action is declared');
	is($by_do{'feel'}->{'kind'} // '', 'write', 'the feel action is the logging write, owned by the Health window follow-up');
	command('staged write feel (stays in the Health window)');
	# The Health Connect read is the phone bridge's own capability, declared as a
	# read row so the Guide can ask it; it invents no write for this tool.
	ok($by_do{'health_connect'}, 'the Health Connect read action is declared');
	is($by_do{'health_connect'}->{'kind'} // '', 'read', 'the Health Connect action is a read');
	ok(!length($by_do{'health_connect'}->{'confirm'} // ''), 'the Health Connect action stages no write confirmation');
	command('staged read health_connect');
	foreach my $do (qw(log edit delete remove update checkin)) {
		ok(!$by_do{$do}, "no staged health $do action exists to invent a write from");
		command("no write action $do");
	}
}
{
	my $writes = 0;
	local *subs::setting_setter = sub { $writes++; return 1; };
	my $before = $db->query('select count(*) as n from appointments')->hash->{n};
	my $exp_before = $db->query("select value from settings where app = 'health' and setting = 'experiences'")->hash->{value};
	for my $mode (qw(log edit delete remove update create checkin)) {
		my $r = &subs::guide_health_answer(qa({ mode => $mode, q => 'tired', symptom => 'pain' }));
		ok($r && !$r->{'ok'}, "the read tool refuses the command mode $mode");
		command("decline mode $mode");
	}
	# and the ordinary reads write nothing either
	for my $mode (qw(status today feelings symptom history rest profile counts)) {
		my $r = &subs::guide_health_answer(qa({ mode => $mode, symptom => 'pain', q => 'tired' }));
		ok($r && $r->{'ok'}, "the read tool answers mode $mode without writing");
	}
	is($writes, 0, 'no setting write helper was called by any read or command shape');
	my $after = $db->query('select count(*) as n from appointments')->hash->{n};
	is($after, $before, 'the fixture appointments are unchanged after the command shapes');
	my $exp_after = $db->query("select value from settings where app = 'health' and setting = 'experiences'")->hash->{value};
	is($exp_after, $exp_before, 'the fixture experiences setting is unchanged');
	command('fixture DB unchanged');
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'health_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds health_query');
like($tool->{'desc'} // '', qr/fingerprint-gated/, 'its words name the fingerprint gate');
like($tool->{'desc'} // '', qr/Logging a feeling \("I feel \.\.\."\) and check-in answers stay with the Health window/, 'its words name the logging boundary');
like($tool->{'desc'} // '', qr/this tool never writes/, 'its words say it never writes');
like($tool->{'desc'} // '', qr/Sleep readings, weight and height stay with the measure tool/, 'its words name the measure boundary');
like($tool->{'desc'} // '', qr/the doctor and rest casts stay theirs/, 'its words name the cast boundary');
like($tool->{'desc'} // '', qr/people stay people_query/, 'its words name the people boundary');
like($tool->{'desc'} // '', qr/travel stays travel_query/, 'its words name the travel boundary');
like($tool->{'desc'} // '', qr/appointment agenda stays appointments_query/, 'its words name the agenda boundary');
ok($tool && ($tool->{'args'} // {})->{'symptom'}, 'it takes a symptom');
ok($tool && ($tool->{'args'} // {})->{'person'}, 'it takes a person');
my ($fallback) = grep { ($_->{'name'} // '') eq 'health_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('health_query') }, 'records', 'its voice group resolves to records');
ok(eval { &subs::guide_private_verb('health_query') }, 'health_query is registered as a private verb (GuidePrivate core)');
ok(eval { &subs::guide_private_verb('folders_query') }, 'folders_query stays a private verb alongside it');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/health_query'}, 'action_37748', 'the health route names its action');
ok(defined &main::Manager::action_37748, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/health_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'health_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/health_query => \{ path => '\/manager\/help\/health_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?health_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
{
	# Post-core seam (explicit): the controller no longer requires the
	# panel's media_unlock_open token - the private core's executor owns the
	# fingerprint interrupt, and the answer's own gate is the only door, as
	# with folders. A shut panel padlock therefore does not lock this route.
	local *Manager::media_unlock_open = sub { return 0 };
	my $c = $controller->('/manager/help/health_query');
	$c->req->url->query({ mode => 'status', timestamp => $now });
	&main::Manager::action_37748($c);
	my $body = $c->res->json;
	# the manual body row was deleted by the profile-fallback block above;
	# status does not read it, so the speech is unaffected
	ok($body && $body->{'ok'}, 'the controller answers revealed, panel token or not (core gate is at the answer)');
	like($body->{'speech'} // '', qr/^Health: 4 feelings today/, 'with the status line');
	is($body->{'ephemeral'} // 0, 1, 'and passes the ephemeral marker through');
	ok(!($body->{'needs_fingerprint'} // 0), 'and no fingerprint marker while revealed');

	$revealed = 0;
	$c = $controller->('/manager/help/health_query');
	$c->req->url->query({ mode => 'status', timestamp => $now });
	&main::Manager::action_37748($c);
	$body = $c->res->json;
	ok($body && $body->{'ok'}, 'the controller still answers ok while the private lock is shut');
	is($body->{'needs_fingerprint'} // 0, 1, 'and passes the fingerprint marker through');
	ok(!($body->{'ephemeral'} // 0), 'and no ephemeral marker while locked');
	unlike($body->{'speech'} // '', qr/tired|headache/, 'and no health data through the route while locked');
	$revealed = 1;

	$c = $controller->('/manager/help/health_query');
	$c->req->url->query({ mode => 'teleport', timestamp => $now });
	&main::Manager::action_37748($c);
	$body = $c->res->json;
	ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');
}
{
	# locked at the answer: the controller passes needs_fingerprint through
	# (the executor interrupt keys off it), with no data and no ephemeral
	$revealed = 0;
	my $c = $controller->('/manager/help/health_query');
	$c->req->url->query({ mode => 'today', timestamp => $now });
	&main::Manager::action_37748($c);
	my $body = $c->res->json;
	ok($body && $body->{'ok'}, 'the controller answers ok with only the locked speech');
	is($body->{'needs_fingerprint'} // 0, 1, 'with the fingerprint marker for the core interrupt');
	ok(!($body->{'ephemeral'} // 0), 'and no ephemeral marker');
	like($body->{'speech'} // '', qr/^Health is locked\. Unlock it with your fingerprint/, 'the locked speech names the fingerprint');
	unlike($body->{'speech'} // '', qr/tired|headache/, 'and no health data through the route while locked');
	$revealed = 1;
}

diag('reads: ' . scalar(@reads) . ', extra reads: ' . $extra_statements . ', locked pairs: ' . (scalar(@locked_modes) * 3) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + $extra_statements + scalar(@locked_modes) * 3 + scalar(@commands)));
done_testing();
