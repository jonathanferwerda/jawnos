# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/help.js public/js/chunks/assistant.js
# covers:    Automatic gesture capture. A browser thumbs-up on a successful page
#            action sends the action, the question and the app to the feedback
#            route; agent_tool_gesture_propose validates only the closed page
#            verbs (press/click/key/select/focus/hover/scroll), derives a name
#            from the question, refuses duplicates, and creates a proposed
#            gesture. A fill/type/read is never captured. The browser keeps the
#            page action by turn and posts it with the verdict; the associate and
#            the Help window both do so.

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

require JawnOS::Domain::Loader;
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::preload($_) for qw(
	agent_tool_kinds agent_tool_gesture_validate agent_tool_gesture_propose
	agent_tool_create agent_tool_get agent_tool_list agent_tool_hash
	db_select db_insert db_update setting_grabber setting_setter
	rightNow jawn_version random_string_creator unformat_name
	guide_turn_verdict guide_turn_prune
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

my $press = {
	do => 'press', target => 'music_list_view',
	expect => { target => 'video', attr => 'theatre_mode', equals => 'on' },
};

# ------------------------------------------------------------ the proposal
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
	local *subs::unformat_name = sub { return defined $_[0] ? lc($_[0]) : '' };

	my $made = subs::agent_tool_gesture_propose({
		requested_by => 'guide',
		app => 'music',
		question => 'go to theatre mode',
		action => $press,
	});
	ok( $made->{'ok'}, 'a successful press is proposed as a gesture' );
	is( $made->{'name'}, 'music_theatre_mode', 'the name comes from the app and the question' );

	my $row = subs::agent_tool_get($made->{'uuid'});
	is( $row->{'kind'}, 'gesture', 'the row is a gesture' );
	is( $row->{'status'}, 'proposed', 'and is only proposed' );
	my $spec = ref $row->{'spec'} eq 'HASH' ? $row->{'spec'} : decode_json($row->{'spec'});
	is( $spec->{'app'}, 'music', 'the app is stored' );
	is( $spec->{'action'}->{'do'}, 'press', 'the action verb is stored' );
	is( $spec->{'action'}->{'target'}, 'music_list_view', 'the anchor is stored' );
	is( $spec->{'action'}->{'expect'}->{'attr'}, 'theatre_mode', 'and its expect' );
	is_deeply( $spec->{'surfaces'}, [ 'guide', 'associate', 'voice' ], 'and it defaults to all three surfaces' );

	my $again = subs::agent_tool_gesture_propose({
		requested_by => 'guide', app => 'music', question => 'go to theatre mode', action => $press,
	});
	is( $again->{'error'}, 'already_noted', 'the same action is not proposed twice' );

	my $fill = subs::agent_tool_gesture_propose({
		requested_by => 'guide', app => 'music', question => 'fill the title',
		action => { do => 'fill', target => 'title', value => 'x' },
	});
	is( $fill->{'error'}, 'not_a_gesture', 'a fill is never captured' );

	my $read = subs::agent_tool_gesture_propose({
		requested_by => 'guide', app => 'music', question => 'read the title',
		action => { do => 'read', target => 'title' },
	});
	is( $read->{'error'}, 'not_a_gesture', 'a read is never captured' );

	my $no_anchor = subs::agent_tool_gesture_propose({
		requested_by => 'guide', app => 'music', question => 'do something',
		action => { do => 'press' },
	});
	is( $no_anchor->{'error'}, 'not_a_gesture', 'a press with no anchor is refused' );

	my $no_app = subs::agent_tool_gesture_propose({
		requested_by => 'guide', app => '', question => 'go to theatre mode', action => $press,
	});
	is( $no_app->{'error'}, 'not_a_gesture', 'a gesture with no app is refused' );

	# A different action with the same question takes the next free name.
	my $second = subs::agent_tool_gesture_propose({
		requested_by => 'guide', app => 'music', question => 'go to theatre mode',
		action => { do => 'press', target => 'music_shuffle' },
	});
	ok( $second->{'ok'}, 'a different control is proposed' );
	is( $second->{'name'}, 'music_theatre_mode_2', 'and the name is suffixed' );
}

# ------------------------------------------------------- the feedback route
{
	my @propose;
	local *subs::guide_turn_verdict = sub { return 1 };
	local *subs::guide_turn_prune = sub { return 0 };
	local *subs::agent_tool_gesture_propose = sub {
		push @propose, { %{ $_[0] || {} } };
		return { ok => 1, name => 'music_theatre_mode', uuid => 'g1' };
	};

	my $c = FakeController->new(param => {
		good => 1, turn => 'turn-1', app => 'music', question => 'go to theatre mode',
		action => encode_json($press),
	});
	Manager::action_34799($c);
	is( $c->{'rendered'}->{'ok'}, 1, 'a good verdict answers ok' );
	is( $c->{'rendered'}->{'gesture'}, 'music_theatre_mode', 'and names the proposed gesture' );
	is( scalar @propose, 1, 'the proposal was asked for once' );
	is( $propose[0]->{'app'}, 'music', 'with the app' );
	is( $propose[0]->{'question'}, 'go to theatre mode', 'with the question' );
	is( $propose[0]->{'action'}->{'target'}, 'music_list_view', 'with the page action' );

	@propose = ();
	my $bad = FakeController->new(param => {
		good => 0, turn => 'turn-2', app => 'music', question => 'go to theatre mode',
		action => encode_json($press),
	});
	Manager::action_34799($bad);
	ok( !exists $bad->{'rendered'}->{'gesture'}, 'a bad verdict proposes nothing' );
	is( scalar @propose, 0, 'and asks for nothing' );

	@propose = ();
	my $plain = FakeController->new(param => {
		good => 1, turn => 'turn-3', question => 'hello', answer => 'hi',
	});
	Manager::action_34799($plain);
	is( $plain->{'rendered'}->{'ok'}, 1, 'a verdict with no page action still answers ok' );
	ok( !exists $plain->{'rendered'}->{'gesture'}, 'and proposes nothing' );
	is( scalar @propose, 0, 'with no proposal call' );
}

# --------------------------------------------------------------- the client
{
	my $root = root();
	my $help = read_file("$root/public/js/manager/help.js");
	like( $help, qr/function jawnosGestureRemember\(turn, action\)/, 'the Help window remembers a page action by turn' );
	like( $help, qr/function jawnosGestureAction\(turn\)/, 'and can look it up for the verdict' );
	like( $help, qr/jawnosGestureRemember\(turn, a\)/, 'the page action is recorded before it runs' );
	like( $help, qr/a\.app = pageAgentApp\(panel\)/, 'a page action with no app takes the window app' );
	like( $help, qr/action: act \? JSON\.stringify\(act\) : ''/, 'the verdict posts the action' );
	like( $help, qr/noted that control as a gesture/, 'and says when it was noted' );

	my $mgr = read_file("$root/public/js/chunks/assistant.js");
	like( $mgr, qr/jawnosGestureAction\(turn\)/, 'the associate reads the same per-turn action' );
	like( $mgr, qr/action: act \? JSON\.stringify\(act\) : ''/, 'and posts it with its verdict' );
	like( $mgr, qr/Noted as a gesture to approve/, 'and notes the proposal on its bar' );

	my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
	like( $ctrl, qr/agent_tool_gesture_propose/, 'the feedback route proposes from a good page turn' );
}

done_testing();
