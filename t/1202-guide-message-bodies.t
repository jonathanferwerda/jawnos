# tests-for: lib/JawnOS/Manager/Part26.pm lib/JawnOS/Manager/Part27.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Domain/GuideFacts.pm perl/gb/guide_facts.jawncode lib/JawnOS/Controller/manager_misc10.pm lib/JawnOS/Routes/manager_misc10.pm templates/handbook/today.html.ep public/js/manager/manager/08_handbook.js perl/help/topics_configure.pl
# covers:    message bodies as the last Guide-learning source: three
#            independent off-by-default source ticks (mail/chat/phone), each
#            recording when it was turned on so history is never ingested; the
#            sealed body is opened transiently and only a derived fact is kept;
#            the named-source Datalog guard means a mail fact cannot answer
#            while only chat is ticked; venting teaches nothing; unopenable and
#            quoted bodies are skipped without crashing; uuid dedupe, per-source
#            forget, and the labelled Today section and routes.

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
	note_encrypter note_decrypter suds_grabber
	ai_role_thinking_effective evaluation_model_call_role
	guide_facts_program guide_facts_from_profile guide_facts_derive
	guide_facts_explain guide_facts_render
	datalog_read datalog_eval datalog_explain
);
require(root() . '/lib/JawnOS/Manager/Part26.pm');

ok(Manager->can('handbook_messages_learn'), 'the message learner is in Part26');
ok(Manager->can('handbook_message_source_set'), 'the per-source tick is in Part26');
ok(Manager->can('handbook_messages_forget'), 'the per-source forget is in Part26');

my $NOW  = 1_800_000_000_000;
my $DAY  = 86_400_000;
my $HOUR = 3_600_000;
my $DEVICE = 'guide-message-test';
local $subs::device = $DEVICE;

subs::setting_setter({ app => '__president', setting => 'schema_version', value => $DEVICE });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'handbook');
subs::db_query('delete from mailbox');
subs::db_query('delete from appointments');
subs::setting_setter({ app => 'mail', setting => 'help_assistant', value => 'test-model' });

# Bodies are sealed at rest. The sandbox has no vault key, so the test stands a
# marker in for each ciphertext and opens only the markers it wrote: a real body
# never appears in the database, and an unopenable one opens as ''.
my %BODY_PLAIN;
local *subs::note_decrypter = sub {
	my ($key, $sealed, $ost) = @_;
	return '' unless defined $sealed && length $sealed;
	return $BODY_PLAIN{$sealed} if exists $BODY_PLAIN{$sealed};
	return '';
};
my $seal = sub {
	my ($text) = @_;
	my $marker = 'CIPHER-' . (scalar keys %BODY_PLAIN);
	$BODY_PLAIN{$marker} = $text;
	return $marker;
};

my $seed_mail = sub {
	my ($uuid, $ts, $body) = @_;
	subs::db_insert('mailbox', {
		uuid => $uuid, timestamp => "$ts", server_time => "$ts",
		email => 'email_test', status => 'inbox',
		body => $seal->($body), subject => $seal->('Re: the deck'),
	});
};
my $seed_chat = sub {
	my ($uuid, $ts, $body) = @_;
	subs::db_insert('mailbox', {
		uuid => $uuid, timestamp => "$ts", server_time => "$ts",
		contact => 'testing', status => 'sent',
		body => $seal->($body),
	});
};
my $seed_phone = sub {
	my ($uuid, $ts, $message) = @_;
	subs::db_insert('appointments', {
		app => 'testing', type => 'sms', timestamp => "$ts", server_time => "$ts",
		data => $seal->(encode_json({ digits => '5199188319', message => $message })),
		duration => 5000, uuid => $uuid, device => $DEVICE,
	});
};

$seed_mail->('mail-old', $NOW - 10 * $DAY, 'OLDBODYTOKEN an old letter that predates the tick');
$seed_mail->('mail-1',   $NOW - 2 * $HOUR, 'MAILTOKEN I am building the deck and quiet mornings matter.');
$seed_chat->('chat-1',   $NOW - 1 * $HOUR, 'CHATTOKEN my sister Testing is visiting in July.');
$seed_chat->('chat-noise', $NOW - 40 * 60_000,
	"> earlier words\n> On Monday, Testing wrote:\n> From: testing\n> To: email_test");
