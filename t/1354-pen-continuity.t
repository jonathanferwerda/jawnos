# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Controller/mail_ws.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl docs/pen-room-roadmap.md
# covers:    Pen's person continuity. When the session person is the principal,
#           solo Pen names them, carries the house persona block and the
#           delivery mirror, and adds a bounded "what you know about" block
#           built from the person's own turns in other conversations. An
#           unknown speaker or a guest gets none of it; a room gets the name
#           and the person layer only with pen_identity=principal, and an
#           anonymous room gets nothing new. Cross-conversation recall reads
#           the synced pen_messages archive by person only on an explicit
#           recall phrase or a named entity, never on a neutral turn, and the
#           always-on block stays bounded. Solo Pen carries the one-to-one
#           pen_solo register while a room keeps the multi-speaker pen register.
#           A new Pen row is attributable by `person`, and the session's person
#           is derived from the session or the paired device. The person's own
#           row carries an explicit `app = 'person'` marker (the uuid shape is
#           only the legacy fallback), and a scheduled principal room with no
#           session inherits the house owner's person layer while an anonymous
#           one stays anonymous; a live session person still wins. The room bar
#           names the person replies address: the live session's principal when
#           one is present, else the scheduled principal (its Room owner, else
#           the house owner), and never names anyone in an anonymous room or
#           raises a guest to principal.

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

subs::preload($_) for qw(
	pen_message pen_person_identity pen_person_marker pen_room_person pen_room_kick pen_room_participants
	pen_room_owner_person pen_room_owner_choices pen_room_apply_ops
	pen_room_owner_label pen_room_live_person format_name
	memory_new memory_normalize memory_storage_form memory_focus_update
	memory_window memory_prompt_block memory_rank memory_recall_query memory_recall_lines
	memory_summary_should_refresh memory_segment_summary
	setting_grabber setting_setter settings_grabber
	db_query database_grabber db_select person_for_device
	suds_grabber note_encrypter note_decrypter
	manager_file_maker rightNow unix_socket_sender
	ai_role_thinking_effective ai_chat_parts_with_fallback html_text
	ai_generation_instruction ai_extract_generation_action
	the_jawn_block the_jawn_mirror the_jawn_relation_for
	guide_character_normalize guide_character_name
);

package TestLog;
sub info { }
package FakeRows;
sub new { return bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }
sub hash { return $_[0]->{'rows'}->[0] }
package main;

my $CLOCK = 1_800_000_000_000;
my $ROOT = root();
my @ALL_ROWS;      # every archived Pen row, any conversation
my %SETTINGS;
my %MAIL_SETTINGS;
my @MAIL_SENT;
my $CAPTURED;
my $CAPTURED_MODEL;
my $REPLY = 'A calm answer.';
my $DECRYPT_CALLS = 0;
my @SQL;
my @BLOCK_CALLS;
my @MIRROR_CALLS;
my @ALLOW_FALLBACK;

%MAIL_SETTINGS = (
	chatbot_conversation => 'conv-now',
	chatbot_model => 'test-model',
	chatbot_model_fallback => 'fallback-model',
	visual_assistant => 'vision-model',
	chatbot_conversations => encode_json({
		'conv-now' => {
			uuid => 'conv-now', chatbot_conversation_name => 'Around the house',
			chatbot_model => 'test-model', chatbot_system_message => 'House notes.',
		},
		'conv-old' => { uuid => 'conv-old', chatbot_conversation_name => 'Star Trek', chatbot_model => 'test-model' },
		'conv-money' => { uuid => 'conv-money', chatbot_conversation_name => 'Money', chatbot_model => 'test-model' },
		'room-open' => {
			uuid => 'room-open', chatbot_conversation_name => 'Open room',
			chatbot_model => 'room-model', chatbot_topic => 'The rota',
			pen_identity => 'principal', participants => [ { character => 'jawn' } ],
		},
		'room-shut' => {
			uuid => 'room-shut', chatbot_conversation_name => 'Shut room',
			chatbot_model => 'room-model', chatbot_topic => 'The rota',
			participants => [ { character => 'jawn' } ],
		},
		'room-mark' => {
			uuid => 'room-mark', chatbot_conversation_name => 'Marked room',
			chatbot_model => 'room-model', chatbot_topic => 'The rota',
			pen_identity => 'principal',
			participants => [ { character => 'jawn' }, { character => '', name => 'Ghost' } ],
		},
		'room-sched-open' => {
			uuid => 'room-sched-open', chatbot_conversation_name => 'Scheduled principal room',
			chatbot_model => 'room-model', chatbot_topic => 'The rota',
			pen_identity => 'principal', pen_schedule => 1440, pen_free => 1,
			participants => [ { character => 'jawn' } ],
		},
		'room-sched-shut' => {
			uuid => 'room-sched-shut', chatbot_conversation_name => 'Scheduled anonymous room',
			chatbot_model => 'room-model', chatbot_topic => 'The rota',
			pen_schedule => 1440,
			participants => [ { character => 'jawn' } ],
		},
		'room-sched-owned' => {
			uuid => 'room-sched-owned', chatbot_conversation_name => 'Scheduled owned room',
			chatbot_model => 'room-model', chatbot_topic => 'The rota',
			pen_identity => 'principal', pen_owner => 'mara', pen_schedule => 1440,
			participants => [ { character => 'jawn' } ],
		},
	}),
);

