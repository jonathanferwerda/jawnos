# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/GuideDevice.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl perl/help/topics_configure.pl public/js/manager/help.js t/2003-accessibility-guide.t
# covers:    The accessibility service's Guide-side uses: ephemeral on-demand
#            screen context (accessibility.context) for "what am I looking at?"
#            and screen actions (accessibility.action) with validated action
#            names/required args and the existing confirmation hold. Verified
#            with mocked device_call responses: the screen text reaches the
#            answer flow but no guide_turn row, answer cache entry, note or log
#            line keeps it; unavailable/blocked bridge states return clear text.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);

use JawnOSTest;

local $ENV{HOME} = sandbox();

my $root = root();
subs::preload($_) for qw(
	accessibility_screen_context accessibility_screen_context_summary
	accessibility_action accessibility_action_validate accessibility_error_message
	guide_device_screen_read guide_device_screen_action guide_device_open_url
	device_call setting_grabber setting_setter rightNow device_setter log_writer
	guide_turn_open guide_turn_prune guide_turn_result guide_private_ephemeral_store
	guide_private_open guide_private_verb update_database cache_get cache_set cache_delete
	media_unlock_device ai_role_thinking_effective ai_chat_parts_with_fallback ai_parts_text
	json_from_model render_in_subprocess
);
require "$root/lib/JawnOS/Domain/Accessibility.pm";
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';
require "$root/lib/JawnOS/Controller/manager_help.pm";

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'accessibility-guide-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query("delete from cache where context in ('guide_answer','guide_ephemeral','app_action_pending')");

# ------------------------------------------------------------ domain helpers
my (@calls, $reply, @logs);
local *subs::device_setter = sub { 'mobile' };
local *subs::device_call = sub {
	my ($method, $args, $wait) = @_;
	push @calls, [ $method, { %{ ref $args eq 'HASH' ? $args : {} } }, $wait ];
	return $reply;
};
local *subs::log_writer = sub { push @logs, join(' ', map { ref $_ ? encode_json($_) : (defined $_ ? "$_" : '') } @_); return 1 };

$reply = {
	service_connected => 1, package => 'ca.libro.android', window_title => 'Libro',
	line_count => 2, text => "Available Balance \$22.94\nCoffee -\$4.00", nodes => [ { id => 'n1', text => 'Coffee' } ],
};
my $screen = subs::accessibility_screen_context({ package => ' ca.libro.android ', screenshot => 1 });
ok($screen->{'ok'}, 'accessibility.context reads the active screen');
is($calls[-1]->[0], 'accessibility.context', 'through the accessibility.context bridge method');
is($calls[-1]->[1]->{'package'}, 'ca.libro.android', 'the optional package is trimmed');
is($calls[-1]->[1]->{'screenshot'}, 1, 'and screenshot is passed when requested');
is($screen->{'context'}->{'window_title'}, 'Libro', 'the screen context is returned');
like(subs::accessibility_screen_context_summary($screen->{'context'}), qr/Available Balance \$22.94/, 'the summary carries the visible text');
like(subs::accessibility_screen_context_summary($screen->{'context'}), qr/Libro \(ca\.libro\.android\)/, 'and names the window and package');
like(subs::accessibility_screen_context_summary($screen->{'context'}), qr/\[n1\] "Coffee"/, 'and lists a bridge node with the id an action can name');
is(scalar @logs, 0, 'reading the screen writes no log line');

$reply = { service_connected => 0, error => 'service_not_enabled' };
my $off = subs::accessibility_screen_context();
is($off->{'ok'}, 0, 'a disconnected service is an error');
is($off->{'error'}, 'service_not_enabled', 'and keeps the bridge error code');
like(subs::accessibility_error_message($off->{'error'}), qr/Turn it on in Settings/, 'the message tells the person how to enable it');

$reply = { error => 'blocked_package' };
my $blocked = subs::accessibility_screen_context();
is($blocked->{'error'}, 'blocked_package', 'a blocked package surfaces its code');
like(subs::accessibility_error_message('blocked_package'), qr/blocked from accessibility capture/, 'with a clear blocked message');
like(subs::accessibility_error_message('no_active_window'), qr/active window/, 'no_active_window has a clear message');

$reply = undef;
my $missing = subs::accessibility_screen_context();
is($missing->{'ok'}, 0, 'a missing bridge is an error');
like(subs::accessibility_error_message($missing->{'error'}), qr/bridge did not answer/, 'and says the phone bridge did not answer');