# A sealed body that will not open is inserted raw, not through $seal.
subs::db_insert('mailbox', {
	uuid => 'chat-locked', timestamp => '' . ($NOW - 20 * 60_000),
	server_time => '' . ($NOW - 20 * 60_000), contact => 'testing',
	status => 'sent', body => 'JS1:not-a-real-seal',
});
$seed_phone->('phone-1', $NOW - 30 * 60_000, 'PHONETOKEN I prefer the quiet trail.');

# A model stub that answers per token, so each source's derivation is visible.
my @prompts;
my $answer_for = sub {
	my ($prompt) = @_;
	return 'Building the deck'        if $prompt =~ /MAILTOKEN/;
	return 'Sister Testing visits in July' if $prompt =~ /CHATTOKEN/;
	return 'Prefers the quiet trail'  if $prompt =~ /PHONETOKEN/;
	return 'A venting fact that must not survive' if $prompt =~ /VENTTOKEN/;
	return 'A retried fact'           if $prompt =~ /FAILTOKEN/;
	return 'An unrelated fact';
};
my $call_model = sub {
	my (undef, $system, $prompt) = @_;
	push @prompts, $prompt;
	my $venting = $prompt =~ /VENTTOKEN/ ? 1 : 0;
	return (encode_json({
		venting => $venting,
		facts => $venting ? [ { kind => 'value', text => 'Hates mornings' } ] : [ { kind => 'project', text => $answer_for->($prompt) } ],
	}), undef);
};

sub clear_ticks {
	subs::db_query('delete from settings where app = ?', 'handbook');
	Manager::handbook_journal_profile_forget();
}

subtest 'default off: no source is read and nothing is learned' => sub {
	local *subs::evaluation_model_call_role = sub { push @prompts, $_[2]; return ('{}', undef) };
	clear_ticks();
	for my $source (qw(mail chat phone)) {
		is(Manager::handbook_message_source_enabled($source), 0, "$source starts off");
	}
	@prompts = ();
	my $r = Manager::handbook_messages_learn({});
	is($r->{learned}, 0, 'nothing is learned');
	is($r->{changed}, 0, 'and the profile is not changed');
	is(scalar @prompts, 0, 'no body is read');
	is(Manager::handbook_journal_profile_block('tell me about me', 1), '', 'no message block reaches the Guide');
};

subtest 'mail-only reads new mail since its tick, never history, and keeps no body' => sub {
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = $call_model;
	clear_ticks();
	Manager::handbook_message_source_set('mail', 1);
	Manager::handbook_message_source_since('mail', $NOW - 3 * $HOUR);
	my $since = Manager::handbook_message_source_since('mail');
	is($since, $NOW - 3 * $HOUR, 'the tick remembers when it was turned on');

	@prompts = ();
	my $r = Manager::handbook_messages_learn({});
	is($r->{learned}, 1, 'one new mail fact is learned');
	is(scalar @prompts, 1, 'only one message reaches the model');
	like($prompts[0], qr/MAILTOKEN/, 'the new message is read');
	unlike($prompts[0], qr/OLDBODYTOKEN/, 'a message older than the tick is never read');
	unlike($prompts[0], qr/CHATTOKEN/, 'and another source is not read');

	my $profile = Manager::handbook_journal_profile_load();
	is(scalar @{ $profile->{messages}{mail}{facts} }, 1, 'the derived fact is stored under mail');
	is($profile->{messages}{mail}{facts}[0]{source}, 'mail', 'with its source');
	is($profile->{messages}{mail}{facts}[0]{uuid}, 'mail-1', 'and its message pointer');
	is($profile->{messages}{mail}{facts}[0]{text}, 'Building the deck', 'and the derived words, not the body');
	is(scalar @{ $profile->{messages}{chat}{facts} }, 0, 'chat has learned nothing');
	is(scalar @{ $profile->{messages}{phone}{facts} }, 0, 'phone has learned nothing');

	my $sealed_profile = encode_json($profile);
	unlike($sealed_profile, qr/MAILTOKEN/, 'the raw body is not in the sealed profile');
	like($sealed_profile, qr/Building the deck/, 'only the derived fact is');

	my $block = Manager::handbook_journal_profile_block('tell me about me', 1);
	like($block, qr/FROM THEIR MESSAGES/, 'a ticked mail fact reaches the Guide');
	like($block, qr/Building the deck/, 'with the derived fact');
	unlike($block, qr/MAILTOKEN/, 'and never the body');
};

