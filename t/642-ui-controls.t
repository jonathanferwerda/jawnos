# tests-for: public/js/manager/page_agent.js public/js/manager/manager.js public/js/chunks/assistant.js public/js/manager/help.js lib/JawnOS/Controller/manager_help.pm perl/help.pl templates/manager.html.ep
# covers:    The Guide's control agent. page_agent.js discovers image/icon controls
#           with stable ids and hints, refuses an ambiguous name instead of
#           pressing the first, and supports press, key, fill/type, select, focus,
#           hover and scroll with an expect/attr postcondition. manager.js sends
#           the app window's control catalogue on a non-page-mode associate turn;
#           help.js records ambiguous/unchanged instead of a false ran; the act
#           controller offers the page verb for a controls-only turn and writes
#           CONTROLS ON SCREEN; the prompt prefers a visible control over
#           request_tool. Static assertions plus a controller turn.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './perl/help.pl';

subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_outcome update_database
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'ui-controls-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');

my $root = root();
my $page = read_file("$root/public/js/manager/page_agent.js");
my $mgr  = read_file("$root/public/js/chunks/assistant.js");
my $shell = read_file("$root/templates/manager.html.ep");
my $help = read_file("$root/public/js/manager/help.js");
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my $hpl  = read_file("$root/perl/help.pl");

