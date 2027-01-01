#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding2.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Notify.pm lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Routes/manager_misc6.pm lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/gb/coding_tools.jawncode perl/gb/coding_tools_generated.pl public/js/manager/taskbar_notifications.js public/js/manager/manager/09_app_back.js public/js/manager/ide_agent.js public/css/manager.css perl/help/topics_apps.pl docs/agent-teams.md
# covers:    the coding agent's multiple-choice ask: the ask verb and
#            coding_await_choice pause, the short notification with one pill per
#            option on the web panel and (up to three) on the phone, the
#            one-answer guard on the choice route, and the tap target opening
#            the agent's conversation.
#
# suite: fresh-perl
# The verdict and run-state helpers touch the settings store; run clean.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP ();

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $JSON = JSON::PP->new->utf8;

# ---- the verb vocabulary and the batch rule ---------------------------------
ok((grep { $_ eq 'ask' } @subs::CODING_READ_VERBS), 'ask is in the offered read verb list');
ok((grep { $_ eq 'ask' } @subs::CODING_VERB_ORDER), 'ask is a recognized coding verb');
{
	my ($list, $err) = subs::coding_batch_validate({ actions => [ { action => 'read', path => 'x' }, { action => 'ask' } ] }, 0);
	ok(!$list && defined $err && $err =~ /cannot batch/, 'ask cannot ride in a batch (it pauses the run)');
}

