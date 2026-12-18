# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm perl/help.pl public/js/manager/help.js public/js/chunks/console_router.js public/js/manager/page_agent.js public/js/manager/configure/15_agent_tools.js
# covers:    The gesture kind: a closed page action a person approves and merges,
#            appended to __president/agent_gestures. The validator refuses a
#            selector, a non-page verb and a bad expect; create/approve/merge/
#            disable round-trips; the Guide prompt lists the name; a screen turn
#            gets the ready page action back, and a voice turn sends the same
#            action as pageAgentRun to the last active screen. The browser runs
#            it through pageAgentDo and the console router; the panel names the
#            kind.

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
	agent_tool_kinds agent_tool_gesture_validate agent_tool_create
	agent_tool_transition agent_tool_get agent_tool_merge
	agent_tool_active_gestures agent_tool_disable agent_tool_hash
	db_select db_insert db_update setting_grabber setting_setter
	rightNow jawn_version random_string_creator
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
			if (defined $want) {
				$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
			}
			else {
				$match = 0 if defined $row->{$key};
			}
			last unless $match;
		}
		push @out, { %{$row} } if $match;
	}
	return FakeResult->new(\@out);
}

my $music_gesture = {
	name => 'music_theatre',
	app => 'music',
	action => {
		do => 'press',
		target => 'music_list_view',
		expect => { target => 'video', attr => 'theatre_mode', equals => 'on' },
	},
	words => 'theatre mode',
	desc => 'switch Music between the theatre and the list',
	surfaces => [ 'guide', 'associate', 'voice' ],
};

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
				my $want = $params->{$key};
				$match = 0 unless defined $want && defined $row->{$key} && $row->{$key} eq $want;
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
	local *subs::unformat_name = sub { return defined $_[0] ? lc($_[0]) : '' };

	ok( scalar( grep { $_ eq 'gesture' } subs::agent_tool_kinds() ), 'gesture is a kind' );

	my $valid = subs::agent_tool_gesture_validate($music_gesture);
	ok( $valid->{'ok'}, 'a press gesture with an expect validates' );
	is( $valid->{'hash'}, subs::agent_tool_hash($valid->{'spec'}), 'the validator returns the canonical hash' );
	is_deeply( $valid->{'spec'}->{'surfaces'}, [ 'guide', 'associate', 'voice' ], 'surfaces are carried' );
	is( $valid->{'spec'}->{'action'}->{'expect'}->{'attr'}, 'theatre_mode', 'the expect is carried' );

	my $default = subs::agent_tool_gesture_validate({
		%{$music_gesture}, surfaces => undef,
	});
	is_deeply( $default->{'spec'}->{'surfaces'}, [ 'guide', 'associate', 'voice' ],
		'an unnamed surface list defaults to all three' );

	my @refused = (
		[ { %{$music_gesture}, action => { do => 'run_command', target => 'x' } }, 'bad_do' ],
		[ { %{$music_gesture}, action => { do => 'press', target => '#music_list_view' } }, 'bad_target' ],
		[ { %{$music_gesture}, action => { do => 'press', target => 'div > img' } }, 'bad_target' ],
		[ { %{$music_gesture}, action => { do => 'key' } }, 'key_needs_key' ],
		[ { %{$music_gesture}, action => { do => 'press', target => 'x', expect => { selector => 'x' } } }, 'bad_expect' ],
		[ { %{$music_gesture}, action => { do => 'press', target => 'x', expect => { attr => { nested => 1 } } } }, 'bad_expect' ],
		[ { %{$music_gesture}, surfaces => ['phone'] }, 'bad_surfaces' ],
		[ { %{$music_gesture}, risk => 'wild' }, 'bad_risk' ],
		[ { %{$music_gesture}, name => 'Bad Name' }, 'bad_name' ],
		[ { %{$music_gesture}, app => '' }, 'bad_app' ],
	);
	foreach my $case (@refused) {
		my ($spec, $error) = @{$case};
		my $got = subs::agent_tool_gesture_validate($spec);
		is( $got->{'error'}, $error, 'refused: ' . $error );
	}

	my $created = subs::agent_tool_create({
		requested_by => 'guide', kind => 'gesture', spec => $music_gesture,
	});
	ok( $created->{'ok'}, 'the Guide creates a proposed gesture' );
	my $uuid = $created->{'uuid'};
	my $row = subs::agent_tool_get($uuid);
	is( $row->{'kind'}, 'gesture', 'the row is a gesture' );
	is( $row->{'status'}, 'proposed', 'and starts proposed' );
	is( $row->{'app'}, 'music', 'with its app' );

	ok( subs::agent_tool_transition($uuid, 'approved', 'person')->{'ok'}, 'a person approves it' );
	my $merged = subs::agent_tool_merge($uuid, {});
	ok( $merged->{'ok'}, 'a person merges it' );
	my $active = subs::agent_tool_active_gestures();
	is( scalar @{$active}, 1, 'one active gesture' );
	is( $active->[0]->{'name'}, 'music_theatre', 'the active name is the stored one' );
	is( $active->[0]->{'action'}->{'do'}, 'press', 'and the stored action' );

	ok( subs::agent_tool_disable($uuid)->{'ok'}, 'a person disables it' );
	is( scalar @{ subs::agent_tool_active_gestures() }, 0, 'the disabled gesture is no longer active' );
}

