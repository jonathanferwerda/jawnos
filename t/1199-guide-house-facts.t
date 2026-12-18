# tests-for: lib/JawnOS/Manager/Part26.pm lib/JawnOS/Manager/Part27.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_misc6.pm templates/handbook/today.html.ep public/js/manager/manager/08_handbook.js public/css/manager.css perl/help/topics_configure.pl perl/help/topics_people.pl
# covers:    phase 2 of the Guide learning from the journal and house records:
#            a venting entry counts as feeling only (no facts from a rant),
#            the deterministic adapters - appointments/durations,
#            budget/store aggregates, communication metadata (who, how often,
#            by which road, never a body), the agents' own turn ledgers, and
#            place matched to home plates - behind their own opt-in ticks, the
#            padlock/principal doors, and per-question relevance; and the Notes
#            app as the next free-text source through the same bounded shape.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter setting_deleter
	secret_seal secret_open secret_setting_read
	rightNow device_setter update_database db_query db_insert
	duration_sayer format_name price_formatter plate_anchor plate_distance_km
	ai_role_thinking_effective evaluation_model_call_role health_feel_write
);
require(root() . '/lib/JawnOS/Manager/Part26.pm');

ok(Manager->can('handbook_house_facts_appointments'), 'the appointments adapter is loaded from Part26');
ok(Manager->can('handbook_house_facts_money'), 'the budget/store adapter is loaded from Part26');
ok(Manager->can('handbook_house_facts_communication'), 'the communication adapter is loaded from Part26');
ok(Manager->can('handbook_house_facts_agents'), 'the agent-ledger adapter is loaded from Part26');
ok(Manager->can('handbook_house_facts_place'), 'the place adapter is loaded from Part26');

my $NOW = 1_800_000_000_000;
local $subs::device = 'house-facts-test';

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'house-facts-test' });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'handbook');
subs::db_query('delete from appointments');
subs::db_query('delete from warehouse');
subs::setting_setter({ app => 'mail', setting => 'help_assistant', value => 'test-model' });

my $DAY = 86_400_000;
my $evening = int($NOW / $DAY) * $DAY + 19 * 3600_000;
my $at = sub { my ($days_ago) = @_; return $evening - $days_ago * $DAY; };

sub seed_appointment {
	my ($app, $type, $ts, $duration) = @_;
	subs::db_insert('appointments', {
		app => $app, type => $type, timestamp => "$ts", duration => "$duration",
		uuid => "seed-$app-$ts-$duration", device => 'house-facts-test',
	});
}
seed_appointment('music',   'note',    $at->(1), 3600000);
seed_appointment('music',   'note',    $at->(2), 3600000);
seed_appointment('music',   'note',    $at->(3), 1800000);
seed_appointment('music',   'note',    $at->(5), 600000);
seed_appointment('music',   'note',    $at->(6), 600000);
seed_appointment('music',   'note',    $at->(7), 600000);
seed_appointment('music',   'note',    $at->(8), 600000);
seed_appointment('music',   'note',    $at->(9), 600000);
seed_appointment('video',   'note',    $at->(1), 7200000);
seed_appointment('video',   'note',    $at->(4), 7200000);
seed_appointment('journal', 'note',    $at->(1), 5000);
seed_appointment('weather', 'measure', $at->(1), 999999999);

subs::db_insert('appointments', {
	app => 'store', type => 'sale', timestamp => '' . $at->(2),
	data => encode_json({ numbers => { total => 42.50 }, register => { items => [ {}, {} ] } }),
	uuid => 'seed-sale-1', device => 'house-facts-test',
});
subs::db_insert('appointments', {
	app => 'store', type => 'sale', timestamp => '' . $at->(3),
	data => encode_json({ numbers => { total => 7.50 }, register => { items => [ {} ] } }),
	uuid => 'seed-sale-2', device => 'house-facts-test',
});

