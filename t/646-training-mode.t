# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/page_agent.js public/js/manager/help.js public/js/manager/travel.js templates/manager.html.ep templates/apps/help.html.ep templates/travel/travel.html.ep
# covers:    Training mode. A gesture may carry 1..20 `steps`; the validator
#            refuses both action and steps, empty steps and a bad step. A trained
#            task is proposed, approved, merged and read back with its steps. The
#            executor replays/fills every step and the voice sends pageAgentRun
#            with the steps. The train route accepts the browser's steps and
#            creates a proposal. The watcher shows a yellow border, records
#            presses/keys/changes (never secrets) and posts to the route.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part29.pm';
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::preload($_) for qw(
	agent_tool_gesture_validate agent_tool_gesture_train agent_tool_create
	agent_tool_gesture_app_key agent_tool_gesture_app_matches
	agent_tool_transition agent_tool_get agent_tool_merge
	agent_tool_active_gestures agent_tool_hash agent_tool_list
	db_select db_insert db_update setting_grabber setting_setter
	rightNow jawn_version random_string_creator unformat_name
	agent_tool_active_definitions agent_tool_active_bindings
	voice_verb_group voice_verb_allowed activity_most_recent
);

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
sub hash   { return $_[0]->{'rows'}->[0] }

package FakeController;
sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
sub param { return $_[0]->{'param'}->{ $_[1] } }
sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }

package main;

my (%TABLES, %SETTINGS);
my $seq = 0;
my $clock = 1000;

sub fake_rows {
	my ($table, $params) = @_;
	$params ||= {};
	my @out;
	for my $row ( @{ $TABLES{$table} || [] } ) {
		my $match = 1;
		for my $key ( sort keys %{$params} ) {
			my $want = $params->{$key};
			$match = 0 unless defined $want && defined $row->{$key} && $row->{$key} eq $want;
			last unless $match;
		}
		push @out, { %{$row} } if $match;
	}
	return FakeResult->new(\@out);
}

my @STEPS = (
	{ do => 'press', target => 'music_list_view' },
	{ do => 'press', target => 'music_shuffle' },
);