subtest 'chat-only: the mail fact stays cached but cannot answer' => sub {
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = $call_model;
	# Mail stays ticked so its fact remains in the profile, then chat alone is
	# allowed to answer: the named-source gate must refuse mail.
	Manager::handbook_message_source_set('mail', 1);
	Manager::handbook_message_source_set('chat', 1);
	Manager::handbook_message_source_since('chat', $NOW - 3 * $HOUR);
	@prompts = ();
	my $r = Manager::handbook_messages_learn({});
	is($r->{learned}, 1, 'the chat message teaches one fact');
	is(scalar @prompts, 1, 'the quoted reply and the unopenable body are skipped');
	like($prompts[0], qr/CHATTOKEN/, 'the chat body is read');
	is(scalar @{ Manager::handbook_journal_profile_load()->{messages}{mail}{facts} }, 1, 'mail facts remain cached');

	my $profile = Manager::handbook_journal_profile_load();
	my $chat_only = subs::guide_facts_derive({
		profile => $profile, now => $NOW, topics => { identity => 1 },
		allowed_sources => { chat => 1 },
	});
	ok($chat_only->{ok}, 'the source-gated program evaluates');
	my @refs = map { $_->[5] } @{ $chat_only->{selected} };
	ok(scalar @refs, 'the chat fact is selected');
	ok(!(grep { /^message:mail:/ } @refs), 'the cached mail fact is not selected while only chat is ticked');
	ok((grep { /^message:chat:/ } @refs), 'the chat fact is');

	my $mail_only = subs::guide_facts_derive({
		profile => $profile, now => $NOW, topics => { identity => 1 },
		allowed_sources => { mail => 1 },
	});
	my @mail_refs = map { $_->[5] } @{ $mail_only->{selected} };
	ok((grep { /^message:mail:/ } @mail_refs), 'ticking mail alone selects the mail fact');
	ok(!(grep { /^message:chat:/ } @mail_refs), 'and never the chat fact');

	# The live block builder agrees with the rule path.
	local *Manager::handbook_messages_learn = sub { return { ok => 1, learned => 0, changed => 0 } };
	Manager::handbook_message_source_set('mail', 0);
	my $block = Manager::handbook_journal_profile_block('tell me about me', 1);
	like($block, qr/Sister Testing visits in July/, 'chat is read for a who-they-are question');
	unlike($block, qr/Building the deck/, 'the unticked mail fact is not');
};

subtest 'phone-only reads sealed SMS data and selects only phone' => sub {
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = $call_model;
	Manager::handbook_message_source_set('chat', 0);
	Manager::handbook_message_source_set('phone', 1);
	Manager::handbook_message_source_since('phone', $NOW - 3 * $HOUR);
	@prompts = ();
	my $r = Manager::handbook_messages_learn({});
	is($r->{learned}, 1, 'the sealed SMS teaches one fact');
	is(scalar @prompts, 1, 'one phone body is read');
	like($prompts[0], qr/PHONETOKEN/, 'the sealed data opens for the read');
	my $profile = Manager::handbook_journal_profile_load();
	is($profile->{messages}{phone}{facts}[0]{source}, 'phone', 'the fact names phone');
	my $sealed = encode_json($profile);
	unlike($sealed, qr/PHONETOKEN/, 'the SMS body is not stored');
	unlike($sealed, qr/5199188319/, 'nor the number it came from');

	local *Manager::handbook_messages_learn = sub { return { ok => 1, learned => 0, changed => 0 } };
	my $block = Manager::handbook_journal_profile_block('tell me about me', 1);
	like($block, qr/Prefers the quiet trail/, 'the phone fact reaches the Guide');
	unlike($block, qr/Sister Testing visits in July/, 'the unticked chat fact does not');
};