# The associate's Brief answers tick: one setting for every panel, written by
# the handler and read by both prompts.
like($shell, qr/class="assistant_brief"/, 'the associate panel has a Brief answers tick');
like($shell, qr/setting => 'guide_brief'/, 'the tick reads the brief setting');
like($mgr, qr/function assistantBriefChange/, 'the tick has a handler');
like($mgr, qr/setting: 'guide_brief'/, 'and writes the setting');
like($hpl, qr/guide_brief/, 'the action prompt reads the brief setting');
like($ctrl, qr/guide_brief/, 'the help prompt reads it too');
like($ctrl, qr/Answer the question directly/, 'the help prompt asks for the answer first');
like($ctrl, qr/Do not list the app's capabilities/, 'and not a list of abilities');
like($ctrl, qr/Keep it under about 60 words/, 'the brief word limit is in the help prompt');

# ---------------------------------------------------------- the control catalogue
like($page, qr/function pageAgentControls\(panel\)/, 'the app-scoped catalogue exists');
like($page, qr/img\[hint\]/, 'image controls that carry a hint are discovered');
like($page, qr/span\[hint\].*div\[hint\]/s, 'hinted spans and divs are discovered too');
like($page, qr/function pageAgentCatalogue\(root\)/, 'the root-level catalogue is separate from the app guard');
like($page, qr/assistantTopicFor\(assistantConversation\(panel\)\)/, 'an app associate keeps its topic as the control scope');
like($page, qr/function pageAgentFindControls\(root, spec\)/, 'a control resolves by key, id, name, hint, label or class');
like($page, qr/function pageAgentResolve\(root, spec\)/, 'resolution reports ambiguity');
like($page, qr/ambiguous: matches\.length > 1 && !exact/, 'more than one label match is ambiguous, never the first');
like($page, qr/Which one\?/, 'an ambiguous press names the candidates');
like($page, qr/pageAgentFindById\(root, name\)/, 'a real id is read with getElementById, not a selector');
like($page, qr/function pageAgentExpect\(root, spec, el\)/, 'an action can be checked against an expected state');
like($page, qr/function pageAgentSignature\(el\)/, 'an action with no expect still reports a changed control');

# ------------------------------------------------------------ the action vocabulary
like($page, qr/if \(op === 'key'\)/, 'keyboard input is a page action');
like($page, qr/function pageAgentDispatchKey\(destination, keyName, mods\)/, 'key events are dispatched with keyCode/which');
like($page, qr/if \(op === 'select'\)/, 'a select action exists');
like($page, qr/if \(op === 'focus'\)/, 'a focus action exists');
like($page, qr/if \(op === 'hover'\)/, 'a hover action exists');
like($page, qr/if \(op === 'scroll'\)/, 'a scroll action exists');

# --------------------------------------------------------------- the risk guards
like($page, qr/var PAGE_AGENT_DESTRUCTIVE =/, 'the destructive label guard is one regex');
like($page, qr/unlock\|log out\|logout\|sign out/, 'the destructive guard covers unlock and signing out');
like($page, qr/ctrl, alt or meta changes the machine/, 'a modified key needs a confirmation');
like($page, qr/Deleting with/, 'delete/backspace needs a confirmation');
like($page, qr/which one\?|Which one\?/, 'an ambiguous action asks instead of guessing');

# ------------------------------------------------------------ the client wiring
like($mgr, qr/data\.controls = JSON\.stringify\(controls\);/, 'an associate sends the control catalogue when not in page mode');
like($mgr, qr/if \(controls && controls\.controls && controls\.controls\.length\)/, 'an empty catalogue is not sent');
like($help, qr/function \(obs, friendly, result\)/, 'the page callback receives the truthful result');
like($help, qr/result\.ambiguous/, 'an ambiguous page action is recorded as ambiguous');
like($help, qr/result\.changed === false/, 'an unchanged page action is recorded as unchanged');
like($help, qr/outcome: outcome/, 'the page outcome is posted to the turn');

# ------------------------------------------------------------- the server gate
like($ctrl, qr/my \$controls_json = \$c->param\('controls'\)/, 'the act controller reads the controls payload');
like($ctrl, qr/my \$page_available = \$page_on \|\| \$controls_on;/, 'a controls-only turn makes the page verb available');
like($ctrl, qr/delete \$allowed->\{'page'\} unless \$page_available;/, 'the page verb is gated on a page or controls');
like($ctrl, qr/CONTROLS ON SCREEN/, 'the controller writes the controls block');
like($ctrl, qr/Use \\"page\\" with \\"do\\":\\"press\\"/, 'the block names the press form');
like($ctrl, qr/Field values are not available unless the person attaches you to the form/, 'a controls-only turn cannot read field values');
like($hpl, qr/When a CONTROLS ON SCREEN block is given/, 'the prompt explains the controls block');
like($hpl, qr/prefer a listed control that plainly serves the request/, 'a visible control is preferred over asking for a tool');
like($hpl, qr/never repeat the same unchanged action/, 'an unchanged action is not retried');

# --------------------------------------------------- the act controller gate
{
	package UIControlsTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

my $acted = sub {
	my (%param) = @_;
	my $with_page = -1;
	local *subs::rightNow = sub { 1800000000000 };
	local *subs::device_setter = sub { 'computer' };
	local *subs::setting_grabber = sub { undef };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::voice_funnel_resolve = sub { { ok => 0 } };
	local *help::actions_prompt = sub { $with_page = $_[1]; '' };
	local *Manager::guide_resolve_action = sub { $_[0] };
	local *subs::render_in_subprocess = sub {
		my ($c2, $job, $cb) = @_;
		$cb->($c2, { text => encode_json({ action => 'page', do => 'press', target => 'b1' }), thinking => '' });
	};
	my $c = UIControlsTestController->new(param => {
		model => 'qwen3:8b',
		context => '{}',
		transcript => encode_json([ { role => 'user', content => 'go to theatre mode' } ]),
		page => '',
		%param,
	});
	Manager::action_34818($c);
	return ($c->{'rendered'}, $with_page);
};

my $controls = encode_json({
	app => 'music', title => 'Music',
	controls => [
		{ key => 'b1', tag => 'img', label => '', hint => 'Theatre mode', id => 'music_list_view', class => 'little_thumb hover', state => '' },
	],
});
my ($with_out, $with_page) = $acted->(controls => $controls);
is($with_page, 1, 'a controls catalogue passes the page verb to the prompt');
is($with_out->{'action'}->{'action'}, 'page', 'and the model may return a page action');

my ($without_out, $without_page) = $acted->();
is($without_page, 0, 'a turn with no page and no controls does not offer the page verb');
is($without_out->{'action'}->{'action'}, 'say', 'and a page action falls back to plain words');

# ---- the JawnOS browser block on a browser turn ---------------------------
{
	my ($fetched, @prompts);
	local *subs::guide_device_browse_snapshot = sub {
		$fetched++;
		return { ok => 1, prompt => "BROWSER PAGE - the JawnOS browser's current tab\nTitle: Tubi\n" };
	};
	my $run = sub {
		my ($transcript, $question) = @_;
		@prompts = ();
		$fetched = 0;
		local *subs::rightNow = sub { 1800000000000 };
		local *subs::device_setter = sub { 'computer' };
		local *subs::setting_grabber = sub { undef };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *help::actions_prompt = sub { 'BASE PROMPT' };
		local *help::action_apps_for = sub { [] };
		local *help::append_action_lines = sub { 1 };
		local *help::prompt_tool_set = sub { undef };
		local *help::live_verb_names = sub { {} };
		local *help::binding_verb_names = sub { [] };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			my $r = $job->();
			$cb->($cc, $r);
		};
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($m, $f, $messages) = @_;
			push @prompts, join("\n", map { ref $_ eq 'HASH' ? ($_->{'content'} // '') : '' } @{ $messages || [] });
			return ({ text => '{"action":"say","text":"ok"}' }, undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $key) = @_;
			return ref $parts eq 'HASH' ? ($parts->{$key} // '') : '';
		};
		local *subs::json_from_model = sub { return { action => 'say', text => 'ok' } };
		my $c = UIControlsTestController->new(param => {
			model => 'qwen3:8b', topic => '', context => '{}', page => '',
			transcript => encode_json($transcript),
			question => $question,
			conversation => '',
		});
		Manager::action_34818($c);
		return \@prompts;
	};
	my $after_browser = $run->(
		[ { role => 'user', content => 'watch it' },
		  { role => 'assistant', content => '{"action":"browser","do":"click","target":"b2"}' },
		  { role => 'tool', content => 'Clicked b2 "Donnie Darko". Browser page: Tubi (https://tubitv.com/); 12 controls.' } ],
		'watch it');
	like($after_browser->[0], qr/BASE PROMPT/, 'a browser turn keeps the action prompt');
	like($after_browser->[0], qr/BROWSER PAGE - the JawnOS browser's current tab/,
		'and adds the browser page block');
	like($after_browser->[0], qr/Title: Tubi/, 'with the page snapshot');
	is($fetched, 1, 'the browser snapshot was read once');

	my $plain = $run->(
		[ { role => 'user', content => 'what is the weather' } ], 'what is the weather');
	unlike($plain->[0], qr/BROWSER PAGE/, 'an ordinary turn has no browser block');
	is($fetched, 0, 'and does not read the browser');
}

done_testing();
