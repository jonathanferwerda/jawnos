# tests-for: perl/gb/13_voice_actions_media.pl lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm public/js/manager/marker.js public/js/manager/marker/05_ai_console.js public/js/manager/websocket/00_console_router.js
# covers:    Marker's AI edit is reachable by the Guide and the voice. The server
#           cannot read the canvas, so a new route asks the open Marker window to
#           run its own edit: it names the change and the strength, and the page
#           fills its prompt and presses the same Edit with AI button. The ask is
#           a declared write, so a voice turn holds it for the next yes.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::Parameters;

require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Controller/manager_misc13.pm';

# The server only builds a command; the browser is what presses the button. A
# recording Websocket is enough to see what the route asked for.
no warnings 'redefine';
no warnings 'prototype';
our @ws_sent;
local *Websocket::console_command = sub {
	my ($cmd, @args) = @_;
	return { cmd => $cmd, args => \@args };
};
local *Websocket::send = sub {
	my ($app, $msg) = @_;
	push @ws_sent, { app => $app, msg => $msg };
	return 1;
};

# ------------------------------------------------------------ the registry
my $edit = help::app_action_find('marker', 'ai_edit');
ok($edit, 'marker ai_edit is a declared app action');
is($edit->{'kind'}, 'write', 'and it is a write');
is(lc($edit->{'method'}), 'post', 'so its route is a POST');
is($edit->{'route'}, '/manager/marker/ai/ask', 'and names the marker ask route');
ok($edit->{'required'} && $edit->{'required'}->{'prompt'}, 'the prompt is required');
ok($edit->{'params'} && $edit->{'params'}->{'strength'}, 'the strength is a declared parameter');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'post /manager/marker/ai/ask'}, 'action_44851', 'the ask route names its action');
ok(defined &main::Manager::action_44851, 'the ask action exists');

# ------------------------------------------------------------ the route
my $mojo = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($params) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('POST');
	$tx->req->url->path('/manager/marker/ai/ask');
	$tx->req->headers->content_type('application/x-www-form-urlencoded');
	$tx->req->body(Mojo::Parameters->new(%{ $params || {} })->to_string);
	push @keep_tx, $tx;
	return $mojo->build_controller($tx);
};

@ws_sent = ();
my $c1 = $controller->({ prompt => '  make it sunny  ', strength => '0.4' });
&main::Manager::action_44851($c1);
my $j1 = $c1->res->json;
ok($j1 && $j1->{'ok'}, 'the ask route answers JSON');
is($j1->{'action'}, 'ai_edit', 'and reports the action');
is($j1->{'prompt'}, 'make it sunny', 'the prompt is trimmed');
is($j1->{'strength'}, 40, 'a fraction normalizes to the slider integer');
is(scalar @ws_sent, 1, 'exactly one socket command is sent');
is($ws_sent[0]{'app'}, 'marker', 'on the marker app channel');
is($ws_sent[0]{'msg'}{'console'}{'cmd'}, 'markerAction', 'as a marker action');
is_deeply($ws_sent[0]{'msg'}{'console'}{'args'}, ['ai_edit', 'make it sunny', 40],
	'naming the edit, the prompt and the strength');

# The slider's own integer passes through; an out-of-range ask clamps to its ends.
@ws_sent = ();
my $c2 = $controller->({ prompt => 'add a beard', strength => '95' });
&main::Manager::action_44851($c2);
is($c2->res->json->{'strength'}, 95, 'an integer strength passes through');
@ws_sent = ();
my $c3 = $controller->({ prompt => 'add a beard', strength => '0.01' });
&main::Manager::action_44851($c3);
is($c3->res->json->{'strength'}, 5, 'a strength below the range clamps to 5');
@ws_sent = ();
my $c4 = $controller->({ prompt => 'add a beard', strength => '99' });
&main::Manager::action_44851($c4);
is($c4->res->json->{'strength'}, 95, 'a strength above the range clamps to 95');

# No strength means the slider's default; a long prompt is capped; empty is refused.
@ws_sent = ();
my $c5 = $controller->({ prompt => 'add a beard' });
&main::Manager::action_44851($c5);
is($c5->res->json->{'strength'}, 65, 'the strength defaults to 65');
@ws_sent = ();
my $c6 = $controller->({ prompt => ('x' x 1200) });
&main::Manager::action_44851($c6);
is(length($c6->res->json->{'prompt'}), 1000, 'the prompt is capped at 1000 characters');
@ws_sent = ();
my $c7 = $controller->({ prompt => '   ', strength => '70' });
&main::Manager::action_44851($c7);
my $j7 = $c7->res->json;
ok($j7 && !$j7->{'ok'}, 'an empty prompt is refused');
is(scalar @ws_sent, 0, 'and nothing is sent to the page');

# ------------------------------------------------------------ the voice runs it
my $c = $controller->({ prompt => 'make it sunny' });
local *Manager::help_app_visible = sub { 1 };
local *Manager::media_unlock_device = sub { 'device123' };
local *subs::setting_grabber = sub { '' };

@ws_sent = ();
my $ran = Manager::app_action_execute($c,
	{ action => 'app', app => 'marker', do => 'ai_edit',
		params => { prompt => 'make it sunny', strength => '70' } },
	{ voice => 1, resume => 1 });
ok($ran->{'ok'}, 'the voice turn runs the ask');
is($ran->{'speech'}, 'I asked Marker to change the drawing.', 'and speaks the request');
is(scalar @ws_sent, 1, 'one socket command is sent');
is($ws_sent[0]{'app'}, 'marker', 'on the marker app channel');
is($ws_sent[0]{'msg'}{'console'}{'cmd'}, 'markerAction', 'as a marker action');
is_deeply($ws_sent[0]{'msg'}{'console'}{'args'}, ['ai_edit', 'make it sunny', 70],
	'carrying the words and the strength');
my $verbs = subs::voice_funnel_verbs({ app => 'marker', id => 'marker' });
ok($verbs->{'app'}, 'a scoped marker voice turn is offered the app-action verb');
like(help::app_action_lines('marker'), qr/"ai_edit" \(write\)/, 'and the marker prompt lists ai_edit');

# ------------------------------------------------------------ the browser side
my $part = read_file('public/js/manager/marker/05_ai_console.js');
like($part, qr/function jawnMarkerCommand/, 'the marker part owns the press');
like($part, qr/#marker_ai_prompt/, 'it fills the prompt box');
like($part, qr/#marker_ai_strength/, 'it sets the strength when one is given');
like($part, qr/\.marker_ai_edit/, 'and presses the Edit with AI button');
like($part, qr/document\.hidden/, 'and ignores a hidden tab');
like(read_file('public/js/manager/marker.js'), qr/05_ai_console\.js/,
	'the marker index names the new part');
my $router = read_file('public/js/manager/websocket/00_console_router.js');
like($router, qr/markerAction:\s*function/, 'the console router knows the marker action');
like($router, qr/jawnMarkerCommand\(/, 'and calls the marker press');

done_testing();