sub seed_money {
	my ($movement, $vendor, $total, $days_ago, $item) = @_;
	subs::db_insert('warehouse', {
		kind => 'money', type => 'transaction', movement => $movement,
		vendor => $vendor, total => "$total", item => $item || '',
		timestamp => '' . $at->($days_ago), uuid => "seed-money-$movement-$vendor-$total-$days_ago",
	});
}
seed_money('expense', 'testing market', -120.50, 2, 'groceries');
seed_money('expense', 'testing market', -30, 5, 'snacks');
seed_money('payment', 'landlord', -900, 6, 'rent');
seed_money('income', '', 2000, 4, 'pay');
seed_money('payable', 'testing market', -80, 1, 'bill not yet due');

subtest 'the appointments adapter totals durations, apps and daypart' => sub {
	local *subs::rightNow = sub { $NOW };
	my $lines = Manager::handbook_house_facts_appointments();
	my $text = join("\n", @{$lines});
	like($text, qr/across 10 sessions in 2 apps/, 'journal notes and measures stay out of the count');
	like($text, qr/Most time went to Video \(4\.0h\), Music \(3\.3h\)/, 'hours by app, biggest first');
	like($text, qr/Longest single session: Video/, 'the longest stint is named');
	like($text, qr/Most sessions start in the evening/, 'a clear daypart majority is stated');
};

subtest 'the budget adapter totals out, in, vendors and store sales' => sub {
	local *subs::rightNow = sub { $NOW };
	my $lines = Manager::handbook_house_facts_money();
	my $text = join("\n", @{$lines});
	like($text, qr/went out and .* came in across 4 money records/, 'outflow and income over the month, payables excluded');
	like($text, qr/Biggest outflows went to landlord/, 'the biggest outflow vendor leads');
	like($text, qr/testing market/, 'and the grocer follows');
	like($text, qr/Largest single outflow: landlord/, 'the largest single outflow is named');
	like($text, qr/Store sales in the last 30 days: 2 sales totalling .*50.* \(3 items\)/, 'till sales total with their item count');
};

subtest 'house lines reach the Guide only ticked-on, relevant, and current' => sub {
	local *subs::rightNow = sub { $NOW };
	subs::db_query('delete from settings where app = ?', 'handbook');

	is(Manager::handbook_journal_profile_block('how do I spend my time?', 1), '', 'appointments tick off: no time lines');
	is(Manager::handbook_journal_profile_block('how much did I spend?', 1), '', 'budget tick off: no money lines');

	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_appointments', value => 'on' });
	my $time = Manager::handbook_journal_profile_block('how do I usually spend my time?', 1);
	like($time, qr/HOUSE RECORDS/, 'appointments tick on: house lines arrive');
	like($time, qr/Video/, 'with the time totals');
	is(Manager::handbook_journal_profile_block('how much did I spend?', 1), '', 'but money stays gated by its own tick');

	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_money', value => 'on' });
	my $money = Manager::handbook_journal_profile_block('what did I spend this month?', 1);
	like($money, qr/Store sales/, 'budget tick on: money lines arrive, store included');
	like($money, qr/testing market/, 'with the outflow vendors');

	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_appointments', value => 'off' });
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_money', value => 'off' });
	is(Manager::handbook_journal_profile_block('how do I spend my time?', 1), '', 'unticking stops the read at once, cache notwithstanding');
};

