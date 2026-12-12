# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Domain/Memory.pm perl/help/topics_apps.pl
# covers:    Pen's conversation memory. A turn reads only the tail of the
#           mailbox thread, not the 500-row archive: the wire carries a bounded
#           RECENT window, the EARLIER summary and a sealed per-conversation
#           memory, while only the newest user line rides as the user message.
#           The memory updates after each turn, an explicit recall phrase reads
#           the older rows (and only those) and ranks the right one into
#           RECALLED, a normal turn decrypts only its window, two conversations
#           keep separate memories, and the assistant/image branch is unchanged.
#           The retired ~/.president/pen tally is gone, and the help topic says
#           what the Pen now remembers.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::Loader;

# Load every real definition before any local stub: a later lazy load would
# otherwise replace the stub (t/660's rule).
subs::preload($_) for qw(
	pen_message ai_generation_instruction ai_extract_generation_action
	memory_new memory_normalize memory_storage_form memory_focus_update
	memory_window memory_prompt_block memory_rank memory_recall_query
	memory_summary_should_refresh memory_segment_summary
	setting_grabber setting_setter settings_grabber
	db_query database_grabber
	suds_grabber note_encrypter note_decrypter
	manager_file_maker rightNow unix_socket_sender
	ai_role_thinking_effective ai_chat_parts_with_fallback html_text
);

package TestLog;
sub info { }
package FakeRows;
sub new { return bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }
package main;

my $CLOCK = 1_800_000_000_000;
my %MAILBOX;       # conversation uuid -> chronological rows
my %SETTINGS;      # "app\x1fsetting" -> value
my %MAIL_SETTINGS; # what settings_grabber returns
my @MAIL_SENT;     # Websocket::mail_send calls
my @WS_SENT;       # Websocket::send calls
my $CAPTURED;      # the messages the model was called with
my $CAPTURED_MODEL;
my $STREAM = 0;    # call on_delta instead of answering whole
my $REPLY = 'A calm answer.';
my $DECRYPT_CALLS = 0;

%MAIL_SETTINGS = (
	chatbot_conversation => 'conv-a',
	chatbot_model => 'test-model',
	chatbot_model_fallback => 'fallback-model',
	visual_assistant => 'vision-model',
	chatbot_conversations => encode_json({
		'conv-a' => { uuid => 'conv-a', chatbot_conversation_name => 'Star Trek', chatbot_model => 'test-model' },
		'conv-b' => { uuid => 'conv-b', chatbot_conversation_name => 'Gardening', chatbot_model => 'test-model' },
		'conv-x' => { uuid => 'conv-x', chatbot_conversation_name => 'Star Trek', chatbot_model => 'test-model' },
		'conv-y' => { uuid => 'conv-y', chatbot_conversation_name => 'Gardening', chatbot_model => 'test-model' },
		'conv-normal' => { uuid => 'conv-normal', chatbot_conversation_name => 'Weather', chatbot_model => 'test-model' },
		'conv-recall' => { uuid => 'conv-recall', chatbot_conversation_name => 'Money', chatbot_model => 'test-model' },
	}),
);

# ---------------------------------------------------------------- fixtures

# pairs are [ user text, assistant text ]; the last answer may be undef (the
# current turn, before the reply is written). A blank reply row, the one the
# live path opens before it calls the model, is added when $blank is true.
sub seed {
	my ($conv, $pairs, $blank) = @_;
	my @rows;
	my $seq = 0;
	my $base = $CLOCK - scalar(@$pairs) * 60_000;
	for my $i (0 .. $#$pairs) {
		my ($u, $a) = @{ $pairs->[$i] };
		push @rows, {
			uuid => "$conv-u$i", body => $u, manager_file => 'jane',
			timestamp => $base + $i * 60_000, _seq => ++$seq,
			contact => 'pen', conversation_uuid => $conv,
		};
		next unless defined $a;
		push @rows, {
			uuid => "$conv-a$i", body => $a, manager_file => 'pen-reply',
			timestamp => $base + $i * 60_000 + 1, _seq => ++$seq,
			contact => 'pen', conversation_uuid => $conv,
		};
	}
	if ($blank) {
		push @rows, {
			uuid => "$conv-reply", body => '', manager_file => 'pen-reply',
			timestamp => $CLOCK + 5_000, _seq => ++$seq,
			contact => 'pen', conversation_uuid => $conv,
		};
	}
	$MAILBOX{$conv} = \@rows;
	return scalar @rows;
}

