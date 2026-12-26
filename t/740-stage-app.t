# tests-for: lib/JawnOS/Routes/manager_stage.pm lib/JawnOS/Controller/manager_stage.pm templates/apps/stage.html.ep lib/JawnOS/Routes.pm lib/JawnOS/Domain/Access.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Stage/Mode.pm perl/gb/13_voice_actions_media.pl perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl perl/help/topics_apps.pl templates/start_menu/start_menu.html.ep public/js/manager/manager/05_start_menu.js public/js/manager/windows/01_storage.js public/js/manager/stage.js public/js/manager/stage/01_results.js public/js/manager/stage/02_scene_editor.js public/js/manager/stage/03_device_editor.js public/js/manager/stage/04_wiring.js lib/JawnOS/Manager/Core1_tables_hooks.pm
# covers:    The Stage app: the help topic, the page GUI (run/edit/delete and the
#            two editors), the bundle entry that loads stage.js, the run/page
#            route rows, the access and voice-group classification, the
#            stage/run_scene app action, the store-backed page with its stored
#            scenes and last-run note, the mode resolver result, a no-op run, a
#            late night cap, and a music run that relays the scene's query/machine
#            through the structured Manager::remote_command_execute without
#            searching locally.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource qw(js_source);

my $root = root();

# The domain layer is lazy: load the real definitions before the local stubs
# below, or a later module load would replace a stub mid-test.
subs::preload($_) for qw(ui format_name sound_house_level voice_action_group access_app_for_path setting_grabber setting_setter rightNow signatorial_designer);

require "$root/perl/help.pl";
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

# The store keys runs by the machine's signatorial. A fixed test identity keeps
# the run collection in the test's own row and off the sandbox identity path.
local *subs::signatorial_designer = sub { return 'test-machine' };

# ------------------------------------------------------------------ help topic
my $topic = $help::topic{'stage'};
ok(ref $topic eq 'HASH', 'the help registry has a stage topic');
is($topic->{'app'}, 'stage', 'the topic names the app it explains');
is($topic->{'title'}, 'Stage', 'the title is the on-screen name');
ok(ref $topic->{'body'} eq 'ARRAY' && @{ $topic->{'body'} },
	'the topic has a briefing');
ok(defined $topic->{'prompt'} && length $topic->{'prompt'},
	'and a Guide prompt in on-screen words');
ok(ref $topic->{'controls'} eq 'ARRAY' && @{ $topic->{'controls'} },
	'and a controls list');
ok(-e "$root/templates/apps/stage.html.ep", 'the page the topic names exists');

my $page = read_file("$root/templates/apps/stage.html.ep");
like($page, qr/<div id="stage" app="stage">/, 'the page carries the app mount');
like($page, qr/&subs::ui\('Stage'\)/, 'and the heading');
like($page, qr/&subs::ui\('Scenes'\)/, 'it lists the stored scenes');
unlike($page, qr/The first slice/, 'and no longer calls itself the first slice');
unlike($page, qr/<script\b/, 'no JavaScript rides the page');
like($page, qr/class="stage_new_scene"/, 'the page offers a new-scene control');
like($page, qr/class="stage_scene_run"/, 'a run control on each scene');
like($page, qr/class="stage_scene_edit"/, 'an edit control on each scene');
like($page, qr/class="stage_device_edit"/, 'an edit control on each device');
like($page, qr/class="stage_scene_editor"/, 'a scene editor');
like($page, qr/class="stage_device_editor"/, 'a device editor');
like($page, qr/stage_device_kind_input[\s\S]*heat-pump/, 'the kind list offers a heat pump');
like($page, qr/class="stage_device_brand_input"/, 'the device editor has a brand field');
like($page, qr/class="stage_device_skin_input"/, 'and a skin select');
like($page, qr/<option value="stereo">stereo<\/option>/, 'with the stereo face');
like($page, qr/<option value="heatpump">heatpump<\/option>/, 'and the heat-pump face');
my $device_js = js_source('public/js/manager/stage/03_device_editor.js');
like($device_js, qr/stage_device_brand_input/, 'the editor reads the brand field');
like($device_js, qr/stage_device_skin_input/, 'and the skin select');
like($device_js, qr/'brand', 'skin'/, 'both are basic fields, not advanced JSON');

# A pill bar over four panes: Mixer, Scenes, Devices and Remote. Scenes is the
# pane a reader lands on; Mixer and Remote hold the empty containers their own
# scripts fill.
like($page, qr/<div class="stage_pills"[^>]*role="tablist"/, 'the page has a pill bar');
for my $pill (qw(mixer scenes devices remote)) {
	like($page, qr/<button[^>]*class="stage_pill[^"]*"[^>]*data-pill="$pill"/,
		"the pill bar has the $pill pill");
}
like($page, qr/<div class="stage_pane[^"]*" data-pill="mixer" id="stage_mixer"><\/div>/,
	'the Mixer pill is an empty container');