subtest 'the communication adapter counts who, how often and by which road' => sub {
	local *subs::rightNow = sub { $NOW };
	# Seeded after the earlier subtests, so the time adapter's session count
	# above is untouched. The sealed notes stand for message bodies: the
	# adapter must never read them.
	my $seed_comm = sub {
		my ($app, $type, $subtype, $account, $ts, $duration, $data) = @_;
		subs::db_insert('appointments', {
			app => $app, type => $type, subtype => $subtype, account => $account,
			timestamp => "$ts", duration => "$duration",
			data => $data ? encode_json($data) : undef,
			notes => 'SEALED-SECRET-BODY',
			uuid => 'seed-comm-' . $app . '-' . $type . '-' . $ts,
			device => 'house-facts-test',
		});
	};
	$seed_comm->('email_test',   'email',  '',      '',           $at->(2),   2000,   undef);
	$seed_comm->('email_test',   'email',  '',      '',           $at->(6),   2000,   undef);
	$seed_comm->('email_tester', 'sms',    '',      '',           $at->(0.5), 5000,   undef);
	$seed_comm->('email_tester', 'sms',    '',      '',           $at->(3),   5000,   undef);
	$seed_comm->('email_tester', 'sms',    '',      '',           $at->(7),   5000,   undef);
	$seed_comm->('testing',      'stop',   'phone', '5199188319', $at->(1),   120000, { direction => 'incoming' });
	$seed_comm->('testing',      'stop',   'phone', '5199188319', $at->(5),   60000,  { direction => 'outgoing' });
	$seed_comm->('testing',      'cancel', 'phone', '5199188319', $at->(4),   0,      { direction => 'incoming' });
	$seed_comm->('testing',      'cancel', 'phone', '5199188319', $at->(2),   0,      { direction => 'incoming', blocked => 'yes' });
	$seed_comm->('testing',      'start',  'phone', '5199188319', $at->(0),   0,      { direction => 'incoming', live => 1 });

	my $lines = Manager::handbook_house_facts_communication();
	my $text = join("\n", @{$lines});
	like($text, qr/exchanged 2 emails with 1 person/, 'email is counted per person');
	like($text, qr/exchanged 3 texts with 1 person/, 'texts are counted per person');
	like($text, qr/made or took 3 calls \(2 answered, 1 missed, 3m talking\)/, 'calls split answered and missed, with talk time');
	like($text, qr/Most calls with Testing \(3\)/, 'the person is named from the contact app');
	like($text, qr/most recent contact was a text with Email Tester/, 'the latest contact names the road and the person');
	unlike($text, qr/SEALED-SECRET-BODY/, 'no message body is ever read');
	unlike($text, qr/made or took 4 calls/, 'a blocked call is not counted');

	subs::db_query('delete from settings where app = ?', 'handbook');
	is(Manager::handbook_journal_profile_block('who have I been talking to?', 1), '', 'communication tick off: no lines');
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_communication', value => 'on' });
	my $block = Manager::handbook_journal_profile_block('who have I been talking to?', 1);
	like($block, qr/Email Test/i, 'tick on: the lines reach a communication question');
	like($block, qr/Most calls with Testing/, 'with the call half too');
	is(Manager::handbook_journal_profile_block('what did I spend this month?', 1), '', 'a money question does not read communication');
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_communication', value => 'off' });
	is(Manager::handbook_journal_profile_block('who have I been talking to?', 1), '', 'unticking stops the read at once');
};