# Allowed action names and required arguments.
my %allowed_args = (
	click => { resource_id => 'n1' }, set_text => { text => 'hello' },
	scroll_forward => {}, scroll_backward => {}, back => {}, home => {}, recents => {},
);
foreach my $name ( sort keys %allowed_args ) {
	my $v = subs::accessibility_action_validate({ action => $name, %{ $allowed_args{$name} } });
	ok($v->{'ok'}, "$name validates with its required arguments");
}
is(subs::accessibility_action_validate({ action => 'teleport' })->{'error'}, 'unsupported_action', 'an unknown screen action is refused');
is(subs::accessibility_action_validate({ action => 'click' })->{'error'}, 'missing_resource_id', 'click requires a resource id');
is(subs::accessibility_action_validate({ action => 'set_text' })->{'error'}, 'missing_text', 'set_text requires text');
is(subs::accessibility_action_validate({ action => 'set_text', text => 'x', resource_id => { bad => 1 } })->{'error'}, 'invalid_resource_id', 'a structured argument is refused');

@calls = ();
$reply = { ok => 1, action => 'click', matched => 'n1' };
my $acted = subs::accessibility_action({ action => 'click', resource_id => 'n1' });
ok($acted->{'ok'}, 'accessibility.action succeeds');
is($acted->{'matched'}, 'n1', 'and returns matched');
is($calls[-1]->[0], 'accessibility.action', 'through the accessibility.action bridge method');
is($calls[-1]->[1]->{'action'}, 'click', 'passing the action');
is($calls[-1]->[1]->{'resource_id'}, 'n1', 'and its resource id');

$reply = { ok => 0, error => 'node_not_found' };
my $failed = subs::accessibility_action({ action => 'click', resource_id => 'gone' });
is($failed->{'ok'}, 0, 'a bridge action error is a failure');
is($failed->{'error'}, 'node_not_found', 'with the bridge error code');
like(subs::accessibility_error_message($failed->{'error'}), qr/no longer on the phone/, 'surfaced as a clear message');

# ------------------------------------------------------------ Guide tool execution
my $confirm = 'on';
local *subs::setting_grabber = sub {
	my ($h) = @_;
	return $confirm if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
	return '';
};
local *subs::rightNow = sub { 1_800_000_000_000 };

{
	package AccessGuideCtl;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub session { return undef }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
}
my $c = AccessGuideCtl->new(param => {});

@calls = ();
$reply = {
	service_connected => 1, package => 'ca.libro.android', window_title => 'Libro',
	line_count => 1, text => 'Available Balance $22.94', nodes => [ { id => 'n1' } ],
};
my $tool = Manager::guide_verb_execute($c, { action => 'screen_context' });
ok(ref $tool eq 'HASH' && $tool->{'ok'}, 'the screen_context Guide tool runs');
like($tool->{'speech'}, qr/Available Balance \$22.94/, 'and returns the screen text in its observation');
ok($tool->{'volatile'}, 'marked volatile so no surface persists it');
is($calls[-1]->[0], 'accessibility.context', 'it called accessibility.context');

# A click is proposed, not run, and nothing reaches the bridge until confirmed.
@calls = ();
my $held = Manager::guide_verb_execute($c,
	{ action => 'accessibility_action', do => 'click', resource_id => 'n1' },
	{ chip_id => 'screen-guide-test' });
ok(ref $held eq 'HASH' && $held->{'confirm'}, 'a screen click is proposed for confirmation');
ok($held->{'staged'}, 'and held for the next yes');
like($held->{'speech'}, qr/use the phone screen: click n1/, 'the proposal names the action');
is(scalar @calls, 0, 'the bridge is not called while the click waits');
ok(!Manager::guide_verb_execute($c, { action => 'accessibility_action', do => 'click' }, { resume => 1 })->{'ok'},
	'a click with no resource id is refused before running');

# Invalid action names are refused immediately.
my $bad = Manager::guide_verb_execute($c,
	{ action => 'accessibility_action', do => 'explode' }, { resume => 1 });
ok(!$bad->{'ok'}, 'an unknown screen action is refused');
like($bad->{'error'}, qr/do not know that screen action/, 'with a clear error');

# Confirming the held action runs accessibility.action with its arguments.
$reply = { ok => 1, action => 'click', matched => 'n1' };
my $done = Manager::app_action_pending_confirm($c, $held->{'staged'});
ok($done->{'ok'}, 'the held screen click confirms');
like($done->{'observation'}, qr/Done: click on the phone screen/, 'and reports the action ran');
is($calls[-1]->[0], 'accessibility.action', 'the bridge action method was called');
is($calls[-1]->[1]->{'action'}, 'click', 'with click');
is($calls[-1]->[1]->{'resource_id'}, 'n1', 'and the node id');