sub call_pen {
	my ($conv, $msg, %opts) = @_;
	$CAPTURED = undef;
	$CAPTURED_MODEL = undef;
	@MAIL_SENT = ();
	@WS_SENT = ();
	$CLOCK += 10_000;

	local $subs::log = bless {}, 'TestLog';
	local *subs::settings_grabber = sub { return { %MAIL_SETTINGS } };
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		$h ||= {};
		return $SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$h ||= {};
		$SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
		return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
	};
	local *subs::database_grabber = sub { return () };
	local *subs::suds_grabber = sub { return 'test-suds' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::unix_socket_sender = sub { return 1 };
	local *subs::manager_file_maker = sub { return $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::html_text = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::note_encrypter = sub {
		return defined $_[1] ? 'SEALED:' . $_[1] : undef;
	};
	local *subs::note_decrypter = sub {
		$DECRYPT_CALLS++;
		my $c = $_[1];
		return '' unless defined $c && length $c;
		$c =~ s/^SEALED://;
		return $c;
	};
	local *subs::db_query = sub {
		my ($sql, @bind) = @_;
		my ($contact, $conv) = @bind;
		my @rows = grep {
			($_->{'contact'} // '') eq ($contact // '')
				&& ($_->{'conversation_uuid'} // '') eq ($conv // '')
		} @{ $MAILBOX{ $conv // '' } || [] };
		@rows = sort { ($b->{'_seq'} // 0) <=> ($a->{'_seq'} // 0) } @rows;
		my ($limit) = $sql =~ /limit\s+(\d+)/i;
		splice @rows, $limit if defined $limit && @rows > $limit;
		return FakeRows->new(\@rows);
	};
	local *subs::ai_role_thinking_effective = sub { return 0 };
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($model, $fallback, $messages, $thinking, $role, $wire_opts) = @_;
		$CAPTURED = $messages;
		$CAPTURED_MODEL = $model;
		if ($STREAM && $wire_opts && $wire_opts->{'on_delta'}) {
			$wire_opts->{'on_delta'}->('text', $REPLY);
			return ([], undef);
		}
		return ([ { type => 'text', text => $REPLY } ], undef);
	};
	local *Websocket::mail_send = sub { push @MAIL_SENT, { %{ $_[0] || {} } }; return 1 };
	local *Websocket::send = sub { push @WS_SENT, { %{ $_[1] || {} } }; return 1 };
	local *Websocket::console_command = sub { return 'console' };
	local *subs::generate_ai_media = sub { return (undef, undef) };

	my ($reply) = subs::pen_message({
		msg => $msg,
		uuid => $opts{'uuid'},
		msg_data => $opts{'msg_data'},
		conversation_uuid => $conv,
		type => (defined $opts{'type'} ? $opts{'type'} : 'chat'),
		images => $opts{'images'},
		system_msg => $opts{'system_msg'},
		mail_contact => $opts{'mail_contact'},
	});
	return ($reply, $CAPTURED, \@MAIL_SENT, \@WS_SENT);
}

sub stored_memory {
	my ($conv) = @_;
	my $sealed = $SETTINGS{ "pen\x1fpen_memory_$conv" };
	return undef unless defined $sealed;
	my $json = $sealed;
	$json =~ s/^SEALED://;
	return eval { decode_json $json };
}

my $SOURCE = read_file(root() . '/lib/JawnOS/Domain/Sent.pm');
like($SOURCE, qr/from pen_messages/, 'the memory reads Pen rows from the Pen table');

# ---------------------------------------------------------------- long thread: window, not archive
{
	my @pairs;
	for my $i (1 .. 120) {
		push @pairs, [ "turn $i about Star Trek", "answer $i" ];
	}
	push @pairs, [ 'turn 121 about Star Trek', undef ];
	my $rows = seed('conv-a', \@pairs, 1);
	cmp_ok($rows, '>', 200, 'the archive really holds hundreds of rows');

	my ($reply, $messages) = call_pen('conv-a', 'turn 121 about Star Trek');
	is(scalar @{$messages}, 2, 'the wire is a system message and one user turn');
	is($messages->[0]{'role'}, 'system', 'the memory block rides in the system message');
	is($messages->[1]{'role'}, 'user', 'and the current line is the user turn');
	is($messages->[1]{'content'}, 'turn 121 about Star Trek', 'the current line is exactly the newest one');

	my $system = $messages->[0]{'content'};
	like($system, qr/^RECENT \(verbatim, oldest to newest\):/m, 'the wire carries a RECENT window');
	like($system, qr/\Qturn 120 about Star Trek\E/, 'with the last prior line');
	like($system, qr/\Qanswer 120\E/, 'and the answer before it');
	unlike($system, qr/\Qturn 40 about Star Trek\E/, 'an old line is not sent verbatim');
	unlike($system, qr/\Qturn 5 about Star Trek\E/, 'nor the start of the thread');
	cmp_ok(length($system), '<', 8000, 'a 121-exchange thread keeps the prompt bounded');
	my $mentions = () = $system =~ /about Star Trek/g;
	cmp_ok($mentions, '<', 20, 'the system message is a window, not the whole thread');
	like($system, qr/Answer only the newest USER line/, 'the final guard remains');

	# The turn folded into the sealed memory.
	my $mem = stored_memory('conv-a');
	ok($mem, 'the conversation memory is saved');
	is($mem->{'kind'}, 'pen', 'it names the pen kind');
	is($mem->{'archive'}{'source'}, 'mailbox', 'and the mailbox archive');
	is($mem->{'focus'}{'label'}, 'Star Trek', 'the named subject is the focus');
	is($mem->{'archive'}{'last_turn'}, 1, 'one turn is folded');
	like(join(' ', @{ $mem->{'recent'} || [] }), qr/turn 121 about Star Trek/,
		'and the newest question is in its recent list');
	like($SETTINGS{'pen' . "\x1f" . 'pen_memory_conv-a'}, qr/^SEALED:/,
		'the memory is sealed like the message bodies');

	# A second turn sees the EARLIER summary from the first.
	push @{ $MAILBOX{'conv-a'} }, {
		uuid => 'conv-a-u121', body => 'turn 122 about Star Trek', manager_file => 'jane',
		timestamp => $CLOCK + 6_000, _seq => 9_999,
		contact => 'pen', conversation_uuid => 'conv-a',
	};
	my ($r2, $m2) = call_pen('conv-a', 'turn 122 about Star Trek');
	like($m2->[0]{'content'}, qr/^EARLIER \(summary\):.*Star Trek/mi,
		'the next turn carries the EARLIER summary');
}

# ---------------------------------------------------------------- a normal turn decrypts only its window
{
	my @pairs;
	for my $i (1 .. 100) {
		push @pairs, [ "weather number $i", "Cold and clear $i." ];
	}
	push @pairs, [ 'weather number 101', undef ];
	my $rows = seed('conv-normal', \@pairs, 1);
	$DECRYPT_CALLS = 0;
	my ($reply, $messages) = call_pen('conv-normal', 'weather number 101');
	cmp_ok($DECRYPT_CALLS, '>', 0, 'the turn decrypts the rows it reads');
	cmp_ok($DECRYPT_CALLS, '<', 25, 'but only its window and the memory, not 200 rows');
	cmp_ok($DECRYPT_CALLS, '<', int($rows / 4), 'far below the archive size');
	like($messages->[0]{'content'}, qr/\Qweather number 100\E/, 'the window is present');
	unlike($messages->[0]{'content'}, qr/\Qweather number 3\E/, 'the oldest rows are not decrypted into the prompt');
}

# ---------------------------------------------------------------- explicit recall
{
	my @pairs = ( [ 'how much did I spend on cigarettes', '$285.73 in 2026' ] );
	for my $i (2 .. 30) {
		push @pairs, [ "weather number $i", 'Cold and clear.' ];
	}
	push @pairs, [ 'what did I say about cigarettes earlier', undef ];
	seed('conv-recall', \@pairs, 1);

	$DECRYPT_CALLS = 0;
	my ($reply, $messages) = call_pen('conv-recall', 'what did I say about cigarettes earlier');
	my $system = $messages->[0]{'content'};
	like($system, qr/^RECALLED \(from earlier in this conversation\):/m,
		'an explicit recall phrase adds a RECALLED block');
	my ($recalled) = $system =~ /RECALLED \(from earlier in this conversation\):\n(.*?)(?:\n\n|\z)/s;
	like($recalled // '', qr/\Qcigarettes\E/, 'with the old question');
	like($recalled // '', qr/\$285\.73 in 2026/, 'and its answer');
	unlike($recalled // '', qr/\Qweather number\E/, 'the working window is not recalled');
	cmp_ok($DECRYPT_CALLS, '>', 25, 'a recall turn scans the bounded archive');
}

# ---------------------------------------------------------------- two conversations stay apart
{
	seed('conv-x', [ [ 'talk about Star Trek', undef ] ], 0);
	seed('conv-y', [ [ 'talk about Gardening', undef ] ], 0);
	call_pen('conv-x', 'talk about Star Trek');
	call_pen('conv-y', 'talk about Gardening');

	my $mx = stored_memory('conv-x');
	my $my = stored_memory('conv-y');
	ok($mx && $my, 'each conversation has its own memory setting');
	is($mx->{'focus'}{'label'}, 'Star Trek', 'the first keeps its own subject');
	is($my->{'focus'}{'label'}, 'Gardening', 'the second keeps another');
	isnt($mx->{'focus'}{'label'}, $my->{'focus'}{'label'}, 'and they do not share a focus');
}

# ---------------------------------------------------------------- the assistant/image branch
{
	$MAIL_SETTINGS{'chatbot_conversation'} = 'conv-a';
	my $before = scalar @{ $MAILBOX{'conv-a'} || [] };
	my ($reply, $messages, $sent, $ws) = call_pen('', 'What do you see?',
		type => 'assistant', images => [ 'shot.png' ], uuid => 'tab-1',
		system_msg => 'This is an image', mail_contact => 'assistant');

	is(scalar @{$messages}, 2, 'the image branch still sends a system and one user message');
	is($messages->[1]{'content'}, 'What do you see?', 'with the question');
	is_deeply($messages->[1]{'images'}, [ 'shot.png' ], 'and its image');
	unlike($messages->[0]{'content'}, qr/RECENT/, 'the image branch carries no chat memory block');
	is($messages->[0]{'content'}, 'This is an image', 'its system message is unchanged');
	is($CAPTURED_MODEL, 'vision-model', 'and the visual assistant answers it');
	ok(@{$ws}, 'the answer reaches the tab');
	is(scalar @{ $MAILBOX{'conv-a'} || [] }, $before, 'the image turn writes no mailbox row');
	ok(!exists $SETTINGS{'pen' . "\x1f" . 'pen_memory_conv-a_reply'},
		'and folds nothing into a conversation memory');
}

# ---------------------------------------------------------------- the streaming sink
{
	seed('conv-b', [ [ 'stream something', undef ] ], 0);
	$STREAM = 1;
	$REPLY = 'Streamed words.';
	my ($reply, $messages, $sent) = call_pen('conv-b', 'stream something');
	$STREAM = 0;
	$REPLY = 'A calm answer.';
	is($reply, 'Streamed words.', 'the streamed deltas become the reply');
	ok(@{$sent} && grep({ ($_->{'type'} // '') eq 'writing' } @{$sent}),
		'and each delta is sent to the mail window');
}

# ---------------------------------------------------------------- the tally is retired
{
	unlike($SOURCE, qr/read_file\(&subs::home\('~\/\.president\/pen'\)/,
		'the global pen tally is never read');
	unlike($SOURCE, qr/write_file\(&subs::home\('~\/\.president\/pen'\)/,
		'and never written');
	unlike($SOURCE, qr/limit 500/, 'the 500-row history load is gone');
}

# ---------------------------------------------------------------- the help topic
{
	my $help = read_file(root() . '/perl/help/topics_apps.pl');
	like($help, qr/recalls the line instead of resending the whole thread/,
		'the Pen topic says it recalls a line without resending the thread');
	like($help, qr/remembers the current subject/, 'and names the current subject');
	unlike($help, qr/read back when you write again/,
		'the old whole-thread wording is gone');
}

done_testing();
