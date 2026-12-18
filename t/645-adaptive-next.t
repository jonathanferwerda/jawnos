# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Records2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm perl/help.pl public/js/manager/help.js
# covers:    App-scoped gestures, parameterised gestures and the coding consult.
#            A gesture's slots are preserved through create, approve, merge and
#            the active read; the executor fills a value slot and refuses a
#            missing value or another app's gesture. The prompt lists only the
#            app's gestures. consult_coding asks the Coding agent with the full
#            read-phase toolset and batched reads, never writes or files a
#            proposal, and is screen-only.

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
	agent_tool_gesture_validate agent_tool_create agent_tool_transition
	agent_tool_get agent_tool_merge agent_tool_active_gestures agent_tool_hash
	agent_tool_list db_select db_insert db_update setting_grabber setting_setter
	rightNow jawn_version random_string_creator unformat_name
	agent_tool_active_definitions agent_tool_active_bindings
	coding_consult error_watch_repo error_watch_rel error_watch_path
	watch_tokens_add evaluation_model_call_with_fallback ai_role_thinking_effective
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
my $merged_gesture;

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

my $slot_spec = {
	name => 'seek_music',
	app => 'music',
	slots => { percent => { type => 'number', min => 0, max => 100 } },
	action => { do => 'fill', target => 'video_position', value => { slot => 'percent' } },
	words => 'seek the music',
	desc => 'seek the music player',
	surfaces => [ 'guide', 'associate', 'voice' ],
};

# --------------------------------------------------- slots through the lifecycle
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

	my $valid = subs::agent_tool_gesture_validate($slot_spec);
	ok( $valid->{'ok'}, 'a parameterised gesture validates' );
	is( $valid->{'spec'}->{'slots'}->{'percent'}->{'type'}, 'number', 'the slot type is stored' );
	is( $valid->{'spec'}->{'action'}->{'value'}->{'slot'}, 'percent', 'the value slot reference is stored' );

	my $undeclared = subs::agent_tool_gesture_validate({
		%{$slot_spec}, action => { do => 'fill', target => 'x', value => { slot => 'nope' } },
	});
	is( $undeclared->{'error'}, 'bad_slot', 'an undeclared slot is refused' );

	my $bad_slots = subs::agent_tool_gesture_validate({
		%{$slot_spec}, slots => { percent => { type => 'number', min => 'low' } },
	});
	is( $bad_slots->{'error'}, 'bad_slots', 'a non-numeric number bound is refused' );

	my $made = subs::agent_tool_create({
		requested_by => 'guide', kind => 'gesture', spec => $slot_spec,
	});
	ok( $made->{'ok'}, 'the gesture is created' );
	ok( subs::agent_tool_transition($made->{'uuid'}, 'approved', 'person')->{'ok'}, 'approved' );
	ok( subs::agent_tool_merge($made->{'uuid'}, {})->{'ok'}, 'merged' );
	my $active = subs::agent_tool_active_gestures();
	is( scalar @{$active}, 1, 'one active gesture' );
	$merged_gesture = $active->[0];
	is( $merged_gesture->{'slots'}->{'percent'}->{'type'}, 'number', 'merge keeps the slots' );
	is( $merged_gesture->{'action'}->{'value'}->{'slot'}, 'percent', 'and the slot reference' );
}