# ------------------------------------------------------------ the domain
{
	local *subs::db_select = sub { return fake_rows($_[0], $_[2]) };
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		my %row = %{ $data || {} };
		$row{'uuid'} = 'uuid' . (++$seq) unless defined $row{'uuid'} && length $row{'uuid'};
		push @{ $TABLES{$table} ||= [] }, \%row;
		return 1;
	};
	local *subs::db_update = sub {
		my ($table, $data, $params) = @_;
		my $changed = 0;
		for my $row ( @{ $TABLES{$table} || [] } ) {
			my $match = 1;
			for my $key ( sort keys %{ $params || {} } ) {
				$match = 0 unless defined $params->{$key} && defined $row->{$key} && $row->{$key} eq $params->{$key};
			}
			next unless $match;
			$row->{$_} = $data->{$_} for sort keys %{ $data || {} };
			$changed++;
		}
		return $changed;
	};
	local *subs::setting_grabber = sub {
		my $key = join("\0", $_[0]->{'app'} // '', $_[0]->{'setting'} // '', $_[0]->{'device'} // '');
		return $SETTINGS{$key};
	};
	local *subs::setting_setter = sub {
		my $key = join("\0", $_[0]->{'app'} // '', $_[0]->{'setting'} // '', $_[0]->{'device'} // '');
		$SETTINGS{$key} = $_[0]->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return ++$clock };
	local *subs::jawn_version = sub { return '9.9.9' };
	local *subs::random_string_creator = sub { return 'id' . (++$seq) };
	local *subs::_agent_tool_head = sub { return 'basecommit' };

	my $valid = subs::agent_tool_gesture_validate({
		name => 'music_evening', app => 'music', steps => \@STEPS,
		words => 'evening music', desc => 'set the music up', surfaces => ['guide','associate','voice'],
	});
	ok( $valid->{'ok'}, 'a two-step gesture validates' );
	is( scalar @{ $valid->{'spec'}->{'steps'} }, 2, 'both steps are kept' );

	my $both = subs::agent_tool_gesture_validate({
		name => 'music_both', app => 'music', steps => \@STEPS,
		action => { do => 'press', target => 'x' },
	});
	is( $both->{'error'}, 'bad_steps', 'action and steps together are refused' );

	my $empty = subs::agent_tool_gesture_validate({ name => 'music_empty', app => 'music', steps => [] });
	is( $empty->{'error'}, 'bad_steps', 'empty steps are refused' );

	my $bad = subs::agent_tool_gesture_validate({
		name => 'music_bad', app => 'music',
		steps => [ { do => 'run_command', target => 'x' } ],
	});
	is( $bad->{'error'}, 'bad_do', 'a bad step verb is refused' );

	my $trained = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'music', question => 'evening music', steps => \@STEPS,
	});
	ok( $trained->{'ok'}, 'a training task is proposed' );
	like( $trained->{'name'}, qr/^music_/, 'with a name from the task' );
	my $row = subs::agent_tool_get($trained->{'uuid'});
	is( $row->{'status'}, 'proposed', 'it is only proposed' );
	my $spec = ref $row->{'spec'} eq 'HASH' ? $row->{'spec'} : decode_json($row->{'spec'});
	is( scalar @{ $spec->{'steps'} }, 2, 'the stored steps are kept' );

	my $again = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'music', question => 'evening music', steps => \@STEPS,
	});
	is( $again->{'error'}, 'already_noted', 'the same task is not proposed twice' );

	my $other = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'music', question => 'evening music',
		steps => [ { do => 'press', target => 'music_repeat' } ],
	});
	ok( $other->{'ok'}, 'a different task is proposed' );
	like( $other->{'name'}, qr/_2$/, 'and takes the next name' );

	ok( subs::agent_tool_transition($trained->{'uuid'}, 'approved', 'person')->{'ok'}, 'approved' );
	ok( subs::agent_tool_merge($trained->{'uuid'}, {})->{'ok'}, 'merged' );
	my $active = subs::agent_tool_active_gestures();
	my ($routed) = grep { ($_->{'name'} // '') eq $trained->{'name'} } @{$active};
	ok( $routed, 'the trained gesture is active' );
	is( scalar @{ $routed->{'steps'} }, 2, 'and keeps its steps through merge' );

	# The three tasks Watch me is meant to learn: seek a track, zoom the map,
	# and add a video effect. Each is a plain recorded sequence, so training
	# stores it whole.
	my $seek = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'music', question => 'seek the track',
		steps => [ { do => 'fill', target => 'video_position', value => '42.5' } ],
	});
	ok( $seek->{'ok'}, 'seeking a track is learned' );
	my $seek_row = subs::agent_tool_get($seek->{'uuid'});
	my $seek_spec = ref $seek_row->{'spec'} eq 'HASH' ? $seek_row->{'spec'} : decode_json($seek_row->{'spec'});
	is( $seek_spec->{'steps'}->[0]->{'do'}, 'fill', 'the seek step fills the position' );
	is( $seek_spec->{'steps'}->[0]->{'target'}, 'video_position', 'on the track position' );
	is( $seek_spec->{'steps'}->[0]->{'value'}, '42.5', 'at the point the person chose' );

	my $zoom = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'travel', question => 'zoom the map',
		steps => [ { do => 'press', target => 'travel_zoom_in' } ],
	});
	ok( $zoom->{'ok'}, 'zooming the map is learned' );
	my $zoom_row = subs::agent_tool_get($zoom->{'uuid'});
	my $zoom_spec = ref $zoom_row->{'spec'} eq 'HASH' ? $zoom_row->{'spec'} : decode_json($zoom_row->{'spec'});
	is( $zoom_spec->{'app'}, 'travel', 'the zoom is scoped to the map app' );
	is( $zoom_spec->{'steps'}->[0]->{'target'}, 'travel_zoom_in', 'and presses the zoom-in control' );

	my $effect = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'music', question => 'add a video effect',
		steps => [
			{ do => 'fill', target => 'music_video_fx_sepia_enabled', value => 'checked' },
			{ do => 'press', target => 'music_video_fx_apply' },
		],
	});
	ok( $effect->{'ok'}, 'adding a video effect is learned' );
	my $effect_row = subs::agent_tool_get($effect->{'uuid'});
	my $effect_spec = ref $effect_row->{'spec'} eq 'HASH' ? $effect_row->{'spec'} : decode_json($effect_row->{'spec'});
	is( scalar @{ $effect_spec->{'steps'} }, 2, 'both effect steps are kept' );
	is( $effect_spec->{'steps'}->[0]->{'value'}, 'checked', 'the pedal is switched on' );
	is( $effect_spec->{'steps'}->[1]->{'target'}, 'music_video_fx_apply', 'then applied' );

	# Merge them all and read them back as active gestures.
	for my $t ( $seek, $zoom, $effect ) {
		ok( subs::agent_tool_transition($t->{'uuid'}, 'approved', 'person')->{'ok'}, 'approved ' . $t->{'name'} );
		ok( subs::agent_tool_merge($t->{'uuid'}, {})->{'ok'}, 'merged ' . $t->{'name'} );
	}
	my $active2 = subs::agent_tool_active_gestures();
	for my $t ( $seek, $zoom, $effect ) {
		my ($hit) = grep { ($_->{'name'} // '') eq $t->{'name'} } @{$active2};
		ok( $hit, 'active: ' . $t->{'name'} );
	}

	# An appointment window is keyed by its part of speech: service, product and
	# idea appointments behave differently. A window with no pos is the bare
	# `appointment`, which matches any appointment window.
	$SETTINGS{"programming\0pos\0"} = 'service';
	$SETTINGS{"vape\0pos\0"} = 'product';
	$SETTINGS{"laydown\0pos\0"} = 'idea';
	is( subs::agent_tool_gesture_app_key('programming'), 'appointment_service', 'a service appointment is keyed by its pos' );
	is( subs::agent_tool_gesture_app_key('vape'), 'appointment_product', 'a product appointment is a different key' );
	is( subs::agent_tool_gesture_app_key('music'), 'music', 'a built-in app keeps its own key' );
	ok( subs::agent_tool_gesture_app_matches('appointment_service', 'programming'), 'a service task matches another service appointment' );
	ok( !subs::agent_tool_gesture_app_matches('appointment_service', 'vape'), 'but not a product appointment' );
	ok( subs::agent_tool_gesture_app_matches('appointment', 'vape'), 'a bare appointment task matches any appointment window' );
	ok( !subs::agent_tool_gesture_app_matches('appointment_service', 'music'), 'and an appointment task never matches a built-in app' );
	ok( subs::agent_tool_gesture_app_matches('music', 'music'), 'a built-in app matches itself' );
	ok( !subs::agent_tool_gesture_app_matches('music', 'travel'), 'and not another app' );

	my $appt = subs::agent_tool_gesture_train({
		requested_by => 'guide', app => 'programming', question => 'start the timer',
		steps => [ { do => 'press', target => 'app_run' } ],
	});
	ok( $appt->{'ok'}, 'an appointment-window task is learned' );
	my $appt_row = subs::agent_tool_get($appt->{'uuid'});
	my $appt_spec = ref $appt_row->{'spec'} eq 'HASH' ? $appt_row->{'spec'} : decode_json($appt_row->{'spec'});
	is( $appt_spec->{'app'}, 'appointment_service', 'and scoped to service appointments' );
	like( $appt->{'name'}, qr/^appointment_service_/, 'its name carries the pos' );

	# A parameterised step fills from the model args in the executor below.
}

# ------------------------------------------------------- the executor
{
	my $g = {
		name => 'evening_music', app => 'music',
		slots => { percent => { type => 'number' } },
		steps => [
			{ do => 'press', target => 'music_list_view' },
			{ do => 'fill', target => 'video_position', value => { slot => 'percent' } },
		],
		words => 'evening music', desc => 'set the music up',
		surfaces => [ 'guide', 'associate', 'voice' ], risk => 'low',
	};
	local *subs::agent_tool_active_gestures = sub { return [ $g ] };
	local *subs::agent_tool_active_definitions = sub { return [] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::setting_grabber = sub { return undef };
	local *subs::voice_verb_group = sub { return 'system' };
	local *subs::voice_verb_allowed = sub { return 1 };
	local *subs::activity_most_recent = sub { return 'device-1' };
	my @sent;
	local *Websocket::send = sub { push @sent, $_[1]; return 1 };
	local *Websocket::console_command = sub { return { cmd => $_[0], args => [ @_[1 .. $#_] ] } };

	my $c = FakeController->new;
	my $screen = Manager::guide_verb_execute($c, { action => 'evening_music', percent => 42 });
	is( $screen->{'ok'}, 1, 'a trained gesture runs on the screen' );
	is( scalar @{ $screen->{'gesture'}->{'steps'} }, 2, 'as its steps' );
	is( $screen->{'gesture'}->{'steps'}->[1]->{'value'}, 42, 'with the slot filled' );

	my $missing = Manager::guide_verb_execute($c, { action => 'evening_music' });
	is( $missing->{'ok'}, 0, 'a missing step slot is refused' );
	like( $missing->{'error'}, qr/percent/, 'and names it' );

	my $wrong = Manager::guide_verb_execute($c, { action => 'evening_music', percent => 42 }, { scope_app => 'budget' });
	is( $wrong->{'ok'}, 0, 'another app may not run it' );

	my $voice = Manager::guide_verb_execute($c, { action => 'evening_music', percent => 42 },
		{ voice => 1, voice_controls => { level => 'full', types => {} } });
	is( $voice->{'ok'}, 1, 'the voice gesture answers' );
	is( scalar @sent, 1, 'with one console command' );
	is( $sent[0]->{'console'}->{'cmd'}, 'pageAgentRun', 'the pageAgentRun command' );
	is( scalar @{ $sent[0]->{'console'}->{'args'}->[0]->{'steps'} }, 2, 'carrying the steps' );
}

# ------------------------------------------- appointment vs app scoping
{
	my $g = {
		name => 'appointment_start', app => 'appointment_service',
		steps => [ { do => 'press', target => 'app_run' } ],
		words => 'start the timer', desc => 'start the timer',
		surfaces => [ 'guide', 'associate', 'voice' ], risk => 'low',
	};
	local *subs::agent_tool_active_gestures = sub { return [ $g ] };
	local *subs::agent_tool_active_definitions = sub { return [] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::setting_grabber = sub {
		my $r = $_[0] || {};
		return 'service' if ($r->{'app'} // '') eq 'programming' && ($r->{'setting'} // '') eq 'pos';
		return 'product' if ($r->{'app'} // '') eq 'vape' && ($r->{'setting'} // '') eq 'pos';
		return undef;
	};
	local *subs::voice_verb_group = sub { return 'system' };
	local *subs::voice_verb_allowed = sub { return 1 };
	local *subs::activity_most_recent = sub { return 'device-1' };

	my $listed = help::gesture_verb_names('guide', 'programming');
	is( scalar @{$listed}, 1, 'a service task is listed in another service appointment' );
	my $not_listed = help::gesture_verb_names('guide', 'vape');
	is( scalar @{$not_listed}, 0, 'but not in a product appointment' );
	my $not_app = help::gesture_verb_names('guide', 'music');
	is( scalar @{$not_app}, 0, 'and not in a built-in app' );

	my $c = FakeController->new;
	my $ok = Manager::guide_verb_execute($c, { action => 'appointment_start' }, { scope_app => 'programming' });
	is( $ok->{'ok'}, 1, 'it runs in another service appointment' );
	is( $ok->{'gesture'}->{'app'}, 'appointment_service', 'and names the pos it is scoped to' );
	my $wrong_pos = Manager::guide_verb_execute($c, { action => 'appointment_start' }, { scope_app => 'vape' });
	is( $wrong_pos->{'ok'}, 0, 'but not a product appointment' );
	my $no = Manager::guide_verb_execute($c, { action => 'appointment_start' }, { scope_app => 'music' });
	is( $no->{'ok'}, 0, 'and not a built-in app' );
}

# ------------------------------------------------------------ the train route
{
	my @train;
	local *subs::agent_tool_gesture_train = sub {
		push @train, { %{ $_[0] || {} } };
		return { ok => 1, name => 'evening_music', uuid => 'g1' };
	};
	my $c = FakeController->new(param => {
		app => 'music', words => 'evening music', steps => encode_json(\@STEPS),
	});
	Manager::action_37719($c);
	is( $c->{'rendered'}->{'ok'}, 1, 'the train route answers ok' );
	is( $c->{'rendered'}->{'name'}, 'evening_music', 'and names the proposal' );
	is( scalar @train, 1, 'it asks once' );
	is( $train[0]->{'app'}, 'music', 'with the app' );
	is( $train[0]->{'question'}, 'evening music', 'with the task words' );
	is( scalar @{ $train[0]->{'steps'} }, 2, 'with the steps' );

	@train = ();
	my $bad = FakeController->new(param => { app => 'music', words => 'x', steps => 'not json' });
	Manager::action_37719($bad);
	is( $bad->{'rendered'}->{'ok'}, 0, 'a non-array steps value is refused' );
	is( scalar @train, 0, 'with no proposal call' );
}

# --------------------------------------------------------------- the client
{
	my $root = root();
	my $page = read_file("$root/public/js/manager/page_agent.js");
	like( $page, qr/function pageAgentRunSteps/, 'the page agent replays steps' );
	like( $page, qr/if \(\$\.isArray\(a\.steps\)\)/, 'pageAgentDo dispatches a step list' );
	like( $page, qr/function pageAgentTrainStart/, 'the watcher starts' );
	like( $page, qr/#jawnos_training_border/, 'the yellow border exists' );
	like( $page, qr/#ffd400/, 'and is yellow' );
	like( $page, qr/PAGE_AGENT_TRAIN_SECRET/, 'secret fields are excluded' );
	like( $page, qr{/manager/help/train}, 'Done posts the training route' );

	my $help = read_file("$root/public/js/manager/help.js");
	like( $help, qr/\.assistant_train, #help_train/, 'both Watch me buttons start the watcher' );

	my $mgr = read_file("$root/templates/manager.html.ep");
	like( $mgr, qr/assistant_train/, 'the associate carries the button' );
	# Watch me moved from the composer into the configuration menu, just above
	# Staged, so the cramped input row no longer hides it.
	my ($cfg_menu) = $mgr =~ /(assistant_config_menu.*?assistant_chat_log)/s;
	like( $cfg_menu, qr/assistant_train/, 'Watch me sits in the configuration menu' );
	like( $cfg_menu, qr/assistant_train.*?assistant_staged_open/s, 'and above Staged' );
	my ($input_row) = $mgr =~ /(assistant_input_row.*?<\/div>)/s;
	like( $input_row, qr/assistant_send/, 'the composer still has its Ask button' );
	unlike( $input_row, qr/assistant_train/, 'and no longer carries Watch me' );

	my $pagejs = read_file("$root/public/js/manager/page_agent.js");
	like( $pagejs, qr/window_app/, 'the watcher records the window it worked in' );
	like( $pagejs, qr/noteWindow/, 'from the element the person interacted with' );
	like( $pagejs, qr/t\.window_app = name/, 'and sends the window\'s own name for the server to key by pos' );
	like( $pagejs, qr/pageAgentTrainOfferTest/, 'Done offers a Test replay' );
	like( $pagejs, qr/#jawnos_training_test/, 'with its own bar' );
	like( $pagejs, qr/appointment_/, 'and a pos-scoped appointment key runs on the front appointment window' );

	# The map's zoom buttons make a zoom teachable (a wheel cannot be recorded).
	my $travel_tpl = read_file("$root/templates/travel/travel.html.ep");
	like( $travel_tpl, qr/id="travel_zoom_in"/, 'the map has a zoom-in control' );
	like( $travel_tpl, qr/id="travel_zoom_out"/, 'the map has a zoom-out control' );
	my ($map_wrap) = $travel_tpl =~ /(id="travel_map_wrap".*?<\/div>)/s;
	like( $map_wrap, qr/id="travel_zoom_in"/, 'the zoom buttons sit over the map' );
	my ($cfg_row) = $travel_tpl =~ /(id="travel_config".*?id="travel_near")/s;
	unlike( $cfg_row, qr/travel_zoom/, 'and not in the configuration bar' );
	my $travel_js = read_file("$root/public/js/manager/travel.js");
	like( $travel_js, qr/#travel_zoom_in/, 'zoom-in is wired' );
	like( $travel_js, qr/#travel_zoom_out/, 'zoom-out is wired' );
	like( $travel_js, qr/function travelZoom/, 'through the map engine' );
	my $helpwin = read_file("$root/templates/apps/help.html.ep");
	like( $helpwin, qr/id="help_train"/, 'the Help window carries the button' );

	my $part29 = read_file("$root/lib/JawnOS/Manager/Part29.pm");
	like( $part29, qr/\$g->\{'steps'\}|steps/, 'the executor knows a step gesture' );
	my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
	like( $ctrl, qr/agent_tool_gesture_train/, 'the train route asks the domain' );
	my $domain = read_file("$root/lib/JawnOS/Domain/AgentTools.pm");
	like( $domain, qr/sub agent_tool_gesture_train/, 'the training creator exists' );
	like( $domain, qr/sub _agent_tool_gesture_app_pos/, 'the server reads an appointment\'s part of speech' );
	like( $domain, qr/appointment_/, 'and keys an appointment gesture by it' );
}

done_testing();
