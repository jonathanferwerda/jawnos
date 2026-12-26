# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Manager/Part28.pm perl/help/topics_features.pl
# covers:    The Guide's already-built tools are reachable by voice: the spoken
#           allow-list offers show_place to Travel, open_gallery to Gallery and
#           media, translate/translate_languages to Translation and the Assistant,
#           and help to the Help/Assistant topics; the server executor resolves
#           each one (a measured place and Travel's saved view, Gallery's album or
#           search, the translation engine and its language list, the saved home
#           address); "what can I say" answers from the help registry and the
#           turn's scope without a model; and a page read with no attached window
#           leaves the turn instead of pretending the server can see a screen.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use Mojo::JSON qw(decode_json);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";

&subs::preload('voice_brain');
# Every domain module whose sub we replace below must be loaded first: a module
# that loads later defines the real sub and would overwrite the local stub.
&subs::preload($_) for qw/
	setting_setter setting_grabber unformat_name format_name
	translate_engine translation_languages contact_lines db_query
	ai_role_models ai_role_thinking_effective evaluation_model_call_role
	json_from_model guide_resolve_action voice_card_show say_it rightNow watch_reply
	controller_builder
/;

package FakeQuery;
sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) }
sub hash   { return $_[0]->{'row'} }
package TestLog;
sub info { }
sub warn { }
sub error { }
package main;

# ------------------------------------------------------------ the spoken set
# Each verb is offered only to the app families that can act on it.
my $travel = &subs::voice_funnel_verbs({ app => 'travel', id => 'travel' });
ok($travel->{'show_place'}, 'a Travel turn may show a place on the map');
my $weather = &subs::voice_funnel_verbs({ app => 'weather', id => 'weather' });
ok(!$weather->{'show_place'}, 'a weather turn is not offered the map');

my $gallery = &subs::voice_funnel_verbs({ app => 'gallery', id => 'gallery' });
ok($gallery->{'open_gallery'}, 'a Gallery turn may open the photo browser');
my $video = &subs::voice_funnel_verbs({ app => 'video', id => 'video' });
ok($video->{'open_gallery'}, 'a Video turn may open it too');
ok(!$travel->{'open_gallery'}, 'Travel is not offered the gallery');

my $translation = &subs::voice_funnel_verbs({ id => 'translation' });
ok($translation->{'translate'}, 'a Translation turn may translate words');
ok($translation->{'translate_languages'}, 'and list the languages');
my $assistant = &subs::voice_funnel_verbs({ id => 'assistant' });
ok($assistant->{'translate'}, 'the Assistant topic may translate');
ok($assistant->{'translate_languages'}, 'and list its languages');
ok($assistant->{'help'}, 'and answer what can I say');
ok(!$translation->{'generate'}, 'Translation is not the media generator');

my $help = &subs::voice_funnel_verbs({ app => 'help', id => 'help_app' });
ok($help->{'help'}, 'the Help app may answer what can I say');
my $configure = &subs::voice_funnel_verbs({ app => 'configure', id => 'configure' });
ok($configure->{'lookup'}, 'the Settings topic may read a saved value');
ok(!$configure->{'translate'}, 'Settings is not offered translation');