# ---------------------------------------------------- prompt and execution
{
	local *subs::agent_tool_active_gestures = sub { return [ $merged_gesture ] };
	local *subs::agent_tool_active_definitions = sub { return [] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::setting_grabber = sub { return undef };
	local *subs::guide_rules_read = sub { return [] };
	local *subs::voice_verb_group = sub { return 'system' };
	local *subs::voice_verb_allowed = sub { return 1 };
	local *subs::activity_most_recent = sub { return 'device-1' };

	my $c = FakeController->new;
	my $run = Manager::guide_verb_execute($c, { action => 'seek_music', percent => 42 });
	is( ref $run, 'HASH', 'a parameterised gesture returns a structure' );
	is( $run->{'gesture'}->{'value'}, 42, 'the slot is filled from the model argument' );
	is( $run->{'gesture'}->{'do'}, 'fill', 'and the page action is intact' );

	my $missing = Manager::guide_verb_execute($c, { action => 'seek_music' });
	is( $missing->{'ok'}, 0, 'a missing slot is refused' );
	like( $missing->{'error'}, qr/percent/, 'and names the value' );

	my $wrong_app = Manager::guide_verb_execute($c, { action => 'seek_music', percent => 42 }, { scope_app => 'budget' });
	is( $wrong_app->{'ok'}, 0, 'another app may not run the gesture' );
	like( $wrong_app->{'error'}, qr/different app/, 'and says so' );

	is( scalar @{ help::gesture_verb_names('guide', 'music') }, 1, 'the gesture is listed for its app' );
	is( scalar @{ help::gesture_verb_names('guide', 'budget') }, 0, 'and not for another app' );
	like( help::gesture_prompt_facts($merged_gesture), qr/percent/, 'the prompt facts name the slot' );
	like( help::learned_tool_lines(1, 'guide', 'music'), qr/\{"action":"seek_music","percent":"\.\.\."\}/,
		'and the action example carries the slot' );

	my $music_prompt = help::actions_prompt(undef, 0, '', undef, 'guide', 'music');
	my $budget_prompt = help::actions_prompt(undef, 0, '', undef, 'guide', 'budget');
	like( $music_prompt, qr/seek_music/, 'the Music prompt lists it' );
	unlike( $budget_prompt, qr/seek_music/, 'the Budget prompt does not' );

	my @consult;
	local *subs::coding_consult = sub {
		push @consult, [ @_ ];
		return { ok => 1, text => 'The theatre control is music_list_view.', steps => [], model => 'fake' };
	};
	my $answer = Manager::guide_verb_execute($c, {
		action => 'consult_coding', question => 'how do I switch theatre mode?',
	});
	is( $answer->{'ok'}, 1, 'the consult answers' );
	like( $answer->{'speech'}, qr/music_list_view/, 'with the Coding agent words' );
	ok( scalar( grep { $_ eq 'consult_coding' } keys %{ help::live_verb_names('guide') } ),
		'the Guide may choose consult_coding' );
	like( help::actions_prompt(undef, 0, '', undef, 'guide'), qr/consult_coding/,
		'the screen prompt offers the consult' );
	like( help::actions_prompt(undef, 0, '', undef, 'voice'), qr/consult_coding/,
		'the voice prompt offers the consult too' );
}

# --------------------------------------------------------- the consult loop
{
	my @replies = (
		encode_json({ action => 'read', path => 'docs/agent-tools.md' }),
		encode_json({ action => 'done', text => 'The theatre control is music_list_view.' }),
	);
	local *subs::setting_grabber = sub {
		my $s = shift;
		return 'fake-model' if (($s->{'setting'} // '') eq 'coding_assistant');
		return undef;
	};
	local *subs::ai_role_thinking_effective = sub { return 0 };
	local *subs::watch_tokens_add = sub { return 0 };
	local *subs::error_watch_repo = sub { return root() };
	local *subs::error_watch_path = sub {
		my $rel = shift; $rel =~ s{^/+}{}; return root() . '/' . $rel;
	};
	local *subs::error_watch_rel = sub { return $_[0] };
	local *subs::evaluation_model_call_with_fallback = sub {
		my $text = shift @replies;
		return ($text, undef);
	};
	$subs::ai_tokens = { calls => 0, in => 0, out => 0 };

	my $r = subs::coding_consult('how do I switch theatre mode?', app => 'music');
	ok( $r->{'ok'}, 'a consult completes' );
	like( $r->{'text'}, qr/music_list_view/, 'with a concrete answer' );
	is( scalar @{ $r->{'steps'} }, 2, 'it read a file, then answered' );
	like( $r->{'steps'}->[0]->{'observation'}, qr/agent-tools/, 'the read observation is the file' );

	@replies = (
		encode_json({ action => 'write', path => 't/never.t', content => '# x' }),
		encode_json({ action => 'done', text => 'I did not write.' }),
	);
	my $w = subs::coding_consult('write a test');
	like( $w->{'steps'}->[0]->{'observation'}, qr/consultation does not write/,
		'a consult never writes a file' );

	# A fenced stub with no action and no words is nudged back into
	# protocol, not filed as the answer (the live failure: a fenced done).
	@replies = (
		"```json\ndone\n```",
		encode_json({ action => 'done', text => 'The theatre control is music_list_view.' }),
	);
	$r = subs::coding_consult('how do I switch theatre mode?');
	ok( $r->{'ok'}, 'a stub reply is recovered' );
	like( $r->{'text'}, qr/music_list_view/, 'with the answer from the retry' );
	is( scalar @{ $r->{'steps'} }, 1, 'the nudge itself is no step' );

	# A done with no text is nudged the same way.
	@replies = (
		encode_json({ action => 'done', text => '' }),
		encode_json({ action => 'done', text => 'A real answer here.' }),
	);
	$r = subs::coding_consult('how do I switch theatre mode?');
	is( $r->{'text'}, 'A real answer here.', 'an empty done is nudged into giving its answer' );

	# Fenced JSON is read as the action it fences.
	@replies = (
		"```json\n" . encode_json({ action => 'done', text => 'Fenced and answered.' }) . "\n```",
	);
	$r = subs::coding_consult('how do I switch theatre mode?');
	is( $r->{'text'}, 'Fenced and answered.', 'a fenced done answers' );

	# A plain answer long enough to be the reply is the reply.
	@replies = (
		'The theatre control is music_list_view, in the Music app toolbar.',
	);
	$r = subs::coding_consult('how do I switch theatre mode?');
	like( $r->{'text'}, qr/music_list_view/, 'a plain prose answer is accepted' );
	is( scalar @{ $r->{'steps'} }, 0, 'with no steps taken' );

	# The consult carries the full read-phase prompt, sources and tools, and a
	# batch of reads runs in one model call. A batch containing a write is
	# refused whole before anything executes.
	my @systems;
	local *subs::evaluation_model_call_with_fallback = sub {
		my ($m, $fb, $sys) = @_;
		push @systems, $sys;
		my $text = shift @replies;
		return ($text, undef);
	};
	@replies = (
		encode_json({ actions => [
			{ action => 'list', path => 'docs' },
			{ action => 'read', path => 'docs/agent-tools.md', limit => 2 },
		] }),
		encode_json({ action => 'done', text => 'batched answer' }),
	);
	$r = subs::coding_consult('what docs cover agent tools?');
	ok( $r->{'ok'}, 'a batched consult completes' );
	is( $r->{'text'}, 'batched answer', 'with the final answer' );
	like( $systems[0], qr/read-only consultation/, 'the consult tells the Coding agent it is read-only' );
	like( $systems[0], qr/Sources beyond the code/, 'and carries the wider JawnOS source map' );
	like( $systems[0], qr/\{"action":"grep"/, 'and offers the read-only research tools' );
	like( $r->{'steps'}->[0]->{'observation'}, qr/\[1\/2\]/, 'the batch answers arrive labelled together' );
	@replies = (
		encode_json({ actions => [
			{ action => 'read', path => 'docs/agent-tools.md' },
			{ action => 'write', path => 't/never.t', content => '# x' },
		] }),
		encode_json({ action => 'done', text => 'I did not write.' }),
	);
	my $b = subs::coding_consult('change the docs');
	like( $b->{'steps'}->[0]->{'observation'}, qr/consultation does not write/,
		'a batch with a write is refused whole before any read runs' );
}

# --------------------------------------------------------------- the client
{
	my $help = read_file(root() . '/public/js/manager/help.js');
	like( $help, qr/pageAgentApp\(panel\)/, 'the verb post carries the window app' );
	my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like( $controller, qr/scope_app => \$app/, 'the verb route scopes a gesture to its app' );
	my $records = read_file(root() . '/lib/JawnOS/Domain/Records2.pm');
	like( $records, qr/sub coding_consult/, 'the consult lives in the coding domain' );
}

done_testing();