like($page, qr/<div class="stage_pane[^"]*" data-pill="remote" id="stage_remote"><\/div>/,
	'the Remote pill is an empty container');
like($page, qr/<div class="stage_pane is-active" data-pill="scenes" id="stage_scenes">/,
	'Scenes is the pane a no-script reader lands on');
like($page, qr/<div class="stage_pane" data-pill="devices" id="stage_devices">/,
	'Devices is its own pane');
like($page, qr/class="stage_pane is-active" data-pill="scenes"[\s\S]*class="stage_scenes"/,
	'the stored scene list stays in the Scenes pane');
like($page, qr/id="stage_devices"[\s\S]*class="stage_devices"/,
	'the device list stays in the Devices pane');
# The run/command result is page level, not inside a pane, so a Command sent
# from Devices is seen while Devices is open and a scene Run is seen from Scenes.
like($page, qr/class="stage_pills"[\s\S]*class="stage_result"[\s\S]*id="stage_mixer"/,
	'the run/command result sits outside the panes, visible from every pill');

ok(-e "$root/public/js/manager/stage.js", 'the Stage app script exists');
my $stage_js = js_source('public/js/manager/stage.js');
like($stage_js, qr/function stageInit\b/, 'the script has the init hook');
like($stage_js, qr{url: '/manager/stage/scene'}, 'and saves a scene through its route');
like($stage_js, qr{url: '/manager/stage/device'}, 'and saves a device through its route');
like($stage_js, qr{url: '/manager/stage/run'}, 'and runs a scene through its route');
like($stage_js, qr/function stageShowPill\b/, 'the shell switches panes by pill');
like($stage_js, qr/data-pill=/, 'using the pill name on the button and the pane');
like($stage_js, qr/typeof stageMixerInit === 'function'/, 'the Mixer init is called only when it exists');
like($stage_js, qr/typeof stageRemoteInit === 'function'/, 'and the Remote init only when it exists');
like($stage_js, qr/\bstageMixerInit\(\)/, 'the shell calls stageMixerInit');
like($stage_js, qr/\bstageRemoteInit\(\)/, 'the shell calls stageRemoteInit');
like($stage_js, qr/stagePillInit\('mixer'\)/, 'Mixer is asked to start with the page');
like($stage_js, qr/stagePillInit\('remote'\)/, 'and so is Remote');
like($page, qr/class="stage_rooms"/, 'the page has a rooms section');
like($page, qr/class="stage_room_cards"/, 'with a room card holder');
like($page, qr/class="stage_all_off"/, 'and an All off control');
like($stage_js, qr/function stageRenderRooms\b/, 'the script renders room cards');
like($stage_js, qr{url: '/manager/stage/state'}, 'reading rooms and now-playing from the state route');
like($stage_js, qr/scene: 'all_off'/, 'and All off runs the all_off scene');

my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/stage\.js}, 'the manager bundle loads the Stage script');
my $menu = read_file("$root/public/js/manager/manager/05_start_menu.js");
like($menu, qr/stageInit\(\)/, 'the Stage opener starts the editor after the window is made');

# --------------------------------------------------------------- routes/actions
my %route;
foreach my $row ( @{ JawnOS::Routes->table } ) {
	$route{ lc($row->[1]) . ' ' . $row->[2] } = [ $row->[0], $row->[3], $row->[4] ];
}
my $get = $route{'get /manager/stage'};
ok($get, 'GET /manager/stage is registered');
is($get ? $get->[0] : undef, 53100, 'and names route 53100');
is($get ? $get->[1] : undef, 'action_53100', 'the page action');
is($get ? $get->[2] : undef, 'manager_stage', 'from the manager_stage module');

my $post = $route{'post /manager/stage/run'};
ok($post, 'POST /manager/stage/run is registered');
is($post ? $post->[0] : undef, 53101, 'and names route 53101');
is($post ? $post->[1] : undef, 'action_53101', 'the run action');
is($post ? $post->[2] : undef, 'manager_stage', 'from the manager_stage module');

my $delete = $route{'post /manager/stage/delete'};
ok($delete, 'POST /manager/stage/delete is registered');
is($delete ? $delete->[0] : undef, 53107, 'and names route 53107');
is($delete ? $delete->[1] : undef, 'action_53107', 'the delete action');
is($delete ? $delete->[2] : undef, 'manager_stage', 'from the manager_stage module');

