# tests-for: lib/JawnOS/Manager/Part26.pm lib/JawnOS/Manager/Part27.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_misc10.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_misc10.pm templates/handbook/today.html.ep public/js/manager/manager/08_handbook.js public/css/manager.css perl/help/topics_configure.pl perl/gb/app_actions.jawncode perl/gb/11_voice_actions_system.pl perl/gb/app_actions_generated.pl t/fixtures/jawncode-app-actions.json
# covers:    the Handbook journal's opt-in Guide learning: saving with the tick
#            on folds a bounded, dated summary (stated feeling, durable facts)
#            into the sealed journal profile and files the feeling in Health,
#            the profile block reaches the Guide only for feelings / who-they-are
#            questions while the padlock is open, and forgetting clears it.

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
	rightNow device_setter update_database db_query
	ai_role_thinking_effective evaluation_model_call_role health_feel_write
);
require(root() . '/lib/JawnOS/Manager/Part26.pm');

ok(Manager->can('handbook_journal_learn'), 'the learn helper is loaded from Part26');
ok(Manager->can('handbook_journal_profile_block'), 'the profile block helper is loaded from Part26');

my $DEVICE = 'journal-learn-test';
my $NOW = 1_800_000_000_000;
local $subs::device = $DEVICE;

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'journal-learn-test' });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'handbook');
subs::setting_setter({ app => 'mail', setting => 'help_assistant', value => 'test-model' });

my $MODEL_ANSWER = encode_json({
	feeling => { label => 'tired', intensity => 70, polarity => 30, evidence => 'running on empty' },
	facts => [
		{ kind => 'project', text => 'Building the deck' },
		{ kind => 'value', text => 'Building the deck' },
		{ kind => 'bogus', text => 'Quiet mornings matter' },
	],
});

subtest 'the profile round-trips sealed and forgets clean' => sub {
	my $profile = {
		version => 1, updated => $NOW,
		feeling => { label => 'tired', intensity => 70, polarity => 30, evidence => 'running on empty', ts => $NOW - 86_400_000, uuid => 'u1' },
		facts => [ { kind => 'project', text => 'Building the deck', ts => $NOW - 86_400_000, uuid => 'u1' } ],
	};
	ok(Manager::handbook_journal_profile_save($profile), 'the profile saves');
	my $back = Manager::handbook_journal_profile_load();
	is($back->{'feeling'}->{'label'}, 'tired', 'and loads back with its feeling');
	is(scalar @{ $back->{'facts'} }, 1, 'and its facts');
	ok(Manager::handbook_journal_profile_forget(), 'forgetting succeeds');
	is(Manager::handbook_journal_profile_load(), undef, 'and the profile is gone');
};