subtest 'an unopenable, HTML-only or quoted body is skipped without crashing' => sub {
	local *subs::evaluation_model_call_role = sub { push @prompts, $_[2]; return ('{}', undef) };
	clear_ticks();
	Manager::handbook_message_source_set('chat', 1);
	Manager::handbook_message_source_since('chat', $NOW - 50 * 60_000);
	subs::db_insert('mailbox', {
		uuid => 'chat-html', timestamp => '' . ($NOW - 10 * 60_000), server_time => '' . ($NOW - 10 * 60_000),
		contact => 'testing', status => 'sent', body => $seal->('<div><br></div>'),
	});
	@prompts = ();
	my $r = Manager::handbook_messages_learn({});
	is($r->{learned}, 0, 'no fact comes from noise');
	is(scalar @prompts, 0, 'and no body is sent to the model');
	my $profile = Manager::handbook_journal_profile_load();
	ok($profile->{messages}{chat}{seen}{'chat-locked'}, 'the unopenable body is marked seen');
	ok($profile->{messages}{chat}{seen}{'chat-noise'}, 'the quoted body is marked seen');
	ok($profile->{messages}{chat}{seen}{'chat-html'}, 'the HTML-only body is marked seen');
};

subtest 'venting teaches nothing; a model failure is retried, not lost' => sub {
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = $call_model;
	clear_ticks();
	Manager::handbook_message_source_set('mail', 1);
	Manager::handbook_message_source_since('mail', $NOW - 4 * $HOUR);
	subs::db_query("delete from mailbox where uuid like 'mail-%'");
	$seed_mail->('mail-vent', $NOW - 3 * $HOUR, 'VENTTOKEN everything is broken and I hate mornings');
	@prompts = ();
	my $vent = Manager::handbook_messages_learn({});
	is($vent->{learned}, 0, 'a venting message learns no fact');
	my $profile = Manager::handbook_journal_profile_load();
	is(scalar @{ $profile->{messages}{mail}{facts} }, 0, 'and stores no fact');
	ok($profile->{messages}{mail}{seen}{'mail-vent'}, 'but the message itself is marked seen');

	# A model failure on a real message must not mark it seen, so a later run
	# retries it instead of losing it.
	$seed_mail->('mail-fail', $NOW - 2 * $HOUR, 'FAILTOKEN the deck is nearly finished');
	local *subs::evaluation_model_call_role = sub { push @prompts, $_[2]; return (undef, 'down'); };
	my $down = Manager::handbook_messages_learn({});
	is($down->{learned}, 0, 'a failed read learns nothing');
	$profile = Manager::handbook_journal_profile_load();
	ok(!$profile->{messages}{mail}{seen}{'mail-fail'}, 'the failed message is left for a retry');

	local *subs::evaluation_model_call_role = $call_model;
	my $retry = Manager::handbook_messages_learn({});
	is($retry->{learned}, 1, 'the retry learns the message');
	like(encode_json(Manager::handbook_journal_profile_load()), qr/A retried fact/, 'and the fact is stored');
};

subtest 'dedupe: a message uuid is learned once' => sub {
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = $call_model;
	# Rewind the floor so the same rows are offered again.
	my $profile = Manager::handbook_journal_profile_load();
	$profile->{messages}{mail}{last_ts} = 0;
	Manager::handbook_journal_profile_save($profile);
	Manager::handbook_message_source_since('mail', $NOW - 4 * $HOUR);
	@prompts = ();
	my $again = Manager::handbook_messages_learn({});
	is($again->{learned}, 0, 'nothing is learned twice');
	is(scalar @prompts, 0, 'and no seen message reaches the model');
};