ok(defined &Manager::action_53100, 'the page action is defined');
ok(defined &Manager::action_53101, 'the run action is defined');
ok(defined &Manager::action_53107, 'the delete action is defined');

# ------------------------------------------------------------- access / voice
is(subs::access_app_for_path('/manager/stage'), 'stage', 'the page is the stage permission');
is(subs::access_app_for_path('/manager/stage/run'), 'stage', 'the run route is the stage permission');
is(subs::access_app_for_path('/manager/stage/delete'), 'stage', 'the delete route is the stage permission');
is(subs::voice_action_group({ app => 'stage' }), 'house',
	'Stage actions belong to the house voice group, not records');

# -------------------------------------------------------------- app action row
my ($action) = grep {
	($_->{'app'} // '') eq 'stage' && ($_->{'do'} // '') eq 'run_scene'
} @gb::app_actions;
ok($action, 'the app-action registry declares stage/run_scene');
is($action ? $action->{'kind'} : undef, 'write', 'running a scene is a write');
is($action ? lc($action->{'method'} || '') : undef, 'post', 'it posts');
is($action ? $action->{'route'} : undef, '/manager/stage/run',
	'to the run route');
is($action ? $action->{'confirm'} : undef, 'I can run that scene. Confirm it and I will.',
	'and waits for a confirmation');
ok(ref $action && ref $action->{'speech'} eq 'CODE', 'it carries a speech sub');

is_deeply(
	[ sort keys %{ ($action && ref $action->{'params'} eq 'HASH') ? $action->{'params'} : {} } ],
	[ sort qw(scene room mode requested music_query machine force late_night) ],
	'only the declared parameters are offered to the model',
);
is_deeply(($action && ref $action->{'required'} eq 'HASH') ? $action->{'required'} : {},
	{}, 'no parameter is required');

# The generated data row carries the same contract.
my ($generated) = grep {
	($_->{'app'} // '') eq 'stage' && ($_->{'do'} // '') eq 'run_scene'
} @gb::app_actions_generated;
ok($generated, 'the generated registry carries stage/run_scene');
is($generated ? $generated->{'route'} : undef, '/manager/stage/run',
	'with the same route');
is($generated ? ($generated->{'speaks'} ? 1 : 0) : undef, 1,
	'and marks that it speaks');

# ------------------------------------------------------------------ the speech
my $speech = $action->{'speech'}->(
	{
		scene => 'watch_movie', room => 'living room',
		mode  => { ok => 1, volume => 30 },
		music => { ok => 1, speech => 'Playing the film on the living room machine.' },
	},
	{},
);
like($speech, qr/watch movie/i, 'the speech names the scene');
like($speech, qr/living room/i, 'and the room');
like($speech, qr/Playing the film/, 'and what is playing');

my $failed = $action->{'speech'}->(
	{
		scene => 'music_in_the_kitchen', room => 'kitchen',
		mode  => { ok => 1, volume => 35 },
		music => { ok => 0, speech => 'I could not find a reachable machine called "kitchen".' },
	},
	{},
);
like($failed, qr/could not be played/, 'a failed music step says it could not play');
like($failed, qr/reachable machine/, 'and repeats the reason');

my $blocked = $action->{'speech'}->(
	{ scene => 'party', mode => { ok => 1, blocked => 1 } },
	{},
);
like($blocked, qr/blocking sound/, 'a blocked run says the house is blocking sound');

# --------------------------------------------------------------- the controller
{
	package FakeStageC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef, template => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = ref $args{'json'} eq 'HASH' ? $args{'json'} : undef;
		return $self;
	}
	sub render_to_string {
		my ($self, %args) = @_;
		$self->{'render'} = { %args };
		$self->{'template'} = $args{'template'};
		return '<div id="stage" app="stage"></div>';
	}
}
package main;

# The page action asks for one window and passes the sample list and note.
{
	my ($spec, $window_timestamp);
	local *subs::ui = sub { return $_[0] };
	local *Manager::window_maker = sub {
		my ($s, $ts) = @_;
		$spec = $s;
		$window_timestamp = $ts;
		return { app => $s->{'app'}, contents => $s->{'contents'} };
	};
	my $c = FakeStageC->new({ timestamp => 123456, user_agent => 'test-agent' });
	Manager::action_53100($c);
	is($c->{'template'}, 'apps/stage', 'action_53100 renders the stage page');
	is($c->{'render'}{'scenes'}[0]{'name'}, 'watch_movie', 'the page is handed the stored scenes');
	ok((grep { ($_->{'name'} // '') eq 'music_in_the_kitchen' } @{ $c->{'render'}{'scenes'} || [] }),
		'including the kitchen scene');
	like($c->{'render'}{'note'}, qr/No scene has run/, 'and the last-run note');
	ok(!ref $spec || ($spec->{'app'} // '') eq 'stage', 'the window is the Stage app');
	is($c->{'json'}{'window'}{'app'}, 'stage', 'the answer wraps the window');
	is($window_timestamp, 123456, 'and carries the request timestamp');
}

# A no-op run resolves the mode and returns an empty step list.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my $c = FakeStageC->new({
		scene => 'watch_movie', room => 'living room', mode => 'movie',
	});
	Manager::action_53101($c);
	my $j = $c->{'json'};
	ok($j->{'ok'}, 'a plain run succeeds');
	is($j->{'scene'}, 'watch_movie', 'the scene is echoed');
	is($j->{'room'}, 'living room', 'the room is echoed');
	is($j->{'mode'}{'mode'}, 'movie', 'the resolver names the room mode');
	is($j->{'mode'}{'volume'}, 30, 'movie resolves to its base level');
	is_deeply($j->{'steps'}, [], 'a no-op run has no steps');
	ok(!exists $j->{'music'}, 'and no music result without a query');
}

# A content overlay and the late-night cap use the landed resolver.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my $c = FakeStageC->new({
		scene => 'watch_movie', room => 'living room', mode => 'movie',
		requested => 'action', late_night => '1',
	});
	Manager::action_53101($c);
	my $j = $c->{'json'};
	is($j->{'mode'}{'volume'}, 25, 'the night cap holds action audio at 25');
	is($j->{'mode'}{'values'}{'bass'}, 2, 'the action bass survives the cap');
}

