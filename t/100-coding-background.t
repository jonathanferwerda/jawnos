#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding.pm perl/Coding.pl lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Routes/manager_misc11.pm jawn public/js/manager/coding.js public/js/manager/coding/ public/js/manager/agents.js public/js/chunks/assistant/01_conversation.js public/js/manager/windows/01_storage.js templates/apps/coding_chat.html.ep
# covers:    the Coding agent as a background process - its own queue, the run
#           record the panel reattaches to, the master that leaves it alone on a
#           tree restart, and the browser's remembered panels.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

# Loading the module defines the subs without touching a database: every helper
# that reads one is only called by the job, not at compile time.
require JawnOS::Domain::Coding;
require JawnOS::Domain::Misc;
# Ai2 sizes the model window from the role's context and answers the model call;
# Device2 resolves which provider a model id points at. Both are lazy modules:
# load them before the stubs below, or a load inside the run would replace the
# stub with the real call. The same holds for AgentStore, whose window save the
# run calls.
require JawnOS::Domain::Ai2;
require JawnOS::Domain::Device2;
require JawnOS::Domain::AgentStore;
require JawnOS::Domain::Name;

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

# A split script is its index plus the numbered parts; a source-grep test that
# reads only the index stops seeing the code that moved.
sub js_source {
	my ($rel) = @_;
	my $index = "$root/$rel";
	my @files = -f $index ? ($index) : ();
	(my $dir = $index) =~ s{\.js$}{};
	push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
	return join '', map { read_file($_) } @files;
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return $body // '';
}

# --- the one pure part of the job -------------------------------------------
is_deeply(
	&subs::coding_parse_action('{"action":"read","path":"AGENTS.md"}'),
	{ action => 'read', path => 'AGENTS.md' },
	'a bare JSON action parses'
);

is_deeply(
	&subs::coding_parse_action('Sure, here it is: {"action":"done","text":"ok"} - anything else?'),
	{ action => 'done', text => 'ok' },
	'a JSON object wrapped in prose still parses'
);

is_deeply(
	&subs::coding_parse_action('{"action":"grep","path":"a"}{"action":"read","path":"b"}'),
	{ actions => [ { action => 'grep', path => 'a' }, { action => 'read', path => 'b' } ] },
	'several read-only actions in one reply become one batch'
);

is_deeply(
	&subs::coding_parse_action('{"action":"read","path":"a"}{"action":"patch","path":"b","old":"x","new":"y"}'),
	{ actions => [ { action => 'read', path => 'a' }, { action => 'patch', path => 'b', old => 'x', new => 'y' } ] },
	'a reply mixing a patch now batches whole (writes roll back on refusal)'
);

is_deeply(
	&subs::coding_parse_action('{"action":"read","path":"a"}{"action":"commit","message":"m"}'),
	{ action => 'read', path => 'a' },
	'a reply mixing commit still takes its first action alone'
);

is_deeply(
	&subs::coding_parse_action('Here: {"action":"locate","name":"x"} and {"action":"read","path":"b","symbol":"s"} done.'),
	{ actions => [ { action => 'locate', name => 'x' }, { action => 'read', path => 'b', symbol => 's' } ] },
	'read-only actions wrapped in prose also batch'
);

{
	my $bytes = "\xe2\x86\x92";	# an arrow, as it sits in the file
	my $chars = &subs::coding_text_chars($bytes);
	ok(utf8::is_utf8($chars), 'a UTF-8 read is decoded to characters');
	is($chars, "\x{2192}", 'so the model sees the arrow, not mojibake');
	is(&subs::coding_text_chars("plain ascii"), "plain ascii", 'plain text is unchanged');
}

is_deeply(
	&subs::coding_parse_action('{"actions":[{"action":"read","path":"a.pl"},{"action":"grep","pattern":"x"}]}'),
	{ actions => [ { action => 'read', path => 'a.pl' }, { action => 'grep', pattern => 'x' } ] },
	'a batch object with no single verb still parses'
);

is(&subs::coding_parse_action('I could not find that file.'), undef, 'prose is not an action');
is(&subs::coding_parse_action(''), undef, 'an empty answer is not an action');
is(&subs::coding_parse_action('{"action":""}'), undef, 'an action without a verb is refused');

ok(&subs::coding_looks_like_action('{"action":"agent","tasks":[{"task":'),
	'a cut-off action object is recognised as an action attempt');
ok(&subs::coding_looks_like_action('here: {"action":"read"'),
	'an action key inside prose counts as an attempt');
ok(!&subs::coding_looks_like_action('I could not find that file.'),
	'plain prose is not an action attempt');
ok(!&subs::coding_looks_like_action(''), 'an empty answer is not an action attempt');
ok(&subs::coding_looks_like_action('<result><name>read</name><arguments></arguments></result>'),
	'an XML tool-call block is an attempted action, not a final answer');
ok(!&subs::coding_looks_like_action('all done - the tests pass'),
	'plain prose is still a final answer');
ok(&subs::coding_looks_like_action("</antml:invoke>\n\n</output>"),
	'an Anthropic-style tool-call close is an attempted action too');
ok(&subs::coding_looks_like_action('<tool_result></tool_result>'),
	'a <tool_result> block is an attempted action');
ok(&subs::coding_looks_like_action("[\n<tool_result></tool_result>\nLet me read..."),
	'a final that opens with [ and a tool block is an attempted action');

# --- the bound the panel reads ----------------------------------------------
my $long = 'x' x 5000;
my $view = &subs::coding_step_view($long);
ok(length($view) <= 1210, 'a long observation is trimmed for the panel');
like($view, qr/…$/, 'the trim is marked');
my $why = &subs::coding_reasoning_view('y' x 5000);
ok(length($why) <= 4010, 'a long reasoning is trimmed for the panel');
like($why, qr/…$/, 'the reasoning trim is marked');

