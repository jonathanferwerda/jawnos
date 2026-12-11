# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part28.pm perl/help.pl public/js/chunks/console_router.js
# covers:    the voice has a real branch for every remaining Guide verb, so the
#           embedded device's controls are the only ceiling: schedule applies a
#           pending schedule, discard drops a held write, translate_page
#           sends the browser's translator the same command the Guide panel
#           uses, a spoken rule is handled before the model (and remembered or
#           forgotten through the shared rule list), and close_windows sends the
#           browser's close press. The old hard-coded %voice_unhandled exclusion
#           is gone.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json);
use Mojo::Collection;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";

&subs::preload('voice_brain');
&subs::preload($_) for qw/
	setting_grabber unformat_name format_name ai_role_models
	ai_role_thinking_effective evaluation_model_call_role json_from_model
	guide_resolve_action voice_card_show say_it rightNow watch_reply
	controller_builder voice_funnel_scope voice_funnel_fast voice_funnel_router
	voice_funnel_enabled
/;

package FakeQuery;
sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) }
sub hash   { return $_[0]->{'row'} }
package TestLog;
sub info { }
sub warn { }
sub error { }
package TestController;
sub param { return undef }
sub session { return undef }
package main;

# ------------------------------------------------------------ the source shape
{
	my $ai = do {
		local $/;
		open my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Ai.pm" or die $!;
		<$fh>;
	};
	unlike($ai, qr/%voice_unhandled/, 'the hard-coded voice exclusion map is gone');
	like($ai, qr/if \(\$a eq 'schedule'\)/, 'the voice applies a pending schedule');
	like($ai, qr/if \(\$a eq 'discard'\)/, 'the voice drops a held write');
	like($ai, qr/if \(\$a eq 'remember_rule'\)/, 'the voice remembers a rule');
	like($ai, qr/if \(\$a eq 'forget_rule'\)/, 'the voice forgets a rule');
	like($ai, qr/if \(\$a eq 'close_windows'\)/, 'the voice closes windows');
	like($ai, qr/appWindowsCloseAll/, 'through the browser console close command');
	like($ai, qr/translate_page/, 'and sends the page translator');
	my $router = do {
		local $/;
		open my $fh, '<', "$FindBin::Bin/../public/js/chunks/console_router.js" or die $!;
		<$fh>;
	};
	like($router, qr/jawnosTranslatePage: function/, 'the browser console routes the translator');
}

# ------------------------------------------------------------ the brain
local $subs::log = bless {}, 'TestLog';
local *Manager::app_action_pending_take = sub { return undef };
local *Manager::app_action_pending_peek = sub { return 0 };
local *subs::voice_card_show = sub { return 1 };
local *subs::say_it = sub { return 1 };
local *subs::rightNow = sub { return 1766000000000 };
local *subs::controller_builder = sub { return bless {}, 'TestController' };
local *subs::ai_role_models = sub { return ('test-model', '') };
local *subs::ai_role_thinking_effective = sub { return 'off' };
local *subs::setting_grabber = sub { return '' };
local *subs::voice_funnel_enabled = sub { return 1 };
local *subs::voice_funnel_fast = sub { return undef };
local *subs::voice_funnel_router = sub { return undef };
local *subs::voice_funnel_scope = sub { return { ok => 0 } };

sub say_action {
	my ($json) = @_;
	local *subs::evaluation_model_call_role = sub { return ($json, undef) };
	my @replied;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	my $out = &subs::voice_brain('do the thing', { chip_id => 'watch-test', ts => 1766000000000 });
	return ($out, \@replied);
}