# set_text carries its text and surfaces bridge errors.
$reply = { ok => 1, action => 'set_text', matched => 'n2' };
my $typed = Manager::guide_verb_execute($c,
	{ action => 'accessibility_action', do => 'set_text', text => 'hello', resource_id => 'n2' },
	{ resume => 1 });
ok($typed->{'ok'}, 'set_text runs when resumed');
is($calls[-1]->[1]->{'text'}, 'hello', 'the text reaches the bridge');
$reply = { ok => 0, error => 'blocked_package' };
my $refused = Manager::guide_verb_execute($c,
	{ action => 'accessibility_action', do => 'home' }, { resume => 1 });
ok(!$refused->{'ok'}, 'a bridge refusal fails the action');
like($refused->{'error'}, qr/blocked from accessibility capture/, 'and surfaces a clear message');

# With the Confirmation Requirement off the action runs at once.
$confirm = 'off';
$reply = { ok => 1, action => 'back' };
my $auto = Manager::guide_verb_execute($c, { action => 'accessibility_action', do => 'back' });
ok($auto->{'ok'}, 'with confirmation off the action runs at once');
is($calls[-1]->[1]->{'action'}, 'back', 'and calls accessibility.action');
$confirm = 'on';

# ------------------------------------------------------------ screen question in the Guide act flow
my $model_text = '{"action":"say","text":"It shows Libro with an available balance of $22.94."}';
my $run_act = sub {
	my ($question, $wire_reply) = @_;
	my (@prompts, @device_calls, @act_logs);
	my $ctl = AccessGuideCtl->new(param => {
		model => 'test-model', topic => '', context => '{}', page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
		conversation => '',
	});
	my $before = subs::db_query('select count(*) as n from guide_turn')->hash->{'n'};
	local *subs::device_setter = sub { 'mobile' };
	local *subs::setting_grabber = sub { undef };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::voice_funnel_resolve = sub { { ok => 0 } };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
	local *subs::device_call = sub {
		my ($method, $args) = @_;
		push @device_calls, [ $method, { %{ $args || {} } } ];
		return $wire_reply;
	};
	local *subs::log_writer = sub {
		push @act_logs, join(' ', map { ref $_ ? encode_json($_) : (defined $_ ? "$_" : '') } @_);
		return 1;
	};
	local *help::actions_prompt = sub { '' };
	local *help::action_apps_for = sub { [] };
	local *help::append_action_lines = sub { 1 };
	local *help::prompt_tool_set = sub { undef };
	local *help::live_verb_names = sub { { say => 1, screen_context => 1, accessibility_action => 1 } };
	local *help::binding_verb_names = sub { [] };
	local *Manager::guide_resolve_action = sub { $_[0] };
	local *subs::render_in_subprocess = sub { my ($cc, $job, $cb) = @_; my $r = $job->(); $cb->($cc, $r); };
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($m, $f, $messages) = @_;
		push @prompts, join("\n", map { ref $_ eq 'HASH' ? ($_->{'content'} // '') : '' } @{ $messages || [] });
		return ({ text => $model_text }, undef);
	};
	local *subs::ai_parts_text = sub {
		my ($parts, $key) = @_;
		return ref $parts eq 'HASH' ? ($parts->{$key} // '') : '';
	};
	local *subs::json_from_model = sub { return { action => 'say', text => 'It shows Libro with an available balance of $22.94.' } };
	Manager::action_34818($ctl);
	my $after = subs::db_query('select count(*) as n from guide_turn')->hash->{'n'};
	return ($ctl->{'rendered'}, \@prompts, \@device_calls, \@act_logs, $before, $after);
};

@logs = ();
{
	my $ctx_reply = {
		service_connected => 1, package => 'ca.libro.android', window_title => 'Libro',
		line_count => 1, text => 'Available Balance $22.94', nodes => [],
	};
	my ($out, $prompts, $dev, $act_logs, $before, $after) = $run_act->('what am I looking at?', $ctx_reply);
	is($out->{'action'}->{'action'}, 'say', 'a screen question answers with say');
	like($out->{'action'}->{'text'}, qr/Libro with an available balance/, 'using the model answer from the screen context');
	ok($out->{'ephemeral'}, 'the reply is marked ephemeral');
	ok(!exists $out->{'turn'}, 'and opens no guide turn');
	is($dev->[0]->[0], 'accessibility.context', 'the active screen was read on demand');
	is(scalar @$prompts, 1, 'the answer flow ran once');
	like($prompts->[0], qr/PHONE SCREEN/, 'the screen context block reached the model prompt');
	like($prompts->[0], qr/Available Balance \$22\.94/, 'carrying the visible screen text');
	is($after, $before, 'no guide_turn row was written');
	is(subs::db_query("select count(*) as n from cache where context = 'guide_answer'")->hash->{'n'}, 0,
		'no answer-cache entry was written');
	is(scalar(grep { /Available Balance/ } @$act_logs), 0, 'the screen text was not logged');

	# The verb route drops its ledger row for a volatile screen_context tool too.
	$reply = $ctx_reply;
	my $uuid = subs::guide_turn_open({ surface => 'act', path => 'model', question => 'what is on screen', answer => '' });
	my $verb_ctl = AccessGuideCtl->new(param => {
		action => encode_json({ action => 'screen_context' }), turn => $uuid, app => '',
	});
	Manager::action_36856($verb_ctl);
	my $vout = $verb_ctl->{'rendered'} || {};
	ok($vout->{'ok'}, 'screen_context through the verb route succeeds');
	ok($vout->{'ephemeral'}, 'and is marked ephemeral');
	like($vout->{'observation'}, qr/Available Balance \$22\.94/, 'the observation carries the screen context');
	ok(!subs::db_query('select 1 from guide_turn where uuid = ?', $uuid)->hashes->[0],
		'the volatile tool drops its guide_turn row');
	is(subs::db_query("select count(*) as n from cache where context = 'guide_answer'")->hash->{'n'}, 0,
		'and writes no answer cache');

	# Bridge unavailable gives a clear message and no model call.
	my ($down, $down_prompts, $down_dev, $down_logs, $d_before, $d_after) =
		$run_act->('what am I looking at?', undef);
	is($down->{'action'}->{'action'}, 'say', 'a missing bridge still answers');
	like($down->{'action'}->{'text'}, qr/bridge did not answer/, 'with a clear unavailable message');
	ok($down->{'ephemeral'} && !exists $down->{'turn'}, 'without opening a ledger row');
	is(scalar @$down_prompts, 0, 'and without calling the model');
	is($d_after, $d_before, 'the ledger is untouched');

	# A blocked package gives a clear message and no ledger row.
	my ($blk, $blk_prompts, undef, $blk_logs, $b_before, $b_after) =
		$run_act->('what is on my screen?', { error => 'blocked_package' });
	is($blk->{'action'}->{'action'}, 'say', 'a blocked package still answers');
	like($blk->{'action'}->{'text'}, qr/blocked from accessibility capture/, 'with the blocked message');
	ok($blk->{'ephemeral'} && !exists $blk->{'turn'}, 'and still opens no ledger row');
	is($b_after, $b_before, 'the ledger is untouched for a blocked screen');
}

# The Configure help topic describes both uses without overclaiming.
my $topic = help::get('configure');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/what am I looking at/i, 'the Configure help names screen-aware questions');
like($body, qr/not saved in the Guide/, 'and says the screen text is not saved');
like($body, qr/phone app and its accessibility bridge/, 'and names the phone/bridge requirement');
like($body, qr/proposed for your confirmation/, 'and that screen actions wait for confirmation');

# The speech bubble can name a waiting reconcile line's app and vendor.
{
	no warnings 'redefine';
	local *subs::accessibility_suggestions_read = sub {
		return {
			count => 2,
			suggestions => [ {
				id => 'rec:vercel', kind => 'record_line', account => 'koho',
				date => 'Dec 24, 2026', amount => -8.44, movement => 'expense',
				line => { timestamp => 1798142400000, description => 'VERCEL 1234', amount => -8.44, movement => 'expense', app_default => 'koho' },
			}, {
				id => 'rec:transfer', kind => 'record_line', account => 'koho',
				date => 'Dec 24, 2026', amount => 4.5, movement => 'transfer',
				line => { timestamp => 1798142400000, description => 'E-Transfer From: X', amount => 4.5, movement => 'transfer', app_default => 'libro' },
			} ],
		};
	};
	my $block = Manager::_guide_reconcile_block();
	like($block, qr/RECONCILE LINES WAITING/, 'the prompt lists waiting reconcile lines');
	like($block, qr/account koho/, 'with the line account');
	like($block, qr/VERCEL 1234/, 'and its description');
	like($block, qr/-8\.44/, 'and its signed amount');
	like($block, qr/record_spend/, 'and tells the Guide to record it with record_spend');
	like($block, qr/named vendor as "vendor"/, 'with the named vendor');
	unlike($block, qr/E-Transfer From/, 'a waiting transfer line is not offered for app/vendor teaching');
	like($block, qr/do not record any waiting line/, 'and the Guide is told to record nothing when the message names another merchant');
}

done_testing();