# --- the job loop, with the model and the tools stubbed ----------------------
# The loop is the part a reload used to kill. These stubs stand in for the
# model and the checked toolset, so the whole run - steps, final answer,
# conversation save, Minion finish - is exercised without touching the tree.
{
	package FakeJob;
	sub new { bless { id => 999, done => 0, error => '', result => undef }, shift }
	sub id { $_[0]->{'id'} }
	sub finish { $_[0]->{'done'} = 1; $_[0]->{'result'} = $_[1]; 1 }
	sub fail { $_[0]->{'done'} = 1; $_[0]->{'error'} = $_[1]; 1 }
}
{
	package EmptyRow;
	sub new { my ($class, $has) = @_; return bless { has => $has ? 1 : 0 }, $class }
	sub hash { return $_[0]->{'has'} ? { uuid => 'x' } : {} }
}
{
	package FakeController;
	sub new { bless {}, shift }
	sub render_to_string {
		my %args = @_[1 .. $#_];
		return '<span class="mailbox_message">' . ($args{'m'}{'body'} // '') . '</span>';
	}
}

sub run_fake_job {
	my ($responder, $execute, $remembered, $turn_max, $note_uuid, $pen_uuid, $window_store, $capture, $ping_capture) = @_;
	my $window = ref $window_store eq 'HASH' ? $window_store : {};
	my %state;
	my $calls = 0;
	my $prompt = '';
	my $note_seen = '';
	my $run_seen = '';
	my $pen_seen = '';
	my $job = FakeJob->new;
	{
		no warnings 'redefine';
		local *subs::rightNow = sub { 123 };
		local *subs::setting_grabber = sub {
			my ($a) = @_;
			my $s = ref $a eq 'HASH' ? ($a->{'setting'} // '') : '';
			return undef if $s =~ /_character$/;
			return 'fake-model';
		};
		local *subs::setting_setter = sub { 1 };
		# The job reads the conversation folder, which expands ~ through home().
		local *subs::home = sub { my $p = shift; $p = '' unless defined $p; $p =~ s{^~}{$root}; return $p };
		local *subs::agent_host_for = sub { q(local) };
		# Keep the shared claim board out of the test run: a real /home checkout
		# may hold messages for another thread.
		local *subs::claim_message_common_dir = sub { '/nonexistent-claim-common' };
		local *subs::coding_run_turn_max = sub { $turn_max } if defined $turn_max;
		local *subs::notes_status_set = sub { $note_seen = $_[0]; return 1 };
		local *subs::ai_role_thinking_effective = sub { '' };
		local *subs::ai_chat_parts_with_fallback = sub {
			my (undef, undef, $messages) = @_;
			my $opt = $_[5];
			# A keep-warm ping is not a turn: record it if asked and answer
			# silently, so the scripted conversation still sees only real turns.
			if (ref $opt eq 'HASH' && $opt->{'ping'}) {
				push @{$ping_capture}, {
					messages => [ map { ref $_ eq 'HASH' ? { %{$_} } : $_ } @{ $messages || [] } ],
					opt => { %{$opt} },
				} if ref $ping_capture eq 'ARRAY';
				return ([ { type => 'text', text => '.' } ], undef);
			}
			$run_seen = $opt->{'run'} if ref $opt eq 'HASH';
			push @{$capture}, [ map { ref $_ eq 'HASH' ? { %{$_} } : $_ } @{$messages} ]
				if ref $capture eq 'ARRAY' && ref $messages eq 'ARRAY';
			# The run sends the history and its instruction as two user messages so
			# the history is a stable cache prefix; the checks below read the
			# history, which is the first of them.
			if (ref $messages eq 'ARRAY' && @{$messages}) {
				$prompt = join "\n", map { ref $_ eq 'HASH' ? ($_->{'content'} // '') : '' } @{$messages};
			}
			$calls++;
			my ($text, $err) = $responder->($calls);
			return (undef, $err) if $err;
			return ([ { type => 'reasoning', text => "why $calls" }, { type => 'text', text => $text } ], undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $type) = @_;
			$type = 'text' unless defined $type && length $type;
			return join '', map { $_->{'text'} } grep { ($_->{'type'} // '') eq $type } @{ $parts || [] };
		};
		local *subs::coding_run_state_save = sub { $state{ $_[0] } = $_[1]; 1 };
		local *subs::coding_run_state_load = sub { $state{ $_[0] } || {} };
		local *subs::coding_run_push = sub { 1 };
		# The write-back is exercised on its own below; here it records that a
		# finished handoff offers its answer to the room.
		local *subs::coding_pen_reply = sub {
			$pen_seen = $_[0] . ':' . ($_[1]->{'pen_uuid'} // '');
			return 1;
		};
		local *subs::coding_review_setting = sub { 0 };
		local *subs::jawn_version = sub { '9.9.9' };
		# The job sets the repo override from this helper; a real worktree would
		# touch git, so point it at the tree the test already reads.
		local $subs::coding_conversation_repo = sub { $root };
		local *Manager::coding_conversation_load = sub { ref $remembered eq 'ARRAY' ? [ @{$remembered} ] : [] };
		local *Manager::coding_conversation_save = sub { 1 };
		# The pass window is a derived file on the box; keep it in memory here so
		# a test can hand one pass's window to the next.
		local *subs::agent_store_window_load = sub {
			my ($name) = @_;
			return $window->{$name} ? { %{ $window->{$name} } } : undef;
		};
		local *subs::agent_store_window_save = sub {
			my ($name, $text, $turns, undef, $thinking, $lines, $system_hint) = @_;
			$window->{$name} = {
				text => $text, turns => $turns, thinking => $thinking,
				(ref $lines eq 'ARRAY' ? (lines => [ @{$lines} ]) : ()),
				(defined $system_hint && length $system_hint ? (system_hint => $system_hint) : ()),
			};
			return 1;
		};
		local *Manager::coding_system_prompt = sub { 'system' };
		local *Manager::coding_execute = $execute || sub { 'read 42 bytes' };
		local *Manager::agent_registry_note = sub { { title => 'A title' } };
		my %data = ( task => 'do it', conversation => 'selftest' );
	$data{'note_uuid'} = $note_uuid if defined $note_uuid && length $note_uuid;
	$data{'pen_uuid'} = $pen_uuid if defined $pen_uuid && length $pen_uuid;
	&subs::coding_run_job($job, \%data);
		}
		return ( $state{999} || {}, $job, $calls, $prompt, $note_seen, $run_seen, $pen_seen );
	}

# --- unread claim-board notes ride on the observation ------------------------
{
	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	my $seen = '';
	my $n = 0;
	my $calls;
	my $prompt = '';
	{
		no warnings 'redefine';
		local *subs::coding_claim_messages_note = sub {
			my ($common, $agent, $cache) = @_;
			$seen = (defined $common ? $common : '') . '|' . (defined $agent ? $agent : '');
			return "\n\n[claim board] unread high-priority message:\n  #00000001 from mcp:zed/x (1s ago): heads up";
		};
		my $thread = [];
		my ($state, $job, $taken, $last_prompt) = run_fake_job(sub {
			$n++;
			return $n == 1
				? ('{"action":"read","path":"AGENTS.md"}', undef)
				: ('{"action":"done","text":"noted"}', undef);
		}, undef, $thread);
		$calls = $taken;
		$prompt = $last_prompt;
	}
	like($seen, qr{^/nonexistent-claim-common\|coding-agent/\w+$},
		'the run asks for notes as this thread\'s Coding agent id');
	like($prompt, qr/OBSERVATION:[\s\S]*?\[claim board\] unread high-priority message:/,
		'the note joins the tool observation the next model call sees');
	like($prompt, qr/heads up/, 'with the message text');
	is($calls, 2, 'the run still takes its two scripted turns');
}

# --- the room hears the run's answer ---------------------------------------
{
	my (@inserted, @sent);
	local *subs::db_select = sub { EmptyRow->new(0) };
	local *subs::db_insert = sub { push @inserted, { %{ $_[1] } }; 1 };
	local *subs::db_update = sub { 1 };
	local *subs::manager_file_maker = sub { return $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::rightNow = sub { 777 };
	local *subs::c_maker = sub { FakeController->new };
	local *Websocket::mail_send = sub { push @sent, { %{ $_[0] } }; 1 };
	my $ok = &subs::coding_pen_reply(9, {
		conversation => 'pen-room-1', pen_uuid => 'room-1',
		state => 'finished', final => 'All fixed.',
	});
	is($ok, 1, 'a finished handoff writes back');
	is(scalar @inserted, 1, 'one bubble is filed');
	is($inserted[0]{'conversation_uuid'}, 'room-1', 'in the room it was asked from');
	is($inserted[0]{'person'}, 'coding', 'from the Coding agent');
	is($inserted[0]{'subject'}, 'Coding agent', 'wearing its name');
	is($inserted[0]{'status'}, 'public', 'as a public row the room seals on read');
	is($inserted[0]{'body'}, 'All fixed.', 'with the run\'s answer as the words');
	is(scalar @sent, 1, 'and the live frame is pushed');
	is($sent[0]{'type'}, 'message', 'as a message');
	is($sent[0]{'conversation_uuid'}, 'room-1', 'for the room');
	like($sent[0]{'envelope'}, qr/All fixed/, 'carrying the rendered bubble');
}
{
	# No room id: a conversation that is not a handoff writes nothing.
	my @inserted;
	local *subs::db_insert = sub { push @inserted, { %{ $_[1] } }; 1 };
	is(&subs::coding_pen_reply(9, { conversation => 'ide_agent_1', final => 'x' }), 0,
		'a non-Pen run writes no bubble');
	is(&subs::coding_pen_reply(9, { conversation => 'pen-room', final => 'x' }), 0,
		'the client\'s no-conversation fallback is not a room');
	is(scalar @inserted, 0, 'and inserts nothing');
}
{
	# A handoff from an older client names the room only in the conversation.
	my @inserted;
	local *subs::db_select = sub { EmptyRow->new(0) };
	local *subs::db_insert = sub { push @inserted, { %{ $_[1] } }; 1 };
	local *subs::manager_file_maker = sub { return 'pen-reply' };
	local *subs::rightNow = sub { 777 };
	local *subs::c_maker = sub { undef };
	&subs::coding_pen_reply(9, { conversation => 'pen-room-2', state => 'failed', error => 'boom' });
	is($inserted[0]{'conversation_uuid'}, 'room-2', 'the room id is read from the conversation');
	like($inserted[0]{'body'}, qr/failed: boom/, 'and a failed run says why');
}
{
	# The same run always derives the same bubble, so a retried finish updates.
	my @uuids;
	local *subs::db_select = sub { EmptyRow->new(0) };
	local *subs::db_insert = sub { push @uuids, $_[1]{'uuid'}; 1 };
	local *subs::manager_file_maker = sub { return 'pen-reply' };
	local *subs::rightNow = sub { 777 };
	local *subs::c_maker = sub { undef };
	&subs::coding_pen_reply(9, { conversation => 'pen-room-3', pen_uuid => 'room-3', final => 'a' });
	&subs::coding_pen_reply(9, { conversation => 'pen-room-3', pen_uuid => 'room-3', final => 'a' });
	is($uuids[0], $uuids[1], 'a retried finish derives the same bubble uuid');
}

{
	my $n = 0;
	my ($state, $job, $calls) = run_fake_job(sub {
		$n++;
		return $n == 1
			? ('{"action":"read","path":"AGENTS.md"}', undef)
			: ('{"action":"done","text":"all done"}', undef);
	});
	is($calls, 2, 'the loop takes one action per model turn');
	is($state->{'state'}, 'finished', 'the run finishes');
	is($state->{'final'}, 'all done', 'the last word reaches the panel');
	is(scalar @{ $state->{'steps'} || [] }, 2, 'both steps are in the record');
	is($state->{'steps'}[0]{'reasoning'}, 'why 1', 'the reasoning is kept beside the step');
	ok(defined $state->{'steps'}[0]{'ms'}, 'a step records how long its tool took for the frame foot');
	ok(defined $state->{'model_ms'}, 'and the run times the model calls behind tok/s');
	ok(!exists $state->{'current'}, 'no live line is left on a finished run');
	is($state->{'title'}, 'A title', 'the registry title is carried back');
	is($state->{'version'}, '9.9.9', 'the version is carried back');
	ok($job->{'done'} && !$job->{'error'}, 'the Minion job is finished');
}

# --- a follow-up pass inherits the previous pass's working context ---------
# The pass hands its model window to the next run in the thread, so the prompt
# extends the last request: the provider's cache can reach it and the files the
# first pass read are still there instead of being surveyed again.
{
	my %window;
	my $thread = [
		{ role => 'user', content => 'earlier ask' },
		{ role => 'assistant', content => 'earlier answer' },
	];
	my $n = 0;
	my ($state1, $job1, $calls1) = run_fake_job(sub {
		$n++;
		return $n <= 2
			? ('{"action":"read","path":"AGENTS.md"}', undef)
			: ('{"action":"done","text":"first done"}', undef);
	}, undef, $thread, undef, undef, undef, \%window);
	ok(exists $window{'selftest'}, 'a finished pass saves the window it ended with');
	like($window{'selftest'}{'text'}, qr/OBSERVATION: read 42 bytes/,
		'including the observation it gathered');
	ok(exists $window{'selftest'}{'thinking'},
		'and the thinking slot of the call that produced it');
	# The real caller saves the task and the answer to the thread; the stub
	# conversation store hands the run a copy, so mirror that here.
	push @{$thread}, { role => 'user', content => 'do it' };
	push @{$thread}, { role => 'assistant', content => 'first done' };
	my ($state2, $job2, $calls2, $prompt2) = run_fake_job(
		sub { ('{"action":"done","text":"second done"}', undef) },
		undef, $thread, undef, undef, undef, \%window);
	like($prompt2, qr/OBSERVATION: read 42 bytes/,
		'the follow-up pass still sees the observation the first one gathered');
	like($prompt2, qr/^AGENT: first done$/m, 'and the answer saved between the passes');
	like($prompt2, qr/^TASK: do it$/m, 'with the task it is continuing');
}

# A first run's semantic hint stays in the carried system prompt on the
# follow-up: dropping it would change the head and miss the carried prefix.
{
	my %window;
	my $thread = [];
	my ($cap1, $cap2) = ([], []);
	{
		no warnings 'redefine';
		local *subs::coding_semantic_hint_wanted = sub { my (undef, $turns) = @_; return $turns == 0 ? 1 : 0 };
		local *subs::code_index_context = sub { "HINT-MARKER\nlikely code" };
		my $n = 0;
		my ($state1) = run_fake_job(sub {
			$n++;
			return $n <= 2
				? ('{"action":"read","path":"AGENTS.md"}', undef)
				: ('{"action":"done","text":"first done"}', undef);
		}, undef, $thread, undef, undef, undef, \%window, $cap1);
		ok(exists $window{'selftest'}, 'the hint-bearing pass saves its window');
		is($window{'selftest'}{'system_hint'}, "HINT-MARKER\nlikely code",
			'with the semantic hint its system prompt carried');
		my $win1 = $window{'selftest'}{'text'};
		like($cap1->[0][0]{'content'}, qr/HINT-MARKER/, 'the first call carried the hint in its head');
		push @{$thread}, { role => 'user', content => 'do it' };
		push @{$thread}, { role => 'assistant', content => 'first done' };
		my ($state2) = run_fake_job(
			sub { ('{"action":"done","text":"second done"}', undef) },
			undef, $thread, undef, undef, undef, \%window, $cap2);
		is($cap2->[0][0]{'content'}, $cap1->[0][0]{'content'},
			'the follow-up keeps the same system prompt byte for byte');
		is(index($cap2->[0][1]{'content'}, $win1), 0,
			'and its history extends the carried window, so the prefix cache reaches it');
	}
}

{
	my ($state, $job) = run_fake_job(sub { (undef, 'the model answered 500') });
	# A persistently empty/erroring model no longer hard-fails the thread on
	# the first turn: after three consecutive empty turns the run stops
	# gracefully with that as its final word and the handoff attached.
	is($state->{'state'}, 'finished', 'a persistently empty model stops the run gracefully, not as a failure');
	like($state->{'final'} // '', qr/I stopped:/, 'and says why it stopped');
	is($state->{'error'} // '', '', 'with no stale error left on the run');
	ok($job->{'done'} && !$job->{'error'}, 'the Minion job finishes cleanly too');
}

# --- a note's IDE run completes the note only on a clean finish ------------
{
	my ($state, $job, $calls, $prompt, $note_seen) = run_fake_job(sub {
		return ('{"action":"done","text":"all done"}', undef);
	}, undef, undef, undef, 'note-abc');
	is($state->{'note_uuid'}, 'note-abc', 'the run carries the note id');
	is($note_seen, 'note-abc', 'a clean run completes the note');
}
{
	my ($state, $job, $calls, $prompt, $note_seen) = run_fake_job(sub {
		return (undef, 'the model answered 500');
	}, undef, undef, undef, 'note-fail');
	is($note_seen, 'note-fail', 'a gracefully stopped run still completes the note (with its stopped final)');
}

# --- a Pen handoff's answer comes back to its room --------------------------
{
	my ($state, $job, $calls, $prompt, $note_seen, $run_seen, $pen_seen) = run_fake_job(
		sub { ('{"action":"done","text":"all done"}', undef) }, undef, undef, undef, undef, 'room-123');
	is($state->{'pen_uuid'}, 'room-123', 'the run carries the Pen room it was asked from');
	is($pen_seen, '999:room-123', 'a finished handoff hands its answer back to that room');
}
{
	my ($state, $job, $calls, $prompt, $note_seen, $run_seen, $pen_seen) = run_fake_job(
		sub { (undef, 'the model answered 500') }, undef, undef, undef, undef, 'room-err');
	is($pen_seen, '999:room-err', 'a failed handoff still answers the room');
}

{
	my $n = 0;
	my ($state, $job, $calls) = run_fake_job(sub {
		$n++;
		return $n == 1 ? ('', undef) : ('{"action":"done","text":"retried"}', undef);
	});
	is($calls, 2, 'an empty reply is retried once without thinking');
	is($state->{'state'}, 'finished', 'and the retry finishes the run');
	is($state->{'final'}, 'retried', 'with the retry answer');
	ok($job->{'done'}, 'the job is finished');
}
like(module_source('lib/JawnOS/Domain/Coding.pm'), qr/The previous reply contained no JSON action/,
	'the empty-turn retry is in the job');

# A cut-off action object is retried once, and the fragment is never the answer.
{
	my $n = 0;
	my ($state, $job, $calls) = run_fake_job(sub {
		$n++;
		return $n == 1
			? ('{"action":"agent","tasks":[{"task":', undef)
			: ('{"action":"done","text":"recovered"}', undef);
	});
	is($calls, 2, 'a truncated action is retried once');
	is($state->{'state'}, 'finished', 'the retry finishes the run');
	is($state->{'final'}, 'recovered', 'the truncated fragment is not the final answer');
	ok($job->{'done'} && !$job->{'error'}, 'the job is finished cleanly');
}
{
	# Invalid JSON does not end the thread: the agent is told what went
	# wrong and gets another turn. Three in a row (thinking forced off after
	# the second) stop the run gracefully instead of burning the budget.
	my ($state, $job, $calls) = run_fake_job(sub {
		return ('{"action":"agent","tasks":[{"task":', undef);
	}, undef, undef, 3);
	ok($calls > 1, 'a persistently truncated action is retried past one extra try');
	is($state->{'state'}, 'finished', 'a still-truncated action stops the run gracefully, not as a failure');
	is($state->{'error'} // '', '', 'with no stale error left on the run');
	like($state->{'final'} // '', qr/I stopped: the model repeatedly returned an incomplete JSON action/,
		'the stop is the final, and no truncated text reaches the panel as the answer');
}
like(module_source('lib/JawnOS/Domain/Coding.pm'), qr/incomplete JSON action/,
	'the truncated-action guard is in the job');
like(module_source('lib/JawnOS/Domain/Coding.pm'), qr/num_predict => 16384/,
	'a truncated action is retried with the raised output budget, not the ceiling that cut it off');

# --- the turn budget ---------------------------------------------------------
{
	local *subs::setting_grabber = sub { my ($a) = @_; return $a->{'setting'} eq 'coding_turns' ? '999' : undef };
	is(&subs::coding_run_turn_max(), 300, 'a turn budget above three hundred is clamped to three hundred');
}
{
	local *subs::setting_grabber = sub { my ($a) = @_; return $a->{'setting'} eq 'coding_turns' ? '1' : undef };
	is(&subs::coding_run_turn_max(), 8, 'a turn budget below eight is clamped up');
}
{
	local *subs::setting_grabber = sub { my ($a) = @_; return $a->{'setting'} eq 'coding_turns' ? 'x' : undef };
	is(&subs::coding_run_turn_max(), 60, 'a non-numeric turn budget falls back to the default');
}
{
	my ($state, $job, $calls) = run_fake_job(sub {
		return ('{"action":"read","path":"AGENTS.md"}', undef);
	}, undef, undef, 1);
	is($state->{'state'}, 'failed', 'a run that uses its whole turn budget fails loudly');
	like($state->{'error'} // '', qr/turn budget/, 'and says the budget ran out');
	is($calls, 4, 'it took the one look it had, then refused further looks and stopped after three');
}

# --- a cache-evicting tool makes the run re-warm its own prefix ---------------
{
	my @pings;
	my $n = 0;
	my ($state, $job, $calls) = run_fake_job(sub {
		$n++;
		return $n == 1
			? ('{"action":"semantic","query":"needle"}', undef)
			: ('{"action":"done","text":"warmed"}', undef);
	}, undef, undef, undef, undef, undef, undef, undef, \@pings);
	is($calls, 2, 'the semantic turn and the done are the two scripted calls');
	is($state->{'state'}, 'finished', 'the run still finishes');
	is(scalar @pings, 1, 'the evicting tool is followed by one keep-warm ping');
	is($pings[0]{'opt'}{'ping'}, 1, 'marked as a ping');
	is($pings[0]{'opt'}{'num_predict'}, 1, 'bounded to one token');
	like($pings[0]{'opt'}{'cache_note'} // '', qr/after semantic/,
		'the note names the tool that evicted the cache');
	like($pings[0]{'messages'}[0]{'content'} // '', qr/^system/, 'the ping replays the system prompt');
	like($pings[0]{'messages'}[-1]{'content'} // '', qr/^ping$/, 'and ends with a tiny ping message');
}

# A provider whose ping interval is 0 has pings turned off, even after an
# evicting tool.
{
	my @pings;
	my $n = 0;
	no warnings 'redefine';
	local *subs::ai_model_ping_seconds = sub { 0 };
	my ($state, $job, $calls) = run_fake_job(sub {
		$n++;
		return $n == 1
			? ('{"action":"semantic","query":"needle"}', undef)
			: ('{"action":"done","text":"quiet"}', undef);
	}, undef, undef, undef, undef, undef, undef, undef, \@pings);
	is($calls, 2, 'both scripted turns still run');
	is(scalar @pings, 0, 'a zero ping interval turns pings off');
	is($state->{'state'}, 'finished', 'and the run finishes');
}

# --- the model context is bounded, the store is not --------------------------
{
	my @turns = map { { role => 'user', content => "turn $_" } } 1 .. 50;
	my ($state, $job, $calls, $prompt) = run_fake_job(sub {
		return ('{"action":"done","text":"ok"}', undef);
	}, undef, \@turns);
	like($prompt, qr/USER: turn 11\b/, 'the model context keeps the newest 40 remembered turns');
	unlike($prompt, qr/USER: turn 10\b/, 'older remembered turns are left out of the model call');
	like($prompt, qr/USER: turn 50\b/, 'the newest remembered turn still reaches the model');
}

# --- the worker --------------------------------------------------------------
my $worker = source('perl/Coding.pl');
like($worker, qr/\$ENV\{PURPOSE\}\s*=\s*'coding'/, 'the worker names its purpose');
like($worker, qr/&\w+::coding_minion\(\)/, 'the worker consumes the coding queue, not the tree minion');
like($worker, qr/status->\{queues\}\s*=\s*\['coding'\]/, 'the worker takes only the coding queue');
like($worker, qr/coding_workers/, 'the worker reads the coding_workers setting');
like($worker, qr/\$n < 1/, 'a count below one is clamped up');
like($worker, qr/\$n > 4/, 'a count above four is clamped down');
like($worker, qr/status->\{jobs\}\s*=\s*coding_worker_count\(\)/,
	'the pool size is the configured count, not a hardcoded one');
unlike($worker, qr/status->\{jobs\}\s*=\s*1\b/, 'one run at a time is no longer hardcoded');
like($worker, qr/status->\{spare\}\s*=\s*0/, 'no spare slot, so the count really is the capacity');
like($worker, qr/on\(wait => sub/, 'the worker checks for new code between jobs');
like($worker, qr/jawn_version_forget/, 'and re-reads VERSION instead of its boot cache');
# 'wait' fires before every dequeue, not only when the pool is empty, so the
# recycle must first prove no slot holds a run - otherwise a bump lands under a
# live job and the next boot fails it as orphaned.
my ($wait_body) = $worker =~ /on\(wait => sub \{\n(.*?)\n\}\);/s;
$wait_body //= '';
like($wait_body, qr/my \$active = \@\{\s*\$worker->\{jobs\}/,
	'the recycle counts the runs this worker holds');
like($wait_body, qr/if \(\$active\) \{.*?return;/s,
	'and stays put while a run still holds a slot');
ok(index($wait_body, 'POSIX::_exit(0)') > index($wait_body, 'if ($active)'),
	'so the version compare cannot leave under a live run');
like($wait_body, qr/holding the recycle under \$active active run\(s\)/,
	'a held recycle says so, with the run count');
like($wait_body, qr/recycling \(booted \$boot_version, tree \$now\)/,
	'and an idle one logs the build it is leaving');
like($wait_body, qr/\$hold_version ne \$now/,
	'the hold line is written once per landed version, not once per poll');
like($worker, qr/^\$[|] = 1;/m,
	'the daemon flushes each line, so the recycle line survives _exit');

# --- the run record ---------------------------------------------------------
my $domain = module_source('lib/JawnOS/Domain/Coding.pm');
like($domain, qr/'coding_run_'\s*\.\s*\$id/, 'a run is a per-device setting keyed by id');
like($domain, qr/on_delta => \$sink, run => \$id/, 'the main model calls carry the run id');
like($domain, qr/run => \$opt->\{'run'\}/, 'the subagent model call carries the run id');
like($domain, qr/code_index_context\(\$task/, 'the system prompt carries the automatic retrieval');
like($domain, qr/coding-queue\.db/, 'the queue has a file the master reload does not wipe');
	like($domain, qr/JAWNOS_MASTER_PID/, 'a run stops when the master that owns it is gone');
	like($domain, qr/sub coding_reasoning_view\b/, 'the model\'s reasoning is trimmed for the panel');
{
	my $body = sub_body($domain, 'coding_run_job');
	like($body, qr/coding_run_state_save\(\$id,\s*\$state\)/,
		'the state is written as the run goes, not only at the end');
	like($body, qr/coding_run_cancel_requested\(\$id\)/, "the stop flag is read between model turns");
	like($body, qr/coding_conversation_save/, 'the finished turn joins the remembered conversation');
	like($body, qr/agent_registry_note/, 'the agents list learns the run');
	like($body, qr/coding_thread_lines\(\$carried, \$remembered, \$task\)/,
		'the history is seeded from the carried window and the thread');
	like(sub_body($domain, 'coding_thread_lines'), qr/\$count > 40 \? \$count - 40/,
		'the fallback still bounds the model context to the newest 40 remembered turns');
	like($body, qr/my \$timed_model = sub/, 'each model call is timed as it is made');
	like($body, qr/\$step->\{'ms'\} = \$tool_ms/, 'and each step keeps how long its tool took');
	like($body, qr/version\s*=>\s*&subs::jawn_version\(\)/,
		'a run records the build it started on, so a bump under it can be told');
}
{
	my $view = sub_body($domain, 'coding_run_view');
	like($view, qr/tokens_in\s*=>\s*\$spend->\{'tokens_in'\}/, 'the snapshot carries tokens up');
	like($view, qr/tokens_out\s*=>\s*\$spend->\{'tokens_out'\}/, 'and tokens down');
	like($view, qr/started\s*=>/, 'and the run clock');
	like($view, qr/model_ms\s*=>/, 'and the model time behind tok/s');
	like($view, qr/coding_conversation_cost\(\$view->\{'conversation'\}\)/, 'and the thread\'s lifetime spend');
	like($view, qr/coding_tokens_cost/, 'and the run\'s own spend priced the same way');
	like($view, qr/\{'run_cost_text'\}/, 'the run cost text rides the snapshot');
	like(sub_body($domain, 'coding_run_spend'), qr/from ai_spend where run = \?/,
		'a run\'s tokens come from the ledger, so a subagent\'s spend is included');
	my $thread = sub_body($domain, 'coding_conversation_spend');
	like($thread, qr/from ai_spend s join agent_run r on r\.id = s\.run/,
		'the conversation total joins each run to its durable name');
	like($thread, qr/coding_conversation_epoch/, 'and stops at the moment the thread was last emptied');
	like(sub_body($domain, 'coding_tokens_cost'), qr/ai_token_price\('1w'\)/,
		'the run and the thread are priced at the house\'s inferred per-thousand rate');
	like(sub_body($domain, 'coding_conversation_cost'), qr/coding_tokens_cost/,
		'and the thread uses the same price as the run');
	like(sub_body($domain, 'coding_run_push'), qr/coding_tokens_out/,
		'the live frame carries the same counts, so a push-driven run keeps the line current');
	like(sub_body($domain, 'coding_run_push'), qr/coding_cost_text/,
		'and the conversation cost');
	like(sub_body($domain, 'coding_run_push'), qr/coding_run_cost_text/,
		'and the run cost beside it');
	like($view, qr/tree_version\s*=>\s*\$tree_version/,
		'the snapshot names the build on disk beside the one the run started on');
	like($view, qr/restart_waiting\s*=>\s*&coding_run_restart_waiting\(\$state, \$tree_version\)/,
		'and decides whether a newer build is waiting for this run to end');
}

# The wait note: a run finishes on the build it started on, so a newer build
# on disk is a wait, not a fault - and only while the run can still act.
{
	is(&subs::coding_run_restart_waiting({ state => 'active', version => '0.1.2' }, '0.1.2'), 0,
		'a run on the build on disk has nothing waiting');
	is(&subs::coding_run_restart_waiting({ state => 'active', version => '0.1.2' }, '0.1.3'), 1,
		'a bump under a live run is named');
	is(&subs::coding_run_restart_waiting({ state => 'awaiting_approval', version => '0.1.2' }, '0.1.3'), 1,
		'a run waiting on its review is still held');
	is(&subs::coding_run_restart_waiting({ state => 'finished', version => '0.1.2' }, '0.1.3'), 0,
		'a finished run has nothing to hold');
	is(&subs::coding_run_restart_waiting({ state => 'active' }, '0.1.3'), 0,
		'a state recorded before the field existed is not guessed at');
	is(&subs::coding_run_restart_waiting({ state => 'active', version => '0.1.2' }, ''), 0,
		'an unread build is not a difference');
}
like(source('templates/apps/coding_chat.html.ep'), qr/class="coding_chat_stats"/,
	'the floating panel has the run stats line above its composer');
like(source('templates/apps/coding_chat.html.ep'), qr/class="coding_chat_stats_cost"/,
	'and the conversation cost beside the tokens');
like(source('templates/apps/coding_chat.html.ep'), qr/class="coding_chat_stats_run_cost"/,
	'and the run cost beside the total');
like(source('templates/apps/coding_chat.html.ep'), qr/class="coding_chat_stats_build"/,
	'the stats line has a place for the wait a build bump causes');
like(source('templates/apps/coding_chat.html.ep'), qr/coding_chat_stats_build[^>]*hint="/,
	'with the wait explained in the hint, in the on-screen words');
like(source('templates/apps/coding_chat.html.ep'), qr/coding\.run_cost/,
	'and the run and total labels come from the core catalog');
like(source('templates/apps/ide_agent.html.ep'), qr/class="coding_chat_stats_cost"/,
	'the IDE panel carries it too');
like(source('templates/apps/ide_agent.html.ep'), qr/class="coding_chat_stats_run_cost"/,
	'and the run cost');
like(source('templates/apps/ide_agent.html.ep'), qr/data-run-label=.*coding\.run_cost/,
	'with the translated labels written onto the stats line');
like(source('public/js/manager/coding/01_fixes.js'), qr/\.coding_chat_stats.*show \? 'none'/s,
	'and the fixes view hides it along with the composer');
my $coding_panels = source('public/js/manager/coding/02_panels.js');
like($coding_panels, qr/coding_restart_waiting/, 'the panel reads the wait from the run snapshot');
like($coding_panels, qr/new build waiting/, 'and names it in the line above the input');
like($coding_panels, qr/r\.restart_waiting !== undefined/, 'and a push frame does not clear the wait the poll drew');
like($coding_panels, qr/removeData\('coding_restart_waiting'\)/, 'a fresh run clears the last wait');

# --- the live snapshot is dual-written to the durable store ------------------
{
	my $body = sub_body($domain, 'coding_run_state_save');
	like($body, qr/my \$durable = \{ %\{\$state\} \}/,
		'the live snapshot is copied for the durable row');
	like($body, qr/delete \$durable->\{'steps'\}/,
		'and the step list is left to agent_step, not repeated');
	like($body, qr/agent_store_run_save\(\$id,\s*\$state,\s*encode_json\(\$durable\)\)/,
		'the compact copy is what the store receives');
	like($body, qr/eval \{ &subs::agent_store_run_save/,
		'and a store failure cannot fail the live save');
}
{
	my $body = sub_body($domain, 'coding_run_state_load');
	like($body, qr/agent_store_run_load\(\$id\)/, 'a missing live snapshot falls back to the durable store');
}
{
	my @stored;
	local *subs::setting_setter = sub { 1 };
	local *subs::agent_store_run_save = sub { push @stored, [ @_ ]; 1 };
	is(&subs::coding_run_state_save(5, { run => 5, state => 'active' }), 1, 'the state save succeeds');
	is(scalar @stored, 1, 'the live snapshot is written to the run store too');
	is($stored[0][0], 5, 'the durable row is keyed by the run id');
	is($stored[0][1]{'state'}, 'active', 'and carries the snapshot');
	like($stored[0][2] // '', qr/"steps_len":\s*0/, 'with a step count, not the step list');
}
{
	local *subs::setting_grabber = sub { undef };
	local *subs::agent_store_run_load = sub { { run => 5, state => 'finished' } };
	is_deeply(&subs::coding_run_state_load(5), { run => 5, state => 'finished' },
		'a missing live snapshot falls back to the durable run store');
}
{
	local *subs::setting_grabber = sub { '{"run":5,"state":"active"}' };
	local *subs::agent_store_run_load = sub { die 'the store must not be read when the setting exists' };
	is_deeply(&subs::coding_run_state_load(5), { run => 5, state => 'active' },
		'the live snapshot still wins over the durable copy');
}
{
	# A stop or a steer reads the live run and saves it back. The steps that
	# come with it are the run's history, not appends from this process; without
	# the marker the store wrote them again and a 17-step run became 34.
	local *subs::setting_grabber = sub { '{"run":5,"state":"active"}' };
	local *subs::agent_store_transcript_steps = sub {
		[ { action => { action => 'read' }, observation => 'x' },
		  { action => { action => 'done' }, observation => 'y' } ];
	};
	my $loaded = &subs::coding_run_state_load(5);
	is(scalar @{ $loaded->{'steps'} }, 2, 'a live state load re-attaches the run\'s steps');
	is($loaded->{'steps_loaded'}, 1, 'and marks them as read back rather than made here');
	my @stored;
	local *subs::setting_setter = sub { 1 };
	local *subs::agent_store_run_save = sub { push @stored, [ @_ ]; 1 };
	&subs::coding_run_state_save(5, $loaded);
	is($stored[0][1]{'steps_loaded'}, 1, 'the store is told the list was loaded');
	unlike($stored[0][2] // '', qr/steps_loaded/, 'but the durable snapshot does not carry the marker');
}

# --- one worktree per conversation, one writer per conversation ----------------
{
	# coding_repo answers the override a run sets; the primary is the fallback.
	no warnings 'redefine';
	local *subs::home = sub { my $p = $_[0]; $p =~ s{^~}{/home/tester}; return $p };
	local $subs::coding_repo_override = '/home/tester/jawnos/.worktrees/coding-x';
	is(&subs::coding_repo(), '/home/tester/jawnos/.worktrees/coding-x',
		'coding_repo returns the per-run override');
	$subs::coding_repo_override = undef;
	is(&subs::coding_repo(), '/home/tester/jawnos',
		'and falls back to the primary checkout when no run set one');
}

like($domain, qr/our \$coding_conversation_slug\s*=\s*sub\b/,
	'the worktree name is sanitised by one private helper');
like($domain, qr/our \$coding_conversation_repo\s*=\s*sub\b/,
	'a conversation resolves its own worktree');
like($domain, qr{\.worktrees/coding-}, 'the worktree lives under .worktrees/coding-<name>');
like($domain, qr{agent/coding-\$slug}, 'on its own agent/coding-<name> branch');
like($domain, qr{origin/working}, 'branched from origin/working');
like($domain, qr/never falls back to the primary checkout|It never falls back/,
	'the helper documents that it never falls back to the shared checkout');
{
	my ($repo) = $domain =~ /our \$coding_conversation_repo\s*=\s*sub\s*\{(.*?)\n\};/s;
	$repo = '' unless defined $repo;
	like($repo, qr/'fetch', 'origin', 'working'/, 'it refreshes origin/working best-effort');
	like($repo, qr/\$base_ref = 'origin\/working'/, 'the default tree branches from origin/working');
	like($repo, qr/'worktree', 'add', \$path, '-b', \$branch,\s*\$base_ref/s,
		'and adds the worktree from the base ref it chose');
	like($repo, qr/rev-parse', '--show-toplevel'/, 'a chosen folder is resolved to its repository');
	like($repo, qr/return \$folder unless/, 'a folder that is not a repository is worked in place');
	like($repo, qr/\$folder = &coding_conversation_folder\(\$conversation\)/, 'the conversation names its working folder');
	like($repo, qr/die "could not create the worktree/, 'failing to create one is a clear error');
}
{
	my $body = sub_body($domain, 'coding_run_enqueue');
	like($body, qr/coding_run_current\(\$conversation\)/, 'enqueue asks whether a run is already going');
	like($body, qr/already going in this conversation/, 'and refuses a second ask with a clear message');
	like($body, qr/awaiting_approval/, 'an approval still waiting counts as in flight');
	like($body, qr/finished, failed or stale/, 'while a finished run may start a new one');
}
{
	# The guard itself, with the run record and the queue stubbed.
	package FakeMinion;
	sub enqueue { 42 }
}
{
	# A handoff names its room on the job, so the worker can answer it.
	package CaptureMinion;
	sub enqueue { push @main::QUEUED, $_[2]; return 77 }
}
{
	no warnings 'redefine';
	local *subs::coding_run_current = sub { { state => 'active' } };
	my $queued = eval { &subs::coding_run_enqueue('t', 'guard'); 1 };
	ok(!$queued, 'an active run refuses a second ask');
	like($@ // '', qr/already going/, 'and the reason reaches the controller');
}
{
	no warnings 'redefine';
	local *subs::coding_run_current = sub { { state => 'finished' } };
	local *subs::coding_minion = sub { bless {}, 'FakeMinion' };
	local *subs::coding_run_state_save = sub { 1 };
	local *subs::setting_setter = sub { 1 };
	local *subs::rightNow = sub { 123 };
	is(&subs::coding_run_enqueue('t', 'guard'), 42, 'a finished run may start a new one');
}
{
	no warnings 'redefine';
	my %saved;
	@main::QUEUED = ();
	local *subs::coding_run_current = sub { { state => 'finished' } };
	local *subs::coding_minion = sub { bless {}, 'CaptureMinion' };
	local *subs::coding_run_state_save = sub { $saved{ $_[0] } = $_[1]; 1 };
	local *subs::setting_setter = sub { 1 };
	local *subs::rightNow = sub { 123 };
	is(&subs::coding_run_enqueue('t', 'pen-room-9', undef, 'room-9'), 77, 'a Pen handoff enqueues');
	is($main::QUEUED[0][0]{'pen_uuid'}, 'room-9', 'the job carries the room id');
	is($saved{77}{'pen_uuid'}, 'room-9', 'and the queued state records it');
}

# --- push and restart do not leave a worktree ---------------------------------
my $part29 = source('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/this conversation runs in its own worktree/, 'push and restart refuse a worktree');
like($part29, qr/land_enqueue\.pl --trunk working --wait/, 'and point at the landing script');
like($part29, qr/restart_request\('the coding agent asked for a restart'\)/,
	'the primary checkout still restarts the house');

# --- the master -------------------------------------------------------------
my $master = source('jawn');
like($master, qr/sub coding_start\b/, 'the master starts the coding process');
my $start = sub_body($master, 'coding_start');
like($start, qr/JawnOS::Platform::use_fork\(\)/,
	'the start asks whether this platform has a real fork');
like($start, qr/coding_start_runner/,
	'and sends the no-fork platform to the runner seam');
unlike($start, qr/POSIX::_exit/,
	'the dispatch never exits the master process');
like(sub_body($master, 'coding_start_fork'), qr/POSIX::setsid/,
	'the native daemon detaches through POSIX, which is imported');
unlike(sub_body($master, 'coding_start_fork'), qr/(?<!::)\bsetsid\(/,
	'no bare setsid in the spawn: ./jawn does not import it');
# The root cause this pins: on Windows the emulated fork is threads in one OS
# process, so POSIX::_exit(0) in the intermediate killed the master itself. Only
# the native double-fork may name it, and only the native path runs there.
my $fork_body = sub_body($master, 'coding_start_fork');
like($fork_body, qr/POSIX::_exit/, 'the native double-fork still leaves its intermediate');
my $runner_body = sub_body($master, 'coding_start_runner');
unlike($runner_body, qr/POSIX::_exit/, 'the runner path never calls POSIX::_exit');
unlike($runner_body, qr/\bfork\b\s*\(/, 'and never forks');
like($runner_body, qr/JawnOS::Platform::Runner/,
	'the no-fork daemon is spawned through the runner seam');
like($runner_body, qr/write_file\(\$coding_pid_file/,
	'its pid reaches the pid file');
like($runner_body, qr/coding_log_append/,
	'and its output is appended to ~/coding.log');
like($runner_body, qr/local \$ENV\{'JAWNOS_MASTER_PID'\}/,
	'and it still learns which master owns it');
like($master, qr/sub coding_stop\b/, 'the master can stop it');
like(sub_body($master, 'coding_stop'), qr/JawnOS::Platform::Process::signal/,
	'the stop signals through the platform seam (taskkill on Windows)');
like($master, qr/sub coding_log_append\b/, 'the no-fork daemon writes its own log');
like($master, qr/&coding_supervise\(\)/, 'the tick keeps it alive');
like($master, qr/coding-queue\.db/, 'the queue database survives a master reload wipe');
my $keeps = () = $master =~ /&shut_down\(1\)/g;
ok($keeps >= 2, 'a restart and a master reload both keep the coding process');
like(sub_body($master, 'shut_down'), qr/&coding_stop\(\) unless \$keep_coding/,
	'a real stop still takes it down');

# --- the route ---------------------------------------------------------------
my $controller = source('lib/JawnOS/Controller/manager_misc11.pm');
{
	my $heal = sub_body($controller, 'action_37291');
	like($heal, qr/coding_run_enqueue/, 'heal queues a run');
	unlike($heal, qr/coding_execute\(/, 'heal no longer runs the loop inside the request');
	like($heal, qr/queued\s*=>\s*1/, 'heal answers with the run, not the answer');
	like($heal, qr/pen_uuid/, 'and a Pen handoff carries the room its answer belongs in');
}
{
	my $host_route = source('lib/JawnOS/Controller/manager_agent_host.pm');
	like(sub_body($host_route, 'action_41202'), qr/pen_uuid/,
		'a remote host carries the room id to the worker that finishes the run');
}
like(sub_body($controller, 'action_37569'), qr/coding_run_view|coding_run_current/,
	'the run route reads the record');
like(sub_body($controller, 'action_37570'), qr/coding_run_cancel/, 'the cancel route exists');
like(sub_body($controller, 'action_37582'), qr/coding_run_steer/, 'the steer route hands a live run the note');
like(sub_body($controller, 'action_37582'), qr{/manager/agent/host/steer}, 'and forwards it to a peer host');
like(sub_body($controller, 'action_37338'), qr/coding_conversation_epoch_bump/,
	'forget starts a fresh conversation cost at the same name');
my $coding_src = module_source('lib/JawnOS/Domain/Coding.pm');
$coding_src =~ s/[^\x00-\x7F]/ /g;
like(sub_body($coding_src, 'coding_conversation_delete_local'), qr/coding_conversation_epoch_bump/,
	'and a deleted thread does not price the next one under that name');

require JawnOS::Routes::manager_misc11;
my $routes = [ JawnOS::Routes::manager_misc11::routes() ];
my ($run_route) = grep { ($_->[2] // '') eq '/manager/coding/run' } @$routes;
ok($run_route, 'the run route is registered');
is($run_route->[1], 'get', 'the panel polls it with GET');
is($run_route->[3], 'action_37569', 'it names its action');
my ($cancel_route) = grep { ($_->[2] // '') eq '/manager/coding/cancel' } @$routes;
ok($cancel_route && $cancel_route->[1] eq 'post', 'the cancel route is a POST');
my ($steer_route) = grep { ($_->[2] // '') eq '/manager/coding/steer' } @$routes;
ok($steer_route && $steer_route->[1] eq 'post', 'the steer route is a POST');

# --- the browser -------------------------------------------------------------
my $coding_js = js_source('public/js/manager/coding.js');
like($coding_js, qr{/manager/coding/run}, 'the panel polls the run');
like($coding_js, qr{/manager/coding/cancel}, 'the panel can stop');
like($coding_js, qr{/manager/coding/steer}, 'the panel can steer a live run');
like($coding_js, qr/function codingChatSteer\b/, 'the steer call exists');
like($coding_js, qr/text\(live \? 'Steer' : 'Send'\)/, 'the button reads Steer while the run is going');
like($coding_js, qr/function codingChatPoll\b/, 'the poller exists');
like($coding_js, qr/function codingChatReattach\b/, 'a reload reattaches to the run');
like($coding_js, qr/run:\s*panel\.data\('coding_run'\)/, 'the run id rides the reload');
like($coding_js, qr/steps:\s*panel\.data\('coding_steps_shown'\)/, 'the step count rides the reload');
like($coding_js, qr/coding_chat_thought_toggle/, 'a step can open the model\'s reasoning');
like($coding_js, qr/coding_chat_now/, 'the log names what the run is doing now');

my $agents_js = source('public/js/manager/agents.js');
like($agents_js, qr/jawnos_agents_open/, 'the browser remembers the open panels');
like($agents_js, qr/function jawnosAgentOpenRestore\b/, 'and puts them back on load');
like($agents_js, qr/function jawnosAgentOpenForget\b/, 'closing one forgets it');

my $guide_js = source('public/js/chunks/assistant/01_conversation.js');
like($guide_js, qr/jawnosAgentOpenRemember\('guide:'/, 'a spawned guide associate is remembered');

# --- an icon is not a picture -----------------------------------------------
# The menu, the taskbar and the desk draw their controls with <img>, so the drop
# has to read the markers rather than the tag: a hint, a button, the chrome it
# sits in or the icon classes mean "the program", and everything else is a
# picture to look at.
like($guide_js, qr/function assistantImageIsControl\b/, 'the drop tells an icon from a picture');
like($guide_js, qr/\$e\.is\('\[hint\], \[title\], \[aria-label\], \[help\]'\)/, 'a control carries the words that explain it');
like($guide_js, qr/jonathan\|draggable\|start_menu_corner\|\[\\w-\]\+_icon/, 'the icon classes are part of the program');
unlike($guide_js, qr/little_thumb\|tiny_thumb\|medium_thumb/, 'a sizing class alone does not make a picture a control');
like($guide_js, qr/var picture = !assistantImageIsControl\(elementLandedOn\)/, 'the tag alone no longer decides');
like($guide_js, qr/if \(\$target\.is\('img'\) && picture\)/, 'a picture is still sent to be looked at');
like($guide_js, qr/assistantHelpFor\(assistantPanel\(this\), elementLandedOn\)/, 'an icon falls through to the guide');
like($guide_js, qr/function assistantAppFor\b/, 'a drop resolves the app it landed in');
like($guide_js, qr/panel\.data\('topic', \$\(el\)\.closest\('\[help\]'\)\.attr\('help'\) \|\| assistantAppFor\(el\)\)/, 'the app supplies the help topic');

my $storage_js = source('public/js/manager/windows/01_storage.js');
like($storage_js, qr/terminal_id:\s*\$\(v\)\.attr\('data-terminal-id'\)/,
	'a terminal window saves its id');
like($storage_js, qr/terminalOpener\(\{ 'window_maker': 'yes', 'terminal_id':/,
	'restoring the window reuses that id, so the coding chat keeps its conversation');

my $template = source('templates/apps/coding_chat.html.ep');
like($template, qr/coding_chat_stop/, 'the panel carries the stop control');

# --- the turn budget is capped at 300 --------------------------------------
{
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return '9999' if ref $a eq 'HASH' && ($a->{'setting'} // '') eq 'coding_turns';
		return undef;
	};
	is(&subs::coding_run_turn_max(), 300, 'a huge coding_turns is capped at 300');
}
{
	local *subs::setting_grabber = sub { return '80' };
	is(&subs::coding_run_turn_max(), 80, 'a configured budget under the cap is used');
}

done_testing();