# schedule: the server helper's summary is spoken.
{
	our @calls;
	local *Manager::guide_apply_schedule = sub {
		my ($c, $token, $text) = @_;
		push @calls, [ $token, $text ];
		return { ok => 1, summary => 'scheduled 3 more' };
	};
	my ($out, $replied) = say_action('{"action":"schedule","token":"tok-1","text":"every week"}');
	ok($out && $out->{'handled'}, 'schedule is handled by voice_brain');
	is_deeply(\@calls, [ [ 'tok-1', 'every week' ] ], 'the token and words reach the schedule helper');
	like($replied->[0] // '', qr/Scheduled 3 more/, 'and its summary is spoken');
}

# discard: the first held write is cancelled when no id is named.
{
	our @cancelled;
	local *Manager::app_action_pending_list = sub { return [ { id => 'aabbccddeeff001122334455' } ] };
	local *Manager::app_action_pending_cancel = sub {
		my ($c, $id) = @_;
		push @cancelled, $id;
		return { ok => 1 };
	};
	my ($out, $replied) = say_action('{"action":"discard"}');
	ok($out && $out->{'handled'}, 'discard is handled by voice_brain');
	is_deeply(\@cancelled, [ 'aabbccddeeff001122334455' ], 'the held write is cancelled');
	like($replied->[0] // '', qr/Dropped it/, 'and the person hears it was dropped');
}

# translate_page: the browser translator is the executor.
{
	our @executed;
	local *Manager::remote_command_execute = sub {
		my ($c, $action) = @_;
		push @executed, [ $action->{'action'}, $action->{'to'} ];
		return 'translating this window into French';
	};
	my ($out, $replied) = say_action('{"action":"translate_page","to":"French"}');
	ok($out && $out->{'handled'}, 'translate_page is handled by voice_brain');
	is_deeply(\@executed, [ [ 'translate_page', 'French' ] ], 'the page translator is asked for French');
	like($replied->[0] // '', qr/translating this window into French/i, 'and the observation is spoken');
}

# A rule stated in words runs before the model and needs no model at all.
{
	our @remembered_plain;
	local *subs::guide_rule_remember = sub {
		my ($match, $rule) = @_;
		push @remembered_plain, [ $match, $rule ];
		return { ok => 1, text => 'Remembered: turn them down' };
	};
	local *subs::ai_role_models = sub { return () };
	my @replied;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	my $out = &subs::voice_brain('when I say lights, turn them down',
		{ chip_id => 'watch-test', ts => 1766000000000 });
	ok($out && $out->{'handled'}, 'a spoken rule is handled without a model');
	is($out->{'action'}, 'remember_rule', 'as a remember_rule turn');
	is_deeply($remembered_plain[0], [ ['lights'], 'turn them down' ],
		'the words reach the rule list');
	like($replied[0] // '', qr/Remembered/, 'and the helper words are spoken');
}

# remember_rule: the shared rule list is written and the helper's words spoken.
{
	our @remembered;
	local *subs::guide_rule_remember = sub {
		my ($match, $rule, $app, $when) = @_;
		push @remembered, [ $match, $rule, $app, $when ];
		return { ok => 1, text => 'Remembered: turn them down' };
	};
	my ($out, $replied) = say_action('{"action":"remember_rule","match":["lights"],"rule":"turn them down"}');
	ok($out && $out->{'handled'}, 'remember_rule is handled by voice_brain');
	is($out->{'action'}, 'remember_rule', 'and names the action it ran');
	is_deeply($remembered[0], [ ['lights'], 'turn them down', undef, undef ],
		'the match and rule reach the shared helper');
	like($replied->[0] // '', qr/Remembered/, 'and the helper words are spoken');
}

# forget_rule: the named rule is removed by the shared helper.
{
	our @forgotten;
	local *subs::guide_rule_forget = sub {
		my ($which) = @_;
		push @forgotten, $which;
		return { ok => 1, text => 'Forgot the rule: turn them down' };
	};
	my ($out, $replied) = say_action('{"action":"forget_rule","match":"lights"}');
	ok($out && $out->{'handled'}, 'forget_rule is handled by voice_brain');
	is_deeply(\@forgotten, [ 'lights' ], 'the rule words reach the shared helper');
	like($replied->[0] // '', qr/Forgot the rule/, 'and the helper words are spoken');
}

# close_windows: the browser's own close press is sent to the last screen.
{
	our (@console, @sent);
	local *Websocket::console_command = sub {
		my ($name, @args) = @_;
		push @console, [ $name, @args ];
		return 'CMD(' . join('|', $name, @args) . ')';
	};
	local *Websocket::send = sub {
		my ($channel, $payload) = @_;
		push @sent, [ $channel, $payload ];
		return 1;
	};
	my ($out, $replied) = say_action('{"action":"close_windows","app":"music"}');
	ok($out && $out->{'handled'}, 'close_windows is handled by voice_brain');
	is_deeply(\@console, [ [ 'appWindowsCloseAll', 'music' ] ],
		'the window closer is asked for the app');
	ok(@sent && $sent[0][0] eq 'server', 'and the command is sent to the screen');
	like($replied->[0] // '', qr/Closing the music window/i, 'and the person hears which window');
}

done_testing();