# ------------------------------------------------------- prompt and executor
{
	my @sent;
	local *subs::agent_tool_active_gestures = sub { return [ { %{$music_gesture}, risk => 'low' } ] };
	local *subs::agent_tool_active_definitions = sub { return [] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::setting_grabber = sub { return undef };
	local *subs::voice_verb_group = sub { return 'system' };
	local *subs::voice_verb_allowed = sub { return 1 };
	local *subs::activity_most_recent = sub { return 'device-1' };
	local *Websocket::send = sub { push @sent, $_[1]; return 1 };
	local *Websocket::console_command = sub { return { cmd => $_[0], args => [ @_[1 .. $#_] ] } };

	ok( help::gesture_visible_on($music_gesture, 'voice'), 'a gesture is offered on a surface it declares' );
	ok( help::gesture_visible_on({ %{$music_gesture}, surfaces => ['guide'] }, 'voice'),
		'and a guide gesture is available to the voice' );
	ok( !help::gesture_visible_on({ %{$music_gesture}, surfaces => ['peer'] }, 'voice'),
		'while a surface the voice does not share stays out' );

	my $names = help::live_verb_names('voice');
	ok( $names->{'music_theatre'}, 'the gesture name is in the voice allow-list' );
	like( help::live_ability_lines('voice'), qr/LEARNED GESTURES[\s\S]*music_theatre/,
		'the prompt lists it as a learned gesture' );
	like( help::learned_tool_lines(1, 'voice'), qr/\{"action":"music_theatre"\}/,
		'and offers the action name' );

	my $c = FakeController->new;
	my $screen = Manager::guide_verb_execute($c, { action => 'music_theatre' });
	is( ref $screen, 'HASH', 'a screen gesture returns a structure, not a flattened sentence' );
	is( $screen->{'ok'}, 1, 'the screen gesture is ok' );
	is( $screen->{'gesture'}->{'action'}, 'page', 'it is a page action' );
	is( $screen->{'gesture'}->{'do'}, 'press', 'with the stored do' );
	is( $screen->{'gesture'}->{'target'}, 'music_list_view', 'and the stored anchor' );
	is( $screen->{'gesture'}->{'app'}, 'music', 'and the app its window is found by' );
	is( $screen->{'gesture'}->{'gesture'}, 'music_theatre', 'and the name for the ledger' );

	my $voice = Manager::guide_verb_execute($c, { action => 'music_theatre' }, {
		voice => 1, voice_controls => { level => 'full', types => {} },
	});
	is( ref $voice, 'HASH', 'a voice gesture answers with a speech structure' );
	is( $voice->{'ok'}, 1, 'the voice gesture is ok' );
	like( $voice->{'speech'}, qr/sent|screen/i, 'and says it went to the screen' );
	is( scalar @sent, 1, 'one console command was sent' );
	is( $sent[0]->{'console'}->{'cmd'}, 'pageAgentRun', 'the command is pageAgentRun' );
	is( $sent[0]->{'console'}->{'args'}->[0]->{'device_uuid'}, 'device-1',
		'and it targets the last active screen' );
}

# ------------------------------------------------------------ the controller
{
	local *Manager::guide_verb_execute = sub {
		return {
			ok => 1,
			gesture => { action => 'page', do => 'press', target => 'music_list_view', app => 'music', gesture => 'music_theatre' },
			speech => 'Switched the picture.',
		};
	};
	my $c = FakeController->new(param => {
		action => encode_json({ action => 'music_theatre' }),
		turn => '', app => 'music',
	});
	Manager::action_36856($c);
	is( $c->{'rendered'}->{'ok'}, 1, 'the verb route answers ok' );
	is( $c->{'rendered'}->{'gesture'}->{'do'}, 'press', 'and hands the page action to the browser' );
	is( $c->{'rendered'}->{'observation'}, 'Switched the picture.', 'with the speech as the observation' );
}

# --------------------------------------------------------------- the client
{
	my $root = root();
	my $helpjs = read_file("$root/public/js/manager/help.js");
	like( $helpjs, qr/r\.gesture/, 'the browser reads a gesture from the verb route' );
	like( $helpjs, qr/pageAgentDo\(r\.gesture/, 'and runs it through the page agent' );
	my $router = read_file("$root/public/js/chunks/console_router.js");
	like( $router, qr/pageAgentRun: function \(a\)/, 'the console router carries pageAgentRun' );
	like( $router, qr/not this device/, 'and refuses a command aimed at another screen' );
	my $page = read_file("$root/public/js/manager/page_agent.js");
	like( $page, qr/function pageAgentRootForApp\(app\)/, 'the page agent can find an app window by name' );
	like( $page, qr/pageAgentRootForApp\(a\.app\)/, 'and a gesture runs against its own app' );
	my $panel = read_file("$root/public/js/manager/configure/15_agent_tools.js");
	like( $panel, qr/kind === 'gesture'/, 'the QA panel knows the gesture kind' );
	like( $panel, qr/Gesture/, 'and names it on the row' );
}

done_testing();