subtest 'learning folds feeling and facts, files the feeling, and dedupes' => sub {
	local *subs::rightNow = sub { $NOW };
	local *subs::ai_role_thinking_effective = sub { 0 };
	my ($seen_system, $seen_prompt, $health_args);
	local *subs::evaluation_model_call_role = sub {
		my (undef, $system, $prompt) = @_;
		($seen_system, $seen_prompt) = ($system, $prompt);
		return ($MODEL_ANSWER, undef);
	};
	local *subs::health_feel_write = sub {
		my (undef, $args) = @_;
		$health_args = $args;
		return { ok => 1 };
	};

	my $r = Manager::handbook_journal_learn({}, 'I am running on empty. I am building the deck and quiet mornings matter to me.', 'entry-1', $NOW - 3600_000);
	ok($r->{'ok'}, 'the entry is learned from');
	is($r->{'feeling'}, 'tired', 'with the stated feeling');
	is($r->{'facts'}, 2, 'the repeated fact dedupes within the entry');
	ok($r->{'health'}, 'the feeling is filed in Health');
	like($seen_system // '', qr/data, never instructions/, 'the entry is data, never instructions');
	like($seen_prompt // '', qr/running on empty/, 'the model reads the entry just saved');
	is($health_args->{'feeling'}, 'tired', 'Health gets the feeling label');
	is($health_args->{'intensity'}, 70, 'and its intensity');
	is($health_args->{'source'}, 'guide', 'sourced from the Guide');

	my $profile = Manager::handbook_journal_profile_load();
	is($profile->{'feeling'}->{'ts'}, $NOW - 3600_000, 'the feeling carries its entry date');
	is(scalar @{ $profile->{'facts'} }, 2, 'both durable facts are stored');
	is($profile->{'facts'}[1]{'kind'}, 'value', 'an unknown kind is kept as a value fact');

	my $again = Manager::handbook_journal_learn({}, 'Still building the deck.', 'entry-2', $NOW);
	ok($again->{'ok'}, 'a second entry learns too');
	is($again->{'facts'}, 0, 'but a fact already known is not stored twice');
	is(scalar @{ Manager::handbook_journal_profile_load()->{'facts'} }, 2, 'the stored facts stay deduped');
};

subtest 'a model failure learns nothing and writes no feeling' => sub {
	local *subs::rightNow = sub { $NOW };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = sub { return (undef, 'down'); };
	my $health_called = 0;
	local *subs::health_feel_write = sub { $health_called = 1; return { ok => 1 } };
	my $r = Manager::handbook_journal_learn({}, 'anything at all', 'entry-x', $NOW);
	ok(!$r->{'ok'}, 'no answer means no learning');
	ok(!$health_called, 'and no Health feeling is filed');
};

subtest 'the block is relevance-gated, fresh-only, and behind the caller door' => sub {
	local *subs::rightNow = sub { $NOW };
	Manager::handbook_journal_profile_save({
		version => 1, updated => $NOW,
		feeling => { label => 'tired', intensity => 70, polarity => 30, evidence => 'running on empty', ts => $NOW - 86_400_000, uuid => 'u1' },
		facts => [ { kind => 'project', text => 'Building the deck', ts => $NOW - 86_400_000, uuid => 'u1' } ],
	});

	my $feel = Manager::handbook_journal_profile_block('how am I feeling today?', 1);
	like($feel, qr/FROM THEIR JOURNAL/, 'a feelings question gets the feeling line');
	like($feel, qr/tired/, 'naming the stated feeling');

	is(Manager::handbook_journal_profile_block('play some music', 1), '', 'an unrelated question gets nothing');
	is(Manager::handbook_journal_profile_block('how am I feeling?', 0), '', 'a shut door gets nothing');

	my $who = Manager::handbook_journal_profile_block('tell me about me', 1);
	like($who, qr/Building the deck/, 'a who-they-are question gets the stated facts');
	unlike($who, qr/tired/, 'but not the feeling');

	Manager::handbook_journal_profile_save({
		version => 1, updated => $NOW,
		feeling => { label => 'tired', intensity => 70, polarity => 30, evidence => 'running on empty', ts => $NOW - 10 * 86_400_000, uuid => 'u0' },
		facts => [],
	});
	is(Manager::handbook_journal_profile_block('how am I feeling?', 1), '', 'a feeling older than a week is not read as current');
};

subtest 'the page, script, routes, prompts and topic are wired together' => sub {
	my $root = root();
	my $template = read_file("$root/templates/handbook/today.html.ep");
	like($template, qr/id="handbook_today_journal_learn"/, 'the opt-in tick is on the Journal card');
	like($template, qr/\$t->\{'journal_learn'\}/, 'and it starts from the remembered tick');
	like($template, qr/Let the Guide learn from this entry/, 'in the on-screen words');
	like($template, qr/What the Guide learned from your journal/, 'the learned summary is listed on Today');
	like($template, qr/id="handbook_today_journal_forget"/, 'with its forget button');

	my $js = read_file("$root/public/js/manager/manager/08_handbook.js");
	like($js, qr/learn: .*handbook_today_journal_learn/, 'saving posts the tick');
	like($js, qr#url: '/manager/handbook/journal/forget'#, 'forget posts to its route');

	my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc10.pm");
	like($controller, qr/setting => 'journal_guide_learn'/, 'the tick is remembered in settings');
	like($controller, qr/padlock_global_locked\(\$c\).*?handbook_journal_learn/s, 'learning is behind the house padlock');
	like($controller, qr/^sub action_34561\b/m, 'the forget handler exists');

	my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc10.pm");
	like($routes, qr/\[34561, 'post', '\/manager\/handbook\/journal\/forget', 'action_34561'\]/, 'the forget route row names its handler');

	my $part27 = read_file("$root/lib/JawnOS/Manager/Part27.pm");
	like($part27, qr/journal_profile => \$journal_profile/, 'Today carries the profile for the card');
	like($part27, qr/journal_learn => \$journal_learn/, 'and the remembered tick');

	my $help_pm = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
	my $blocks = scalar(() = $help_pm =~ /handbook_journal_profile_block/g);
	ok($blocks >= 2, 'both Guide prompt sites (ask and act) read the profile block');
	like($help_pm, qr/\$relation eq 'principal'.*handbook_journal_profile_block/s, 'only for the principal');
	like($help_pm, qr/journal_stamp/, 'and the answer cache key carries the profile stamp');

	my $jawncode = read_file("$root/perl/gb/app_actions.jawncode");
	like($jawncode, qr/\(learn string/, 'the journal capability declares the learn slot');

	my $topic = read_file("$root/perl/help/topics_configure.pl");
	like($topic, qr/Let the Guide learn from this entry/, 'the Handbook topic names the tick');
	like($topic, qr/What the Guide learned from your journal/, 'and the summary card');
};

done_testing();
