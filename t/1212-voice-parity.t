# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Manager/Part28.pm public/js/manager/websocket/00_console_router.js
# covers:    the voice has a real branch for every remaining Guide verb, so the
#           embedded device's controls are the only ceiling: schedule applies a
#           pending schedule, discard drops a held write, and translate_page
#           sends the browser's translator the same command the Guide panel
#           uses. The old hard-coded %voice_unhandled exclusion is gone.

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
	like($ai, qr/translate_page/, 'and sends the page translator');
	my $router = do {
		local $/;
		open my $fh, '<', "$FindBin::Bin/../public/js/manager/websocket/00_console_router.js" or die $!;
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

done_testing();