subtest 'the agent-ledger adapter reads the Guide and coding ledgers' => sub {
	local *subs::rightNow = sub { $NOW };
	my $seed_guide = sub {
		my ($surface, $outcome, $verdict, $action_ok, $model, $latency, $days_ago) = @_;
		subs::db_insert('guide_turn', {
			uuid => 'seed-guide-' . $surface . '-' . $outcome . '-' . $days_ago,
			timestamp => '' . $at->($days_ago), device => 'house-facts-test',
			surface => $surface, outcome => $outcome, verdict => $verdict,
			action_ok => $action_ok, model => $model, latency_ms => '' . $latency,
			question => 'SEED QUESTION', answer => 'SEED ANSWER',
		});
	};
	$seed_guide->('act',   'ran',    '1',  '1', 'test-model',  1200, 1);
	$seed_guide->('act',   'failed', '0',  '0', 'test-model',  2000, 2);
	$seed_guide->('act',   'staged', '',   '',  'test-model',  1500, 3);
	$seed_guide->('act',   '',       '',   '1', 'other-model', 1000, 4);
	$seed_guide->('voice', 'ran',    '',   '1', 'other-model', 1300, 5);
	# The evidence-only semantic shadow is not a turn the person had: it must not
	# change the Guide's own counts, surfaces, models, latency or ratings.
	subs::db_insert('guide_turn', {
		uuid => 'seed-shadow',
		timestamp => '' . $at->(1), device => 'house-facts-test',
		surface => 'act', path => 'semantic_shadow', outcome => 'ran',
		verdict => '1', action_ok => '1', model => 'test-model', latency_ms => '9',
		question => 'SHADOW QUESTION', answer => 'SHADOW ANSWER',
	});
	my $seed_turn = sub {
		my ($conversation, $role, $days_ago) = @_;
		subs::db_insert('agent_turn', {
			uuid => 'seed-coding-' . $conversation . '-' . $role . '-' . $days_ago,
			conversation_uuid => $conversation, kind => 'coding', name => 'terminal',
			role => $role, content => 'SEED CODE', created_at => '' . $at->($days_ago),
		});
	};
	$seed_turn->('coding-c1', 'user', 1);
	$seed_turn->('coding-c1', 'assistant', 1);
	$seed_turn->('coding-c2', 'user', 2);

	my $lines = Manager::handbook_house_facts_agents();
	my $text = join("\n", @{$lines});
	like($text, qr/answered 5 turns: 3 landed, 1 failed, 1 staged waiting/, 'turns and outcomes are counted');
	like($text, qr/Most on the Guide window \(4\), voice \(1\)/, 'the surfaces are named in plain words');
	like($text, qr/Most answers came from test-model \(3\)/, 'the newest model leads');
	like($text, qr/Average answer time 1s over 5 timed turns/, 'the average latency is stated');
	like($text, qr/Rated 2 turns: 1 liked, 1 disliked/, 'thumbs are split');
	like($text, qr/coding agent held 2 conversations with 3 turns, 2 of them from the person/, 'the coding ledger is counted');
	unlike($text, qr/SEED QUESTION|SEED ANSWER|SEED CODE/, 'no question, answer or turn content is read');

	subs::db_query('delete from settings where app = ?', 'handbook');
	is(Manager::handbook_journal_profile_block('what have you been doing?', 1), '', 'agent tick off: no lines');
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_agents', value => 'on' });
	my $block = Manager::handbook_journal_profile_block('what have you been doing?', 1);
	like($block, qr/the Guide window/, 'tick on: the ledger reaches an agent question');
	is(Manager::handbook_journal_profile_block('what did I spend this month?', 1), '', 'a money question does not read the agents');
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_agents', value => 'off' });
	is(Manager::handbook_journal_profile_block('what have you been doing?', 1), '', 'unticking stops the read at once');
};

subtest 'a venting entry is feeling evidence only, never identity facts' => sub {
	local *subs::rightNow = sub { $NOW };
	local *subs::ai_role_thinking_effective = sub { 0 };
	subs::db_query('delete from settings where app = ?', 'handbook');
	Manager::handbook_journal_profile_forget();

	local *subs::health_feel_write = sub { return { ok => 1 } };
	local *subs::evaluation_model_call_role = sub {
		return ('{"feeling":{"label":"furious","intensity":90,"polarity":10,"evidence":"everything is broken","venting":true},"facts":[{"kind":"value","text":"Hates mornings"}]}', undef);
	};
	my $r = Manager::handbook_journal_learn({}, 'Everything is broken and I hate mornings and everyone.', 'vent-1', $NOW - 3600_000);
	ok($r->{'ok'}, 'the venting entry is learned from');
	is($r->{'venting'}, 1, 'marked as venting');
	is($r->{'facts'}, 0, 'but no facts are taken from a rant');
	is($r->{'feeling'}, 'furious', 'the feeling itself is still recorded');
	my $profile = Manager::handbook_journal_profile_load();
	is($profile->{'feeling'}->{'venting'}, 1, 'venting rides on the stored feeling');
	is(scalar @{ $profile->{'facts'} }, 0, 'and the profile holds no rant facts');

	my $block = Manager::handbook_journal_profile_block('how am I feeling?', 1);
	like($block, qr/venting/, 'the Guide is told it was venting');
	like($block, qr/furious/, 'with the feeling named');
	is(Manager::handbook_journal_profile_block('tell me about me', 1), '', 'a who-they-are question gets nothing from a rant');

	local *subs::evaluation_model_call_role = sub {
		return ('{"feeling":{"label":"glad","intensity":60,"polarity":80,"evidence":"the deck held","venting":false},"facts":[{"kind":"project","text":"The deck is finished"}]}', undef);
	};
	my $r2 = Manager::handbook_journal_learn({}, 'The deck is finished and it held. I am glad.', 'glad-1', $NOW);
	is($r2->{'venting'}, 0, 'a glad entry is not venting');
	is($r2->{'facts'}, 1, 'and its durable fact is kept');
	like(Manager::handbook_journal_profile_block('tell me about me', 1), qr/The deck is finished/, 'for a who-they-are question');
};