subtest 'per-source forget removes only that source' => sub {
	local *subs::rightNow = sub { $NOW };
	Manager::handbook_message_source_set('chat', 1);
	Manager::handbook_message_source_since('chat', $NOW - 4 * $HOUR);
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::evaluation_model_call_role = $call_model;
	Manager::handbook_messages_learn({});
	my $before = Manager::handbook_journal_profile_load();
	ok(scalar @{ $before->{messages}{mail}{facts} }, 'mail has facts before forgetting');
	ok(scalar @{ $before->{messages}{chat}{facts} }, 'chat has facts before forgetting');

	ok(Manager::handbook_messages_forget('mail'), 'forgetting mail succeeds');
	my $after = Manager::handbook_journal_profile_load();
	is(scalar @{ $after->{messages}{mail}{facts} }, 0, 'mail facts are gone');
	ok(scalar @{ $after->{messages}{chat}{facts} }, 'chat facts remain');
	is(Manager::handbook_message_source_enabled('mail'), 1, 'the mail tick is left as the person set it');
	is(Manager::handbook_message_source_since('mail') >= 0, 1, 'and the mail since is kept');
};

subtest 'the Datalog source_allowed gate needs the named source' => sub {
	my $profile = {
		messages => {
			mail  => { facts => [ { kind => 'project', text => 'Mail fact about the deck', ts => $NOW - $HOUR, uuid => 'm1' } ] },
			chat  => { facts => [ { kind => 'person', text => 'Chat fact about Testing', ts => $NOW - $HOUR, uuid => 'c1' } ] },
			phone => { facts => [ { kind => 'preference', text => 'Phone fact about the trail', ts => $NOW - $HOUR, uuid => 'p1' } ] },
		},
	};
	my $built = subs::guide_facts_from_profile($profile, { now => $NOW });
	my @msg = grep { $_->{pred} eq 'message_fact' } @{ $built->{facts} };
	is(scalar @msg, 3, 'each source becomes one typed message fact');
	is($msg[0]{scope}, 'identity', 'the fact is durable identity');
	is($msg[0]{source}, 'mail', 'and names its source');
	ok((grep { $_->{evidence}{uuid} } @msg), 'and keeps its message pointer');
	my $terms = join("\n", map { join("\x1f", @$_) } @{ $built->{terms} });
	unlike($terms, qr/Mail fact about the deck/, 'the derived words stay out of the EDB');
	like($terms, qr/source_allowed\x1fmail/, 'the caller injects the allowed sources');

	for my $only (qw(mail chat phone)) {
		my $d = subs::guide_facts_derive({
			profile => $profile, now => $NOW, topics => { identity => 1 },
			allowed_sources => { $only => 1 },
		});
		my @refs = map { $_->[5] } @{ $d->{selected} };
		is(scalar @refs, 1, "only $only is selected when only $only is ticked");
		like($refs[0], qr/^message:\Q$only\E:/, "and it is the $only fact");
	}
	my $none = subs::guide_facts_derive({ profile => $profile, now => $NOW, topics => { identity => 1 }, allowed_sources => {} });
	is(scalar @{ $none->{selected} }, 0, 'with no source allowed nothing answers');

	my $program = subs::guide_facts_program();
	like($program, qr/source_allowed/, 'the checked-in rules require the gate');
};

subtest 'the rule path and the line-builder fallback agree on the message section' => sub {
	local *subs::rightNow = sub { $NOW };
	local *Manager::handbook_messages_learn = sub { return { ok => 1, learned => 0, changed => 0 } };
	Manager::handbook_journal_profile_save({
		version => 1, updated => $NOW,
		facts => [], messages => {
			mail => {
				since => $NOW - $DAY, last_ts => $NOW - $HOUR, seen => {},
				facts => [ { kind => 'project', text => 'Building the deck', ts => $NOW - $HOUR, source => 'mail', uuid => 'm1' } ],
			},
		},
	});
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_mail', value => 'on' });
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_chat', value => 'off' });
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_phone', value => 'off' });

	my $rules = Manager::handbook_journal_profile_block('tell me about me', 1);
	like($rules, qr/FROM THEIR MESSAGES/, 'the rule path renders the message section');
	like($rules, qr/Building the deck/, 'with the derived fact');
	my $fallback;
	{
		local *subs::datalog_eval = sub { return { ok => 0, error => 'stub_failure' } };
		$fallback = Manager::handbook_journal_profile_block('tell me about me', 1);
	}
	like($fallback, qr/FROM THEIR MESSAGES/, 'the fallback renders it too');
	is($rules, $fallback, 'and the prompt text is identical');
};