my $JANE = 'janeperson0123456789abcde';

# The people a room's owner can resolve against: the house owner at its fixed
# row, the session person, a second principal with a stable person app, and a
# guest who is a person but not the principal.
my @PEOPLE = (
	{ uuid => 'owner', name => 'Gou', app => '', privilege => 'citizen', status => 'active' },
	{ uuid => $JANE, name => 'Jane', app => 'jawn', privilege => 'citizen', status => 'active' },
	{ uuid => 'mara-uuid', name => 'Mara', app => 'mara', privilege => 'citizen', status => 'active' },
	{ uuid => 'sam-guest-uuid', name => 'Sam', app => 'sam_guest', privilege => 'guest', status => 'active' },
);

# The people read, for the blocks that resolve a room owner. A where key the
# test leaves out is not a filter; a status is honoured like the real select.
sub people_db_select {
	my ($table, $cols, $where) = @_;
	$where ||= {};
	my @hit = grep {
		(!exists $where->{'uuid'} || ($_->{'uuid'} // '') eq ($where->{'uuid'} // ''))
			&& (!exists $where->{'app'} || ($_->{'app'} // '') eq ($where->{'app'} // ''))
			&& (!defined $where->{'status'} || ($_->{'status'} // '') eq $where->{'status'})
	} @PEOPLE;
	return FakeRows->new(\@hit);
}

sub row {
	my (%a) = @_;
	my $seq = scalar @ALL_ROWS;
	return {
		uuid => $a{'uuid'} // ('r' . $seq),
		body => $a{'body'} // '',
		manager_file => $a{'manager_file'} // 'jane',
		person => (exists $a{'person'} ? $a{'person'} : ''),
		app => (exists $a{'app'} ? $a{'app'} : ''),
		timestamp => $a{'timestamp'} // ($CLOCK - ($seq * 60_000)),
		contact => 'pen',
		conversation_uuid => $a{'conversation_uuid'} // '',
		status => $a{'status'} // 'sent',
		_seq => $seq,
	};
}

sub seed_person {
	my ($conv, $pairs) = @_;
	my $i = 0;
	my $base = $CLOCK - (scalar(@{$pairs}) * 120_000) - 60_000;
	foreach my $p (@{$pairs}) {
		my ($u, $a) = @{$p};
		push @ALL_ROWS, row(
			uuid => "$conv-u$i", body => $u, manager_file => 'jane',
			conversation_uuid => $conv, person => $JANE,
			timestamp => $base + $i * 120_000,
		);
		if (defined $a) {
			push @ALL_ROWS, row(
				uuid => "$conv-a$i", body => $a, manager_file => 'pen-reply',
				conversation_uuid => $conv, person => $JANE,
				timestamp => $base + $i * 120_000 + 1_000,
			);
		}
		$i++;
	}
}

sub reset_rows { @ALL_ROWS = (); }

# The one harness for a Pen turn with the person contract. Every stub the real
# code reaches is local, so a test can call it repeatedly.
sub call_pen {
	my (%opts) = @_;
	$CAPTURED = undef;
	$CAPTURED_MODEL = undef;
	@MAIL_SENT = ();
	@SQL = ();
	$DECRYPT_CALLS = 0;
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
	local *subs::note_encrypter = sub { return defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::note_decrypter = sub {
		$DECRYPT_CALLS++;
		my $c = $_[1];
		return '' unless defined $c && length $c;
		$c =~ s/^SEALED://;
		return $c;
	};
	# Two query shapes reach here: the conversation's own tail (conversation_uuid
	# = ?) and the person's archive (person = ?). The person archive's LIMIT is
	# the bound under test, so the stub honours it exactly like SQLite.
	local *subs::db_query = sub {
		my ($sql, @bind) = @_;
		push @SQL, $sql;
		return FakeRows->new([]) if $sql =~ /^\s*delete\b/i;
		my ($limit) = $sql =~ /limit\s+(\d+)/i;
		my @rows;
		if ($sql =~ /person\s*=\s*\?/) {
			my ($contact, $person) = @bind;
			@rows = grep {
				($_->{'contact'} // '') eq ($contact // '')
					&& ($_->{'person'} // '') eq ($person // '')
			} @ALL_ROWS;
		}
		elsif ($sql =~ /conversation_uuid\s*=\s*\?/ && $sql =~ /status\s*=\s*\?/) {
			my ($contact, $conv, $status, $since) = @bind;
			@rows = grep {
				($_->{'contact'} // '') eq ($contact // '')
					&& ($_->{'conversation_uuid'} // '') eq ($conv // '')
					&& ($_->{'status'} // '') eq ($status // '')
					&& (($_->{'timestamp'} // 0) > ($since // 0))
			} @ALL_ROWS;
		}
		elsif ($sql =~ /conversation_uuid\s*=\s*\?/) {
			my ($contact, $conv) = @bind;
			@rows = grep {
				($_->{'contact'} // '') eq ($contact // '')
					&& ($_->{'conversation_uuid'} // '') eq ($conv // '')
			} @ALL_ROWS;
		}
		@rows = sort { ($b->{'timestamp'} // 0) <=> ($a->{'timestamp'} // 0) } @rows;
		splice @rows, $limit if defined $limit && @rows > $limit;
		return FakeRows->new(\@rows);
	};
	local *subs::ai_role_thinking_effective = sub { return 0 };
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($model, $fallback, $messages, $thinking, $role, $wire_opts) = @_;
		$CAPTURED = $messages;
		$CAPTURED_MODEL = $model;
		if ($wire_opts && $wire_opts->{'on_delta'}) {
			$wire_opts->{'on_delta'}->('text', $REPLY);
			return ([], undef);
		}
		return ([ { type => 'text', text => $REPLY } ], undef);
	};
	local *subs::generate_ai_media = sub { return (undef, undef) };
	local *Websocket::mail_send = sub { push @MAIL_SENT, { %{ $_[0] || {} } }; return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return 'console' };
	local *subs::the_jawn_block = sub {
		my ($surface, $opts) = @_;
		push @BLOCK_CALLS, { surface => $surface, %{ $opts || {} } };
		return 'PERSONA-BLOCK';
	};
	local *subs::the_jawn_mirror = sub {
		my ($opts) = @_;
		push @MIRROR_CALLS, { %{ $opts || {} } };
		return (($opts || {})->{'relation'} // '') eq 'principal' ? 'MIRROR-NOTE' : '';
	};

	my ($reply) = subs::pen_message({
		msg => $opts{'msg'},
		uuid => $opts{'uuid'} // 'turn-uuid',
		msg_data => $opts{'msg_data'},
		conversation_uuid => $opts{'conversation_uuid'},
		type => $opts{'type'} // 'chat',
		pen_speaker => $opts{'pen_speaker'},
		pen_participants => $opts{'pen_participants'},
		pen_buffered => $opts{'pen_buffered'},
		pen_chair_turn => $opts{'pen_chair_turn'},
		pen_person => $opts{'pen_person'},
		pen_person_name => $opts{'pen_person_name'},
		pen_person_relation => $opts{'pen_person_relation'},
		mail_contact => 'pen',
	});
	return ($reply, $CAPTURED);
}

sub system_of { return (ref $_[0] eq 'ARRAY' && @{$_[0]}) ? ($_[0]->[0]{'content'} // '') : ''; }

# ---------------------------------------------------------------- fixtures
reset_rows();
seed_person('conv-old', [
	[ 'talk about Star Trek', 'The original series is the one.' ],
]);
seed_person('conv-money', [
	[ 'how much did I spend on cigarettes', '$285.73 in 2026' ],
]);
seed_person('conv-now', [
	[ 'the kettle is on', 'Let it steep.' ],
	[ 'what should I cook tonight', 'Something simple.' ],
]);

# ---------------------------------------------------------------- solo principal
{
	@BLOCK_CALLS = ();
	@MIRROR_CALLS = ();
	my ($reply, $messages) = call_pen(
		conversation_uuid => 'conv-now',
		msg => 'tell me something nice',
		pen_person => $JANE,
		pen_person_name => 'Jane',
		pen_person_relation => 'principal',
	);
	my $system = system_of($messages);
	like($system, qr/\QYou are speaking with Jane.\E/,
		'a known principal is named in solo Pen');
	like($system, qr/\QHouse notes.\E/, 'the conversation notes still ride along');
	like($system, qr/\QPERSONA-BLOCK\E/, 'the house persona block is present');
	like($system, qr/\QMIRROR-NOTE\E/, 'and the delivery mirror');
	like($system, qr/WHAT YOU KNOW ABOUT JANE \(from your earlier Pen conversations\):/,
		'with a bounded what-you-know block');
	like($system, qr/\Q[Star Trek] talk about Star Trek\E/,
		'carrying a subject from another conversation');
	unlike($system, qr/RECALLED \(from your earlier conversations/,
		'a neutral turn recalls nothing across conversations');
	is(scalar @{$messages}, 2, 'the wire is still a system message and the newest turn');
	is($BLOCK_CALLS[0]{'surface'}, 'pen_solo',
		'solo Pen speaks on its own one-to-one register, not the room register');
	is($BLOCK_CALLS[0]{'relation'}, 'principal', 'as the principal');
	is($MIRROR_CALLS[0]{'relation'}, 'principal', 'and the mirror is asked for the principal');
	is($MIRROR_CALLS[0]{'person'}, $JANE, 'with the person whose reading it is');
}

# ---------------------------------------------------------------- no person: unchanged
{
	@BLOCK_CALLS = ();
	@MIRROR_CALLS = ();
	my ($reply, $messages) = call_pen(
		conversation_uuid => 'conv-now',
		msg => 'tell me something nice',
	);
	my $system = system_of($messages);
	unlike($system, qr/You are speaking with/, 'an unknown speaker gets no name line');
	unlike($system, qr/PERSONA-BLOCK/, 'no house persona block');
	unlike($system, qr/MIRROR-NOTE/, 'no delivery mirror');
	unlike($system, qr/WHAT YOU KNOW ABOUT/, 'and no person block');
	is(scalar @BLOCK_CALLS, 0, 'the persona is not even asked for');
	is(scalar @MIRROR_CALLS, 0, 'nor the mirror');
	like($system, qr/\QHouse notes.\E/, 'the conversation notes are unchanged');
}

# ---------------------------------------------------------------- a named guest is not the principal
{
	@BLOCK_CALLS = ();
	@MIRROR_CALLS = ();
	my ($reply, $messages) = call_pen(
		conversation_uuid => 'conv-now',
		msg => 'tell me something nice',
		pen_person => 'guest-uuid',
		pen_person_name => 'Sam',
		pen_person_relation => 'guest',
	);
	my $system = system_of($messages);
	unlike($system, qr/You are speaking with Sam/, 'a guest is never named');
	unlike($system, qr/PERSONA-BLOCK|MIRROR-NOTE|WHAT YOU KNOW ABOUT/,
		'and gets none of the principal material');
	is(scalar @BLOCK_CALLS, 0, 'the persona is not asked for either');
}

# ---------------------------------------------------------------- cross-conversation recall
{
	# The live path files the person's line before the turn, so the newest user
	# row is the recall phrase.
	push @ALL_ROWS, row(
		uuid => 'conv-now-recall',
		body => 'what did I say about cigarettes earlier',
		manager_file => 'jane',
		conversation_uuid => 'conv-now',
		person => $JANE,
		timestamp => $CLOCK + 5_000,
	);
	my ($reply, $messages) = call_pen(
		conversation_uuid => 'conv-now',
		msg => 'what did I say about cigarettes earlier',
		pen_person => $JANE,
		pen_person_name => 'Jane',
		pen_person_relation => 'principal',
	);
	my $system = system_of($messages);
	like($system, qr/RECALLED \(from your earlier conversations with Jane\):/,
		'an explicit recall adds the person RECALLED block');
	my ($recalled) = $system =~ /RECALLED \(from your earlier conversations with Jane\):\n(.*?)(?:\n\n|\z)/s;
	like($recalled // '', qr/\Qcigarettes\E/, 'with the old question');
	like($recalled // '', qr/\$285\.73 in 2026/, 'and its answer');
	unlike($recalled // '', qr/\Qkettle\E/,
		'the current thread is deduped, not repeated');
	my @wide = grep { /person\s*=\s*\?/ && /limit\s+200/ } @SQL;
	ok(scalar @wide, 'a recall turn reads the bounded person archive');
}

# ---------------------------------------------------------------- bounded always-on block
{
	reset_rows();
	my @pairs;
	for my $i (1 .. 120) {
		push @pairs, [ "note $i about the same thing", 'Noted.' ];
	}
	seed_person('conv-many', \@pairs);
	seed_person('conv-now', [ [ 'the kettle is on', 'Let it steep.' ] ]);

	my ($reply, $messages) = call_pen(
		conversation_uuid => 'conv-now',
		msg => 'tell me something nice',
		pen_person => $JANE,
		pen_person_name => 'Jane',
		pen_person_relation => 'principal',
	);
	my $system = system_of($messages);
	my ($block) = $system =~ /(WHAT YOU KNOW ABOUT JANE.*?)(?:\n\n|\z)/s;
	ok(defined $block && length $block, 'the person block is present on a neutral turn');
	my @lines = grep { /^- / } split /\n/, ($block // '');
	cmp_ok(scalar @lines, '<=', 6, 'it carries at most six subjects');
	cmp_ok(length($block // ''), '<=', 700, 'and stays inside its character cap');
	my @block_sql = grep { /person\s*=\s*\?/ && /limit\s+40/ } @SQL;
	ok(scalar @block_sql, 'the block query carries its own bound');
	my @wide = grep { /person\s*=\s*\?/ && /limit\s+200/ } @SQL;
	is(scalar @wide, 0, 'a neutral turn never scans the wider person archive');
	cmp_ok($DECRYPT_CALLS, '<', 70, 'and decrypts only the bounded tails');
	unlike($system, qr/RECALLED \(from your earlier conversations/,
		'with nothing recalled');
}

# ---------------------------------------------------------------- a principal room, and a shut room
{
	push @ALL_ROWS, row(
		uuid => 'room-open-u0', body => 'Should we keep the rota?', manager_file => 'jane',
		conversation_uuid => 'room-open', person => $JANE, timestamp => $CLOCK + 1_000,
	);
	push @ALL_ROWS, row(
		uuid => 'room-shut-u0', body => 'Should we keep the rota?', manager_file => 'jane',
		conversation_uuid => 'room-shut', person => $JANE, timestamp => $CLOCK + 1_000,
	);
	my @roster = (
		{ key => 'jawn', character => 'jawn', name => 'Jawn', model => '', system_message => '', media => [], vision => 0 },
	);
	@BLOCK_CALLS = ();
	my ($reply, $messages) = call_pen(
		conversation_uuid => 'room-open',
		msg => 'Should we keep the rota?',
		type => 'chat',
		pen_speaker => $roster[0],
		pen_participants => \@roster,
		pen_buffered => 1,
		pen_person => $JANE,
		pen_person_name => 'Jane',
		pen_person_relation => 'principal',
	);
	my $system = system_of($messages);
	like($system, qr/\QYou are speaking with Jane.\E/,
		'a room that opted in names the principal');
	like($system, qr/WHAT YOU KNOW ABOUT JANE/, 'and carries the person layer');
	my ($principal_block) = grep { ($_->{'relation'} // '') eq 'principal' } @BLOCK_CALLS;
	ok($principal_block, 'the cast voice still speaks with the principal relation');
	is($principal_block->{'surface'}, 'pen', 'a room turn keeps the multi-speaker register');
	my @user_lines = map { $_->{'content'} // '' } grep { ref $_ eq 'HASH' && ($_->{'role'} // '') eq 'user' } @{$messages};
	ok((grep { /\AYou: Should we keep the rota\?/ } @user_lines),
		'an attributed person row reads as You, not as a character');
	ok(!(grep { /\AJawn: Should we keep the rota\?/ } @user_lines),
		'and never takes a cast name');

	@BLOCK_CALLS = ();
	my ($shut, $shut_messages) = call_pen(
		conversation_uuid => 'room-shut',
		msg => 'Should we keep the rota?',
		type => 'chat',
		pen_speaker => $roster[0],
		pen_participants => \@roster,
		pen_buffered => 1,
		pen_person => $JANE,
		pen_person_name => 'Jane',
		pen_person_relation => 'principal',
	);
	my $shut_system = system_of($shut_messages);
	unlike($shut_system, qr/You are speaking with Jane/,
		'an anonymous room never learns the name, even with a principal session');
	unlike($shut_system, qr/WHAT YOU KNOW ABOUT JANE/,
		'and never sees the private person block');
	unlike($shut_system, qr/\QJane\E/, 'the name does not leak in another form');
}

# ---------------------------------------------------------------- an explicit person marker
{
	my $base = $CLOCK + 3_000;
	push @ALL_ROWS, row(
		uuid => 'room-mark-p0', body => 'marked person line', manager_file => 'jane',
		conversation_uuid => 'room-mark', person => 'owner', app => 'person', timestamp => $base,
	);
	push @ALL_ROWS, row(
		uuid => 'room-mark-c0', body => 'cast line', manager_file => 'pen-reply',
		conversation_uuid => 'room-mark', person => 'ghost', timestamp => $base + 1_000,
	);
	push @ALL_ROWS, row(
		uuid => 'room-mark-u0', body => 'old person line', manager_file => 'jane',
		conversation_uuid => 'room-mark', person => $JANE, timestamp => $base + 2_000,
	);
	my @roster = (
		{ key => 'jawn', character => 'jawn', name => 'Jawn', model => '', system_message => '', media => [], vision => 0 },
		{ key => 'ghost', character => '', name => 'Ghost', model => '', system_message => '', media => [], vision => 0 },
	);
	my ($reply, $messages) = call_pen(
		conversation_uuid => 'room-mark',
		msg => 'the newest line',
		type => 'chat',
		pen_speaker => $roster[0],
		pen_participants => \@roster,
		pen_buffered => 1,
		pen_person => $JANE,
		pen_person_name => 'Jane',
		pen_person_relation => 'principal',
	);
	my $user_text = join "\n",
		map { $_->{'content'} // '' }
		grep { ref $_ eq 'HASH' && ($_->{'role'} // '') eq 'user' } @{$messages};
	like($user_text, qr/^You: marked person line$/m,
		'the explicit marker reads a short person id as You');
	like($user_text, qr/^Ghost: cast line$/m,
		'a cast row keeps its own name, never You');
	like($user_text, qr/^You: old person line$/m,
		'a row written before the marker still reads as You by its uuid shape');
	unlike($user_text, qr/^owner: /m, 'the marked row never takes a cast name');
	is(subs::pen_person_marker(), 'person', 'the marker value is the row contract');
}

# ---------------------------------------------------------------- the archive row is attributable
{
	my $ws = read_file($ROOT . '/lib/JawnOS/Controller/mail_ws.pm');
	like($ws, qr/\$pen_msg\{'person'\}\s*=\s*\$pen_person_uuid/,
		'the person\'s own Pen row stores its person');
	like($ws, qr/\$pen_msg\{'app'\}\s*=\s*&subs::pen_person_marker\(\)/,
		'and marks that row explicitly as the person, not by uuid shape');
	like($ws, qr/\$mesg->\{'person'\}\s*=\s*\$pen_person_uuid/,
		'and the solo reply row is attributable too');
	like($ws, qr/person\s*=>\s*\$pen_person_uuid/, 'the room run is handed the person');
	like($ws, qr/pen_person_identity\(\$c\)/, 'from one derivation of the session person');

	my $sent = read_file($ROOT . '/lib/JawnOS/Domain/Sent.pm');
	like($sent, qr/pen_person_name\s*=>\s*\$opts->\{'person_name'\}/,
		'the runner carries the person into every turn');
}

# ---------------------------------------------------------------- the person is derived once
{
	package FakeSession;
	sub new { my ($class, %s) = @_; return bless { %s }, $class }
	sub session { my ($self, $key) = @_; return $self->{$key} }
	package main;

	my @people = (
		{ uuid => $JANE, name => 'Jane', app => 'jawn', privilege => 'citizen' },
		{ uuid => 'guest-uuid', name => 'Sam', app => '', privilege => 'guest' },
	);
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		my @hit = grep { ($_->{'uuid'} // '') eq ($where->{'uuid'} // '') } @people;
		return FakeRows->new(\@hit);
	};
	local *subs::person_for_device = sub {
		my ($device) = @_;
		return undef unless $device eq 'dev-jane';
		return { uuid => $JANE, name => 'Jane', app => 'jawn', privilege => 'citizen' };
	};

	my ($uuid, $name, $relation) = subs::pen_person_identity(FakeSession->new(person_uuid => $JANE));
	is($uuid, $JANE, 'the session person is the person');
	is($name, 'Jane', 'with their name');
	is($relation, 'principal', 'and the principal relation');

	($uuid, $name, $relation) = subs::pen_person_identity(FakeSession->new(device_uuid => 'dev-jane'));
	is($uuid, $JANE, 'a session with no person falls back to its paired device');
	is($name, 'Jane', 'and still finds the name');
	is($relation, 'principal', 'as the principal');

	($uuid, $name, $relation) = subs::pen_person_identity(FakeSession->new());
	is($uuid, '', 'no person, no device: nothing is carried');
	is($name, '', 'and no name is invented');
	is($relation, '', 'and no relation is guessed');

	($uuid, $name, $relation) = subs::pen_person_identity(FakeSession->new(person_uuid => 'guest-uuid'));
	is($relation, 'guest', 'a guest stays a guest');
	is($name, 'Sam', 'with their own name');
}

# ---------------------------------------------------------------- a scheduled room inherits the owner
{
	local *subs::db_select = \&people_db_select;

	my @inherited = subs::pen_room_person({ pen_identity => 'principal' });
	is_deeply(\@inherited, [ 'owner', 'Gou', 'principal' ],
		'a scheduled principal room with no session inherits the house owner');

	my @none = subs::pen_room_person({ pen_identity => 'anonymous' });
	is_deeply(\@none, [ '', '', '' ], 'a scheduled anonymous room stays anonymous');

	my @live = subs::pen_room_person(
		{ pen_identity => 'principal' },
		FakeSession->new(person_uuid => $JANE),
	);
	is_deeply(\@live, [ $JANE, 'Jane', 'principal' ],
		'a live session person wins over the derived owner');

	# The room's own owner, by person app or by row uuid.
	my @owned = subs::pen_room_person({ pen_identity => 'principal', pen_owner => 'mara' });
	is_deeply(\@owned, [ 'mara-uuid', 'Mara', 'principal' ],
		"a principal room's own owner wins over the house owner");
	my @owned_uuid = subs::pen_room_person({ pen_identity => 'principal', pen_owner => 'mara-uuid' });
	is_deeply(\@owned_uuid, [ 'mara-uuid', 'Mara', 'principal' ],
		'a room owner stored as a row uuid resolves the same person');

	my @guest_owner = subs::pen_room_person({ pen_identity => 'principal', pen_owner => 'sam_guest' });
	is_deeply(\@guest_owner, [ 'owner', 'Gou', 'principal' ],
		'a guest room owner falls back to the house owner');
	my @unknown_owner = subs::pen_room_person({ pen_identity => 'principal', pen_owner => 'nobody-here' });
	is_deeply(\@unknown_owner, [ 'owner', 'Gou', 'principal' ],
		'an unknown room owner falls back to the house owner');

	my @anonymous_owned = subs::pen_room_person({ pen_identity => 'anonymous', pen_owner => 'mara' });
	is_deeply(\@anonymous_owned, [ '', '', '' ], 'an anonymous room ignores its owner');

	my @live_owned = subs::pen_room_person(
		{ pen_identity => 'principal', pen_owner => 'mara' },
		FakeSession->new(person_uuid => $JANE),
	);
	is_deeply(\@live_owned, [ $JANE, 'Jane', 'principal' ],
		'a live session person still wins over the room owner');

	# The resolver and the picker's source.
	is(subs::pen_room_owner_person('mara')->{'uuid'}, 'mara-uuid', 'a person app resolves the owner');
	is(subs::pen_room_owner_person('mara-uuid')->{'uuid'}, 'mara-uuid', 'a row uuid resolves the owner');
	is(subs::pen_room_owner_person($JANE)->{'uuid'}, $JANE, 'the session person is a principal owner');
	ok(!defined subs::pen_room_owner_person('sam_guest'), 'a guest never resolves as an owner');
	ok(!defined subs::pen_room_owner_person('nobody-here'), 'an unknown key never resolves');

	my $choices = subs::pen_room_owner_choices();
	is_deeply([ map { $_->{'key'} } @{$choices} ], [ 'jawn', 'mara' ],
		'the picker lists the principals by their stable key, without the house owner');
	is_deeply([ map { $_->{'name'} } @{$choices} ], [ 'Jane', 'Mara' ], 'with their names');
}

# ---------------------------------------------------------------- the room bar names the owner
{
	local *subs::db_select = \&people_db_select;

	# The live session's principal is the person the replies address, so the bar
	# names them first; the scheduled owner stays the fallback when the session
	# carries no principal, and an anonymous room still names nobody.
	my $live = { uuid => $JANE, name => 'Jane', relation => 'principal' };
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' }, $live), 'Jane',
		'a live principal wins the bar over the scheduled room owner');
	is(subs::pen_room_owner_label({ pen_identity => 'principal' }, $live), 'Jane',
		'and over the house owner');
	is(subs::pen_room_owner_label({ pen_identity => 'anonymous', pen_owner => 'mara' }, $live), '',
		'an anonymous room still names nobody, even with a live principal');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' },
		{ uuid => 'sam-guest-uuid', name => 'Sam', relation => 'guest' }), 'Mara',
		'a live guest never takes the bar; the scheduled owner stays');
	is(subs::pen_room_owner_label({ pen_identity => 'principal' },
		{ uuid => 'sam-guest-uuid', name => 'Sam', relation => 'guest' }), 'Gou',
		'and the house owner stays for a guest with no room owner');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' },
		FakeSession->new(person_uuid => $JANE)), 'Jane',
		'the session is derived into the live principal the bar names');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' },
		FakeSession->new(person_uuid => 'sam-guest-uuid')), 'Mara',
		'a guest session is never named');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' },
		FakeSession->new()), 'Mara',
		'with no session the scheduled owner is unchanged');

	my $live_person = subs::pen_room_live_person(FakeSession->new(person_uuid => $JANE));
	is($live_person->{'uuid'}, $JANE, 'the live helper resolves the session person');
	is($live_person->{'name'}, 'Jane', 'with their name');
	is($live_person->{'relation'}, 'principal', 'only when the relation calls them the principal');
	ok(!defined subs::pen_room_live_person(FakeSession->new(person_uuid => 'sam-guest-uuid')),
		'a guest is not a live principal');
	ok(!defined subs::pen_room_live_person(FakeSession->new()),
		'and no session is no live person');

	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' }), 'Mara',
		'a principal room bar names the principal it runs as');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara-uuid' }), 'Mara',
		'a row uuid resolves to the same name');
	is(subs::pen_room_owner_label({ pen_identity => 'principal' }), 'Gou',
		'with no owner chosen it names the house owner');
	is(subs::pen_room_owner_label({ pen_identity => 'anonymous', pen_owner => 'mara' }), '',
		'an anonymous room never names its stored owner');
	is(subs::pen_room_owner_label({ pen_identity => 'anonymous' }), '',
		'and an anonymous room with no owner names nobody');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'sam_guest' }), 'Gou',
		'a guest key names the house owner the room falls back to');
	is(subs::pen_room_owner_label({}), '', 'a plain conversation names nobody');
	is(eval { subs::pen_room_owner_label() }, '', 'a missing conversation is not fatal');

	# The stored owner went inactive: the room runs as the house owner, so the
	# bar shows the principal it actually speaks as, never the revoked name.
	my @saved_people = @PEOPLE;
	my @inactive = map { { %$_, ($_->{'uuid'} eq 'mara-uuid' ? (status => 'inactive') : ()) } } @PEOPLE;
	@PEOPLE = @inactive;
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'mara' }), 'Gou',
		'an inactive owner shows the house owner the room actually runs as');
	is(subs::pen_room_owner_label({ pen_identity => 'principal', pen_owner => 'nobody-here' }), 'Gou',
		'an unknown owner shows the same safe fallback');

	# With no house owner row either, the choice is named instead of nothing.
	my @no_owner = grep { $_->{'uuid'} ne 'owner' } @PEOPLE;
	@PEOPLE = @no_owner;
	is(subs::pen_room_owner_label({ pen_identity => 'principal' }), 'House owner',
		'with no house owner row the bar says House owner rather than nothing');
	is(subs::pen_room_owner_label({ pen_identity => 'anonymous', pen_owner => 'mara' }), '',
		'and an anonymous room still names nobody when the rows are gone');
	@PEOPLE = @saved_people;
}

# ---------------------------------------------------------------- the room owner round-trips through a save
{
	local *subs::db_select = \&people_db_select;

	my $convs = { 'room-x' => { uuid => 'room-x', pen_identity => 'principal' } };
	subs::pen_room_apply_ops($convs, 'room-x', [ { scope => 'conversation', field => 'pen_owner', value => 'mara' } ]);
	is($convs->{'room-x'}->{'pen_owner'}, 'mara', 'a save stores the chosen principal by its app');

	subs::pen_room_apply_ops($convs, 'room-x', [ { scope => 'conversation', field => 'pen_owner', value => $JANE } ]);
	is($convs->{'room-x'}->{'pen_owner'}, 'jawn', 'a uuid save stores the stable person app');

	subs::pen_room_apply_ops($convs, 'room-x', [ { scope => 'conversation', field => 'pen_owner', value => 'sam_guest' } ]);
	is($convs->{'room-x'}->{'pen_owner'}, 'jawn', 'a guest save is ignored and the stored owner stays');

	subs::pen_room_apply_ops($convs, 'room-x', [ { scope => 'conversation', field => 'pen_owner', value => 'nobody-here' } ]);
	is($convs->{'room-x'}->{'pen_owner'}, 'jawn', 'an unknown save is ignored too');

	# The stored blob is what a later read sees: the key survives the JSON.
	my $stored = decode_json(encode_json($convs));
	is($stored->{'room-x'}->{'pen_owner'}, 'jawn', 'the owner survives the settings JSON round-trip');

	subs::pen_room_apply_ops($convs, 'room-x', [ { scope => 'conversation', field => 'pen_owner', value => '' } ]);
	ok(!exists $convs->{'room-x'}->{'pen_owner'}, 'an emptied control drops the owner back to the house owner');
}

# ---------------------------------------------------------------- the kicked room carries its person
{
	my ($INSERTED, $RUN_OPTS);
	local *subs::pen_settings = sub {
		return { chatbot_conversations => $MAIL_SETTINGS{'chatbot_conversations'} };
	};
	local *subs::pen_room_participants = sub {
		return [ { key => 'jawn', character => 'jawn', name => 'Jawn', model => '', system_message => '', media => [], vision => 0 } ];
	};
	local *subs::pen_room_senses = sub { return [] };
	local *subs::pen_room_schedule = sub { return { targets => [] } };
	local *subs::pen_room_run = sub { $RUN_OPTS = $_[0]; return { turns => 1 } };
	local *subs::db_insert = sub { $INSERTED = $_[1]; return 1 };
	local *subs::random_string_creator = sub { return 'kick-row' };
	local *subs::manager_file_maker = sub { return 'jane' };
	local *subs::note_encrypter = sub { return defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::suds_grabber = sub { return 'test-suds' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::pen_room_visible = sub { return 1 };
	local *subs::c_maker = sub { return undef };
	local *subs::db_select = \&people_db_select;

	my $turns = subs::pen_room_kick('room-sched-open');
	is($turns, 1, 'the scheduled principal room runs a turn');
	is($INSERTED->{'person'}, 'owner', 'its opening row is attributed to the owner');
	is($INSERTED->{'app'}, 'person', 'and carries the explicit person marker');
	is($RUN_OPTS->{'person'}, 'owner', 'the round is handed the owner');
	is($RUN_OPTS->{'person_name'}, 'Gou', 'with their name');
	is($RUN_OPTS->{'person_relation'}, 'principal', 'and the principal relation');
	is($RUN_OPTS->{'conversation'}{'pen_free'}, 1, 'and the room\'s free-run switch rides the kick');

	$INSERTED = undef;
	$RUN_OPTS = undef;
	subs::pen_room_kick('room-sched-owned');
	is($INSERTED->{'person'}, 'mara-uuid', "a room with its own owner attributes that principal's opening row");
	is($RUN_OPTS->{'person'}, 'mara-uuid', 'and the round runs as that principal');
	is($RUN_OPTS->{'person_name'}, 'Mara', 'with their name');
	is($RUN_OPTS->{'person_relation'}, 'principal', 'and the principal relation');

	$INSERTED = undef;
	$RUN_OPTS = undef;
	subs::pen_room_kick('room-sched-shut');
	ok(!exists $INSERTED->{'person'}, 'a scheduled anonymous room attributes nobody');
	ok(!exists $INSERTED->{'app'}, 'and marks no row as the person');
	is($RUN_OPTS->{'person'}, '', 'the round is handed no person');
	is($RUN_OPTS->{'person_relation'}, '', 'and no relation');

	$INSERTED = undef;
	$RUN_OPTS = undef;
	local *subs::pen_room_visible = sub { return 0 };
	my $hidden_turns = subs::pen_room_kick('room-sched-open');
	is($hidden_turns, 0, 'a scheduled kick refuses while Pen is not on a screen');
	ok(!defined $INSERTED, 'and files no opening line for a room nobody can see');
	ok(!defined $RUN_OPTS, 'and starts no round');
}

# ---------------------------------------------------------------- bounded by construction
{
	my $source = read_file($ROOT . '/lib/JawnOS/Domain/Sent.pm');
	like($source, qr/\$PEN_PERSON_BLOCK_SCAN\s*=\s*\d+/, 'the block scan is a constant');
	like($source, qr/\$PEN_PERSON_RECALL_SCAN\s*=\s*\d+/, 'the recall scan is a constant');
	like($source, qr/\$PEN_PERSON_BLOCK_CAP\s*=\s*\d+/, 'the block has a character cap');
}

done_testing();