subtest 'a note saved in the Notes app learns through the same shape' => sub {
	local *subs::rightNow = sub { $NOW };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::health_feel_write = sub { return { ok => 1 } };
	subs::db_query('delete from settings where app = ?', 'handbook');
	Manager::handbook_journal_profile_forget();
	my $system_seen = '';
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system) = @_;
		$system_seen = $system;
		return ('{"feeling":null,"facts":[{"kind":"preference","text":"Prefers the quiet trail"}]}', undef);
	};
	my $r = Manager::handbook_journal_learn({}, 'The quiet trail is the one I like best.', 'note-1', $NOW, 'note');
	ok($r->{'ok'}, 'the note is learned from');
	is($r->{'kind'}, 'note', 'marked as a note');
	like($system_seen, qr/private note/, 'the model is told it reads a note');
	unlike($system_seen, qr/journal entry/, 'not a journal entry');
	is($r->{'facts'}, 1, 'its durable fact is kept');
	like(Manager::handbook_journal_profile_block('tell me about me', 1), qr/quiet trail/, 'and reaches a who-they-are question');

	local *subs::evaluation_model_call_role = sub {
		return ('{"feeling":{"label":"furious","intensity":90,"polarity":10,"evidence":"","venting":true},"facts":[{"kind":"value","text":"Hates mondays"}]}', undef);
	};
	my $vent = Manager::handbook_journal_learn({}, 'Mondays are awful and I hate them.', 'note-2', $NOW, 'note');
	is($vent->{'venting'}, 1, 'a venting note is marked');
	is($vent->{'facts'}, 0, 'and learns no facts');
};

subtest 'the place adapter matches the person to the home plates' => sub {
	local *subs::rightNow = sub { $NOW };
	subs::db_query('delete from settings where app = ?', 'handbook');
	subs::db_query('delete from settings where app = ?', 'me');
	# This subtest owns the plate list: the sandbox is a copy of the live house,
	# and other apps' plates would otherwise fill the adapter's twelve-row cap.
	subs::db_query("delete from settings where setting = 'home_plate' and app <> 'me'");
	subs::db_query('delete from continent');
	subs::setting_setter({ app => 'me', setting => 'name', value => 'Home' });
	subs::setting_setter({ app => 'me', setting => 'home_plate', value => encode_json({
		kind => 'area',
		areas => [ { lat => '43.000000', lon => '-82.000000', radius_m => '200', shape => 'circle' } ],
	}) });
	my $seed_fix = sub {
		my ($lat, $lon, $days_ago) = @_;
		subs::db_insert('continent', {
			uuid => 'seed-fix-' . $lat . '-' . $lon . '-' . $days_ago,
			app => 'me', type => 'home_plate',
			latitude => $lat, longitude => $lon,
			timestamp => '' . $at->($days_ago),
		});
	};
	$seed_fix->('43.0001', '-82.0001', 1);
	$seed_fix->('43.0002', '-82.0002', 2);
	$seed_fix->('44.5000', '-83.5000', 3);
	$seed_fix->('42.0000', '-81.0000', 0.5);

	my $lines = Manager::handbook_house_facts_place();
	my $text = join("\n", @{$lines});
	like($text, qr/recorded 4 location fixes/, 'the fixes are counted');
	like($text, qr/Most were near Home \(2\)/, 'the plates name the fixes');
	like($text, qr/last fix was away from every home plate/, 'the newest fix is the far one');
	like($text, qr/Home plates: Home/, 'the plates are listed');

	subs::db_query('delete from settings where app = ?', 'handbook');
	is(Manager::handbook_journal_profile_block('where have I been?', 1), '', 'place tick off: no lines');
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_place', value => 'on' });
	my $block = Manager::handbook_journal_profile_block('where have I been?', 1);
	like($block, qr/Home plates: Home/, 'tick on: the place lines reach a place question');
	is(Manager::handbook_journal_profile_block('what did I spend this month?', 1), '', 'a money question does not read place');
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_place', value => 'off' });
	is(Manager::handbook_journal_profile_block('where have I been?', 1), '', 'unticking stops the read at once');
};

