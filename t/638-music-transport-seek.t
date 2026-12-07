# tests-for: perl/gb/10_voice_actions_comms.pl lib/JawnOS/Controller/voice_music_extra.pm lib/JawnOS/Domain/CapabilityLang.pm lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Routes/voice_music_extra.pm perl/Music/09_remote_control.pl public/js/manager/websocket/00_console_router.js
# covers:    The Music transport can seek inside the current track. The app
#            action declares `percent` beside `action` and accepts seek_percent;
#            the controller validates 0..100 and calls the browser's existing
#            seek_percent primitive; a jawncode app term carrying
#            (action "seek_percent") (percent 50) compiles, executes and reaches
#            that call. The browser's own seek is unchanged.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Controller/voice_music_extra.pm';

&subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings
	agent_tool_definition_validate capability_lang_hash capability_lang_compile
	setting_grabber setting_setter private_reachable_now private_revealed
	rightNow unformat_name db_insert device_setter random_string_creator
);

package MusicTransportTestController;
sub new {
	my ($class, %params) = @_;
	return bless { params => \%params, rendered => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %arg) = @_;
	$self->{'rendered'} = $arg{'json'};
	return $self;
}

package FakeController;
sub new { return bless {}, shift }

package main;

# ---- the app action declares the seek and its parameter ------------------
my ($transport) = grep {
	($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'transport'
} @gb::app_actions;
ok($transport, 'the music transport app action is declared');
ok(exists $transport->{'params'}{'percent'}, 'it declares a percent parameter');
ok(exists $transport->{'params'}{'delta'}, 'it declares a delta parameter');
like($transport->{'params'}{'action'} // '', qr/seek_percent/,
	'its action description names seek_percent');
like($transport->{'params'}{'action'} // '', qr/seek_delta/,
	'its action description names seek_delta');
like($transport->{'params'}{'percent'} // '', qr/0.*100/,
	'its percent description gives the range');
like($transport->{'desc'} // '', qr/seek/i, 'its description mentions seeking');
ok(!exists $transport->{'required'}{'percent'},
	'percent is not required for every transport action');
like($transport->{'speech'}->({ action => 'seek_percent' }), qr/seek/i,
	'it speaks a seek');

# ---- the controller validates and calls the primitive --------------------
my (@transport_calls, @calls, @DEFS);
{
	local *Manager::music_transport_local = sub {
		my ($action, $opts) = @_;
		push @transport_calls, { action => $action, opts => { %{ $opts || {} } } };
		return 1;
	};

	my $c = MusicTransportTestController->new(action => 'seek_percent', percent => '50');
	Manager::action_99710($c);
	is($c->{'rendered'}{'ok'}, 1, 'a 50 percent seek is accepted');
	is($c->{'rendered'}{'action'}, 'seek_percent', 'the answer names the action');
	is($c->{'rendered'}{'percent'}, 50, 'and the percent it used');
	is(scalar @transport_calls, 1, 'the controller called the transport once');
	is($transport_calls[0]{'action'}, 'seek_percent', 'with seek_percent');
	is($transport_calls[0]{'opts'}{'percent'}, 50, 'and the requested percent');

	for my $edge ('0', '100') {
		@transport_calls = ();
		my $ec = MusicTransportTestController->new(action => 'seek_percent', percent => $edge);
		Manager::action_99710($ec);
		is($ec->{'rendered'}{'ok'}, 1, "the ${edge} percent edge is accepted");
		is($transport_calls[0]{'opts'}{'percent'}, 0 + $edge, 'and passed through');
	}

	for my $bad (undef, 'nope', '-1', '101', '50%') {
		@transport_calls = ();
		my %params = (action => 'seek_percent');
		$params{'percent'} = $bad if defined $bad;
		my $bc = MusicTransportTestController->new(%params);
		Manager::action_99710($bc);
		is($bc->{'rendered'}{'ok'}, 0,
			'a bad percent is refused (' . (defined $bad ? $bad : 'missing') . ')');
		like($bc->{'rendered'}{'error'} // '', qr/0 to 100/,
			'and the refusal names the range');
		is(scalar @transport_calls, 0, 'and nothing reaches the player');
	}

	# ---- a relative seek reads the player clock and sends an absolute time ---
	{
		local *Manager::music_transport_state = sub {
			return { ok => 1, currentTime => 60, duration => 180 };
		};
		for my $case ( [ 30, 90 ], [ -30, 30 ], [ 300, 180 ], [ -300, 0 ] ) {
			my ($delta, $target) = @{$case};
			@transport_calls = ();
			my $dc = MusicTransportTestController->new(action => 'seek_delta', delta => "$delta");
			Manager::action_99710($dc);
			is($dc->{'rendered'}{'ok'}, 1, "a ${delta}s seek is accepted");
			is($dc->{'rendered'}{'action'}, 'seek_delta', 'the answer names seek_delta');
			is($dc->{'rendered'}{'target'}, $target, "it clamps to $target");
			is(scalar @transport_calls, 1, 'the player is asked once');
			is($transport_calls[0]{'action'}, 'seek_time', 'with seek_time');
			is($transport_calls[0]{'opts'}{'time'}, $target, 'and the absolute target');
		}
	}
	{
		local *Manager::music_transport_state = sub {
			return { ok => 1, currentTime => 0, duration => 0 };
		};
		@transport_calls = ();
		my $nc = MusicTransportTestController->new(action => 'seek_delta', delta => '30');
		Manager::action_99710($nc);
		is($nc->{'rendered'}{'ok'}, 0, 'an unknown track length is refused');
		like($nc->{'rendered'}{'error'} // '', qr/track length/i, 'and the refusal says why');
		is(scalar @transport_calls, 0, 'nothing reaches the player');
	}
	for my $bad (undef, 'nope', '0', '4000') {
		@transport_calls = ();
		my %params = (action => 'seek_delta');
		$params{'delta'} = $bad if defined $bad;
		my $bc = MusicTransportTestController->new(%params);
		Manager::action_99710($bc);
		is($bc->{'rendered'}{'ok'}, 0,
			'a bad seek delta is refused (' . (defined $bad ? $bad : 'missing') . ')');
		like($bc->{'rendered'}{'error'} // '', qr/-3600 to 3600/,
			'and the refusal names the range');
		is(scalar @transport_calls, 0, 'and nothing reaches the player');
	}

	# ---- the jawncode app term compiles and executes ---------------------
	my $source = '(define-capability (seek_music)'
		. ' (words "seek the music") (desc "seek within the track") (surfaces :guide)'
		. ' (does (app "music" "transport" (action "seek_percent") (percent 50))))';
	my $v = subs::agent_tool_definition_validate($source);
	ok($v->{'ok'}, 'the seek definition compiles')
		or diag(join(', ', @{ $v->{'errors'} || [] }));
	my $cap = $v->{'compiled'}{'capability'} || {};
	my ($term) = grep { ($_->{'prim'} // '') eq 'app' } @{ $cap->{'body'} || [] };
	ok($term, 'the compiled body holds the app term');
	is($term->{'app'}, 'music', 'the term names music');
	is($term->{'do'}, 'transport', 'and the transport action');
	is($term->{'params'}{'action'}, 'seek_percent', 'with the seek action');
	is($term->{'params'}{'percent'}, 50, 'and the percent literal');

	# The executor's collaborators; a definition is data, so nothing here opens
	# the live database or a running service.
	local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::setting_grabber = sub { return 'on' };
	local *subs::setting_setter = sub { return 1 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::unformat_name = sub { return defined $_[0] ? "$_[0]" : '' };
	local *subs::random_string_creator = sub { return 'a' x 20 };
	local *subs::db_insert = sub { return 1 };
	local *subs::device_setter = sub { return 'computer' };
	local *Manager::media_unlock_device = sub { return 'dev-12345678' };
	local *Manager::guide_duration_ms = sub { return undef };
	local *Manager::guide_when_ms = sub { return 123456 };
	local *Manager::app_action_pending_store = sub { return 'a' x 24 };
	local *Manager::app_action_execute = sub {
		my ($controller, $action, $opts) = @_;
		push @calls, { %{ $action || {} } };
		my $player = MusicTransportTestController->new(%{ $action->{'params'} || {} });
		Manager::action_99710($player);
		return {
			ok => 1,
			speech => 'did ' . ($action->{'do'} // 'it')
				. (($player->{'rendered'}{'ok'} // 0) ? ' ok' : ' no'),
		};
	};

	@DEFS = ({
		name => $v->{'name'}, source => $v->{'source'},
		compiled => $v->{'compiled'}, spec_hash => $v->{'hash'},
	});
	@calls = ();
	@transport_calls = ();
	my $ran = Manager::guide_verb_execute(FakeController->new, { action => 'seek_music' }, { resume => 1 });
	ok(ref $ran eq 'HASH' && $ran->{'ok'}, 'the compiled seek definition executes');
	is(scalar @calls, 1, 'its app step ran once');
	is($calls[0]{'app'}, 'music', 'the step names music');
	is($calls[0]{'do'}, 'transport', 'and transport');
	is($calls[0]{'params'}{'action'}, 'seek_percent', 'the step carries seek_percent');
	is($calls[0]{'params'}{'percent'}, 50, 'and percent 50');
	is(scalar @transport_calls, 1, 'the step reached the transport primitive');
	is($transport_calls[0]{'action'}, 'seek_percent', 'with a seek');
	is($transport_calls[0]{'opts'}{'percent'}, 50, 'to 50 percent');
}

# ---- the helper accepts and forwards seek_time ---------------------------
# The Music part registers routes when it loads, so it is read as source here;
# the controller path above already proves the seek_delta call.
{
	my $remote = read_file(root() . '/perl/Music/09_remote_control.pl');
	like($remote, qr/seek_time/, 'the local transport accepts seek_time');
	like($remote, qr/console_command\('musicTransportLocal', 'seek_time', \$time \+ 0\)/,
		'and sends the browser the absolute time');
	like($remote, qr/\$time >= 0/, 'and refuses a negative time');
}

# ---- the console router passes seek_time its time -------------------------
{
	my $router = read_file(root() . '/public/js/manager/websocket/00_console_router.js');
	like($router, qr/action === 'seek_time'[\s\S]*?time: a\[1\]/,
		'the console router builds { time } for seek_time');
}

done_testing();