# A muted house blocks the run with no volume.
{
	local *subs::sound_house_level = sub { return 'mute' };
	my $c = FakeStageC->new({ scene => 'party', mode => 'party' });
	Manager::action_53101($c);
	my $j = $c->{'json'};
	ok($j->{'ok'}, 'a blocked run is still a resolved answer');
	ok($j->{'mode'}{'blocked'}, 'the resolver reports the block');
	ok(!defined $j->{'mode'}{'volume'}, 'and writes no volume');
}

# A music run relays the scene's query and machine, and never searches here.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my @calls;
	my $local_search = 0;
	local *Manager::remote_command_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return { ok => 1, speech => 'Playing Elliott Smith on the kitchen machine.',
			machine => 'kitchen', path => '/music/play_search' };
	};
	local *Manager::help_music_file = sub { $local_search++; return {}; };

	my $c = FakeStageC->new({
		scene => 'music_in_the_kitchen', room => 'kitchen', mode => 'music',
		music_query => 'Elliott Smith', machine => 'kitchen',
	});
	Manager::action_53101($c);
	my $j = $c->{'json'};

	ok($j->{'ok'}, 'the music run succeeds');
	is(scalar @calls, 1, 'one remote command is sent');
	is($calls[0]{'action'}{'action'}, 'play_music', 'it is the named-play action');
	is($calls[0]{'action'}{'query'}, 'Elliott Smith', 'with the scene\'s query');
	is($calls[0]{'action'}{'machine'}, 'kitchen', 'and the scene\'s machine');
	ok($calls[0]{'opts'}{'structured'}, 'the run asks for the structured result');
	is($j->{'music'}{'ok'}, 1, 'the music result is marked ok');
	is($j->{'music'}{'speech'}, 'Playing Elliott Smith on the kitchen machine.',
		'its speech is carried in the result');
	is($local_search, 0, 'nothing searches this machine');
}

# A remote failure is reported rather than claimed as a play.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my @opts;
	local *Manager::remote_command_execute = sub {
		my ($c, $action, $opts) = @_;
		push @opts, $opts;
		return { ok => 0,
			error => 'I could not find a reachable machine called "kitchen".',
			speech => 'I could not find a reachable machine called "kitchen".' };
	};
	my $c = FakeStageC->new({
		scene => 'music_in_the_kitchen', room => 'kitchen', mode => 'music',
		music_query => 'Elliott Smith', machine => 'kitchen',
	});
	Manager::action_53101($c);
	my $j = $c->{'json'};
	ok($opts[0]{'structured'}, 'the refusal asks for the structured result');
	is($j->{'ok'}, 0, 'a failed relay makes the run unsuccessful');
	is($j->{'music'}{'ok'}, 0, 'the music result is not ok');
	like($j->{'music'}{'speech'}, qr/reachable machine/, 'and the reason is carried');
}

done_testing();