subtest 'the ticks, script and topic are wired together' => sub {
	my $root = root();
	my $template = read_file("$root/templates/handbook/today.html.ep");
	like($template, qr/id="handbook_today_learn_appointments"/, 'the appointments tick is on the Journal card');
	like($template, qr/id="handbook_today_learn_money"/, 'the budget tick is beside it');
	like($template, qr/id="handbook_today_learn_communication"/, 'and the communication tick');
	like($template, qr/id="handbook_today_learn_agents"/, 'and the agent-ledger tick');
	like($template, qr/id="handbook_today_learn_notes"/, 'and the notes tick');
	like($template, qr/id="handbook_today_learn_place"/, 'and the place tick');
	like($template, qr/\$t->\{'journal_learn_appointments'\}/, 'and each starts from its remembered tick');

	my $js = read_file("$root/public/js/manager/manager/08_handbook.js");
	like($js, qr#url: '/manager/setting_setter'#, 'ticking a household read posts through the settings route');
	like($js, qr/guide_learn_appointments/, 'with the appointments setting');
	like($js, qr/guide_learn_money/, 'and the budget setting');
	like($js, qr/guide_learn_communication/, 'and the communication setting');
	like($js, qr/guide_learn_agents/, 'and the agent-ledger setting');
	like($js, qr/guide_learn_notes/, 'and the notes setting');
	like($js, qr/guide_learn_place/, 'and the place setting');

	my $part27 = read_file("$root/lib/JawnOS/Manager/Part27.pm");
	like($part27, qr/journal_learn_appointments => /, 'Today carries the appointments tick');
	like($part27, qr/journal_learn_money => /, 'and the budget tick');
	like($part27, qr/journal_learn_communication => /, 'and the communication tick');
	like($part27, qr/journal_learn_agents => /, 'and the agent-ledger tick');
	like($part27, qr/journal_learn_notes => /, 'and the notes tick');
	like($part27, qr/journal_learn_place => /, 'and the place tick');

	my $topic = read_file("$root/perl/help/topics_configure.pl");
	like($topic, qr/Let the Guide read your appointments and how long they ran/, 'the Handbook topic names the read');
	like($topic, qr/Let the Guide read who you talk with and how often/, 'and the communication read');
	like($topic, qr/Let the Guide read what the house..s agents have been doing/, 'and the agent-ledger read');
	like($topic, qr/Let the Guide learn from your notes/, 'and the notes read');
	like($topic, qr/Let the Guide read where you have been/, 'and the place read');
	like($topic, qr/mood in the moment, not your settled view/, 'and says how venting is read');
	my $notes_controller = read_file("$root/lib/JawnOS/Controller/manager_misc6.pm");
	like($notes_controller, qr/guide_learn_notes/, 'the Notes save asks the tick');
	like($notes_controller, qr/handbook_journal_learn\([^)]*'note'/, 'and learns through the same bounded read');
};

done_testing();