# ---- coding_await_choice: pause, answer, timeout, bad key -------------------
my ($saved, $verdict, $notified);
{
	no warnings 'redefine';
	local *subs::rightNow = sub { 1000 };
	local *subs::coding_run_state_load = sub { { state => 'active', steps => [] } };
	local *subs::coding_run_state_save = sub { my ($id, $s) = @_; $saved = { %{$s} }; 1 };
	local *subs::coding_run_push = sub { 1 };
	local *subs::coding_verdict_set = sub { 1 };
	local *subs::coding_verdict_take = sub { $verdict };
	local *subs::coding_await_resume = sub { my ($id, $c) = @_; $saved->{'resumed'} = $c; 1 };
	local *subs::notification_event_uuid = sub { 'notevent-' . ('a' x 32) };
	local *subs::setting_setter = sub { 1 };
	local *subs::notification_sender = sub { $notified = $_[0]; 1 };
	local $subs::coding_approve_poll = 0;
	local $subs::coding_approve_timeout = 30;

	$verdict = 'choice:working';
	subs::preload('coding_await_choice', 'coding_await_resume');
	my $ans = subs::coding_await_choice(77, 'slice-77', 'Land into which branch?',
		[ { key => 'working', label => 'working' }, { key => 'main', label => 'main' } ]);
	is($ans, 'working', 'an answer returns the chosen key');
	is($saved->{state}, 'awaiting_approval', 'the run paused while it waits');
	is($saved->{pending_question}{question}, 'Land into which branch?', 'the question is on the run state');
	is(scalar(@{ $saved->{pending_question}{options} || [] }), 2, 'both options are on the run state');
	is($saved->{resumed}, 'slice-77', 'the run resumed after the answer');

	ok(ref $notified eq 'HASH', 'a notification was posted') or diag('no notification');
	my $msg = $notified->{message} // '';
	ok(length $msg > 0 && length $msg < 120, "the prompt is one brief line ($msg)");
	is($notified->{conversation}, 'slice-77', 'the notice names the conversation for its tap target');
	my $acts = ref $notified->{actions} eq 'ARRAY' ? $notified->{actions} : [];
	is(scalar(@$acts), 2, 'one phone action per option');
	is($acts->[0]{label}, 'working', 'the first action shows the option label');
	like($acts->[0]{url} // '', qr{^/manager/notifications/choice\?uuid=notevent-a+&choice=working&run=77$},
		'the action url carries the uuid, the key and the run');

	# A malicious/huge question is clipped to a brief line.
	$notified = undef;
	$verdict = 'choice:main';
	subs::coding_await_choice(78, 'slice-78', 'x' x 900,
		[ { key => 'working', label => 'working' }, { key => 'main', label => 'main' } ]);
	is(length($notified->{message} // ''), 120, 'a long question is clipped to 120 chars');
	like($saved->{pending_question}{question} // '', qr/^x{399}$/, 'the stored question is capped at 399');

	# An unoffered key answers nothing; the wait continues until a good one.
	{
		my $n = 0;
		local *subs::coding_verdict_take = sub { $n++; return '' if $n == 1; return 'choice:evil' if $n == 2; return 'choice:production' if $n == 3; return '' };
		my $a2 = subs::coding_await_choice(79, 'slice-79', 'Which branch?',
			[ { key => 'production', label => 'production' }, { key => 'staging', label => 'staging' } ]);
		is($a2, 'production', 'an unknown key is ignored and the offered answer is taken');
	}

	# Timeout is honoured.
	{
		local *subs::coding_verdict_take = sub { '' };
		my $clock = 500;
		local *subs::rightNow = sub { return $clock > 560 ? 999999 : ++$clock };
		local $subs::coding_approve_timeout = 0;
		my $t = subs::coding_await_choice(80, 'slice-80', 'Which?',
			[ { key => 'a', label => 'a' }, { key => 'b', label => 'b' } ]);
		is($t, 'timeout', 'no answer before the deadline times out');
	}

	# A question with fewer than two options is refused, not posted.
	$notified = undef;
	my $bad = subs::coding_await_choice(81, 'slice-81', 'Which?', [ { key => 'only', label => 'only' } ]);
	is($bad, 'invalid', 'one option is not a question');
	is($notified, undef, 'nothing was posted for a refused question');
}

# ---- the verdict vocabulary allows a choice and consumes it once -------------
{
	my $stored;
	no warnings 'redefine';
	local *subs::setting_setter = sub { my ($a) = @_; $stored = $a->{value} if ($a->{setting} // '') eq 'coding_verdict_55'; 1 };
	local *subs::setting_grabber = sub { return $stored };
	is(subs::coding_verdict_set(55, 'choice:working'), 1, 'a choice verdict is accepted');
	is($stored, 'choice:working', 'the choice is stored as one short value');
	is(subs::coding_verdict_take(55), 'choice:working', 'the choice is read back once');
	is($stored, '', 'and cleared on read, so a second answer cannot reuse it');
	is(subs::coding_verdict_take(55), '', 'a second take gets nothing');
	subs::coding_verdict_set(55, 'choice:bad key with spaces');
	is($stored, '', 'a bogus choice value is refused');
}

# ---- route, controller, JS, CSS, help and docs -------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc6.pm");
like($routes, qr/\[\s*99848\s*,\s*'post'\s*,\s*'\/manager\/notifications\/choice'\s*,\s*'action_99848'\s*\]/,
	'the choice POST route is 99848');
like($routes, qr/\[\s*99849\s*,\s*'get'\s*,\s*'\/manager\/notifications\/choice'\s*,\s*'action_99849'\s*\]/,
	'the choice GET route (the phone pill) is 99849');
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc6.pm");
like($ctrl, qr/sub _notification_choice_answer\b/, 'the controller defines the shared answer helper');
like($ctrl, qr/already answered/, 'the answer route has the one-answer guard');
like($ctrl, qr/coding_verdict_set\(\$id, 'choice:' \. \$choice\)/, 'the answer sets the choice verdict');
like($ctrl, qr/device_call\('notification\.remove'/, 'the answer clears the phone notification');
like($ctrl, qr/_notification_choice_question/, 'the status route joins the question into each notice');

my $js = read_file("$root/public/js/manager/taskbar_notifications.js");
like($js, qr/function jawnosNotificationsTaskbarChoices\b/, 'the panel renders the choice pills');
like($js, qr/class="taskbar_notifications_choice"/, 'each pill carries the choice class');
like($js, qr/\$\.ajax\(\{\s*\n\s*url: '\/manager\/notifications\/choice'/, 'a pill POSTs the choice route');
like($js, qr/\.prop\('disabled', true\)/, 'an answered pill is shut');
like($js, qr/e\.stopPropagation\(\);/, 'a pill press never opens the row');
like($js, qr/function jawnosNotificationsTaskbarDrop\b/, 'another screen answering drops the row');
my $ws = read_file("$root/public/js/manager/websocket/01_message_handler.js");
like($ws, qr/jawnosNotificationsTaskbarDrop\(String\(data\['uuid'\]\)\)/, 'the notification_seen frame drops an answered question row');
my $css = read_file("$root/public/css/manager.css");
like($css, qr/\.taskbar_notifications_choice\b/, 'the pills are styled');
like($css, qr/\.taskbar_notifications_choice\.answered/, 'an answered pill is dimmed');

my $appback = read_file("$root/public/js/manager/manager/09_app_back.js");
like($appback, qr/params\.get\('conversation'\)/, 'the desk reads a conversation from the notice address');
like($appback, qr/ideAgentOpenConversation/, 'and opens a coding conversation in the IDE');
like($appback, qr/ideClaimMessageNotice/, 'and opens a message conversation in the IDE');
my $ide = read_file("$root/public/js/manager/ide_agent.js");
like($ide, qr/function ideAgentOpenConversation\b/, 'ide_agent.js has the open-conversation helper');
my $notify = read_file("$root/lib/JawnOS/Domain/Notify.pm");
like($notify, qr/\$m->\{'notify_url'\}/, 'notification_sender honours a caller notify_url');
like($notify, qr/\$m->\{'conversation'\}/, 'and appends a conversation to the tap target');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/multiple-choice question/, 'the notifications help topic describes the ask question');
like($help, qr/only the first answer counts/, 'and the one-answer rule');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/coding_await_choice/, 'docs/agent-teams.md records coding_await_choice');

done_testing();