# ------------------------------------------------------------ the executor
# The server only builds commands; the browser paints and opens. A recording
# Websocket and settings setter are enough to see what each action asked for.
no warnings 'redefine';
no warnings 'prototype';
our @ws_sent;
our @settings_set;
local *Websocket::console_command = sub {
	my ($cmd, @args) = @_;
	return { cmd => $cmd, args => \@args };
};
local *Websocket::send = sub {
	my ($app, $msg) = @_;
	push @ws_sent, { app => $app, msg => $msg };
	return 1;
};
local *Manager::guide_resolve_action = sub { return $_[0] };
local *Manager::media_unlock_device = sub { return 'device123' };
local *Manager::help_app_visible = sub { return 1 };
local *Manager::help_search = sub {
	my ($q, $device) = @_;
	return { apps => [ { app => 'cottage', count => 3 } ], named => [], count => 3 }
		if lc($q // '') =~ /cottage/;
	return { apps => [ { app => 'river_trail', count => 1 } ], named => [], count => 1 };
};
local *Manager::help_search_summary = sub { return 'apps: cottage; newest match: Monday (cottage)' };
local *subs::setting_setter = sub {
	my ($s) = @_;
	push @settings_set, { %{$s} };
	return 1;
};
local *subs::unformat_name = sub {
	my $s = lc($_[0] // '');
	$s =~ s/[^a-z0-9]+/_/g;
	$s =~ s/^_+|_+$//g;
	return $s;
};
local *subs::format_name = sub {
	my $s = $_[0] // '';
	$s =~ s/_/ /g;
	return join(' ', map { ucfirst } split / /, $s);
};
local *subs::contact_lines = sub { return {} };
local *subs::translate_engine = sub {
	my ($p) = @_;
	return { ok => 1, to => { code => 'fr', native => 'Français', name => 'French' },
		translation => 'Bonjour', translations => { ($p->{'text'} // '') => 'Bonjour' } };
};
local *subs::translation_languages = sub {
	return [ map { { code => 'c' . $_, native => 'Language' . $_, name => 'Language ' . $_, interface => 1 } } 1 .. 10 ];
};
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /from settings where setting = 'home_plate'/) {
		return bless { rows => [ { app => 'river_trail', value => '{"latitude":42.5,"longitude":-82.1}' } ] }, 'FakeQuery';
	}
	if ($sql =~ /from continent/) {
		return bless { rows => [] }, 'FakeQuery';
	}
	if ($sql =~ /from settings where app = 'me' and setting = 'address'/) {
		return bless { row => { value => '1 Test Street' } }, 'FakeQuery';
	}
	return bless { rows => [], row => undef }, 'FakeQuery';
};

my $c = bless {}, 'TestController';

# show_place: resolve the name, write Travel's view, open the window.
@ws_sent = ();
@settings_set = ();
my $obs = Manager::remote_command_execute($c, { action => 'show_place', place => 'River Trail' });
like($obs // '', qr/River Trail/, 'show_place names the measured place');
my ($view) = grep { ($_->{'app'} // '') eq 'travel' && ($_->{'setting'} // '') eq 'map_view' } @settings_set;
ok($view, 'show_place writes Travel\'s saved view');
my $v = $view ? decode_json($view->{'value'}) : {};
ok($v->{'lat'} && $v->{'lon'}, 'the saved view carries the coordinates');
ok(scalar(grep { (($_->{'msg'}->{'console'}->{'cmd'} // '') eq 'appWindowOpener')
	&& (($_->{'msg'}->{'console'}->{'args'}[0] // '') eq 'travel') } @ws_sent),
	'show_place opens the Travel window');

# open_gallery: resolve the album, set Gallery's album, open the window.
@ws_sent = ();
@settings_set = ();
$obs = Manager::remote_command_execute($c, { action => 'open_gallery', names => [ 'cottage' ] });
like($obs // '', qr/Gallery/, 'open_gallery says it opened the Gallery');
my ($albums) = grep { ($_->{'app'} // '') eq 'gallery' && ($_->{'setting'} // '') eq 'apps' } @settings_set;
ok($albums, 'open_gallery writes Gallery\'s album list');
is_deeply($albums ? decode_json($albums->{'value'}) : [], [ 'cottage' ], 'the resolved album is the one named');
ok(scalar(grep { (($_->{'msg'}->{'console'}->{'args'}[0] // '') eq 'gallery') } @ws_sent),
	'open_gallery opens the Gallery window');

# translate: the same engine the Translation page uses.
$obs = Manager::remote_command_execute($c, { action => 'translate', text => 'Good morning', to => 'French' });
is($obs // '', 'In Français: Bonjour', 'translate speaks the translation');

# translate_languages: the engine's own list.
$obs = Manager::remote_command_execute($c, { action => 'translate_languages' });
like($obs // '', qr/10 languages/, 'translate_languages names the count');
like($obs // '', qr/Language1/, 'and a sample of the names');

# lookup: the home address is a setting, not a record search.
$obs = Manager::remote_command_execute($c, { action => 'lookup', query => 'address' });
is($obs // '', 'Your home address is 1 Test Street.', 'lookup answers the saved home address');

# lookup: a first-person identity question is clarified, never dumped as an app list.
$obs = Manager::remote_command_execute($c, { action => 'lookup', query => "what's my name?" });
like($obs // '', qr/Tell me your name|enrol each voice|confirm who/i, 'an identity lookup clarifies instead of broad-searching records');
unlike($obs // '', qr/apps:|river_trail|cottage/, 'the identity clarification carries no raw app list');

# a confident speaker hint passed on the turn names the recognized voice.
$obs = Manager::remote_command_execute($c, { action => 'lookup', query => 'who am I?' }, { speaker => { name => 'Jasper' } });
is($obs // '', "You're Jasper.", 'a passed speaker hint names the voice on an identity lookup');
unlike($obs // '', qr/apps:|river_trail/, 'the hinted identity answer also carries no app list');

# page: no attached window on a voice turn, so nothing is claimed.
$obs = Manager::remote_command_execute($c, { action => 'page', do => 'read' });
ok(!defined $obs, 'a page read with no attached window leaves the turn');

# ------------------------------------------------------------ voice_brain
# voice_brain must actually route the new verbs to that executor, and the
# deterministic answers must run before a model is chosen.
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

# Every new verb the model chooses reaches the server executor.
{
	my @replied;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::voice_funnel_scope = sub {
		return { ok => 1, app => 'test', title => 'Test',
			verbs => { map { $_ => 1 } qw/say ask done find open_app show_place open_gallery translate translate_languages lookup help/ } };
	};
	my @executed;
	local *Manager::remote_command_execute = sub {
		my ($controller, $action) = @_;
		push @executed, $action->{'action'};
		return 'did ' . $action->{'action'};
	};
	my %reply = (
		show_place => '{"action":"show_place","place":"River Trail"}',
		open_gallery => '{"action":"open_gallery","names":["cottage"]}',
		translate => '{"action":"translate","text":"good morning","to":"French"}',
		translate_languages => '{"action":"translate_languages"}',
		lookup => '{"action":"lookup","query":"address"}',
	);
	foreach my $verb ( sort keys %reply ) {
		@executed = ();
		@replied = ();
		no warnings 'redefine';
		local *subs::evaluation_model_call_role = sub { return ($reply{$verb}, undef) };
		my $out = &subs::voice_brain('do the ' . $verb . ' thing', { chip_id => 'watch-test', ts => 1766000000000 });
		ok($out && $out->{'handled'}, "$verb is handled by voice_brain");
		is_deeply(\@executed, [ $verb ], "$verb reaches the server executor");
		like($replied[0] // '', qr/did \Q$verb\E/, "$verb's observation is spoken");
	}
}

# "What can I say" is deterministic: the model must not be called.
{
	my @replied;
	my $model_calls = 0;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { $model_calls++; return ('{"action":"say","text":"no"}', undef) };
	local *Manager::remote_command_execute = sub { die 'the command list called the executor' };
	my $out = &subs::voice_brain('what can I say', { chip_id => 'watch-test', ts => 1766000000000 });
	ok($out && $out->{'handled'}, 'what can I say is handled');
	is($model_calls, 0, 'and it never calls the Guide model');
	like($replied[0] // '', qr/Try:/, 'it speaks a command list');
	like($replied[0] // '', qr/ask about the weather|make an appointment/, 'the list names a spoken command');
}

# The home address is answered without a model too.
{
	my @replied;
	my $model_calls = 0;
	my @executed;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { $model_calls++; return ('{"action":"say","text":"no"}', undef) };
	local *Manager::remote_command_execute = sub {
		my ($controller, $action) = @_;
		push @executed, $action->{'action'};
		return 'Your home address is 1 Test Street.';
	};
	my $out = &subs::voice_brain("what's my home address", { chip_id => 'watch-test', ts => 1766000000000 });
	ok($out && $out->{'handled'}, 'the home address is handled');
	is($model_calls, 0, 'without a model call');
	is_deeply(\@executed, [ 'lookup' ], 'through the lookup executor');
	like($replied[0] // '', qr/1 Test Street/, 'and the address is spoken');
}

# A page read is a live verb in the shared registry, but a voice turn has no
# attached window. The voice now offers the page verb when the device's apps
# selection is on (the shared intent selection); with no attached window the
# executor answers nothing, so the turn still leaves for the note fallback.
# When apps is off, the device gate refuses it before the executor.
{
	my @replied;
	my @executed;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::voice_controls_for = sub {
		return { level => 'full', types => { map { $_ => 1 } qw(records apps media comms house system generate remote) } };
	};
	local *subs::voice_funnel_scope = sub {
		return { ok => 1, app => 'test', title => 'Test',
			verbs => { map { $_ => 1 } qw/say ask done find open_app/ } };
	};
	local *subs::activity_most_recent = sub { return '' };
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { return ('{"action":"page","do":"read"}', undef) };
	local *Manager::remote_command_execute = sub {
		my ($controller, $action) = @_;
		push @executed, $action->{'action'};
		return undef;   # no attached window to read
	};
	my $out = &subs::voice_brain('read the page', { chip_id => 'watch-test', ts => 1766000000000 });
	ok(!defined $out, 'a page read with no window leaves the turn');
	is(scalar @replied, 0, 'and says nothing');
	is(scalar @executed, 1, 'a page read reaches the executor when the device allows apps');
}

# The embedded device's controls are the ceiling: the same page action is
# refused before the executor when the device turns apps off.
{
	my @replied;
	my @executed;
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::voice_controls_for = sub {
		return { level => 'full', types => { map { $_ => ($_ eq 'apps' ? 0 : 1) } qw(records apps media comms house system generate remote) } };
	};
	local *subs::voice_funnel_scope = sub {
		return { ok => 1, app => 'test', title => 'Test',
			verbs => { map { $_ => 1 } qw/say ask done find open_app/ } };
	};
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { return ('{"action":"page","do":"read"}', undef) };
	local *Manager::remote_command_execute = sub {
		my ($controller, $action) = @_;
		push @executed, $action->{'action'};
		return undef;
	};
	my $out = &subs::voice_brain('read the page', { chip_id => 'watch-test', ts => 1766000000000 });
	is($out && $out->{'action'}, 'refused', 'the device ceiling refuses the page read');
	is(scalar @executed, 0, 'and the executor is never reached');
	like($replied[0] // '', qr/turned off for this device/, 'the refusal is spoken');
}

done_testing();