subtest 'the ticks, script, routes, flags and topic are wired together' => sub {
	my $root = root();
	my $template = read_file("$root/templates/handbook/today.html.ep");
	like($template, qr/id="handbook_today_learn_mail"/, 'the mail tick is on the Journal card');
	like($template, qr/id="handbook_today_learn_chat"/, 'the chat tick is beside it');
	like($template, qr/id="handbook_today_learn_phone"/, 'and the phone tick');
	like($template, qr/\$t->\{'journal_learn_mail'\}/, 'each starts from its remembered tick');
	like($template, qr/Let the Guide learn from your email/, 'in the on-screen words');
	like($template, qr/What the Guide learned from your messages/, 'the learned facts have their own labelled section');
	like($template, qr/id="handbook_today_messages_learn"/, 'with a Learn now control');
	like($template, qr/class="handbook_today_message_forget"/, 'and a per-source Forget button');
	like($template, qr/Forget what the Guide learned from your email/, 'named for its source');

	my $js = read_file("$root/public/js/manager/manager/08_handbook.js");
	like($js, qr#url: '/manager/handbook/messages/toggle'#, 'the tick posts to its toggle route');
	like($js, qr#url: '/manager/handbook/messages/learn'#, 'Learn now posts to its learn route');
	like($js, qr#url: '/manager/handbook/messages/forget'#, 'Forget posts to its forget route');

	my $part27 = read_file("$root/lib/JawnOS/Manager/Part27.pm");
	like($part27, qr/journal_learn_mail => /, 'Today carries the mail tick');
	like($part27, qr/journal_learn_chat => /, 'and the chat tick');
	like($part27, qr/journal_learn_phone => /, 'and the phone tick');

	my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc10.pm");
	like($controller, qr/^sub action_34562\b/m, 'the toggle handler exists');
	like($controller, qr/^sub action_34563\b/m, 'the forget handler exists');
	like($controller, qr/^sub action_34564\b/m, 'the learn-now handler exists');
	like($controller, qr/padlock_global_locked\(\$c\).*?handbook_messages_learn/s, 'learning now is behind the house padlock');

	my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc10.pm");
	like($routes, qr/\[34562, 'post', '\/manager\/handbook\/messages\/toggle', 'action_34562'\]/, 'the toggle route row names its handler');
	like($routes, qr/\[34563, 'post', '\/manager\/handbook\/messages\/forget', 'action_34563'\]/, 'the forget route row names its handler');
	like($routes, qr/\[34564, 'post', '\/manager\/handbook\/messages\/learn', 'action_34564'\]/, 'the learn route row names its handler');

	my $topic = read_file("$root/perl/help/topics_configure.pl");
	like($topic, qr/Let the Guide learn from your email/, 'the Handbook topic names the mail tick');
	like($topic, qr/Let the Guide learn from your chat messages/, 'and the chat tick');
	like($topic, qr/Let the Guide learn from your texts and calls/, 'and the phone tick');
	like($topic, qr/Learn now from your messages/, 'and Learn now');
	like($topic, qr/What the Guide learned from your messages/, 'and the labelled section');
};

subtest 'a source tick switches the learning utility with it' => sub {
	local *subs::rightNow = sub { $NOW };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	my @applied;
	local *subs::utility_control_apply = sub {
		my ($arg) = @_;
		push @applied, { %$arg };
		return { ok => 1, %$arg };
	};
	subs::db_query('delete from settings where app = ?', 'handbook');
	Manager::handbook_journal_profile_forget();
	Manager::handbook_message_source_set('mail', 1);
	is($applied[-1]->{'control'}, 'guide_learn_messages', 'the first source names the utility');
	is($applied[-1]->{'setting'}, 'toggle', 'it writes the switch');
	is($applied[-1]->{'value'}, 'on', 'and turns it on');
	is($applied[-1]->{'device'}, 'a' x 32, 'for this machine');
	Manager::handbook_message_source_set('chat', 1);
	is($applied[-1]->{'value'}, 'on', 'a second source leaves it on');
	Manager::handbook_message_source_set('mail', 0);
	is($applied[-1]->{'value'}, 'on', 'one source still ticked keeps it on');
	Manager::handbook_message_source_set('chat', 0);
	is($applied[-1]->{'value'}, 'off', 'the last source turns it off');
};

done_testing();
