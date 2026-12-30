package subs;

# Sent: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use JawnOS::PDF::Store ();
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $database;
our $device;
our $gb;
our $log;
our %m;

# How long a letter took to write, from the compose's first keystroke. A
# missing, malformed or implausible stamp - an old client, a clock that jumped,
# a tab left open for a day - falls back to the house's second or two, so an
# email record never inherits the app's years-long default warranty.
sub mail_writing_ms {
	my ($started, $now) = @_;
	$now = &subs::rightNow() unless defined $now;
	my $default = 2000;
	return $default unless defined $started && $started =~ /^\s*\d{12,}\s*$/;
	my $elapsed = $now - ($started + 0);
	return $default if $elapsed < 1000;
	return 24 * 60 * 60 * 1000 if $elapsed > 24 * 60 * 60 * 1000;
	return $elapsed;
}

# A letter that leaves is filed like one that arrives: an appointment on the
# app of the address it went to, so that app's details show both sides of the
# conversation. The attachments are copied into that app's own folders and
# written into the row's file column, and the mailbox row's uuid rides in the
# data so the envelope in the details can open the very message.
sub sent_mail_filer {
	my $data = shift;
	return unless $data->{'to'};
	my $c = $data->{'c'} || &subs::c_maker();
	my $device = &subs::device_setter();
	my $app_row = &subs::db_query('select app from settings where setting = ? and value = ? and device = ? order by app limit 1', 'email', $data->{'to'}, $device)->hashes->[0];
	return unless $app_row && $app_row->{'app'};
	my $app = $app_row->{'app'};
	my $files = [];
	foreach my $f ( @{$data->{'files'} || []} ) {
		next unless $f->{'src'} && -e $f->{'src'};
		my ($destination,$asset,$type) = &subs::file_device_renamer({ file => ($f->{'name'} || $f->{'src'}), app => $app, is_thumb => 0 });
		system('mkdir', '-p', $destination) unless -e $destination;
		copy($f->{'src'}, $destination . $asset);
		push @{$files}, {
			server_time => &subs::rightNow(),
			f => $destination . $asset,
			uuid => &subs::random_string_creator(28),
			type => $f->{'type'} || $type,
			name => $f->{'name'},
			mail_uuid => $data->{'mail_uuid'}
		};
	}
	my $jfile = scalar @{$files} > 0 ? encode_json $files : undef;
	my $stamp = $data->{'timestamp'} || &subs::rightNow();
	# the route measured the writing at the press; a caller with only the
	# first-keystroke stamp (the outbox sweep) is measured against the stamp now
	my $writing_ms = $data->{'writing_ms'};
	$writing_ms = &mail_writing_ms($data->{'started'}, $stamp)
		unless defined $writing_ms && $writing_ms =~ /^\d+$/ && $writing_ms >= 1000;
	$writing_ms = 2000 if $writing_ms < 1000;
	$writing_ms = 24 * 60 * 60 * 1000 if $writing_ms > 24 * 60 * 60 * 1000;
	my $appt = &Manager::appointment_writer($c, {
		app => $app,
		type => 'email',
		timestamp => $stamp,
		# The letter records the writing time as its duration; its warranty stays
		# the app's own, as for any other appointment.
		duration => $writing_ms,
		notes => &subs::note_encrypter(&subs::suds_grabber(), $data->{'body'}),
		file => $jfile,
		data => encode_json({ mail_uuid => $data->{'mail_uuid'}, email => $data->{'to'} })
	});
	&file_encrypter({ app => $app, timestamp => $appt->{'timestamp'}, suds => &subs::suds_grabber() }) if $appt && $appt->{'uuid'};
	return $appt;
}

sub email_send {
	my $data = shift;

	my $c = $data->{'c'} ? $data->{'c'} : &subs::c_maker();
	my $suds = &subs::session_suds($c);
	$data->{'attachments'} = [] unless $data->{'attachments'};
	my $email_server = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_config' }) } || [];
	return { result => 'no server' } if scalar @{$email_server} == 0;
	@{$email_server} = grep { $_->{'uuid'} eq $data->{'from'} } @{$email_server};
	return { result => 'server no longer exists' } if scalar @{$email_server} == 0;
	my $es = $email_server->[0];
	require Email::Stuffer;
	require Email::Sender::Transport::SMTP;
	require Authen::SASL;
	my $smtp_data = {
		host          => $es->{'smtp_server'},
		port          => $es->{'smtp_port'},
		ssl           => $es->{'smtp_encryption'} eq 'SSL' ? 1 : 0,
	};
	# an oauth2 account authenticates with a bearer token (XOAUTH2); a plain one
	# with its password, exactly as before
	if (($es->{'auth'} || '') eq 'oauth2') {
		my $token = &subs::email_oauth_token($es, $suds);
		return { result => 'no oauth token' } unless length $token;
		$smtp_data->{'sasl_authenticator'} = Authen::SASL->new(mechanism => 'XOAUTH2', callback => { user => $es->{'email'}, pass => $token });
	}
	else {
		$smtp_data->{'sasl_username'} = $es->{'email'};
		$smtp_data->{'sasl_password'} = &subs::note_decrypter($suds, $es->{'password'});
	}
	my $transport = Email::Sender::Transport::SMTP->new($smtp_data);
	my $stuffer = Email::Stuffer
		->from(&subs::format_name($es->{'name'} || &subs::self_name() || &subs::setting_grabber({ app => 'me', setting => 'my_name' })) . ' <' . $es->{'email'} . '>')
		->to($data->{'email'})
		->subject(&subs::note_decrypter($suds, $data->{'subject'}))
		->transport($transport);
	# carbon copies: cc is visible to everyone, bcc only reaches the smtp envelope
	# (Email::Stuffer keeps it out of the headers). Both are plain addresses.
	$stuffer->cc($data->{'cc'}) if $data->{'cc'};
	$stuffer->bcc($data->{'bcc'}) if $data->{'bcc'};
	# the thread headers: our own Message-ID (the mailbox row's uuid, so every letter
	# can be named and matched) and, for a reply, what it answers and the chain so far
	$stuffer->header('Message-ID' => $data->{'message_id'}) if $data->{'message_id'};
	$stuffer->header('In-Reply-To' => $data->{'in_reply_to'}) if $data->{'in_reply_to'};
	$stuffer->header('References' => $data->{'references'}) if $data->{'references'};

	my $dom = Mojo::DOM->new(&subs::note_decrypter($suds, $data->{'body'}));

	if ($dom->find('*')->size > 0) {
		$stuffer->html_body(&subs::note_decrypter($suds, $data->{'body'}));
	}
	else {
		$stuffer->text_body(&subs::note_decrypter($suds, $data->{'body'}));
	}
	$data->{'attachments'} = eval { return decode_json $data->{'attachments'} } || [];
	my @locations;
	# the files ride along twice: once for the letter itself, and once to be
	# filed into the recipient's app once the send lands
	my @mail_files;
	foreach my $att ( @{$data->{'attachments'}} ) {
		if ($att->{'type'} eq 'printer') {
			my $loc_name = &subs::format_name($att->{'printer'}->{'type'}) . ' ' . $att->{'printer'}->{'id'} . '.pdf';
			my $loc = $gb::tmp_dir . '/' . $loc_name;
			push @locations, $loc;
			# The store's own engine draws the paper from the attachment's data,
			# with no network and no second renderer to install.
			my ($bytes, $error) = JawnOS::PDF::Store::paper_bytes($att->{'printer'} || {});
			if (defined $bytes && length $bytes) {
				write_file($loc, $bytes);
			}
			&subs::log_writer('mail paper ' . $loc_name . ' drawn: ' . (-s $loc) . ' bytes');
			if (-s $loc) {
				$stuffer->attach_file($loc);
				push @mail_files, { src => $loc, name => $loc_name, type => 'document' };
			}
			else {
				&subs::log_writer('mail paper ' . $loc_name . ' not drawn: ' . ($error || 'no PDF was made'));
			}
		}
		else {

			my $file = $att->{'file'};
			my $app = $att->{'app'};
			my ($destination,$asset,$type,$fapp) = &subs::file_device_renamer({ file => $file->{'f'}, app => $app, type => $file->{'type'} });

			$c->param('file' => $destination . $asset);
			$c->param('duty' => 'collection');
			my $job = &Manager::rock_and_roll($c);

			$stuffer->attach($job->{'data'}, filename => $file->{'of'} || $asset, content_type => $job->{'fd'});
			push @mail_files, { src => $destination . $asset, name => ($file->{'of'} || $asset), type => ($file->{'type'} || $type) };
		}
	}

	my $result = $stuffer->send;

	if ($result->message =~ /2.0.0 OK/gi) {
		$result = 'success';
		&subs::db_delete('mailbox', { status => 'draft', uuid => $data->{'uuid'} });
		&subs::db_update('mailbox', { status => 'sent', timestamp => &subs::rightNow(), server_time => &subs::rightNow() }, { uuid => $data->{'uuid'} });
		# the letter leaves a record like the received ones: an appointment on
		# the address's own app, the attachments saved in its folders, and the
		# mailbox row's uuid in the data for an envelope to open
		&subs::sent_mail_filer({
			c => $c,
			to => $data->{'email'},
			manager_file => $es->{'email'},
			body => &subs::note_decrypter($suds, $data->{'body'}),
			mail_uuid => $data->{'uuid'},
			files => \@mail_files,
			timestamp => &subs::rightNow(),
			started => $data->{'started'},
			writing_ms => $data->{'writing_ms'}
		});
	} else {
		$result = 'fail';
	}
	foreach my $loc ( @locations ) {
		system('shred', '-u', $loc);
	}
	return $result;
}

# The instruction that tells a chat model how to ask for media, appended to the
# system message so the trigger does not depend on a magic marker the model may
# or may not emit: any model that can follow a JSON shape works. Empty when no
# generation agent is configured.
sub ai_generation_instruction {
	my ($settings, $allowed) = @_;
	my @kinds;
	push @kinds, 'image' if $settings->{'text_to_image_assistant'};
	push @kinds, 'audio' if $settings->{'text_to_audio_assistant'};
	push @kinds, 'video' if $settings->{'text_to_video_assistant'};
	if (ref $allowed eq 'ARRAY' && scalar @{$allowed}) {
		my %allow = map { $_ => 1 } @{$allowed};
		@kinds = grep { $allow{$_} } @kinds;
	}
	return '' unless @kinds;
	my $list = join ', ', map { '"' . $_ . '"' } @kinds;
	return "\n\nYou can create media for the person through these agents: $list. "
		. 'When the person asks for an image, a sound, or a video, reply with ONLY one JSON object and nothing else, '
		. 'in exactly this shape: {"action":"generate","kind":"image","prompt":"a full, self-contained description for the agent"}. '
		. 'Set "kind" to one of the agents above, and put everything the agent needs in "prompt" - do not rely on the conversation. '
		. 'Never wrap it in prose or code fences, and never invent a different shape.';
}

# The first balanced {...} object in a string, respecting quoted strings, or
# undef. Lets a reply that mixes prose with the action still be read.
sub ai_first_json_object {
	my ($text) = @_;
	return undef unless defined $text;
	my $start = index($text, '{');
	return undef if $start < 0;
	my $depth = 0;
	my $in_str = 0;
	my $esc = 0;
	my $len = length($text);
	for (my $i = $start; $i < $len; $i++) {
		my $ch = substr($text, $i, 1);
		if ($in_str) {
			if ($esc) { $esc = 0; }
			elsif ($ch eq '\\') { $esc = 1; }
			elsif ($ch eq '"') { $in_str = 0; }
		}
		elsif ($ch eq '"') { $in_str = 1; }
		elsif ($ch eq '{') { $depth++; }
		elsif ($ch eq '}') {
			$depth--;
			return substr($text, $start, $i - $start + 1) if $depth <= 0;
		}
	}
	return undef;
}

# Read a chat model's reply for a media request. Prefers the explicit JSON action
# the instruction above asks for ({"action":"generate","kind":...,"prompt":...}),
# and falls back to the legacy markers (dalle.text2 and kin) so a conversation
# configured the old way keeps working. Returns (kind, prompt) or ().
sub ai_extract_generation_action {
	my ($text) = @_;
	return () unless defined $text && length $text;
	my $clean = $text;
	$clean =~ s/<br>//gi;
	my $json = &ai_first_json_object($clean);
	if ($json) {
		my $action = eval { return decode_json $json };
		if ($action && ref $action eq 'HASH' && ($action->{'action'} || '') =~ /^generate/i) {
			my $kind = lc($action->{'kind'} || '');
			my $label = lc($action->{'action'} || '');
			$kind = 'image' if !$kind && $label =~ /image|dall/;
			$kind = 'audio' if !$kind && $label =~ /audio|sound|speech|music/;
			$kind = 'video' if !$kind && $label =~ /video|movie|clip/;
			$kind =~ s/_gen$//;
			my $prompt = $action->{'prompt'} || '';
			if (!$prompt && $action->{'action_input'}) {
				my $inner = eval { return decode_json $action->{'action_input'} };
				$prompt = ($inner && ref $inner eq 'HASH') ? ($inner->{'prompt'} || '') : $action->{'action_input'};
			}
			return ($kind, $prompt) if $prompt && grep { $_ eq $kind } qw/image audio video/;
		}
	}
	# the legacy markers, so an older conversation still generates
	my %legacy = ('dalle.text2' => 'image', 'audio.text2' => 'audio', 'video.text2' => 'video');
	foreach my $marker ( sort keys %legacy ) {
		next unless $clean =~ /\Q$marker\E/;
		my $outer = eval { return decode_json($json || '') } || {};
		my $inner = eval { return decode_json($outer->{'action_input'} || '') } || {};
		my $prompt = $inner->{'prompt'} || $outer->{'prompt'} || '';
		return ($legacy{$marker}, $prompt) if $prompt && ref $outer eq 'HASH';
	}
	return ();
}

# ---- Pen conversation memory --------------------------------------------
# The Pen keeps the same compact memory the Guide does. The mailbox rows are
# the archive; this little setting is the prompt's view of them. It lives as
# the `pen` setting `pen_memory_<conversation>` beside the conversation blob,
# and it is sealed with the same note cipher as the message bodies it
# summarises: a settings row must not be the one place a conversation sits in
# the clear. The T-Deck Pen target passes the conversation uuid, so the desktop
# and the wrist share one memory for a thread.
#
# These are lexical adapters, not package subs: pen_message is their only
# caller, so they need no entry in the domain loader's name map.
my $PEN_MEMORY_PREFIX = 'pen_memory_';
my $PEN_MEMORY_KEY_CAP = 80;
my $PEN_MEMORY_RECENT = 10;         # messages kept verbatim in RECENT
my $PEN_MEMORY_ARCHIVE_SCAN = 200;  # rows read on a recall turn, never on a normal one

# The person layer sits beside the conversation memory. It is what Pen knows
# about the person across conversations, so it reads the person's own turns in
# other threads from the synced pen_messages archive. Both reads are bounded:
# the always-on block takes a small tail, and only a recall phrase or a named
# entity reaches the wider scan, which is still a cap and never the whole
# archive. The block is capped in topics and characters so a busy person cannot
# crowd out the conversation's own memory and rules.
my $PEN_PERSON_BLOCK_SCAN = 40;     # rows read for "what you know", every turn
my $PEN_PERSON_BLOCK_TOPICS = 6;    # distinct subjects carried
my $PEN_PERSON_BLOCK_CAP = 700;     # characters of block
my $PEN_PERSON_RECALL_SCAN = 200;   # rows read on a person recall turn only
my $PEN_PERSON_RECALL_LIMIT = 5;    # turns ranked into RECALLED
my $PEN_PERSON_TOTAL_CAP = 1600;    # block plus recalled lines together
# `app` is free on a Pen row (the mailbox's app column, never read by the Pen),
# so the person's own turn is marked explicitly instead of being recognized by
# the shape of its person uuid. The room transcript reads this marker first and
# keeps the uuid-shape test only for rows written before the marker existed.
my $PEN_PERSON_ROW_MARK = 'person';
# `people_owner_ensure` fixes the house principal at this uuid; a scheduled room
# reads that row without creating it (a tick must not mint an identity). An
# anonymous room, or a house with no owner row, inherits nobody.
my $PEN_OWNER_UUID = 'owner';

my $_pen_memory_key = sub {
	my ($conversation) = @_;
	$conversation = defined $conversation ? "$conversation" : '';
	$conversation =~ s/^\s+|\s+$//g;
	return substr($conversation, 0, $PEN_MEMORY_KEY_CAP);
};

my $_pen_memory_load = sub {
	my ($conversation, $suds) = @_;
	my $key = $_pen_memory_key->($conversation);
	my $memory = &subs::memory_new('pen', $key, &subs::rightNow());
	return $memory unless length $key;
	$suds ||= &subs::suds_grabber();
	my $raw = eval { &subs::pen_setting_get($PEN_MEMORY_PREFIX . $key) };
	my $json = (defined $raw && length $raw) ? eval { &subs::note_decrypter($suds, $raw) } : undef;
	my $stored = (defined $json && length $json) ? eval { decode_json $json } : undef;
	$memory = $stored if ref $stored eq 'HASH';
	$memory = &subs::memory_normalize($memory);
	$memory->{'conversation'} = $key unless length($memory->{'conversation'} // '');
	return $memory;
};

my $_pen_memory_save = sub {
	my ($conversation, $memory, $suds) = @_;
	return 0 unless ref $memory eq 'HASH';
	my $key = $_pen_memory_key->($conversation);
	return 0 unless length $key;
	$suds ||= &subs::suds_grabber();
	my $sealed = eval {
		&subs::note_encrypter($suds, encode_json(&subs::memory_storage_form($memory)))
	};
	return 0 unless defined $sealed && length $sealed;
	return eval {
		&subs::pen_setting_set($PEN_MEMORY_PREFIX . $key, $sealed);
		1;
	} ? 1 : 0;
};

# A segment that has grown or closed gets its cheap first/last-line summary
# refreshed. Deterministic; it never calls a model, so a turn cannot stall on a
# summary.
my $_pen_memory_refresh = sub {
	my ($memory) = @_;
	return unless ref $memory eq 'HASH' && ref $memory->{'segments'} eq 'ARRAY';
	foreach my $seg ( @{ $memory->{'segments'} } ) {
		next unless ref $seg eq 'HASH';
		next unless &subs::memory_summary_should_refresh($seg);
		my $previous = $seg->{'summary'};
		$seg->{'summary'} = '';
		my $summary = &subs::memory_segment_summary($seg);
		$seg->{'summary'} = length $summary ? $summary : $previous;
	}
};

# The archive rows, paired question -> answer. Rows arrive newest first and a
# room answers one line with several speakers in a row, so consecutive assistant
# lines accumulate into the one answer rather than all but the first being
# dropped. With $group true the rows are bucketed by conversation first, so a
# person-wide recall never pairs one thread's question with another thread's
# answer.
my $_pen_pairs_from_rows = sub {
	my ($rows, $exclude, $suds, $group) = @_;
	$exclude ||= {};
	my $pen_file = eval { &subs::manager_file_maker('pen') } || '';
	my @buckets;
	if ($group) {
		my (%by, @order);
		foreach my $st ( @{ $rows || [] } ) {
			next unless ref $st eq 'HASH';
			my $conv = defined $st->{'conversation_uuid'} ? "$st->{'conversation_uuid'}" : '';
			push @order, $conv unless exists $by{$conv};
			push @{ $by{$conv} }, $st;
		}
		@buckets = map { $by{$_} } @order;
	}
	else {
		@buckets = ( $rows || [] );
	}
	my @pairs;
	foreach my $bucket (@buckets) {
		my @older;
		foreach my $st ( @{ $bucket || [] } ) {
			my $uuid = $st->{'uuid'} // '';
			next if length $uuid && $exclude->{$uuid};
			my $text = &subs::note_decrypter($suds, $st->{'body'});
			next unless defined $text && $text =~ /[A-Z0-9\[\]().!?,a-z]/i;
			my $role = (($st->{'manager_file'} // '') eq $pen_file) ? 'assistant' : 'user';
			push @older, { role => $role, content => $text, uuid => $uuid, timestamp => $st->{'timestamp'} };
		}
		# @older is newest first; reverse to chronological, then take user ->
		# following assistant lines.
		@older = reverse @older;
		my $pending;
		foreach my $m (@older) {
			if ($m->{'role'} eq 'user') {
				if ($pending && @{ $pending->{'answers'} || [] }) {
					push @pairs, {
						uuid => $pending->{'uuid'},
						timestamp => $pending->{'timestamp'},
						question => $pending->{'content'},
						answer => join("\n", @{ $pending->{'answers'} }),
					};
				}
				$pending = { %{$m}, answers => [] };
			}
			elsif ($pending) {
				push @{ $pending->{'answers'} }, $m->{'content'};
			}
		}
		if ($pending && @{ $pending->{'answers'} || [] }) {
			push @pairs, {
				uuid => $pending->{'uuid'},
				timestamp => $pending->{'timestamp'},
				question => $pending->{'content'},
				answer => join("\n", @{ $pending->{'answers'} }),
			};
		}
	}
	return \@pairs;
};

# Older turns the newest line asks for. Only an explicit recall phrase or a
# named entity gets here, so a normal turn never reads past its window. The
# working window is already verbatim in the prompt and its rows are skipped
# before decryption; the scan is bounded, and its rows are decrypted only to be
# ranked.
my $_pen_memory_recall = sub {
	my ($conversation, $query, $exclude, $suds) = @_;
	return [] unless defined $conversation && length $conversation;
	return [] unless ref $query eq 'HASH';
	return [] unless $query->{'explicit'} || @{ $query->{'entities'} || [] };
	$exclude ||= {};
	my $rows = eval {
		&subs::db_query(
			'select uuid, body, manager_file, timestamp from pen_messages '
			. 'where contact = ? and conversation_uuid = ? '
			. 'order by cast(timestamp as integer) desc, rowid desc limit ' . $PEN_MEMORY_ARCHIVE_SCAN,
			'pen', $conversation,
		)->hashes;
	} || [];
	my $pairs = $_pen_pairs_from_rows->($rows, $exclude, $suds, 0);
	return [] unless @{$pairs};
	return &subs::memory_rank($pairs, $query, {
		now => &subs::rightNow(),
		limit => 5,
	});
};

# What Pen already knows about the person, across conversations: the newest
# subjects from their own turns in other threads. Deterministic and bounded —
# no model call, no summary — so a turn cannot stall on it. The current thread
# is left out because its RECENT window already carries it; the block is
# additive, never a duplicate.
my $_pen_person_block = sub {
	my ($person, $name, $opts, $suds) = @_;
	$person = (defined $person && !ref $person) ? "$person" : '';
	return '' unless length $person;
	$opts ||= {};
	my $conversation = (defined $opts->{'conversation'} && !ref $opts->{'conversation'}) ? "$opts->{'conversation'}" : '';
	my $conversations = ref $opts->{'conversations'} eq 'HASH' ? $opts->{'conversations'} : {};
	my $rows = eval {
		&subs::db_query(
			'select uuid, body, manager_file, timestamp, conversation_uuid from pen_messages '
			. 'where contact = ? and person = ? '
			. 'order by cast(timestamp as integer) desc, rowid desc limit ' . $PEN_PERSON_BLOCK_SCAN,
			'pen', $person,
		)->hashes;
	} || [];
	my $pen_file = eval { &subs::manager_file_maker('pen') } || '';
	my (@lines, %seen);
	foreach my $st ( @{ $rows || [] } ) {
		next unless ref $st eq 'HASH';
		my $thread = defined $st->{'conversation_uuid'} ? "$st->{'conversation_uuid'}" : '';
		next if length $conversation && $thread eq $conversation;
		# The person's own lines: the answer rows belong to Pen.
		next if (($st->{'manager_file'} // '') eq $pen_file);
		my $text = &subs::note_decrypter($suds, $st->{'body'});
		next unless defined $text && length $text;
		$text =~ s/<[^>]+>//g;
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		next unless length $text;
		# Dedupe on the named subject when the line has one, else on its own
		# opening, so six lines from one thread do not crowd out the others.
		my $query = &subs::memory_recall_query($text);
		my @entities = @{ $query->{'entities'} || [] };
		my $key = lc(@entities ? $entities[0] : substr($text, 0, 60));
		next if $seen{$key}++;
		my $label = '';
		my $conv = (ref $conversations->{$thread} eq 'HASH') ? $conversations->{$thread} : {};
		$label = (defined $conv->{'chatbot_conversation_name'} && !ref $conv->{'chatbot_conversation_name'})
			? "$conv->{'chatbot_conversation_name'}" : '';
		$label =~ s/<[^>]+>//g;
		$label =~ s/\s+/ /g;
		$label =~ s/^\s+|\s+$//g;
		push @lines, '- ' . (length $label ? '[' . $label . '] ' : '') . substr($text, 0, 140);
		last if @lines >= $PEN_PERSON_BLOCK_TOPICS;
	}
	return '' unless @lines;
	my $who = (defined $name && !ref $name && length $name) ? "$name" : 'this person';
	my $block = 'WHAT YOU KNOW ABOUT ' . uc($who) . ' (from your earlier Pen conversations):'
		. "\n" . join("\n", @lines);
	$block = substr($block, 0, $PEN_PERSON_BLOCK_CAP) if length($block) > $PEN_PERSON_BLOCK_CAP;
	return $block;
};

# Earlier turns from this person's other conversations. Same rule as the
# conversation recall: only an explicit recall phrase or a named entity reaches
# the archive, and the current thread is skipped entirely so a recalled line can
# never duplicate what RECENT already shows. Pairing is per conversation, since
# the person's archive is the synced Pen table across machines.
my $_pen_person_recall = sub {
	my ($person, $query, $opts, $suds) = @_;
	$person = (defined $person && !ref $person) ? "$person" : '';
	return [] unless length $person;
	return [] unless ref $query eq 'HASH';
	return [] unless $query->{'explicit'} || @{ $query->{'entities'} || [] };
	$opts ||= {};
	my $conversation = (defined $opts->{'conversation'} && !ref $opts->{'conversation'}) ? "$opts->{'conversation'}" : '';
	my $rows = eval {
		&subs::db_query(
			'select uuid, body, manager_file, timestamp, conversation_uuid from pen_messages '
			. 'where contact = ? and person = ? '
			. 'order by cast(timestamp as integer) desc, rowid desc limit ' . $PEN_PERSON_RECALL_SCAN,
			'pen', $person,
		)->hashes;
	} || [];
	my @rows = grep {
		ref $_ eq 'HASH'
			&& (!length $conversation || (($_->{'conversation_uuid'} // '') ne $conversation))
	} @{ $rows || [] };
	return [] unless @rows;
	my $pairs = $_pen_pairs_from_rows->(\@rows, {}, $suds, 1);
	return [] unless @{$pairs};
	return &subs::memory_rank($pairs, $query, {
		now => &subs::rightNow(),
		limit => $PEN_PERSON_RECALL_LIMIT,
	});
};

# Fold one answered turn into its conversation's memory. Pen has no action, so
# LAST ACTION stays empty; the subject is the named thing in the newest line,
# then the conversation's own name, then the open focus.
my $_pen_memory_note = sub {
	my ($conversation, $question, $answer, $uuid, $suds, $label) = @_;
	return 0 unless defined $conversation && length $conversation;
	my $memory = $_pen_memory_load->($conversation, $suds);
	my $subject = '';
	my $query = &subs::memory_recall_query($question);
	if (@{ $query->{'entities'} || [] }) {
		$subject = $query->{'entities'}[0];
	}
	elsif (ref $memory->{'focus'} ne 'HASH') {
		$subject = defined $label ? $label : '';
	}
	my %turn = (
		timestamp => &subs::rightNow(),
		question => $question,
		answer => $answer,
		uuid => $uuid,
	);
	$turn{'topic'} = $subject if length $subject;
	$memory = &subs::memory_focus_update($memory, \%turn);
	$_pen_memory_refresh->($memory);
	return $_pen_memory_save->($conversation, $memory, $suds);
};

# ---- Pen rooms -------------------------------------------------------------
# A Pen conversation may carry `participants`: mainstays from the Guide cast,
# picked in the Pen sidebar. Each entry names a character id plus the room's
# own overrides — a model (empty follows the room model), system notes, and
# the media kinds that character may generate. Normalising here keeps every
# reader (the websocket loop, the T-Deck/watch path, tests) on the same
# shape: {key, character, name, model, system_message, media[]}, where key is
# the id a mailbox row's `person` column carries for that speaker.
my %PEN_MEDIA_KINDS = map { $_ => 1 } qw(image audio video);

sub pen_room_media_kinds {
	my ($settings, $speaker) = @_;
	my @configured;
	push @configured, 'image' if $settings->{'text_to_image_assistant'};
	push @configured, 'audio' if $settings->{'text_to_audio_assistant'};
	push @configured, 'video' if $settings->{'text_to_video_assistant'};
	# No media key on the speaker means every configured kind; an empty
	# list the person ticked down to nothing means none at all.
	return \@configured unless ref $speaker eq 'HASH' && ref $speaker->{'media'} eq 'ARRAY';
	my %allow = map { $_ => 1 } grep { $PEN_MEDIA_KINDS{$_} } @{ $speaker->{'media'} };
	return [ grep { $allow{$_} } @configured ];
}

sub pen_room_participants {
	my ($conversation) = @_;
	return [] unless ref $conversation eq 'HASH' && ref $conversation->{'participants'} eq 'ARRAY';
	my @out;
	my %seen;
	foreach my $p (@{ $conversation->{'participants'} }) {
		next unless ref $p eq 'HASH';
		my $character = (defined $p->{'character'} && !ref $p->{'character'}) ? "$p->{'character'}" : '';
		$character =~ s/^\s+|\s+$//g;
		# Only a named cast id normalises ('' would become Jawn, which is
		# exactly what a custom participant is not).
		$character = length($character) ? (eval { &subs::guide_character_normalize($character) } || '') : '';
		# Shuffle names a time slot, not a mainstay; a room that lists it
		# gets Jawn, whose own voice is the house persona.
		$character = 'jawn' if $character eq 'shuffle';
		my $name = '';
		if (length $character) {
			$name = eval { &subs::guide_character_name($character) } || '';
		}
		if (!length $name && defined $p->{'name'} && !ref $p->{'name'}) {
			$name = "$p->{'name'}";
			$name =~ s/^\s+|\s+$//g;
		}
		next unless length $character || length $name;
		my $key = length $character ? $character : 'pen-' . do { my $k = lc $name; $k =~ s/[^a-z0-9]+/-/g; $k =~ s/^-+|-+$//g; $k };
		next if $seen{$key}++;
		# media stays undef when the entry carries no list (every kind
		# allowed) and an arrayref when it does, even an empty one (no
		# kind allowed): the sidebar ticks and pen_room_media_kinds both
		# read that distinction, so "none" survives a round trip.
		my $media;
		if (ref $p->{'media'} eq 'ARRAY') {
			my @media;
			my %have;
			foreach my $k (@{ $p->{'media'} }) {
				next unless defined $k && !ref $k && $PEN_MEDIA_KINDS{$k} && !$have{$k}++;
				push @media, $k;
			}
			$media = \@media;
		}
		push @out, {
			key => $key,
			character => $character,
			name => (length $name ? $name : 'Pen'),
			model => (defined $p->{'model'} && !ref $p->{'model'} ? "$p->{'model'}" : ''),
			system_message => (defined $p->{'system_message'} && !ref $p->{'system_message'} ? "$p->{'system_message'}" : ''),
			media => $media,
			vision => ($p->{'vision'} ? 1 : 0),
		};
	}
	return \@out;
}

# ---- Pen settings ----------------------------------------------------------
# Pen owns its conversations under app 'pen', not the mailbox app. The first
# read seeds that store from the old `mail` rows (the conversation blob, the
# selected conversation and the room memory) so an upgrade keeps every room.
# The shared assistant role - the model, its fallback and the solo notes - stays
# in `mail`, where Configure -> Plat and the other assistant surfaces read it.
sub pen_setting_get {
	my ($setting) = @_;
	return undef unless defined $setting && length $setting;
	return eval { &subs::setting_grabber({ app => 'pen', setting => $setting }) };
}

sub pen_setting_set {
	my ($setting, $value) = @_;
	return 0 unless defined $setting && length $setting;
	return eval { &subs::setting_setter({ app => 'pen', setting => $setting, value => $value }); 1 } ? 1 : 0;
}

my $PEN_SETTINGS_SEEDED = 0;
sub pen_settings {
	my $pen = eval { &subs::settings_grabber({ app => 'pen' }) } || {};
	unless ($PEN_SETTINGS_SEEDED || exists $pen->{'chatbot_conversations'}) {
		my $mail = eval { &subs::settings_grabber({ app => 'mail', settings => [ 'chatbot_conversations', 'chatbot_conversation' ] }) } || {};
		foreach my $setting (qw(chatbot_conversations chatbot_conversation)) {
			next unless defined $mail->{$setting};
			&pen_setting_set($setting, $mail->{$setting});
			$pen->{$setting} = $mail->{$setting};
		}
		unless (defined $pen->{'chatbot_conversations'}) {
			$pen->{'chatbot_conversations'} = '{}';
			&pen_setting_set('chatbot_conversations', '{}');
		}
		# The room and character memories are sealed settings beside the blob;
		# copy them too, but leave the ephemeral active/stop stamps behind.
		my $rows = eval { &subs::db_raw("select setting, value from settings where app = 'mail' and setting like 'pen_%'") } || [];
		foreach my $row ( @{$rows} ) {
			my $setting = $row->{'setting'} // '';
			next unless $setting =~ /\Apen_/;
			next if $setting =~ /\Apen_(?:active|stop)_/;
			next if exists $pen->{$setting};
			&pen_setting_set($setting, $row->{'value'});
			$pen->{$setting} = $row->{'value'};
		}
		$PEN_SETTINGS_SEEDED = 1;
	}
	# The shared assistant role still lives in `mail`; offer it beside the Pen
	# conversation state so a template can read one hash.
	my $role = eval { &subs::settings_grabber({ app => 'mail', settings => [ 'chatbot_model', 'chatbot_model_fallback', 'chatbot_system_message' ] }) } || {};
	foreach my $key ( keys %{$role} ) {
		$pen->{$key} = $role->{$key} unless defined $pen->{$key} && length $pen->{$key};
	}
	return $pen;
}

# A name for a conversation that has none: its topic (capped at a row's
# worth), else who's in it ("Froggoli", "Jawn & Froggoli", "A, B & 2 more"),
# else Solo Pen. $taken is the set of names already in use; a collision gets
# a numbered suffix so list rows stay tellable apart. '' when the
# conversation already has a name.
sub pen_room_auto_name {
	my ($conv, $taken) = @_;
	return '' unless ref $conv eq 'HASH';
	my $name = $conv->{'chatbot_conversation_name'} // '';
	return '' if !ref $name && "$name" =~ /\S/;
	my $base = $conv->{'chatbot_topic'} // '';
	$base = '' if ref $base;
	$base =~ s/^\s+|\s+$//g;
	$base =~ s/\s+/ /g;
	if (length($base) > 48) {
		my $cut = substr($base, 0, 48);
		$cut =~ s/\s*\S*$//;
		$base = $cut if length $cut;
	}
	if (!length $base) {
		my $parts = eval { &pen_room_participants($conv) } || [];
		my @names = grep { length $_ } map { $_->{'name'} || $_->{'key'} } grep { ref $_ eq 'HASH' } @{$parts};
		if (scalar @names == 1) { $base = $names[0]; }
		elsif (scalar @names == 2) { $base = join(' & ', @names); }
		elsif (scalar @names > 2) { $base = join(', ', @names[0, 1]) . ' & ' . (scalar(@names) - 2) . ' more'; }
	}
	$base = 'Solo Pen' unless length $base;
	$taken ||= {};
	my $candidate = $base;
	my $n = 1;
	while ($taken->{$candidate}) { $n++; $candidate = $base . ' (' . $n . ')'; }
	return $candidate;
}

# Who joined or left a room between two snapshots of it, in roster order
# (joins in the new roster's order, then leaves in the old one's). The merge
# below turns these into the thread's "X has joined the room" lines.
sub pen_room_roster_diff {
	my ($before_conv, $after_conv) = @_;
	my $parts = sub {
		my ($conv) = @_;
		return [] unless ref $conv eq 'HASH';
		my $list = eval { &pen_room_participants($conv) } || [];
		return [ grep { ref $_ eq 'HASH' && length($_->{'key'} || '') } @{$list} ];
	};
	my @before = @{ $parts->($before_conv) };
	my @after  = @{ $parts->($after_conv) };
	my %before_keys = map { $_->{'key'} => 1 } @before;
	my %after_keys  = map { $_->{'key'} => 1 } @after;
	my @events;
	push @events, { key => $_->{'key'}, name => ($_->{'name'} || $_->{'key'}), joined => 1 }
		for grep { !$before_keys{$_->{'key'}} } @after;
	push @events, { key => $_->{'key'}, name => ($_->{'name'} || $_->{'key'}), joined => 0 }
		for grep { !$after_keys{$_->{'key'}} } @before;
	return \@events;
}

# Merge one Pen field-op batch into the current conversation store. The read,
# merge and write are one critical section: the manager is pre-forked, so two
# windows saving at once would otherwise drop each other's field. Shared by the
# Pen field route and the room's own writes. A tick (or a custom row) that
# changes who's in the room files a "has joined/left the room" line in the
# thread and pushes it live, like a sense answer; a bulk change (the cast
# header's select-all) collapses to one grouped line per direction.
sub pen_room_merge_ops {
	my ($batches) = @_;
	return 0 unless ref $batches eq 'ARRAY' && scalar @{$batches};
	my $lock;
	open($lock, '>>', &subs::home('~/.president/.pen_room_lock'));
	flock($lock, LOCK_EX) if $lock;
	my $settings = &pen_settings();
	my $conversations = eval { decode_json($settings->{'chatbot_conversations'} || '{}') } || {};
	$conversations = {} unless ref $conversations eq 'HASH';
	my %before;
	foreach my $batch ( @{$batches} ) {
		next unless ref $batch eq 'HASH' && defined $batch->{'uuid'} && !ref $batch->{'uuid'} && length $batch->{'uuid'};
		my $uuid = $batch->{'uuid'};
		$before{$uuid} = eval { decode_json(encode_json($conversations->{$uuid} || {})) } || {}
			unless exists $before{$uuid};
		&pen_room_apply_ops($conversations, $uuid, $batch->{'ops'});
	}
	# Every conversation carries a name: fill any that has none (a legacy
	# room, or one whose name was cleared) from its topic or its roster.
	my %taken_names;
	foreach my $c ( values %{$conversations} ) {
		next unless ref $c eq 'HASH';
		my $n = $c->{'chatbot_conversation_name'} // '';
		$n = '' if ref $n;
		$n =~ s/^\s+|\s+$//g;
		$taken_names{$n} = 1 if length $n;
	}
	foreach my $u ( sort keys %{$conversations} ) {
		my $c = $conversations->{$u};
		next unless ref $c eq 'HASH';
		my $auto = &pen_room_auto_name($c, \%taken_names);
		if (length $auto) {
			$c->{'chatbot_conversation_name'} = $auto;
			$taken_names{$auto} = 1;
		}
	}
	&pen_setting_set('chatbot_conversations', encode_json($conversations));
	flock($lock, LOCK_UN) if $lock;
	close($lock) if $lock;
	eval {
		my $join_names = sub {
			my (@names) = @_;
			return $names[0] if scalar @names == 1;
			return join(' and ', @names) if scalar @names == 2;
			return join(', ', @names[0 .. $#names - 1]) . ' and ' . $names[-1];
		};
		my $post_one = sub {
			my ($uuid, $key, $name, $body) = @_;
			my $row = {
				uuid => &subs::random_string_creator(25),
				conversation_uuid => $uuid,
				timestamp => &subs::rightNow(),
				server_time => &subs::rightNow(),
				manager_file => &subs::manager_file_maker('pen'),
				person => $key,
				subject => $name,
				status => 'public',
				body => $body,
				contact => 'pen',
			};
			&subs::db_insert('pen_messages', $row);
			my $controller = eval { &subs::c_maker() };
			return unless ref $controller;
			my %env = %{$row};
			$env{'decrypted'} = 'yes';
			my $envelope = eval {
				$controller->render_to_string(
					template => 'mail/message',
					'm' => \%env,
					'me' => (eval { &subs::manager_file_maker('') } || 'me'),
				);
			};
			return unless defined $envelope && length $envelope;
			$env{'envelope'} = $envelope;
			$env{'type'} = 'message';
			eval { &Websocket::mail_send(\%env) };
		};
		foreach my $uuid ( sort keys %before ) {
			next unless ref $conversations->{$uuid} eq 'HASH';
			my $events = &pen_room_roster_diff($before{$uuid}, $conversations->{$uuid});
			next unless scalar @{$events};
			my @joined = grep { $_->{'joined'} } @{$events};
			my @left   = grep { !$_->{'joined'} } @{$events};
			if (scalar @joined == 1) {
				$post_one->($uuid, $joined[0]{'key'}, $joined[0]{'name'}, $joined[0]{'name'} . ' has joined the room.');
			}
			elsif (scalar @joined > 1) {
				$post_one->($uuid, 'pen-room', 'Room', $join_names->(map { $_->{'name'} } @joined) . ' have joined the room.');
			}
			if (scalar @left == 1) {
				$post_one->($uuid, $left[0]{'key'}, $left[0]{'name'}, $left[0]{'name'} . ' has left the room.');
			}
			elsif (scalar @left > 1) {
				$post_one->($uuid, 'pen-room', 'Room', $join_names->(map { $_->{'name'} } @left) . ' have left the room.');
			}
		}
	};
	return 1;
}

# ---- Pen room senses -------------------------------------------------------
# A room also carries read-only senses: the Coding agent reads the repo and
# answers, the semantic index ranks the help topics, and the code index ranks
# source symbols. They are tools with a voice, not cast members: a person or a
# character calls one with @Name, and it never writes. Which are offered depends
# on what this machine has configured; a room turns one off by storing its key
# in `pen_senses` (a comma list; absent means every available sense).
my @PEN_SENSE_ORDER = qw(coding semantic code);
my %PEN_SENSE_DEF = (
	coding => {
		name => 'Coding agent',
		aliases => [ 'Coding', 'Coder' ],
		why => 'no Coding model is set (Configure -> Plat)',
	},
	semantic => {
		name => 'Semantic index',
		aliases => [ 'Semantic', 'Help index', 'Help' ],
		why => 'the help index is not built',
	},
	code => {
		name => 'Code index',
		aliases => [ 'Code', 'Source index', 'Source' ],
		why => 'the code index is off or not built',
	},
);

sub pen_room_senses {
	my ($conversation, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# The probes read settings and stat the index files; a caller that already
	# knows (the sidebar, a test) passes opts->{available} to probe once.
	my $available = ref $opts->{'available'} eq 'HASH' ? $opts->{'available'} : undef;
	unless ($available) {
		my $coding_model = eval { &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' }) }
			|| eval { &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }) };
		my $semantic_ok = eval { -f &subs::semantic_index_path() } ? 1 : 0;
		my $code_ok = eval { &subs::code_index_enabled() && -f &subs::code_index_path() } ? 1 : 0;
		$available = {
			coding => (defined $coding_model && length $coding_model) ? 1 : 0,
			semantic => $semantic_ok,
			code => $code_ok,
		};
	}
	my $stored = (ref $conversation eq 'HASH') ? $conversation->{'pen_senses'} : undef;
	my $explicit = defined $stored && !ref $stored;
	my %on;
	if ($explicit) {
		$on{$_} = 1 for grep { $PEN_SENSE_DEF{$_} } split /,/, "$stored";
	}
	my @out;
	foreach my $key ( @PEN_SENSE_ORDER ) {
		my $def = $PEN_SENSE_DEF{$key};
		my $avail = $available->{$key} ? 1 : 0;
		# enabled is the room's choice, not availability: an unavailable sense is
		# still offered, so asking it answers with the reason rather than falling
		# back to the cast. Availability travels separately for the UI.
		my $enabled = $explicit ? ($on{$key} ? 1 : 0) : 1;
		push @out, {
			key => $key,
			name => $def->{'name'},
			aliases => [ @{ $def->{'aliases'} } ],
			available => $avail,
			enabled => $enabled,
			why => ($avail ? '' : $def->{'why'}),
		};
	}
	return \@out;
}

# The IDE threads a Pen handoff can copy its settings from. Built from the
# synced per-conversation settings (so a thread whose run lives on the dev box
# is still listed on this machine), newest first by the IDE's timestamped name.
# A registry row supplies a human title when this machine has one.
sub pen_coding_threads {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my %title;
	my $registry = eval { &subs::agent_store_registry() } || [];
	foreach my $row ( @{$registry} ) {
		next unless ref $row eq 'HASH' && ($row->{'kind'} // '') eq 'coding';
		my $name = $row->{'name'} // '';
		next unless length $name && length($row->{'title'} // '');
		$title{$name} = $row->{'title'};
	}
	my $rows = eval {
		&subs::db_query(q{select setting from settings where app = ? and setting like ?},
			'__president', 'coding_model_ide_agent_%')->hashes;
	} || [];
	my @ranked;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my ($ms) = ($row->{'setting'} // '') =~ /^coding_model_ide_agent_(\d+)$/;
		push @ranked, [ $ms + 0, 'ide_agent_' . $ms ] if defined $ms && length $ms;
	}
	@ranked = sort { $b->[0] <=> $a->[0] } @ranked;
	my @out;
	my %seen;
	foreach my $pair ( @ranked ) {
		my $name = $pair->[1];
		next if $seen{$name}++;
		my $cfg = eval { &subs::coding_conversation_config($name) } || {};
		my $model = $cfg->{'model'} // '';
		$model =~ s{^.*/}{};
		my $level = ($cfg->{'thinking'} // '') eq 'on' ? ($cfg->{'thinking_level'} // '') : '';
		push @out, {
			name => $name,
			title => ($title{$name} || $name),
			model => $model,
			level => $level,
			host => ($cfg->{'host'} // ''),
		};
		last if @out >= 12;
	}
	return \@out;
}

# One read-only sense answer. A missing model or index is a plain answer, never
# a failed turn.
sub pen_room_sense_answer {
	my ($sense, $question, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$sense = (defined $sense && !ref $sense) ? "$sense" : '';
	$question = (defined $question && !ref $question) ? "$question" : '';
	$question =~ s/^\s+|\s+$//g;
	$question = substr($question, 0, 600);
	return { ok => 0, text => 'I need a question to answer.' } unless length $question;
	if ($sense eq 'coding') {
		my $coding_model = eval { &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' }) }
			|| eval { &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }) };
		return { ok => 0, text => 'The Coding agent is unavailable: no Coding model is set (Configure -> Plat).', sense => $sense }
			unless defined $coding_model && length $coding_model;
		my $r = eval { &subs::coding_consult($question,
			app => ($opts->{'app'} // ''),
			context => ($opts->{'context'} // ''),
		) };
		my $text = (ref $r eq 'HASH') ? ($r->{'ok'} ? ($r->{'text'} // '') : ($r->{'error'} // '')) : '';
		$text = 'The Coding agent could not answer.' unless length $text;
		return { ok => 1, text => substr($text, 0, 2000), sense => $sense };
	}
	if ($sense eq 'semantic') {
		return { ok => 0, text => 'The semantic index is unavailable: the help index is not built.', sense => $sense }
			unless eval { -f &subs::semantic_index_path() };
		# Through the retrieval seam (jawnql slice 11): pointers carry
		# title, app and kind over semantic_query.
		my $r = eval { &subs::semantic_index_retrieve($question, limit => 5) };
		if (!(ref $r eq 'HASH' && $r->{'ok'})) {
			my $why = (ref $r eq 'HASH' ? ($r->{'error'} // '') : '');
			return { ok => 0, text => 'The semantic index is unavailable' . (length $why ? ': ' . $why : '') . '.', sense => $sense };
		}
		my @lines;
		foreach my $m ( @{ $r->{'pointers'} || [] } ) {
			next unless ref $m eq 'HASH';
			my $title = $m->{'title'} // $m->{'id'} // '';
			my $app = $m->{'app'} // '';
			my $kind = $m->{'kind'} // '';
			push @lines, '- ' . $title . (length $app ? ' (' . $app . ')' : '') . (length $kind ? " \x{00b7} " . $kind : '');
		}
		return { ok => 1, text => (@lines ? join("\n", @lines) : 'No help topic matched.'), sense => $sense };
	}
	if ($sense eq 'code') {
		return { ok => 0, text => 'The code index is unavailable: the code index is off or not built.', sense => $sense }
			unless eval { &subs::code_index_enabled() && -f &subs::code_index_path() };
		# Through the retrieval seam: pointers are live-read back, so a
		# chunk whose file has gone is dropped instead of named.
		my $r = eval { &subs::code_index_retrieve($question,
			limit => 6, origin => 'human', agent => 'pen') };
		if (!(ref $r eq 'HASH' && $r->{'ok'})) {
			my $why = (ref $r eq 'HASH' ? ($r->{'error'} // '') : '');
			return { ok => 0, text => 'The code index is unavailable' . (length $why ? ': ' . $why : '') . '.', sense => $sense };
		}
		my @lines;
		foreach my $m ( @{ $r->{'pointers'} || [] } ) {
			next unless ref $m eq 'HASH';
			push @lines, sprintf('%s:%s-%s  %s %s',
				$m->{'path'} // '', $m->{'start'} // '', $m->{'end'} // '',
				$m->{'kind'} // '', $m->{'name'} // '');
		}
		return { ok => 1, text => (@lines ? join("\n", @lines) : 'No source symbol matched.'), sense => $sense };
	}
	return { ok => 0, text => 'That sense is not available here.' };
}

# A cast reply may ask a sense by name ("@Coding, where is the seek control?").
# Return the first enabled sense it names and the question after the mention,
# or undef. One sense per reply keeps the loop bounded.
sub pen_room_sense_mentions {
	my ($text, $senses) = @_;
	$text = (defined $text && !ref $text) ? "$text" : '';
	$senses = [] unless ref $senses eq 'ARRAY';
	return undef unless length $text;
	my @phrases;
	foreach my $s ( @{$senses} ) {
		next unless ref $s eq 'HASH' && $s->{'enabled'};
		foreach my $p ( $s->{'name'}, @{ (ref $s->{'aliases'} eq 'ARRAY') ? $s->{'aliases'} : [] } ) {
			next unless defined $p && !ref $p && length $p;
			push @phrases, { phrase => $p, sense => $s };
		}
	}
	@phrases = sort { length($b->{'phrase'}) <=> length($a->{'phrase'}) } @phrases;
	foreach my $p ( @phrases ) {
		my $re = '\\@' . quotemeta($p->{'phrase'}) . '(?=\s|,|;|:|\.|!|\?|$|\n)';
		next unless $text =~ /$re/i;
		my $after = substr($text, $+[0]);
		$after =~ s/^[\s,;:.\-]+//;
		$after =~ s/\s+$//;
		$after = $text unless length $after;
		$after = substr($after, 0, 400);
		return { key => $p->{'sense'}{'key'}, name => $p->{'sense'}{'name'}, question => $after,
			available => ($p->{'sense'}{'available'} ? 1 : 0), why => ($p->{'sense'}{'why'} // '') };
	}
	# A bare address works too, as cast speakers actually write ("Coding
	# agent -- what is this?"): the name opens a line, a sentence or a list
	# of the people addressed, and a question follows in the same breath.
	# Without the question mark a name among the attendees is just talk,
	# not a consult, so it never fires.
	foreach my $p ( @phrases ) {
		my $re = '(?:^|\n|(?<=[.!?])\s+|,\s+)' . quotemeta($p->{'phrase'}) . '(?=[\s,;:\x{2014}.\-]|$)';
		next unless $text =~ /$re/i;
		my $after = substr($text, $+[0]);
		$after =~ s/^[\s,;:.\x{2014}-]+//;
		$after =~ s/\s+$//;
		next unless length $after;
		next unless substr($after, 0, 300) =~ /\?/;
		$after = substr($after, 0, 400);
		return { key => $p->{'sense'}{'key'}, name => $p->{'sense'}{'name'}, question => $after,
			available => ($p->{'sense'}{'available'} ? 1 : 0), why => ($p->{'sense'}{'why'} // '') };
	}
	return undef;
}

# Read the one JSON object a room speaker may use to consult a sense on its
# own (the per-room `pen_consult` switch). The whole reply must be the object,
# so a quoted example in prose is never executed. Only an enabled and
# available sense is accepted.
sub pen_extract_consult_action {
	my ($text, $senses) = @_;
	$text = defined $text ? "$text" : '';
	my $trim = $text;
	$trim =~ s/^\s+|\s+$//g;
	return undef unless $trim =~ /^\{/;
	my $action = eval { decode_json($trim) };
	return undef unless ref $action eq 'HASH';
	my $kind = (defined $action->{'action'} && !ref $action->{'action'}) ? "$action->{'action'}" : '';
	return undef unless $kind =~ /\A(?:coding|semantic|code)\z/;
	my %ok = map { $_->{'key'} => 1 }
		grep { ref $_ eq 'HASH' && $_->{'enabled'} && $_->{'available'} }
		@{ (ref $senses eq 'ARRAY') ? $senses : [] };
	return undef unless $ok{$kind};
	my $q = $action->{'question'} // $action->{'query'} // $action->{'text'} // '';
	$q = '' if ref $q;
	$q =~ s/^\s+|\s+$//g;
	return undef unless length $q;
	return { kind => $kind, question => substr($q, 0, 600) };
}

# ---- Pen room field saves ----------------------------------------------
# A sidebar edit saves only the field it changed, as an op, and the server
# merges the ops into the current chatbot_conversations here. The old save
# serialised the whole conversations blob from the sending window's hidden
# snapshot and overwrote the setting with it, so a second Pen or Mailbox
# window (or a stale restored copy of one) holding an older render quietly
# reverted every change the first window had made since. Ops, applied in
# order against the current hash:
#   {scope:'conversation', field, value}        a room field (model, topic…)
#   {scope:'character', character, field, value}
#       model | system_message | vision | media — media is the ticked kind
#       list, [] for none; kept on the character's preset and on its live
#       participant entry when it is in the room
#   {scope:'tick', character, on}               in/out of the room; ticking
#       in copies the preset live, ticking out keeps the preset
#   {scope:'custom', name, field, value}        a custom participant by its
#       current name; field 'name' renames it ('' removes it)
#   {scope:'custom_tick', name, on}
#   {scope:'delete_conversation'}
my %PEN_ROOM_CONVERSATION_FIELDS = map { $_ => 1 } qw(chatbot_conversation_name chatbot_model chatbot_system_message chatbot_topic pen_max_turns pen_media_max pen_rounds pen_chair pen_schedule pen_free pen_free_turns pen_flow pen_identity pen_owner pen_senses pen_consult pen_coding_source);
my %PEN_ROOM_CHARACTER_FIELDS = map { $_ => 1 } qw(model system_message vision media);

# A free-run room keeps talking after the first round: the chair is asked
# again once each rotation empties, and the room stops when the chair closes
# it, a whole rotation of speakers says PASS (nothing new), or the room's
# Free run cap is reached. The cap is one control: a turn count from the
# closed set, with a wall-clock bound proportional to it (~25 s a turn), so
# the two safety bounds move together and a room left on can never spend
# without a ceiling. The runner re-reads the cap between turns, so an edit in
# the sidebar extends or shortens the run in flight. Stop still halts it
# between speakers at any point.
my @PEN_FREE_TURN_CHOICES = (3, 6, 12, 24, 48, 96, 128);
my $PEN_FREE_DEFAULT_TURNS = 24;    # model calls across one free run
my $PEN_FREE_MS_PER_TURN = 25_000;  # ~5 min at 12, ~10 at 24, ~20 at 48, ~40 at 96

# The room's Free run cap: a turn count from the closed set, else the default.
# Kept in one place so the start of a run and its live re-read agree.
sub pen_room_free_turns {
	my ($conversation) = @_;
	my $v = (ref $conversation eq 'HASH' && defined $conversation->{'pen_free_turns'}
		&& !ref $conversation->{'pen_free_turns'} && "$conversation->{'pen_free_turns'}" =~ /\A\d+\z/)
		? $conversation->{'pen_free_turns'} + 0 : $PEN_FREE_DEFAULT_TURNS;
	return $v if grep { $_ == $v } @PEN_FREE_TURN_CHOICES;
	return $PEN_FREE_DEFAULT_TURNS;
}

# The room's media cap: a non-negative count, default 2 (0 = no media).
sub pen_room_media_cap {
	my ($conversation) = @_;
	return 2 unless ref $conversation eq 'HASH';
	my $v = $conversation->{'pen_media_max'};
	return (defined $v && !ref $v && "$v" =~ /\A\d+\z/) ? $v + 0 : 2;
}

# How a room orders its speakers. Round-robin is the default (the old block
# rotation); Fluid lets the chair direct the next speaker after every line.
sub pen_room_flow {
	my ($conversation) = @_;
	return (ref $conversation eq 'HASH' && ($conversation->{'pen_flow'} // '') eq 'fluid') ? 'fluid' : 'round';
}

# The live per-conversation caps for a room run: the Free run turn count and
# the media count, read from the conversation entry the sidebar saves. When the
# entry is missing or unreadable, the run's current values stand. The settings
# memo is bypassed because a subprocessor can inherit it and would then never
# see a save made after the run started.
sub pen_room_live_caps {
	my ($uuid, $fallback) = @_;
	$fallback = {} unless ref $fallback eq 'HASH';
	my $free_turns = (defined $fallback->{'free_turns'} && !ref $fallback->{'free_turns'} && "$fallback->{'free_turns'}" =~ /\A\d+\z/)
		? $fallback->{'free_turns'} + 0 : $PEN_FREE_DEFAULT_TURNS;
	my $media_cap = (defined $fallback->{'media_cap'} && !ref $fallback->{'media_cap'} && "$fallback->{'media_cap'}" =~ /\A\d+\z/)
		? $fallback->{'media_cap'} + 0 : 2;
	my $flow = (defined $fallback->{'flow'} && !ref $fallback->{'flow'} && ($fallback->{'flow'} eq 'round' || $fallback->{'flow'} eq 'fluid'))
		? $fallback->{'flow'} : 'round';
	$uuid = (defined $uuid && !ref $uuid) ? "$uuid" : '';
	my $blob = do {
		local $subs::setting_memo_on = 0;
		eval { &subs::pen_setting_get('chatbot_conversations') } || '';
	};
	my $convs = eval { decode_json($blob) } || {};
	my $c = (ref $convs eq 'HASH' && length $uuid) ? $convs->{$uuid} : undef;
	return { free_turns => $free_turns, media_cap => $media_cap, flow => $flow } unless ref $c eq 'HASH';
	return {
		free_turns => &pen_room_free_turns($c),
		media_cap => &pen_room_media_cap($c),
		flow => &pen_room_flow($c),
	};
}

sub pen_room_apply_ops {
	my ($conversations, $uuid, $ops) = @_;
	$conversations = {} unless ref $conversations eq 'HASH';
	return $conversations unless defined $uuid && !ref $uuid && length "$uuid" && ref $ops eq 'ARRAY' && scalar @{$ops};

	my $scalar = sub {
		my ($v) = @_;
		return (defined $v && !ref $v) ? "$v" : '';
	};
	my $trim = sub {
		my ($v) = @_;
		my $s = $scalar->($v);
		$s =~ s/^\s+|\s+$//g;
		return $s;
	};
	# One character field onto one stored entry: an emptied model, notes or
	# vision clears its key (the room default reads back); media always
	# stores its validated list, empty for none.
	my $set_field = sub {
		my ($entry, $field, $value) = @_;
		return unless ref $entry eq 'HASH' && $PEN_ROOM_CHARACTER_FIELDS{$field};
		if ($field eq 'media') {
			my @kinds;
			if (ref $value eq 'ARRAY') {
				my %have;
				foreach my $k (@{ $value }) {
					next unless defined $k && !ref $k && $PEN_MEDIA_KINDS{$k} && !$have{$k}++;
					push @kinds, $k;
				}
			}
			$entry->{'media'} = [ grep { my $k = $_; grep { $_ eq $k } @kinds } qw(image audio video) ];
		}
		elsif ($field eq 'vision') {
			if ($value) { $entry->{'vision'} = 1; }
			else { delete $entry->{'vision'}; }
		}
		elsif ($field eq 'system_message') {
			if ($scalar->($value) =~ /\S/) { $entry->{'system_message'} = $scalar->($value); }
			else { delete $entry->{'system_message'}; }
		}
		else {
			my $v = $scalar->($value);
			if (length $v) { $entry->{$field} = $v; }
			else { delete $entry->{$field}; }
		}
	};
	my $find_character = sub {
		my ($list, $character) = @_;
		return undef unless ref $list eq 'ARRAY' && length($character // '');
		foreach my $e (@{$list}) {
			next unless ref $e eq 'HASH';
			return $e if ($e->{'character'} // '') eq $character;
		}
		return undef;
	};
	my $find_custom = sub {
		my ($list, $name) = @_;
		return undef unless ref $list eq 'ARRAY' && length($name // '');
		foreach my $e (@{$list}) {
			next unless ref $e eq 'HASH' && !length($e->{'character'} // '');
			return $e if ($e->{'name'} // '') eq $name;
		}
		foreach my $e (@{$list}) {
			next unless ref $e eq 'HASH' && !length($e->{'character'} // '');
			return $e if lc($e->{'name'} // '') eq lc($name);
		}
		return undef;
	};
	# A ticked-in roster reads in cast order, customs after it in the order
	# they were added, whatever order the ticks arrived in.
	my $order_participants = sub {
		my ($conv) = @_;
		return unless ref $conv->{'participants'} eq 'ARRAY';
		my %cast_order;
		my $cast = eval { &subs::guide_characters_list() };
		if (ref $cast eq 'ARRAY') {
			my $i = 0;
			$cast_order{ $_->{'id'} } = $i++ foreach grep { ref $_ eq 'HASH' && length($_->{'id'} // '') && $_->{'id'} ne 'shuffle' } @{$cast};
		}
		my $i = 0;
		my @ranked = map { {
			entry => $_,
			rank => (exists $cast_order{ $_->{'character'} // '' } ? 0 : (length($_->{'character'} // '') ? 1 : 2)),
			order => (exists $cast_order{ $_->{'character'} // '' } ? $cast_order{ $_->{'character'} } : 0),
			seq => $i++,
		} } grep { ref $_ eq 'HASH' } @{ $conv->{'participants'} };
		$conv->{'participants'} = [ map { $_->{'entry'} } sort { $a->{'rank'} <=> $b->{'rank'} || $a->{'order'} <=> $b->{'order'} || $a->{'seq'} <=> $b->{'seq'} } @ranked ];
	};

	foreach my $op (@{$ops}) {
		next unless ref $op eq 'HASH';
		my $scope = $scalar->($op->{'scope'});
		if ($scope eq 'delete_conversation') {
			delete $conversations->{$uuid};
			next;
		}
		my $conv = $conversations->{$uuid};
		$conv = {} unless ref $conv eq 'HASH';
		$conversations->{$uuid} = $conv;
		if ($scope eq 'conversation') {
			my $field = $scalar->($op->{'field'});
			next unless $PEN_ROOM_CONVERSATION_FIELDS{$field};
			# A room's owner is a person key, not free text: only a key that
			# resolves to an active principal person is kept (a stale or guest
			# value would let a room speak as the wrong person), and an emptied
			# control drops the key so the house owner applies again.
			if ($field eq 'pen_owner') {
				my $key = $trim->($op->{'value'});
				if (!length $key) { delete $conv->{'pen_owner'}; next; }
				my $person = &pen_room_owner_person($key);
				next unless ref $person eq 'HASH';
				my $app = (defined $person->{'app'} && !ref $person->{'app'}) ? "$person->{'app'}" : '';
				$conv->{'pen_owner'} = ($app =~ /\A[a-z0-9_]{1,60}\z/) ? $app : "$person->{'uuid'}";
				next;
			}
			$conv->{$field} = $scalar->($op->{'value'});
			next;
		}
		if ($scope eq 'character' || $scope eq 'tick') {
			my $character = $scalar->($op->{'character'});
			next unless length $character;
			$conv->{'participant_presets'} = [] unless ref $conv->{'participant_presets'} eq 'ARRAY';
			$conv->{'participants'} = [] unless ref $conv->{'participants'} eq 'ARRAY';
			my $preset = $find_character->($conv->{'participant_presets'}, $character);
			my $participant = $find_character->($conv->{'participants'}, $character);
			if ($scope eq 'tick') {
				if ($op->{'on'}) {
					$preset ||= { character => $character };
					push @{ $conv->{'participant_presets'} }, $preset unless $find_character->($conv->{'participant_presets'}, $character);
					unless ($participant) {
						$participant = { character => $character };
						foreach my $f (qw(model system_message media vision)) {
							if (exists $preset->{$f}) {
								$participant->{$f} = (ref $preset->{$f} eq 'ARRAY') ? [ @{ $preset->{$f} } ] : $preset->{$f};
							}
						}
						push @{ $conv->{'participants'} }, $participant;
					}
					$order_participants->($conv);
				}
				else {
					$conv->{'participants'} = [ grep { ref $_ ne 'HASH' || ($_->{'character'} // '') ne $character } @{ $conv->{'participants'} } ];
				}
				next;
			}
			my $field = $scalar->($op->{'field'});
			next unless $PEN_ROOM_CHARACTER_FIELDS{$field};
			unless ($preset) {
				$preset = { character => $character };
				push @{ $conv->{'participant_presets'} }, $preset;
			}
			$set_field->($preset, $field, $op->{'value'});
			$set_field->($participant, $field, $op->{'value'}) if $participant;
			next;
		}
		if ($scope eq 'custom' || $scope eq 'custom_tick') {
			my $name = $trim->($op->{'name'});
			next unless length $name;
			$conv->{'participants'} = [] unless ref $conv->{'participants'} eq 'ARRAY';
			my $entry = $find_custom->($conv->{'participants'}, $name);
			if ($scope eq 'custom_tick') {
				if ($op->{'on'}) {
					unless ($entry) {
						$entry = { name => $name };
						push @{ $conv->{'participants'} }, $entry;
					}
				}
				elsif ($entry) {
					$conv->{'participants'} = [ grep { $_ ne $entry } @{ $conv->{'participants'} } ];
				}
				next;
			}
			my $field = $scalar->($op->{'field'});
			if ($field eq 'name') {
				next unless $entry;
				my $new_name = $trim->($op->{'value'});
				if (length $new_name) { $entry->{'name'} = $new_name; }
				else { $conv->{'participants'} = [ grep { $_ ne $entry } @{ $conv->{'participants'} } ]; }
				next;
			}
			next unless $PEN_ROOM_CHARACTER_FIELDS{$field};
			unless ($entry) {
				$entry = { name => $name };
				push @{ $conv->{'participants'} }, $entry;
			}
			$set_field->($entry, $field, $op->{'value'});
			next;
		}
	}
	return $conversations;
}

# Who speaks for one incoming Pen message. Leading @mentions are read against
# the roster by display name (longest first, so "@Mr. President" beats a
# shorter name it starts with); "@all"/"@everyone" invites the whole roster,
# in roster order. A plain message in a room invites everyone once. The list
# is capped at max_turns (default 6) so one message cannot fan out past what
# the person asked for. Returns {targets, addressed} — addressed says an
# @mention named the speakers, which the caller may show in its working note.
sub pen_room_schedule {
	my ($msg, $participants, $opts) = @_;
	$participants = [] unless ref $participants eq 'ARRAY';
	$opts = {} unless ref $opts eq 'HASH';
	my $senses = ref $opts->{'senses'} eq 'ARRAY' ? $opts->{'senses'} : [];
	my $max = $opts->{'max_turns'};
	$max = 6 unless defined $max && !ref $max && "$max" =~ /\A\d+\z/ && $max > 0;
	# A leading @Name may name a cast member, a custom participant, or a sense.
	# The longest phrase wins, so "@Coding agent" beats "@Code" and
	# "@Mr. President" beats a shorter name it starts with.
	my @by_phrase;
	foreach my $p ( @{$participants} ) {
		next unless ref $p eq 'HASH' && length($p->{'name'} || '');
		push @by_phrase, { phrase => $p->{'name'}, target => $p };
	}
	foreach my $s ( @{$senses} ) {
		next unless ref $s eq 'HASH' && $s->{'enabled'};
		my $target = {
			key => $s->{'key'}, name => $s->{'name'}, sense => $s->{'key'},
			character => '', model => '', system_message => '', media => [], vision => 0,
			available => ($s->{'available'} ? 1 : 0), why => ($s->{'why'} // ''),
		};
		foreach my $phrase ( $s->{'name'}, @{ (ref $s->{'aliases'} eq 'ARRAY') ? $s->{'aliases'} : [] } ) {
			next unless defined $phrase && !ref $phrase && length $phrase;
			push @by_phrase, { phrase => $phrase, target => $target };
		}
	}
	@by_phrase = sort { length($b->{'phrase'}) <=> length($a->{'phrase'}) } @by_phrase;
	my @targets;
	my %seen;
	my $addressed = 0;
	my $rest = defined $msg && !ref $msg ? "$msg" : '';
	$rest =~ s/^\s+//;
	while (length $rest) {
		if ($rest =~ /^@(all|everyone)\b/i) {
			$addressed = 1;
			foreach my $p (@{$participants}) {
				push @targets, $p unless $seen{$p->{'key'}}++;
			}
			last;
		}
		my $hit;
		foreach my $b ( @by_phrase ) {
			my $pat = '\\@' . quotemeta($b->{'phrase'});
			if ($rest =~ /^$pat(?:\s|,|;|:|\.|$)/i) { $hit = $b; last; }
		}
		last unless $hit;
		$addressed = 1;
		push @targets, $hit->{'target'} unless $seen{$hit->{'target'}{'key'}}++;
		$rest =~ s/^\@\Q$hit->{'phrase'}\E//i;
		$rest =~ s/^[\s,;:]+//;
	}
	# A sense named with @ anywhere in the line is consulted too ("ask
	# @Coding agent what this is"): with no leading address it is the only
	# target, as a leading one would be; after a leading cast address it
	# rides along after them. The question is what follows the mention.
	{
		my $whole = defined $msg && !ref $msg ? "$msg" : '';
		foreach my $b ( @by_phrase ) {
			next unless ref $b->{'target'} eq 'HASH' && $b->{'target'}{'sense'};
			my $pat = '\\@' . quotemeta($b->{'phrase'});
			next unless $whole =~ /$pat(?=\s|,|;|:|\.|!|\?|$)/i;
			my $key = $b->{'target'}{'key'};
			next if $seen{$key}++;
			my $after = substr($whole, $+[0]);
			$after =~ s/^[\s,;:.\-]+//;
			$after =~ s/\s+$//;
			$after = $whole unless length $after;
			my $target = { %{ $b->{'target'} }, sense_question => substr($after, 0, 600) };
			push @targets, $target;
			$addressed = 1;
			last;
		}
	}
	@targets = @{$participants} unless scalar @targets;
	splice(@targets, $max) if scalar @targets > $max;
	# A sense answers what is left after the mentions; a cast turn reads the
	# same message as its transcript's current user line.
	foreach my $t ( @targets ) {
		next unless ref $t eq 'HASH' && $t->{'sense'};
		$t->{'sense_question'} = $rest unless length($t->{'sense_question'} // '');
	}
	return { targets => \@targets, addressed => ($addressed ? 1 : 0) };
}

# How often an autonomous room speaks (minutes), from the closed set the
# sidebar offers. 0 is never: a room only speaks when the person writes.
sub pen_room_schedule_minutes {
	my ($conversation) = @_;
	return 0 unless ref $conversation eq 'HASH';
	my $v = $conversation->{'pen_schedule'};
	return 0 unless defined $v && !ref $v && "$v" =~ /\A\d+\z/;
	return $v + 0 if grep { $_ == $v } (720, 1440, 10080);
	return 0;
}

# Who chairs a multi-round room: the conversation's own chair if it names
# one, else Mr. President when he is in the room (the cast's chair by
# temperament), else nobody — the caller may fall back to the first speaker.
sub pen_room_chair_key {
	my ($conversation, $participants) = @_;
	$participants = [] unless ref $participants eq 'ARRAY';
	my $explicit = (ref $conversation eq 'HASH' && defined $conversation->{'pen_chair'} && !ref $conversation->{'pen_chair'})
		? "$conversation->{'pen_chair'}" : '';
	$explicit =~ s/^\s+|\s+$//g;
	return $explicit if length $explicit;
	foreach my $p (@{$participants}) {
		return 'president' if ref $p eq 'HASH' && ($p->{'key'} || '') eq 'president';
	}
	return '';
}

# ---- A mainstay's memory of other rooms ------------------------------------
# Each cast character keeps a small sealed note of what it has said in rooms
# elsewhere, keyed by character id beside the per-conversation pen_memory_
# settings and sealed with the same note cipher. The note is lexical — the
# topic and the first line of each turn it took, newest last, bounded — so a
# character carried into a new room knows the people and subjects it has
# already talked with, without a summary model call per turn.
my $PEN_CHAR_MEMORY_CAP = 20;

my $_pen_char_memory_load = sub {
	my ($character, $suds) = @_;
	$character = (defined $character && !ref $character) ? "$character" : '';
	return [] unless length $character;
	$suds ||= eval { &subs::suds_grabber() };
	my $raw = eval { &subs::pen_setting_get('pen_char_memory_' . $character) };
	my $json = (defined $raw && length $raw && defined $suds) ? eval { &subs::note_decrypter($suds, $raw) } : undef;
	my $list = (defined $json && length $json) ? eval { decode_json $json } : undef;
	return [] unless ref $list eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' && length($_->{'line'} || '') } @{$list} ];
};

sub pen_char_memory_note {
	my ($character, $topic, $line) = @_;
	$character = (defined $character && !ref $character) ? "$character" : '';
	return 0 unless length $character;
	$topic = (defined $topic && !ref $topic) ? "$topic" : '';
	$topic =~ s/<[^>]+>//g;
	$topic =~ s/\s+/ /g;
	$topic =~ s/^\s+|\s+$//g;
	$topic = substr($topic, 0, 80);
	$line = (defined $line && !ref $line) ? "$line" : '';
	$line =~ s/<[^>]+>//g;
	$line =~ s/\s+/ /g;
	$line =~ s/^\s+|\s+$//g;
	$line = substr($line, 0, 160);
	return 0 unless length $line;
	my $suds = eval { &subs::suds_grabber() };
	return 0 unless defined $suds && length "$suds";
	my $list = $_pen_char_memory_load->($character, $suds);
	push @{$list}, { topic => $topic, line => $line, timestamp => eval { &subs::rightNow() } || 0 };
	splice(@{$list}, 0, scalar(@{$list}) - $PEN_CHAR_MEMORY_CAP) if scalar @{$list} > $PEN_CHAR_MEMORY_CAP;
	my $sealed = eval { &subs::note_encrypter($suds, encode_json($list)) };
	return 0 unless defined $sealed && length $sealed;
	return eval { &subs::pen_setting_set('pen_char_memory_' . $character, $sealed); 1 } ? 1 : 0;
}

sub pen_char_memory_block {
	my ($character) = @_;
	my $list = $_pen_char_memory_load->($character);
	return '' unless scalar @{$list};
	my @lines;
	my $from = scalar(@{$list}) > 10 ? scalar(@{$list}) - 10 : 0;
	foreach my $e (@{$list}[$from .. $#{$list}]) {
		my $topic = (defined $e->{'topic'} && !ref $e->{'topic'}) ? $e->{'topic'} : '';
		push @lines, '- ' . (length $topic ? "[$topic] " : '') . $e->{'line'};
	}
	my $block = join "\n", @lines;
	$block = substr($block, -900) if length($block) > 900;
	return $block;
}

# The explicit marker on the person's own Pen row. A writer sets it with
# `app = pen_person_marker()`; a cast row keeps its speaker key in `person` and
# is never marked. The value names the row's owner, not the column's app.
sub pen_person_marker {
	return $PEN_PERSON_ROW_MARK;
}

# The person behind a turn. The session knows them; a paired device that has
# been claimed knows them too. Only the uuid travels into pen_messages and the
# prompt window; the name is used for the identity line and the person block,
# and a room gets either only when it opted in to knowing the principal. The
# relation decides whether the person layer may speak at all: an unknown row or
# a guest is not the principal, so solo Pen adds nothing.
sub pen_person_identity {
	my ($c) = @_;
	return ('', '', '') unless ref $c && eval { $c->can('session') };
	my $person_uuid = eval { $c->session('person_uuid') };
	$person_uuid = '' if !defined $person_uuid || ref $person_uuid;
	my $row;
	if (length $person_uuid) {
		$row = eval { &subs::db_select('people', undef, { uuid => $person_uuid, status => 'active' })->hash };
	}
	else {
		my $paired = eval { $c->session('app_device') || $c->session('device_uuid') };
		if (defined $paired && !ref $paired && length $paired) {
			$row = eval { &subs::person_for_device($paired) };
			if (ref $row eq 'HASH' && defined $row->{'uuid'} && !ref $row->{'uuid'} && length $row->{'uuid'}) {
				$person_uuid = "$row->{'uuid'}";
			}
		}
	}
	# A paired device and a ticket login mint an app-less people row named after
	# the device or the login. Resolve it to the one canonical self, so solo Pen
	# names the human and carries one person layer across every device.
	if (ref $row eq 'HASH') {
		my $settled = eval { &subs::self_person_for_session($row) };
		if (ref $settled eq 'HASH') {
			$row = $settled;
			$person_uuid = "$settled->{'uuid'}"
				if defined $settled->{'uuid'} && !ref $settled->{'uuid'} && length "$settled->{'uuid'}";
		}
	}
	elsif ((eval { $c->session('privilege') } || '') eq 'citizen') {
		my $self = eval { &subs::self_person() };
		if (ref $self eq 'HASH') {
			$row = $self;
			$person_uuid = "$self->{'uuid'}"
				if defined $self->{'uuid'} && !ref $self->{'uuid'} && length "$self->{'uuid'}";
		}
	}
	my $name = (ref $row eq 'HASH' && defined $row->{'name'} && !ref $row->{'name'}) ? "$row->{'name'}" : '';
	$name =~ s/^\s+|\s+$//g;
	my $relation = '';
	if (length $person_uuid) {
		my $for = (ref $row eq 'HASH') ? $row : { uuid => $person_uuid };
		$relation = eval { &subs::the_jawn_relation_for({ person => $for }) } || '';
	}
	return ($person_uuid, $name, $relation);
}

# ---- Solo Pen's short-TTL answer cache -------------------------------------
# A repeated solo turn (the same conversation, the same newest user line, the
# same model and the same memory) must not pay a model call again. The key is
# ids and digests, never the words themselves; it is bound to the person and the
# conversation so two people or two threads never share a reply. A new message
# changes the newest user uuid, so no explicit invalidation is needed; the entry
# also expires on its own. A room turn — several speakers and one shared
# transcript — and any reply that generated or staged media are never stored.
my $PEN_ANSWER_CONTEXT = 'pen_answer';
my $PEN_ANSWER_APP = '__president';
my $PEN_ANSWER_TTL_MS = 45_000;
my $PEN_ANSWER_VERSION = 'v2';

# A one-way digest: a caller can compare two prompts or two memory states
# without either text landing in a cache key.
sub _pen_answer_digest {
	my ($text) = @_;
	my $s = (defined $text && !ref $text) ? "$text" : '';
	return '' unless length $s;
	utf8::encode($s) if utf8::is_utf8($s);
	return sha256_hex($s);
}

# The cache column is small, so the key rides as its own sha256 hex digest.
sub _pen_answer_subcontext {
	my ($key) = @_;
	return '' unless defined $key && length $key;
	my $bytes = $key;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	return sha256_hex($bytes);
}

# The key: version + conversation + person + newest user line (its row uuid,
# else a digest of its words) + model + the memory stamp. No private text rides
# in it.
sub _pen_answer_key {
	my ($params) = @_;
	$params = {} unless ref $params eq 'HASH';
	my $conv = (defined $params->{'conversation'} && !ref $params->{'conversation'})
		? "$params->{'conversation'}" : '';
	return '' unless length $conv;
	my $person = (defined $params->{'person'} && !ref $params->{'person'})
		? "$params->{'person'}" : '';
	my $user = (defined $params->{'user'} && !ref $params->{'user'})
		? "$params->{'user'}" : '';
	$user = 'words:' . &_pen_answer_digest($params->{'words'}) if !length $user;
	my $model = (defined $params->{'model'} && !ref $params->{'model'})
		? "$params->{'model'}" : '';
	my $stamp = (defined $params->{'stamp'} && !ref $params->{'stamp'})
		? "$params->{'stamp'}" : '';
	return join("\x1f", $PEN_ANSWER_VERSION, $conv, $person, $user, $model, $stamp);
}

# The memory stamp is the sealed conversation memory's own digest: the block
# Pen reads is built from it, so a turn that folds a new memory invalidates a
# repeat. The digest keeps the private memory itself out of the key.
sub _pen_answer_stamp {
	my ($conversation) = @_;
	my $conv = (defined $conversation && !ref $conversation) ? "$conversation" : '';
	return '' unless length $conv;
	my $key = eval { $_pen_memory_key->($conv) };
	return '' unless defined $key && length $key;
	my $raw = eval { &subs::pen_setting_get($PEN_MEMORY_PREFIX . $key) };
	return '' unless defined $raw && !ref $raw && length $raw;
	return &_pen_answer_digest($raw);
}

# The answer cache's own counter, one small row in Pen's own settings: how many
# solo lookups hit and how many missed, and when it was last written. No words,
# no ids and no per-conversation detail, so it stays bounded and carries no
# private data. It exists because Pen has no turn ledger: without it the audit
# could say the cache exists but never whether it earns its keep.
#
# The count is per machine, not per device class. A laptop and a table are both
# 'computer', and two servers share 'server', so one machine's hits used to
# inflate another's rate - and Pen's settings row itself is keyed by the class.
# The row now carries a map keyed by the machine's signatorial (the same identity
# the settings layer uses to tell two machines apart); the local figures are the
# entry for this machine. A row written before this rule is a flat counter and is
# read as this machine's own, so an upgrade keeps its history, and the first
# count rewrites it in the map shape. A count lost to two machines racing costs
# one number, never correctness, and the row is rewritten whole so it cannot grow.
my $PEN_ANSWER_STATS_SETTING = 'answer_cache_stats';

sub _pen_answer_stats_clean {
	my ($entry) = @_;
	$entry = {} unless ref $entry eq 'HASH';
	my $out = { hits => 0, misses => 0 };
	foreach my $kind (qw(hits misses)) {
		my $value = $entry->{$kind};
		$out->{$kind} = (defined $value && !ref $value && "$value" =~ /^\d+$/) ? 0 + $value : 0;
	}
	my $updated = $entry->{'updated'};
	$out->{'updated'} = 0 + $updated
		if defined $updated && !ref $updated && "$updated" =~ /^\d+$/;
	return $out;
}

# The whole map of machines, with a legacy flat row read as this machine's own.
sub _pen_answer_stats_devices {
	my $raw = eval { &subs::pen_setting_get($PEN_ANSWER_STATS_SETTING) };
	my $stats = {};
	if (defined $raw && !ref $raw && length $raw) {
		my $decoded = eval { decode_json($raw) };
		$stats = $decoded if ref $decoded eq 'HASH';
	}
	my $devices = {};
	if (ref $stats->{'devices'} eq 'HASH') {
		foreach my $device ( sort keys %{ $stats->{'devices'} } ) {
			next unless length $device;
			my $entry = $stats->{'devices'}{$device};
			next unless ref $entry eq 'HASH';
			$devices->{$device} = &_pen_answer_stats_clean($entry);
		}
	}
	elsif (exists $stats->{'hits'} || exists $stats->{'misses'}) {
		my $device = &subs::setting_machine_device();
		$devices->{$device} = &_pen_answer_stats_clean($stats) if defined $device && length $device;
	}
	return $devices;
}

# The rate a person reads: hits over every lookup that checked the cache.
sub _pen_answer_stats_rate {
	my ($hits, $misses) = @_;
	my $known = ($hits || 0) + ($misses || 0);
	return 0 unless $known;
	# Same rounding the audit's _guide_audit_pct uses, so the card and the CLI
	# never disagree by a point.
	return int(($hits * 100) / $known + 0.5);
}

# This machine's figures, with the whole per-machine map carried beside them so
# the audit can name each machine's share. $device names another machine when a
# caller asks for one; the panel and the audit ask for the local machine.
sub pen_answer_cache_stats {
	my ($device) = @_;
	$device = &subs::setting_machine_device()
		unless defined $device && length $device;
	my $devices = &_pen_answer_stats_devices();
	my $mine = $devices->{$device} || { hits => 0, misses => 0 };
	my %out = (
		hits => $mine->{'hits'} || 0,
		misses => $mine->{'misses'} || 0,
		known => ($mine->{'hits'} || 0) + ($mine->{'misses'} || 0),
		rate => &_pen_answer_stats_rate($mine->{'hits'}, $mine->{'misses'}),
		device => $device,
		devices => $devices,
	);
	$out{'updated'} = $mine->{'updated'} if defined $mine->{'updated'};
	return \%out;
}

# Count one lookup on the machine that ran it. A read-modify-write is enough
# here: a count lost to two turns racing costs one number, never correctness, and
# the row is rewritten whole so it cannot grow.
sub pen_answer_cache_count {
	my ($kind, $device) = @_;
	$device = &subs::setting_machine_device()
		unless defined $device && length $device;
	my $which = (defined $kind && $kind eq 'miss') ? 'misses' : 'hits';
	my $devices = &_pen_answer_stats_devices();
	my $mine = $devices->{$device} || { hits => 0, misses => 0 };
	$mine->{$which} = ($mine->{$which} || 0) + 1;
	$mine->{'updated'} = &subs::rightNow();
	$devices->{$device} = $mine;
	eval { &subs::pen_setting_set($PEN_ANSWER_STATS_SETTING, encode_json({ devices => $devices })) };
	return &subs::pen_answer_cache_stats($device);
}

# Clear this machine's counter and only this machine's: the map keeps every other
# machine's figures, and the Guide's turn ledger (a different store) is never
# touched. Removing the entry, rather than zeroing it, keeps the map from
# collecting a row for every machine that ever ran a solo turn.
sub pen_answer_cache_reset {
	my ($device) = @_;
	$device = &subs::setting_machine_device()
		unless defined $device && length $device;
	my $devices = &_pen_answer_stats_devices();
	delete $devices->{$device};
	my $ok = eval {
		&subs::pen_setting_set($PEN_ANSWER_STATS_SETTING, encode_json({ devices => $devices }));
		1;
	} ? 1 : 0;
	my $stats = &subs::pen_answer_cache_stats($device);
	$stats->{'ok'} = $ok;
	return $stats;
}

sub pen_message {
	my $data = shift;
	my $msg = $data->{'msg'};
	my $msg_data = $data->{'msg_data'};
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_account', 'cloudflare_token', 'ollama_key', 'visual_assistant', 'chatbot_model', 'chatbot_model_fallback', 'chatbot_system_message' ] });
	my $pen_store = &subs::pen_settings();
	$settings->{'chatbot_conversation'} = $pen_store->{'chatbot_conversation'};
	$settings->{'chatbot_conversations'} = $pen_store->{'chatbot_conversations'};
	my $conversations = eval { return decode_json $settings->{'chatbot_conversations'} } || {};
	my $mail_contact = $data->{'mail_contact'};
	my $conversation_uuid = $data->{'conversation_uuid'} || $settings->{'chatbot_conversation'};
	my $conversation = $conversations->{$conversation_uuid};
	my $model = $conversation->{'chatbot_model'} || $settings->{'chatbot_model'};
	# A room turn names its speaker (pen_room_participants shape): that
	# character's own model wins over the room model, and the rest of this
	# call — prompt, transcript mapping, media limits — follows the speaker.
	my $speaker = (ref $data->{'pen_speaker'} eq 'HASH') ? $data->{'pen_speaker'} : undef;
	# The person behind the turn, when the caller knows them (`pen_person_*`
	# from the websocket session, or the room run that carried it). Solo Pen is
	# the person's own assistant: a known principal gets the identity line, the
	# house persona and the person layer. A room opts in with
	# `pen_identity=principal`; an anonymous room gets nothing from this layer.
	my $person_uuid = (defined $data->{'pen_person'} && !ref $data->{'pen_person'}) ? "$data->{'pen_person'}" : '';
	$person_uuid =~ s/[^A-Za-z0-9_-]//g;
	my $person_name = (defined $data->{'pen_person_name'} && !ref $data->{'pen_person_name'}) ? "$data->{'pen_person_name'}" : '';
	$person_name =~ s/^\s+|\s+$//g;
	my $person_relation = (defined $data->{'pen_person_relation'} && !ref $data->{'pen_person_relation'})
		? lc "$data->{'pen_person_relation'}" : '';
	($person_name, $person_relation) = ('', '') unless $person_relation eq 'principal';
	my $room_identity = (ref $conversation eq 'HASH' && ($conversation->{'pen_identity'} // '') eq 'principal')
		? 'principal' : 'anonymous';
	my $person_allowed = ($person_relation eq 'principal' && length $person_uuid)
		? (($speaker) ? ($room_identity eq 'principal' ? 1 : 0) : 1)
		: 0;
	if ($speaker && defined $speaker->{'model'} && length $speaker->{'model'}) {
		$model = $speaker->{'model'};
	}
	my ($db,$database,$sql) = &subs::database_grabber();
	my $suds = &subs::suds_grabber();
	&subs::unix_socket_sender('memory', {
		duty => 'ai',
		message => $msg,
		model => $model
	});

	# The mailbox is the archive; the prompt is a view of it. A normal turn reads
	# only the tail of the thread and decrypts only those rows; the full
	# conversation is scanned only when the newest line asks to recall one.
	my $history = [];
	my $memory_block = '';
	my $memory_question = $msg;
	# The newest solo user line names the answer cache's turn: its row uuid when
	# the archive has one, else a digest of its words. A room turn never uses it.
	my $solo_user_uuid = '';
	my $solo_user_text = $msg;
	unless (($data->{'type'} // '') eq 'assistant') {
		my $rows = eval {
			&subs::db_query(
				'select uuid, body, manager_file, timestamp from pen_messages '
				. 'where contact = ? and conversation_uuid = ? '
				. 'order by cast(timestamp as integer) desc, rowid desc limit ' . ($PEN_MEMORY_RECENT + 2),
				'pen', $conversation_uuid,
			)->hashes;
		} || [];
		my @tail;
		foreach my $st ( @{ $rows || [] } ) {
			my $old_message = &subs::note_decrypter($suds, $st->{'body'});
			# A filed row reads as the words said: legacy escaped bodies and
			# <br> breaks (and a made picture's tag) are undone here.
			if (defined $old_message) {
				$old_message =~ s/<img[^>]*\bchat-generated-img[^>]*>//gi;
				$old_message =~ s/<br\s*\/?>/\n/gi;
				$old_message = html_unescape($old_message);
			}
			next unless defined $old_message && $old_message =~ /[A-Z0-9\[\]().!?,a-z]/i;
			my $role = (($st->{'manager_file'} // '') eq &subs::manager_file_maker('pen')) ? 'assistant' : 'user';
			push @tail, {
				role    => $role,
				content => $old_message,
				uuid    => $st->{'uuid'},
				ts      => $st->{'timestamp'},
			};
		}
		# @tail is newest first; the newest USER line is this turn's request. It
		# rides as the user message, so the window does not repeat it.
		my $at = -1;
		for my $i (0 .. $#tail) {
			next unless $tail[$i]{'role'} eq 'user';
			$at = $i;
			last;
		}
		my ($current, @prior);
		if ($at >= 0) {
			$current = $tail[$at];
			@prior = @tail[ $at + 1 .. $#tail ] if $at < $#tail;
		}
		else {
			@prior = @tail;
		}
		$memory_question = $current->{'content'}
			if $current && length($current->{'content'} // '');
		if ($current) {
			$solo_user_uuid = (defined $current->{'uuid'} && !ref $current->{'uuid'})
				? "$current->{'uuid'}" : '';
			$solo_user_text = $current->{'content'} if defined $current->{'content'};
		}
		my @recent = reverse @prior;
		splice @recent, 0, @recent - $PEN_MEMORY_RECENT if @recent > $PEN_MEMORY_RECENT;

		my $memory = $_pen_memory_load->($conversation_uuid, $suds);
		my $query = &subs::memory_recall_query($memory_question);
		my $recalled = [];
		if ($query->{'explicit'} || @{ $query->{'entities'} || [] }) {
			my %exclude = map { (defined $_->{'uuid'} ? ($_->{'uuid'} => 1) : ()) }
				grep { ref $_ eq 'HASH' } (@recent, $current);
			$recalled = eval { $_pen_memory_recall->($conversation_uuid, $query, \%exclude, $suds) } || [];
		}
		my $block = eval {
			&subs::memory_prompt_block($memory, \@recent, $recalled, { now => &subs::rightNow() })
		};
		$memory_block = defined $block ? $block : '';

		$history = [ {
			role => 'user',
			content => ($current && length($current->{'content'} // '') ? $current->{'content'} : $msg),
		} ];
	}
	else {
		push @{$history}, {role => 'user', content => $msg, images => $data->{'images'} };
		if ($data->{'images'} && $settings->{'visual_assistant'}) {
			$model = $settings->{'visual_assistant'};
		}
	}

	if ($speaker && (($data->{'type'} // '') ne 'assistant')) {
		# A room turn reads the thread as a labelled transcript, not as
		# user/assistant pairs: the speaker's own lines are assistant turns,
		# the person's are "You: …", and every other character's are
		# "Name: …" user turns, so the model hears who said what without
		# any one voice being mistaken for its own. Consecutive same-role
		# runs merge (several providers reject them). The pair-shaped
		# memory block is skipped in a room; the window carries the talk.
		my $skip_uuid = $data->{'uuid'} || ($msg_data->{'uuid'} // '');
		my %speaker_name = map { ((ref $_ eq 'HASH' && length($_->{'key'} || '')) ? ($_->{'key'} => ($_->{'name'} || $_->{'key'})) : ()) }
			grep { ref $_ eq 'HASH' } @{ (ref $data->{'pen_participants'} eq 'ARRAY') ? $data->{'pen_participants'} : [] };
		my $rows = eval {
			&subs::db_query(
				'select uuid, body, manager_file, person, app, attachments, timestamp from pen_messages '
				. 'where contact = ? and conversation_uuid = ? '
				. 'order by cast(timestamp as integer) desc, rowid desc limit 24',
				'pen', $conversation_uuid,
			)->hashes;
		} || [];
		my @room_history;
		my @window_uuids;
		my @room_images;
		my $latest_user = '';
		my $pen_file = eval { &subs::manager_file_maker('pen') } || '';
		foreach my $st (reverse @{ $rows || [] }) {
			next if length $skip_uuid && ($st->{'uuid'} // '') eq $skip_uuid;
			push @window_uuids, $st->{'uuid'} if length($st->{'uuid'} || '');
			my $text = &subs::note_decrypter($suds, $st->{'body'});
			next unless defined $text && length $text;
			my $generated = '';
			if ($text =~ /(<img[^>]*chat-generated-img[^>]*>)/i && $1 =~ /alt="([^"]*)"/) {
				$generated = $1;
				$generated =~ s/&quot;/"/g;
				$generated =~ s/&lt;/</g;
				$generated =~ s/&gt;/>/g;
				$generated =~ s/&amp;/&/g;
			}
			$text =~ s/<br\s*\/?>/\n/gi;
			$text =~ s/<[^>]+>//g;
			$text = html_unescape($text);
			$text =~ s/^\s+|\s+$//g;
			# A picture made in the room rides along for a speaker who can
			# see: its attachment src (a legacy row's img alt names it, a
			# new row's attachment name does), else the img src in the body.
			my $gen_src = '';
			my $gen_name = '';
			my $atts = eval { decode_json($st->{'attachments'} || '') };
			if (ref $atts eq 'ARRAY') {
				foreach my $a (@{$atts}) {
					next unless ref $a eq 'HASH';
					my $s = $a->{'src'} || $a->{'thumb'} || '';
					if (length $s) { $gen_src = $s; $gen_name = $a->{'name'} || ''; last; }
				}
			}
			my $raw = eval { &subs::note_decrypter($suds, $st->{'body'}) } || '';
			$gen_src = $1 if !length($gen_src) && $raw =~ /chat-generated-img[^>]*src="([^"]+)"/i;
			push @room_images, $gen_src if length $gen_src;
			$generated = $gen_name if !length($generated) && length $gen_name;
			$text = '[generated image: ' . $generated . ']' if !length($text) && length $generated;
			next unless length $text && $text =~ /[A-Za-z0-9\[\]().!?,]/;
			my $who = (defined $st->{'person'} && !ref $st->{'person'}) ? $st->{'person'} : '';
			my $marked_person = (defined $st->{'app'} && !ref $st->{'app'} && $st->{'app'} eq $PEN_PERSON_ROW_MARK) ? 1 : 0;
			my ($role, $content);
			if (length $who && $who eq ($speaker->{'key'} || '')) {
				($role, $content) = ('assistant', $text);
			}
			elsif ($marked_person) {
				# The explicit marker the writer put on the person's own row.
				# It wins over the uuid's shape, so the fixed 'owner' uuid and
				# any other short person id read as You.
				($role, $content) = ('user', 'You: ' . $text);
				$latest_user = $text;
			}
			elsif (length $who && !$speaker_name{$who} && $who =~ /\A[A-Za-z0-9]{20,}\z/) {
				# A row written before the marker existed: a person uuid (this
				# session's, or someone else's newer row) is the person's own
				# line, the same voice as the older un-attributed "You:" rows.
				# A cast key is never this shape.
				($role, $content) = ('user', 'You: ' . $text);
				$latest_user = $text;
			}
			elsif (length $who) {
				my $name = $speaker_name{$who} || (eval { &subs::guide_character_name($who) }) || $who;
				($role, $content) = ('user', $name . ': ' . $text);
			}
			elsif (length $pen_file && ($st->{'manager_file'} // '') eq $pen_file) {
				# A pre-room solo Pen line: another voice, never this one's.
				($role, $content) = ('user', 'Pen: ' . $text);
			}
			else {
				($role, $content) = ('user', 'You: ' . $text);
				$latest_user = $text;
			}
			if (@room_history && $room_history[-1]->{'role'} eq $role) {
				$room_history[-1]->{'content'} .= ($role eq 'assistant' ? "\n\n" : "\n") . $content;
			}
			else {
				push @room_history, { role => $role, content => $content };
			}
		}
		if (scalar @room_history) {
			$history = \@room_history;
		}
		else {
			$history = [ { role => 'user', content => 'You: ' . (defined $msg ? $msg : '') } ];
			$latest_user = defined $msg ? "$msg" : '';
		}
		# Room memory beyond the window: the shared conversation memory's
		# earlier summary and any recalled older turns (the verbatim window
		# above already carries the recent talk, so RECENT stays empty).
		$memory_question = $latest_user if length $latest_user;
		$memory_block = '';
		{
			my $memory = eval { $_pen_memory_load->($conversation_uuid, $suds) };
			my $query = eval { &subs::memory_recall_query($memory_question) };
			my $recalled = [];
			if (ref $query eq 'HASH' && ($query->{'explicit'} || @{ $query->{'entities'} || [] })) {
				my %exclude = map { ($_ => 1) } @window_uuids;
				$recalled = eval { $_pen_memory_recall->($conversation_uuid, $query, \%exclude, $suds) } || [];
			}
			my $block = eval {
				&subs::memory_prompt_block($memory, [], $recalled, { now => &subs::rightNow(), omit_final_guard => 1 });
			};
			if (defined $block && $block =~ /\S/ && ((ref $memory eq 'HASH' && ref $memory->{'focus'} eq 'HASH' && %{ $memory->{'focus'} }) || scalar @{$recalled} || $block =~ /EARLIER/)) {
				$memory_block = $block;
			}
		}
		# A speaker who can see pictures gets the room's latest made images
		# (at most two) on its newest turn; with no model of its own it
		# follows the house visual assistant, as solo Pen does.
		if ($speaker->{'vision'} && scalar @room_images && scalar @{$history}) {
			my @send = @room_images > 2 ? @room_images[-2 .. -1] : @room_images;
			$history->[-1]->{'images'} = \@send;
			if (!length($speaker->{'model'} || '') && $settings->{'visual_assistant'}) {
				$model = $settings->{'visual_assistant'};
			}
		}
	}

	# The person layer: what Pen already knows about this person across
	# conversations. It is additive to the conversation memory above. The block
	# is always-on but reads a bounded tail of the person's own turns in other
	# threads; the wider archive is read only when the newest line asks to
	# recall something or names an entity. The rows live in the synced
	# pen_messages table, so a phone and a laptop share one person — the archive
	# is the source of truth, never a per-machine copy.
	my $person_block = '';
	if ($person_allowed && (($data->{'type'} // '') ne 'assistant')) {
		my $block = eval {
			$_pen_person_block->($person_uuid, $person_name, {
				conversation => $conversation_uuid,
				conversations => $conversations,
			}, $suds)
		} || '';
		my $query = eval { &subs::memory_recall_query($memory_question) } || {};
		my $recalled = [];
		if (ref $query eq 'HASH' && ($query->{'explicit'} || @{ $query->{'entities'} || [] })) {
			$recalled = eval {
				$_pen_person_recall->($person_uuid, $query, { conversation => $conversation_uuid }, $suds)
			} || [];
		}
		my @parts;
		push @parts, $block if length $block;
		if (ref $recalled eq 'ARRAY' && scalar @{$recalled}) {
			my @lines = &subs::memory_recall_lines($recalled, { now => &subs::rightNow() });
			if (@lines) {
				my $who = length $person_name ? $person_name : 'this person';
				push @parts, 'RECALLED (from your earlier conversations with ' . $who . '):' . "\n" . join("\n", @lines);
			}
		}
		$person_block = join "\n\n", @parts;
		$person_block = substr($person_block, 0, $PEN_PERSON_TOTAL_CAP) if length($person_block) > $PEN_PERSON_TOTAL_CAP;
	}

	my $response_text = '';


	my $ua = Mojo::UserAgent->new;
	# Tell the model, in code, how to ask for media: an explicit JSON action,
	# rather than a magic marker it may or may not emit. Only added when a
	# generation agent is configured.
	# The system message is the conversation's persona plus the memory block:
	# CURRENT FOCUS, the bounded RECENT window, EARLIER and any RECALLED turns.
	# The newest user line is the user message after it, so nothing is sent
	# twice.
	my $system_message = '';
	if ($speaker) {
		# A room turn's system is the speaker's cast voice (the same overlay
		# the Guide speaks in), the room topic and notes, the roster, and
		# the speaker's own notes — then the media instruction narrowed to
		# the kinds this character may make, and only while the room's
		# per-message media budget lasts.
		# The person is anonymous unless the room explicitly opts in to
		# knowing them as the principal; the cast then learns a name and
		# private context only when the room says so.
		my $identity = $room_identity;
		my @parts;
		if (length($speaker->{'character'} || '')) {
			my $block = eval { &subs::the_jawn_block('pen', { character => $speaker->{'character'}, relation => $identity }) };
			push @parts, $block if defined $block && length $block;
		}
		push @parts, 'CHARACTER - you are ' . ($speaker->{'name'} || 'Pen') . '.' unless scalar @parts;
		# A principal room may name the person and hand its cast the person
		# layer; an anonymous room is told nothing about them, and the block
		# above is the only voice it hears.
		push @parts, 'You are speaking with ' . $person_name . '.'
			if $person_allowed && length $person_name;
		push @parts, $person_block if $person_allowed && length $person_block;
		if (ref $conversation eq 'HASH' && defined $conversation->{'chatbot_topic'} && length $conversation->{'chatbot_topic'}) {
			push @parts, 'Room topic: ' . $conversation->{'chatbot_topic'};
		}
		my @others = map { ($_->{'name'} || '') } grep { ref $_ eq 'HASH' && ($_->{'key'} || '') ne ($speaker->{'key'} || '') }
			@{ (ref $data->{'pen_participants'} eq 'ARRAY') ? $data->{'pen_participants'} : [] };
		my $roster = ($identity eq 'principal')
			? 'You are in a group conversation with the person (addressed as You)'
			: 'You are in a group conversation with the person (addressed as You; you do not know their name or private details)';
		$roster .= ' and ' . join(', ', @others) if scalar @others;
		$roster .= '.';
		$roster .= ' Do not ask for or infer their name, contact details, or private records.' if $identity ne 'principal';
		$roster .= ' Speak only as ' . ($speaker->{'name'} || 'Pen') . ', briefly and in character. '
			. 'Address the others by name, and never write another speaker\'s words. '
			. 'The room is a conversation, not a queue: answer the latest line from the person or another speaker when it concerns you. '
			. 'If the latest line concerns someone else, or another speaker has already made your point, reply with exactly the one word: PASS';
		push @parts, $roster;
		my @sense_names = map { $_->{'name'} } grep { ref $_ eq 'HASH' && $_->{'sense'} && length($_->{'name'} || '') }
			@{ (ref $data->{'pen_participants'} eq 'ARRAY') ? $data->{'pen_participants'} : [] };
		if (scalar @sense_names) {
			push @parts, 'Read-only helpers in this room: ' . join(', ', @sense_names)
				. '. Address one by name with a question when you need what it knows; it answers in its own bubble. Never write a helper\'s words.';
		}
		if (ref $conversation eq 'HASH' && defined $conversation->{'chatbot_system_message'} && length $conversation->{'chatbot_system_message'}) {
			push @parts, 'Room notes: ' . $conversation->{'chatbot_system_message'};
		}
		push @parts, $speaker->{'system_message'} if defined $speaker->{'system_message'} && length $speaker->{'system_message'};
		if (length($speaker->{'character'} || '')) {
			my $remembered = eval { &pen_char_memory_block($speaker->{'character'}) };
			push @parts, "What you remember from other rooms:\n" . $remembered if defined $remembered && length $remembered;
		}
		if ($data->{'pen_director_turn'}) {
			push @parts, 'You are directing this room for this step, not speaking in it. Ignore the speaking instruction above: do not write dialogue. Read the latest line and choose exactly one participant it most concerns; prefer someone other than the last speaker, and do not choose a participant who has passed. Reply with only "Invite: @Name", or "Close." if the line concerns nobody or the conversation has reached a natural pause.';
			push @parts, $data->{'pen_director_note'} if defined $data->{'pen_director_note'} && length $data->{'pen_director_note'};
		}
		elsif ($data->{'pen_chair_turn'}) {
			push @parts, 'You are chairing this room. After your contribution, end with exactly one of: '
				. '"Invite: @Name" naming who should speak next, or "Close." if the topic is settled.';
		}
		my $budget = $data->{'pen_media_budget'};
		if (!defined $budget || $budget > 0) {
			if (my $gen_hint = &ai_generation_instruction($settings, &pen_room_media_kinds($settings, $speaker))) {
				push @parts, $gen_hint;
			}
		}
		$system_message = join "\n\n", @parts;
	}
	else {
		# Solo Pen is the person's own assistant. When the speaker is the known
		# principal it carries the house persona on the one-to-one pen_solo
		# register (the room's multi-speaker register would be wrong here),
		# names them, and adds the delivery mirror; an unknown or anonymous
		# speaker gets none of it, exactly as before. The mirror may return ''
		# — a person with no reading just gets the voice.
		my @parts;
		if ($person_allowed) {
			my $block = eval { &subs::the_jawn_block('pen_solo', { relation => 'principal' }) };
			push @parts, $block if defined $block && length $block;
			push @parts, 'You are speaking with ' . $person_name . '.' if length $person_name;
			my $mirror = eval { &subs::the_jawn_mirror({ relation => 'principal', person => $person_uuid }) };
			push @parts, $mirror if defined $mirror && length $mirror;
		}
		my $own = $data->{'system_msg'} || $conversation->{'chatbot_system_message'} || '';
		push @parts, $own if length $own;
		$system_message = join "\n\n", @parts;
		if (my $gen_hint = &ai_generation_instruction($settings)) {
			$system_message .= $gen_hint;
		}
	}
	# The person layer sits before the conversation memory block, so the
	# memory's own rules and final guard stay last.
	if (length $person_block && !$speaker) {
		$system_message = length $system_message ? $system_message . "\n\n" . $person_block : $person_block;
	}
	if (length $memory_block) {
		$system_message = length $system_message ? $system_message . "\n\n" . $memory_block : $memory_block;
	}
	# Solo Pen's short-TTL answer cache. A room turn never enters it (several
	# speakers share the transcript), and neither does an assistant/console call.
	# The key names the conversation, the person, the newest user row (or a
	# digest of its words), the model and the memory stamp, so a new message, a
	# person switch, a model switch or a changed memory cannot be answered by an
	# older reply. The stamp is taken from the memory state before this turn's
	# fold; a store after the fold recomputes it so the repeat sees the state the
	# first answer left behind.
	my $pen_cache_params = {
		conversation => $conversation_uuid,
		person => $person_uuid,
		user => $solo_user_uuid,
		words => $solo_user_text,
		model => $model,
	};
	my $pen_cache_ok = (!$speaker && (($data->{'type'} // '') ne 'assistant')
		&& defined $conversation_uuid && length $conversation_uuid) ? 1 : 0;
	my $pen_cache_key = '';
	if ($pen_cache_ok) {
		$pen_cache_key = &_pen_answer_key({
			%{$pen_cache_params},
			stamp => &_pen_answer_stamp($conversation_uuid),
		});
	}
	if (length $pen_cache_key) {
		my $cached = eval {
			&subs::cache_get({
				app => $PEN_ANSWER_APP,
				context => $PEN_ANSWER_CONTEXT,
				subcontext => &_pen_answer_subcontext($pen_cache_key),
			});
		};
		if (ref $cached eq 'HASH'
			&& defined $cached->{'answer'} && length $cached->{'answer'}
			&& defined $cached->{'expires'}
			&& (0 + $cached->{'expires'}) > &subs::rightNow()) {
			# A hit is a plain solo answer: no model call, no media, no fold. The
			# first turn already folded its memory and wrote its archive row.
			&subs::pen_answer_cache_count('hit');
			return ($cached->{'answer'}, []);
		}
		# The lookup ran and found nothing usable: count the miss, so the audit
		# can read a real hit rate instead of the hits alone.
		&subs::pen_answer_cache_count('miss');
	}
	# Automatic consult (per-room `pen_consult`): a character may ask a
	# read-only sense when it cannot answer from the room. Only a room speaker
	# uses this; solo Pen and the named @Sense turns are unchanged.
	my @consult_senses;
	if ($speaker && ref $conversation eq 'HASH' && $conversation->{'pen_consult'}) {
		my $all_senses = eval { &pen_room_senses($conversation) } || [];
		@consult_senses = grep { ref $_ eq 'HASH' && $_->{'enabled'} && $_->{'available'} } @{$all_senses};
		if (@consult_senses) {
			my @lines = ( 'READ-ONLY SENSES - consult one when you cannot answer from this room:' );
			foreach my $s ( @consult_senses ) {
				my $args = ($s->{'key'} eq 'coding')
					? '{"action":"coding","question":"..."}'
					: '{"action":"' . $s->{'key'} . '","query":"..."}';
				push @lines, '- ' . $args . ' asks the ' . $s->{'name'} . '.';
			}
			push @lines, 'Reply with exactly one such JSON object and nothing else when you need one; otherwise answer normally in your own voice. Never claim you changed anything; the senses only read.';
			my $block = join "\n", @lines;
			$system_message = length $system_message ? $system_message . "\n\n" . $block : $block;
		}
	}

	# The wire is the shared AI layer, so a conversation may name any model the
	# house can reach - a bare Ollama id, @cf/..., @device/model, or
	# provider:model - and the ledger records the call there, not here.
	my $role = ($data->{'images'} && $settings->{'visual_assistant'}) ? 'visual_assistant' : 'chatbot_model';
	my $thinking = &subs::ai_role_thinking_effective($role);
	my $messages = [ { role => 'system', content => $system_message }, @{$history} ];
	my $accumulated_text = '';
	my $streamed = 0;
	# Every delta is the same visible update the old direct-Ollama loop sent:
	# escaped for the mail window, newlines as <br>, appended to the reply. The
	# raw text is kept beside it, because the media action is read from what the
	# model actually wrote, not from its HTML. Reasoning is not shown here, the
	# same as the old loop, which read only message.content.
	my $sink = sub {
		my ($kind, $piece) = @_;
		return unless defined $piece && length $piece;
		return unless $kind eq 'text';
		$streamed = 1;
		my $text = unidecode($piece);
		$accumulated_text .= $text;
		# A buffered room turn shows nothing until it is whole: a PASS must
		# never flash on screen, and a media action never as raw JSON. The
		# caller renders the finished bubble (below, from $accumulated_text).
		return if $data->{'pen_buffered'};
		unless ($data->{'type'} eq 'assistant') {
			# The reply is HTML in the mail window: escape it there too, or a model answer carrying a tag runs it in WebEngine.
			$text = &subs::html_text($text);
			$text =~ s/\n/<br>/gi;
			$response_text .= $text;
			&Websocket::mail_send({
				type => 'writing',
				uuid => $msg_data->{'uuid'} || $data->{'uuid'},
				new_text => $text,
				all_text => $response_text,
				mail_contact => 'pen'
			});
		}
		else {
			$text = &subs::html_text($text);
			$text =~ s/\n/<br>/gi;
			$response_text .= $text;
			&Websocket::send('tab', {
				console => &Websocket::console_command('setHtml', $data->{'uuid'}, $response_text)
			});
		}
		*STDOUT->flush;
	};
	# The helper already tries the conversation's model and then the configured
	# fallback, so an outage costs one answer, not a hand-rolled retry loop.
	# count_unmetered is the contract with the ledger: a provider that reports no
	# usage still records the call (and the app that made it). A room that lets
	# its characters consult a sense runs this up to twice, appending the
	# observation as a user turn; the final text is the speaker's bubble.
	my $consult_used = 0;
	my ($parts, $wire_error);
	while (1) {
		$accumulated_text = '';
		$response_text = '';
		$streamed = 0;
		($parts, $wire_error) = &subs::ai_chat_parts_with_fallback(
			$model,
			$settings->{'chatbot_model_fallback'},
			$messages,
			$thinking,
			$role,
			{ on_delta => $sink, app => 'pen', count_unmetered => 1 }
		);
		if ($wire_error) {
			# Both the conversation's model and its fallback were tried inside the
			# helper; there is no third model to guess at, so the window keeps what it
			# already showed and the caller gets that.
			$log->info('Pen: ' . $model . ' and its fallback failed: ' . $wire_error);
		}
		elsif (!$streamed) {
			# Cloudflare and a peer's Ollama answer whole, and a provider that ignores
			# the stream flag sends one JSON body; the reply is sent once instead.
			my $wire_text = join '', map { $_->{'text'} } grep { ($_->{'type'} || '') eq 'text' } @{$parts || []};
			if (length $wire_text) {
				$accumulated_text = unidecode($wire_text);
				$response_text = &subs::html_text($accumulated_text);
				$response_text =~ s/\n/<br>/gi;
				unless ($data->{'pen_buffered'}) {
					if ($data->{'type'} eq 'assistant') {
						&Websocket::send('tab', {
							console => &Websocket::console_command('setHtml', $data->{'uuid'}, $response_text)
						});
					}
					else {
						&Websocket::mail_send({
							type => 'writing',
							uuid => $msg_data->{'uuid'} || $data->{'uuid'},
							new_text => $response_text,
							all_text => $response_text,
							mail_contact => 'pen'
						});
					}
				}
			}
		}
		last unless @consult_senses && $consult_used < 2;
		my $ask = &pen_extract_consult_action($accumulated_text, \@consult_senses);
		last unless $ask;
		my $answer = &pen_room_sense_answer($ask->{'kind'}, $ask->{'question'}, {
			context => (ref $conversation eq 'HASH' ? ($conversation->{'chatbot_topic'} // '') : ''),
		});
		my $obs = (ref $answer eq 'HASH' ? ($answer->{'text'} // '') : '');
		$obs = 'The sense did not answer.' unless length $obs;
		push @{$messages}, { role => 'assistant', content => $accumulated_text };
		push @{$messages}, {
			role => 'user',
			content => 'OBSERVATION (' . $ask->{'kind'} . "):\n" . substr($obs, 0, 2000)
				. "\n\nNow answer in your own voice. Do not mention this lookup.",
		};
		$consult_used++;
	}
	# A model that keeps asking after the cap gets a plain answer, not JSON.
	if (@consult_senses && $consult_used >= 2 && &pen_extract_consult_action($accumulated_text, \@consult_senses)) {
		$accumulated_text = 'I could not answer that from the senses.';
	}
	my $attachments = [];
	# Read the reply for a media request: the explicit JSON action the system
	# message asks for, or the legacy markers so older conversations still work.
	my ($generating_kind, $extracted_prompt) = &ai_extract_generation_action($accumulated_text);
	# A room speaker keeps its prose: the words are its bubble and the media
	# rides the same bubble, where solo Pen replaces the reply. The prose is
	# whatever precedes the action JSON. A speaker may only generate kinds
	# its roster entry allows, and only while the room's per-message media
	# budget lasts; a disallowed action is stripped, not obeyed.
	my $prose_text = $accumulated_text;
	if ($speaker && $generating_kind) {
		my $json = &ai_first_json_object($accumulated_text);
		if (defined $json) {
			my $at = index($accumulated_text, $json);
			$prose_text = substr($accumulated_text, 0, $at) if $at > 0;
		}
		$prose_text =~ s/\s+$//;
	}
	my $media_allowed = 1;
	if ($speaker) {
		my %allowed = map { $_ => 1 } @{ &pen_room_media_kinds($settings, $speaker) };
		my $budget = $data->{'pen_media_budget'};
		$media_allowed = ($allowed{$generating_kind || ''} && (!defined $budget || $budget > 0)) ? 1 : 0;
	}
	if ($data->{'pen_buffered'} && !length $response_text) {
		$response_text = &subs::html_text($prose_text);
		$response_text =~ s/\n/<br>/gi;
	}
	# The caller files what this returns as the row's body, and the template
	# escapes it when it draws the bubble: the words travel plain, newlines
	# and all. The escaped, <br>-broken copy above is only for the live
	# streaming surfaces (the mail window's .html() and the assistant's
	# setHtml), which still show a made picture as it is made. A picture
	# rides the attachments, so a solo media reply's words are empty and a
	# speaker's are its prose.
	my $plain_return = $speaker ? $prose_text : $accumulated_text;
	if ($generating_kind && $media_allowed) {
		if ($extracted_prompt) {
			# name who is doing the work, before the (slow) generation call, as a
			# visible working note with a spinner (the client shows all_text)
			my $gen_model = ($generating_kind eq 'image') ? ($settings->{'text_to_image_assistant'} || $model)
				: ($generating_kind eq 'audio') ? ($settings->{'text_to_audio_assistant'} || '')
				: ($settings->{'text_to_video_assistant'} || '');
			my $gen_note = '<span class="ai_generating" style="display:inline-flex;align-items:center;gap:7px;opacity:.85;">'
				. '<span style="width:12px;height:12px;border:2px solid currentColor;border-top-color:transparent;border-radius:50%;display:inline-block;animation:ai_generating_spin .8s linear infinite;"></span>'
				. 'Generating ' . $generating_kind . ' with ' . ($gen_model || 'the ' . $generating_kind . ' agent') . "\x{2026}"
				. '<style>@keyframes ai_generating_spin{to{transform:rotate(360deg)}}</style>'
				. '</span>';
			unless ($data->{'pen_buffered'}) {
				if ($data->{'type'} eq 'assistant') {
					&Websocket::send('tab', { console => &Websocket::console_command('setHtml', $data->{'uuid'}, $gen_note) });
				}
				else {
					&Websocket::mail_send({
						type => 'writing',
						uuid => $msg_data->{'uuid'} || $data->{'uuid'},
						all_text => $gen_note,
						mail_contact => 'pen'
					});
				}
			}

	    my ($media_url,$attachment) = &generate_ai_media({
				ua => $ua,
				kind => $generating_kind,
				prompt => $extracted_prompt,
				msg_uuid => $data->{'uuid'},
				settings => $settings,
				model => $gen_model,
				conversation => $conversation,
				mail_contact => $mail_contact,
				unclaimed => ($conversation->{'chatbot_conversation_name'} ? 0 : 1)
			});
	    $attachments = $attachment if $attachment;
	    if ($media_url) {
        my $safe_url = &subs::html_text($media_url);
        # alt carries the generation prompt in the clear of the tag soup, so
        # the next room speaker's transcript can say what was made.
        my $html = ($generating_kind eq 'image')
					? '<img src="' . $safe_url . '" alt="' . &subs::html_text($extracted_prompt) . '" class="chat-generated-img" style="width:100%;"/><br>'
					: '<a href="' . $safe_url . '" class="chat-generated-file">' . &subs::html_text($generating_kind) . '</a><br>';
        if ($speaker) {
			my $prose_html = &subs::html_text($prose_text);
			$prose_html =~ s/\n/<br>/gi;
			$prose_html .= '<br>' if length $prose_html;
			$response_text = $prose_html . $html;
			$accumulated_text = $response_text;
		}
		else {
			$accumulated_text = $html;
			$response_text = $html;
			$plain_return = '';
		}
				unless ($data->{'pen_buffered'}) {
					unless ($data->{'type'} eq 'assistant') {
						&Websocket::mail_send({
							type => 'writing',
							uuid => $msg_data->{'uuid'} || $data->{'uuid'},
							all_text => $accumulated_text,
							mail_contact => 'pen'
						});
					} else {
						&Websocket::send('tab', {
							console => &Websocket::console_command('setHtml', $data->{'uuid'}, $accumulated_text)
						});
					}
				}
	    }
		}
	}
	# Fold the answered turn into the conversation's memory now that the reply is
	# known. An image turn has no conversation and is not folded.
	if (!$speaker && ($data->{'type'} // '') ne 'assistant' && defined $conversation_uuid && length $conversation_uuid) {
		my $answer = length $accumulated_text ? $accumulated_text : $response_text;
		if ($generating_kind && ref $attachments eq 'ARRAY' && scalar @{$attachments}) {
			# a made picture replaced the words with its tag: the memory
			# keeps the words that were in it, unescaped
			$answer =~ s/<[^>]+>//g;
			$answer = html_unescape($answer);
		}
		my $label = (ref $conversation eq 'HASH') ? ($conversation->{'chatbot_conversation_name'} // '') : '';
		$_pen_memory_note->(
			$conversation_uuid,
			$memory_question,
			$answer,
			$data->{'uuid'} || ($msg_data->{'uuid'} // ''),
			$suds,
			$label,
		);
	}
	# Store the solo answer only after the fold, so the stamp names the memory
	# state the next identical turn will read. A media reply, a consulted sense,
	# a room turn or a failed wire is never stored: only a plain answer is safe
	# to answer again without the model.
	if ($pen_cache_ok && length $pen_cache_key && !$wire_error
		&& !$generating_kind && !$consult_used
		&& !(ref $attachments eq 'ARRAY' && scalar @{$attachments})
		&& length $response_text) {
		my $store_key = &_pen_answer_key({
			%{$pen_cache_params},
			stamp => &_pen_answer_stamp($conversation_uuid),
		});
		if (length $store_key) {
			eval {
				&subs::cache_set(
					{
						app => $PEN_ANSWER_APP,
						context => $PEN_ANSWER_CONTEXT,
						subcontext => &_pen_answer_subcontext($store_key),
						warranty => '-2m',
					},
					{
						answer => $plain_return,
						expires => &subs::rightNow() + $PEN_ANSWER_TTL_MS,
					}
				);
			};
		}
	}
	return ($plain_return,$attachments);

}

# Whether a Pen window is actually on one of this machine's screens. A desktop
# tab writes its latest layout onto its live websockets row (the same source
# sound_open_window_apps reads): the window must be shown (not minimized or
# hidden) and on the workspace the tab is showing. The table is local and never
# synced, and a hidden tab stops beating, so a tab behind another window ages
# out. Each machine answers for its own screens; a Pen window on another device
# does not keep this machine's rooms talking.
sub pen_room_visible {
	my $now = eval { &subs::rightNow() } || 0;
	return 0 unless $now > 0;
	my $hostname = eval { &subs::machine_hostname() } || '';
	my $sql = "select windows from websockets where type = 'stayingAlive' "
		. "and cast(server_time as integer) >= ? and windows is not null and windows != ''";
	my @bind = ($now - 60000);
	if (defined $hostname && length $hostname) {
		$sql .= ' and hostname = ?';
		push @bind, $hostname;
	}
	my $rows = eval { &subs::db_query($sql, @bind)->hashes } || [];
	foreach my $row ( @{$rows} ) {
		my $windows = eval { decode_json($row->{'windows'}) };
		next unless ref $windows eq 'HASH';
		foreach my $window ( values %{$windows} ) {
			next unless ref $window eq 'HASH' && ($window->{'type'} || '') eq 'window';
			next unless ($window->{'app'} || '') eq 'pen';
			next unless ($window->{'visible'} || '') eq 'yes';
			next unless !defined $window->{'ws_visible'} || ($window->{'ws_visible'} || '') eq 'yes';
			return 1;
		}
	}
	return 0;
}

# Run one room round (and its chaired follow-on rounds) to completion, one
# speaker at a time: each turn is buffered whole, attributed in the row's
# `person` column, and checked against the Stop stamp and any newer message
# from the person before it is bought. The budget is hard: at most max_turns
# model calls — chair turns included — and at most media_cap generations
# across the whole message. Between rounds the chair may invite the next
# speaker ("Invite: @Name") or close the topic ("Close."). A free-run room
# (`pen_free`) keeps asking the chair after each rotation instead of stopping
# at the room's own caps, up to its Free run cap (`pen_free_turns`, with a
# proportional wall-clock bound); the cap is re-read between turns, so a
# sidebar edit extends or shortens the run in flight. It ends when the chair
# closes, a whole rotation says PASS, the cap or deadline is hit, or the
# person stops it. In Fluid flow (`pen_flow`) a plain message opens with the
# chair's own visible turn; after each following line the chair directs one
# next speaker invisibly (its control row is deleted), so the characters
# answer each other. A single-participant room stays round.
# Folds one shared room-memory note per message and one cross-room note per
# character turn.
# $opts: conversation_uuid, conversation, participants, targets, msg,
# msg_uuid, start_stamp, controller (may be undef), me, max_turns, rounds,
# chair_key, media_cap, free (default: the conversation's `pen_free`), person,
# person_name, person_relation. The person is the session's principal, carried
# to each turn so a room that opted in to knowing them names them and reads the
# person layer; an anonymous room ignores it.
# Returns {turns, media_used, stopped, free, reason}.
sub pen_room_run {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $uuid = (defined $opts->{'conversation_uuid'} && !ref $opts->{'conversation_uuid'}) ? "$opts->{'conversation_uuid'}" : '';
	return { turns => 0, media_used => 0, stopped => 0, free => 0, reason => 'done' } unless length $uuid;
	my $conv = ref $opts->{'conversation'} eq 'HASH' ? $opts->{'conversation'} : {};
	my $free = exists $opts->{'free'} ? ($opts->{'free'} ? 1 : 0)
		: ((defined $conv->{'pen_free'} && !ref $conv->{'pen_free'} && $conv->{'pen_free'} =~ /\A(?:1|on|yes|true)\z/i) ? 1 : 0);
	my $participants = ref $opts->{'participants'} eq 'ARRAY' ? $opts->{'participants'} : [];
	my $fluid = scalar @{$participants} > 1 && (&pen_room_flow($conv) eq 'fluid');
	my $senses = ref $opts->{'senses'} eq 'ARRAY' ? $opts->{'senses'} : [];
	my @active_senses = grep { ref $_ eq 'HASH' && $_->{'enabled'} && $_->{'available'} } @{$senses};
	# The transcript and roster a cast speaker reads name the senses too, so a
	# character knows it may ask them; the senses are not in `participants`, so
	# @all and a plain message still invite the cast only.
	my @roster = ( @{$participants}, map { {
		key => $_->{'key'}, character => '', name => $_->{'name'},
		model => '', system_message => '', media => [], vision => 0,
	} } @active_senses );
	my $controller = $opts->{'controller'};
	my $me = (defined $opts->{'me'} && !ref $opts->{'me'}) ? "$opts->{'me'}" : '';
	my $msg = (defined $opts->{'msg'} && !ref $opts->{'msg'}) ? "$opts->{'msg'}" : '';
	my $msg_uuid = (defined $opts->{'msg_uuid'} && !ref $opts->{'msg_uuid'}) ? "$opts->{'msg_uuid'}" : '';
	my $start_stamp = (defined $opts->{'start_stamp'} && !ref $opts->{'start_stamp'} && "$opts->{'start_stamp'}" =~ /\A\d+\z/) ? $opts->{'start_stamp'} + 0 : 0;
	my $pos_int = sub {
		my ($v, $default) = @_;
		return (defined $v && !ref $v && "$v" =~ /\A\d+\z/ && $v > 0) ? $v + 0 : $default;
	};
	my $budget = $pos_int->($opts->{'max_turns'}, 6);
	# A free run owns the room's Free run cap (a turn count from the closed
	# set), never less than the first burst; the wall clock scales with it.
	# The room's own Speaker cap would end the run after that burst, which is
	# the behaviour free run is meant to pass.
	my $free_turns = &pen_room_free_turns($conv);
	my $free_started = eval { &subs::rightNow() } || 0;
	my $deadline = $free ? ($free_started + $free_turns * $PEN_FREE_MS_PER_TURN) : 0;
	my $spent = 0;
	$budget = $free_turns if $free && $budget < $free_turns;
	my $rounds = $pos_int->($opts->{'rounds'}, 1);
	$rounds = 3 if $rounds > 3;
	my $media_cap = (defined $opts->{'media_cap'} && !ref $opts->{'media_cap'} && "$opts->{'media_cap'}" =~ /\A\d+\z/)
		? $opts->{'media_cap'} + 0 : &pen_room_media_cap($conv);
	my $label = (defined $conv->{'chatbot_topic'} && length $conv->{'chatbot_topic'}) ? "$conv->{'chatbot_topic'}"
		: (defined $conv->{'chatbot_conversation_name'} ? "$conv->{'chatbot_conversation_name'}" : '');

	my $chair_speaker = sub {
		my $key = (defined $opts->{'chair_key'} && !ref $opts->{'chair_key'}) ? "$opts->{'chair_key'}" : '';
		$key = &pen_room_chair_key($conv, $participants) unless length $key;
		foreach my $p (@{$participants}) {
			return $p if ref $p eq 'HASH' && ($p->{'key'} || '') eq $key;
		}
		return $participants->[0] if $key eq '' && scalar @{$participants};
		# A named chair who is not in the roster still chairs, spoken for
		# by a participant built on the fly from the cast.
		my $id = eval { &subs::guide_character_normalize($key) };
		if (defined $id && length $id && $id ne 'jawn') {
			my $name = eval { &subs::guide_character_name($id) } || $id;
			return { key => $id, character => $id, name => $name, model => '', system_message => '', media => [], vision => 0 };
		}
		return (length $key && scalar @{$participants}) ? $participants->[0] : undef;
	};
	my $rotation_from = sub {
		my ($name) = @_;
		return [] unless scalar @{$participants};
		my $start = 0;
		if (defined $name && length $name) {
			my $want = lc $name;
			$want =~ s/^\@//;
			$want =~ s/[\s.,;:]+$//;
			foreach my $i (0 .. $#{$participants}) {
				my $p = $participants->[$i];
				if (lc($p->{'name'} || '') eq $want || lc($p->{'key'} || '') eq $want) { $start = $i; last; }
			}
		}
		return [ @{ $participants }[$start .. $#{$participants}], @{ $participants }[0 .. $start - 1] ];
	};
	# The participant a control line names, longest name first so "@Mr.
	# President" wins over a shorter name it starts with. Used by the
	# director and by the chair's own opening invite.
	my $match_speaker = sub {
		my ($text) = @_;
		return undef unless defined $text && length $text;
		my @long = sort { length($b->{'name'} || $b->{'key'} || '') <=> length($a->{'name'} || $a->{'key'} || '') } @{$participants};
		foreach my $p (@long) {
			my $name = $p->{'name'} || '';
			my $key = $p->{'key'} || '';
			return $p if (length $name && $text =~ /\Q$name\E/i) || (length $key && $text =~ /\Q$key\E/i);
		}
		return undef;
	};

	eval { &subs::pen_setting_set('pen_active_' . $uuid, &subs::rightNow()) };
	my @queue = grep { ref $_ eq 'HASH' } @{ (ref $opts->{'targets'} eq 'ARRAY') ? $opts->{'targets'} : [] };
	my @replies;
	my $media_used = 0;
	my $stopped = 0;
	my $reason = '';
	my $quiet = 0;
	my $round = 0;
	my $chair_pending = 0;
	my $director_pending = 0;
	my $last_speaker = '';
	my @passed;
	# Fluid flow: a plain message is opened by the chair itself (a visible
	# contribution and invite); after each following line the chair directs
	# the next speaker invisibly. The director's control line is deleted, so
	# the room reads as characters answering each other rather than a
	# moderator speaking between them. Both the opening chair turn and every
	# director call are model calls and spend the Free run cap.
	my $queue_director = sub {
		return 0 unless $fluid;
		my $chair = $chair_speaker->();
		return 0 unless ref $chair eq 'HASH';
		push @queue, $chair;
		$director_pending = 1;
		return 1;
	};
	# A plain message in fluid flow starts with the chair opening it; an
	# explicit @Name/@all keeps the speakers the person asked for. A direct
	# caller that does not say whether the line was addressed keeps its targets.
	my $plain_message = exists $opts->{'addressed'} ? ($opts->{'addressed'} ? 0 : 1) : 0;
	if ($fluid && $plain_message) { @queue = (); }
	if ($fluid && !scalar @queue) {
		my $chair = $chair_speaker->();
		if (ref $chair eq 'HASH') { push @queue, $chair; $chair_pending = 1; }
	}
	while (scalar @queue) {
		# The turn a person asked for may start before the next heartbeat has
		# carried the just-opened window to the server; every turn after it is
		# bought only while a Pen window is actually on screen. A closed,
		# minimized or off-workspace Pen therefore ends the run here.
		if ($spent && !&pen_room_visible()) {
			$reason = 'hidden';
			last;
		}
		# Both caps and the flow are per-conversation and are read again here,
		# so a sidebar (or bar) edit lands on the turns still to come.
		my $caps = &pen_room_live_caps($uuid, { free_turns => $free_turns, media_cap => $media_cap, flow => &pen_room_flow($conv) });
		$media_cap = $caps->{'media_cap'};
		if ($free) {
			if ($caps->{'free_turns'} != $free_turns) {
				$free_turns = $caps->{'free_turns'};
				$deadline = $free_started + $free_turns * $PEN_FREE_MS_PER_TURN;
			}
			$budget = $free_turns - $spent;
			if ($budget <= 0) { $reason = 'cap'; last; }
		}
		elsif ($budget <= 0) {
			last;
		}
		# A Flow edit while the room is talking switches the order for the next
		# speaker: Fluid hands the choice to the director, Round-robin resumes
		# the rotation after the last line. A pending sense stays queued.
		my $live_fluid = scalar @{$participants} > 1 && (($caps->{'flow'} // 'round') eq 'fluid');
		if ($live_fluid != $fluid) {
			$fluid = $live_fluid;
			$director_pending = 0;
			$chair_pending = 0;
			my @pending_senses = grep { ref $_ eq 'HASH' && $_->{'sense'} } @queue;
			@queue = @pending_senses;
			if (!scalar @queue) {
				if ($fluid) { $queue_director->(); }
				else {
					my @rot = @{ $rotation_from->($last_speaker) };
					if (length $last_speaker && scalar @rot && lc($rot[0]{'name'} || '') eq lc($last_speaker)) { shift @rot; }
					@queue = @rot;
				}
			}
		}
		# Keep the running stamp fresh so a window opened mid-run still shows
		# the spinner and Stop; a free run can outlive the 3-minute window.
		eval { &subs::pen_setting_set('pen_active_' . $uuid, &subs::rightNow()) } if $free;
		if ($free && $deadline && (eval { &subs::rightNow() } || 0) > $deadline) {
			$reason = 'deadline';
			last;
		}
		my $stop_stamp = eval { &subs::pen_setting_get('pen_stop_' . $uuid) };
		if (defined $stop_stamp && !ref $stop_stamp && "$stop_stamp" =~ /\A\d+\z/ && $stop_stamp > $start_stamp) {
			$stopped = 1;
			$reason = 'stop';
			last;
		}
		my $newer = eval {
			&subs::db_query(
				'select uuid from pen_messages where contact = ? and conversation_uuid = ? and status = ? and cast(timestamp as integer) > ? order by cast(timestamp as integer) desc limit 1',
				'pen', $uuid, 'sent', $start_stamp,
			)->hashes;
		} || [];
		if (scalar @{$newer} && ($newer->[0]->{'uuid'} || '') ne $msg_uuid) {
			$stopped = 1;
			$reason = 'message';
			last;
		}
		my $speaker = shift @queue;
		# A sense reads, answers and posts its own row; it is never a chair,
		# and it must not consume a pending chair turn.
		if ($speaker->{'sense'}) {
			my $question = (defined $speaker->{'sense_question'} && !ref $speaker->{'sense_question'})
				? "$speaker->{'sense_question'}" : $msg;
			my $answer;
			if (defined $speaker->{'available'} && !$speaker->{'available'}) {
				my $why = (defined $speaker->{'why'} && !ref $speaker->{'why'}) ? "$speaker->{'why'}" : '';
				$answer = { ok => 0, text => ($speaker->{'name'} || 'That sense') . ' is unavailable'
					. (length $why ? ': ' . $why : '') . '.' };
			}
			else {
				$answer = &pen_room_sense_answer($speaker->{'sense'}, $question, { context => $label });
			}
			my $text = (ref $answer eq 'HASH') ? ($answer->{'text'} // '') : '';
			$text = 'I could not answer.' unless length $text;
			# filed as plain words, like every Pen row: the template escapes
			# them when it draws the bubble
			my $smesg = {
				uuid => &subs::random_string_creator(25),
				conversation_uuid => $uuid,
				timestamp => &subs::rightNow(),
				server_time => &subs::rightNow(),
				manager_file => &subs::manager_file_maker('pen'),
				person => $speaker->{'key'},
				subject => $speaker->{'name'} || '',
				status => 'public',
				body => $text,
				contact => 'pen',
			};
			eval { &subs::db_query('delete from pen_messages where contact = ? and conversation_uuid is null', 'pen') };
			eval { &subs::db_insert('pen_messages', $smesg) };
			eval {
				&subs::db_update('pen_messages', {
					body => $text,
					status => 'public',
					server_time => &subs::rightNow(),
				}, { uuid => $smesg->{'uuid'} });
			};
			$smesg->{'body'} = $text;
			$smesg->{'decrypted'} = 'yes';
			push @replies, { speaker => $speaker, text => $text };
			$budget--;
			$spent++;
			if (ref $controller) {
				my $envelope = eval {
					$controller->render_to_string(
						template => 'mail/message',
						'm' => $smesg,
						'me' => $me,
					);
				};
				if (defined $envelope && length $envelope) {
					$smesg->{'envelope'} = $envelope;
					$smesg->{'type'} = 'message';
					eval { &Websocket::mail_send($smesg) };
				}
			}
			eval { &subs::db_query('delete from pen_messages where contact = ? and conversation_uuid is null', 'pen') };
			# A pending round still advances once the queue clears.
			if ($fluid) { $queue_director->() unless scalar @queue; }
			elsif (!scalar @queue && ($free || $round + 1 < $rounds)) {
				$round++;
				my $chair = $chair_speaker->();
				if (ref $chair eq 'HASH') {
					push @queue, $chair;
					$chair_pending = 1;
				}
			}
			next;
		}
		my $is_director = $director_pending ? 1 : 0;
		$director_pending = 0;
		my $is_chair = $is_director ? 0 : ($chair_pending ? 1 : 0);
		$chair_pending = 0;
		my $mesg = {
			uuid => &subs::random_string_creator(25),
			conversation_uuid => $uuid,
			timestamp => &subs::rightNow(),
			server_time => &subs::rightNow(),
			manager_file => &subs::manager_file_maker('pen'),
			person => $speaker->{'key'},
			subject => $speaker->{'name'} || '',
			status => 'public',
			contact => 'pen',
		};
		eval { &subs::db_query('delete from pen_messages where contact = ? and conversation_uuid is null', 'pen') };
		eval { &subs::db_insert('pen_messages', $mesg) };
		my $media_room = $media_cap - $media_used;
		$media_room = 0 if $media_room < 0;
		my $director_note = '';
		if ($is_director) {
			my @notes;
			push @notes, 'The latest line was from ' . $last_speaker . '; prefer another speaker.' if length $last_speaker;
			push @notes, 'These participants passed on the latest line and should not be chosen: ' . join(', ', @passed) . '.' if scalar @passed;
			$director_note = join(' ', @notes);
		}
		my $turn = {
			msg => $msg,
			uuid => $mesg->{'uuid'},
			msg_data => $mesg,
			mail_contact => 'pen',
			conversation_uuid => $uuid,
			type => 'chat',
			pen_speaker => $speaker,
			pen_participants => \@roster,
			pen_buffered => 1,
			pen_media_budget => ($is_director ? 0 : $media_room),
			pen_chair_turn => $is_chair,
			pen_director_turn => $is_director,
			pen_director_note => $director_note,
			pen_person => $opts->{'person'},
			pen_person_name => $opts->{'person_name'},
			pen_person_relation => $opts->{'person_relation'},
		};
		my ($response_text, $attachments) = eval { &subs::pen_message($turn) };
		$budget--;
		$spent++;
		$media_used++ if !$is_director && ref $attachments eq 'ARRAY' && scalar @{$attachments};
		my $plain = defined $response_text ? "$response_text" : '';
		$plain =~ s/<br\s*\/?>/ /gi;
		$plain =~ s/^\s+|\s+$//g;
		if ($is_director) {
			# The director's control line is never a bubble: delete its row,
			# then take the one speaker it names (or the next after the last
			# speaker when it gives no usable name).
			eval { &subs::db_query('delete from pen_messages where uuid = ?', $mesg->{'uuid'}) };
			if (!length $plain || lc($plain) eq 'pass' || $plain =~ /\bClose\.?\s*$/i) {
				@queue = ();
				$reason = 'quiet';
				last;
			}
			my $invite = '';
			$invite = $1 if $plain =~ /Invite:\s*\@([^\n\r]+)/i;
			my $pick = $match_speaker->($invite);
			# The director may name a speaker who just passed; slide to the
			# next participant who did not pass rather than ask the same voice
			# again.
			if (ref $pick eq 'HASH' && scalar @passed) {
				my $pick_name = $pick->{'name'} || $pick->{'key'} || '';
				if (grep { lc($_) eq lc($pick_name) } @passed) {
					my @after = @{ $rotation_from->($pick_name) };
					shift @after;
					foreach my $alt (@after) {
						next unless ref $alt eq 'HASH';
						my $alt_name = $alt->{'name'} || $alt->{'key'} || '';
						next if grep { lc($_) eq lc($alt_name) } @passed;
						$pick = $alt;
						last;
					}
				}
			}
			if (!defined $pick || ref $pick ne 'HASH') {
				my @after = @{ $rotation_from->($last_speaker) };
				shift @after;
				$pick = $after[0] || $participants->[0];
			}
			if (ref $pick eq 'HASH') { @queue = ($pick); }
			else { @queue = (); $reason = 'quiet'; }
			next;
		}
		if (!length $plain || lc($plain) eq 'pass') {
			eval { &subs::db_query('delete from pen_messages where uuid = ?', $mesg->{'uuid'}) };
			if ($is_chair) { @queue = (); $reason = 'quiet' unless length $reason; last; }
			# Free run reads a full rotation of PASS as quiet: every speaker had
			# nothing new, so the topic has run out. A real line resets it.
			if ($free || $fluid) {
				$quiet++;
				if ($quiet >= scalar @{$participants}) { @queue = (); $reason = 'quiet'; last; }
			}
			if ($fluid && !$is_chair) {
				my $passed_name = $speaker->{'name'} || $speaker->{'key'} || '';
				push @passed, $passed_name if length $passed_name && !grep { lc($_) eq lc($passed_name) } @passed;
			}
			$queue_director->() if $fluid;
			next;
		}
		eval {
			&subs::db_update('pen_messages', {
				body => $response_text,
				status => 'public',
				server_time => &subs::rightNow(),
				attachments => encode_json $attachments,
			}, { uuid => $mesg->{'uuid'} });
		};
		$mesg->{'body'} = $response_text;
		$mesg->{'decrypted'} = 'yes';
		push @replies, { speaker => $speaker, text => $plain };
		$last_speaker = $speaker->{'name'} || $speaker->{'key'} || '';
		@passed = ();
		# A chair line is administrative (an invite or a ruling), so only a
		# participant's real line clears the quiet streak.
		$quiet = 0 if ($free || $fluid) && !$is_chair;
		# A cast reply may ask a sense by name; queue that one read before the
		# next speaker, inside the same turn budget. A sense's own answer is
		# never scanned, so the loop cannot feed itself.
		my $sense_target;
		my $sense_hit = &pen_room_sense_mentions($plain, \@active_senses);
		if ($sense_hit && $budget > 0) {
			$sense_target = {
				key => $sense_hit->{'key'}, name => $sense_hit->{'name'}, sense => $sense_hit->{'key'},
				character => '', model => '', system_message => '', media => [], vision => 0,
				sense_question => $sense_hit->{'question'},
				available => ($sense_hit->{'available'} ? 1 : 0),
				why => ($sense_hit->{'why'} // ''),
			};
		}
		if (length($speaker->{'character'} || '')) {
			my ($first_line) = split /\s*\n\s*/, $plain;
			eval { &pen_char_memory_note($speaker->{'character'}, $label, $first_line) };
		}
		if (ref $controller) {
			my $envelope = eval {
				$controller->render_to_string(
					template => 'mail/message',
					'm' => $mesg,
					'me' => $me,
				);
			};
			if (defined $envelope && length $envelope) {
				$mesg->{'envelope'} = $envelope;
				$mesg->{'type'} = 'message';
				eval { &Websocket::mail_send($mesg) };
			}
		}
		eval { &subs::db_query('delete from pen_messages where contact = ? and conversation_uuid is null', 'pen') };

		if ($is_chair) {
			if ($plain =~ /\bClose\.?\s*$/i) {
				@queue = ();
				$reason = 'close';
				last;
			}
			my $invite = '';
			$invite = $1 if $plain =~ /Invite:\s*\@([^\n\r]+)/i;
			if ($fluid) {
				# The chair opens with one invited speaker; the invisible
				# director takes over after that line. If the invite names
				# nobody, start after the chair rather than back at the first
				# roster name.
				my $pick = $match_speaker->($invite);
				if (!defined $pick || ref $pick ne 'HASH') {
					my @after = @{ $rotation_from->($speaker->{'name'} || '') };
					shift @after;
					$pick = $after[0] || $participants->[0];
				}
				@queue = ref $pick eq 'HASH' ? ($pick) : ();
			}
			else {
				@queue = @{ $rotation_from->($invite) };
				$round++ if (!scalar @queue);
			}
		}
		elsif ($fluid) {
			# A sense the speaker asked runs before the director, so only ask
			# the director here when nothing else is already queued for it.
			$queue_director->() unless $sense_target || scalar @queue;
		}
		elsif (!scalar @queue && ($free || $round + 1 < $rounds)) {
			$round++;
			my $chair = $chair_speaker->();
			if (ref $chair eq 'HASH') {
				push @queue, $chair;
				$chair_pending = 1;
			}
		}
		# The sense the speaker asked runs next, before the invited chair or
		# the next round; a closed topic (the `last` above) does not run it.
		unshift @queue, $sense_target if $sense_target;
	}
	eval { &subs::pen_setting_set('pen_active_' . $uuid, '') };
	# Tell the window the round is over, so the spinner and Stop clear at the
	# true end rather than on a quiet timer (a free run's turns can be slow).
	if (ref $controller) {
		eval { &Websocket::mail_send({ type => 'pen_room_idle', conversation_uuid => $uuid }) };
	}
	if (scalar @replies) {
		my $answer = join "\n", map { ($_->{'speaker'}->{'name'} || 'Pen') . ': ' . $_->{'text'} } @replies;
		$answer = substr($answer, 0, 2000) if length($answer) > 2000;
		my $suds = eval { &subs::suds_grabber() };
		eval { $_pen_memory_note->($uuid, $msg, $answer, $msg_uuid, $suds, $label) } if defined $suds;
	}
	$reason = 'cap' if $free && !length $reason && $budget <= 0;
	$reason = 'done' unless length $reason;
	return { turns => scalar @replies, media_used => $media_used, stopped => $stopped, free => $free, reason => $reason };
}

# The person a room's `pen_owner` names, or undef. The key is a person app
# (the stable slug `people_index` and the Health person picker share across a
# person's devices) or a people row uuid. Only an active row the relation calls
# the principal resolves: an unknown key, a revoked person or a guest names
# nobody, so the room keeps the house owner rather than speaking as a stranger.
sub pen_room_owner_person {
	my ($key) = @_;
	$key = (defined $key && !ref $key) ? "$key" : '';
	$key =~ s/^\s+|\s+$//g;
	return undef unless length $key;
	my $person = eval { &subs::db_select('people', undef, { uuid => $key, status => 'active' })->hash };
	unless (ref $person eq 'HASH') {
		$person = eval { &subs::db_select('people', undef, { app => $key, status => 'active' })->hash };
	}
	return undef unless ref $person eq 'HASH';
	return undef unless defined $person->{'uuid'} && !ref $person->{'uuid'} && length "$person->{'uuid'}";
	my $relation = eval { &subs::the_jawn_relation_for({ person => $person }) } || '';
	return undef unless $relation eq 'principal';
	return $person;
}

# The people a principal room may run as, for the sidebar's Room owner picker.
# A people row carries only two relation signals, its app and its privilege, so
# the pass reads those and the relation helper is asked once for the privilege
# arm rather than once per row (the house's self app is also read once). The
# house owner's own row is left out: the picker's blank choice is that owner,
# so listing it twice would only be confusing. One entry per person — the
# person app when the row has one, else the row uuid — because the people table
# keeps a copy of a person per device.
sub pen_room_owner_choices {
	my $rows = eval { &subs::db_select('people', undef, { status => 'active' }) };
	my @people = $rows ? @{ $rows->hashes } : ();
	return [] unless scalar @people;
	my $self_app = eval { &subs::voice_funnel_self_app() } || '';
	$self_app = '' unless defined $self_app && !ref $self_app;
	my $citizen_is_principal = (eval { &subs::the_jawn_relation_for({ privilege => 'citizen' }) } || '') eq 'principal';
	my (@out, %seen);
	foreach my $row (@people) {
		next unless ref $row eq 'HASH';
		my $settled = eval { &subs::self_person_for_session($row) };
		$row = $settled if ref $settled eq 'HASH';
		my $uuid = (defined $row->{'uuid'} && !ref $row->{'uuid'}) ? "$row->{'uuid'}" : '';
		next unless length $uuid;
		next if $uuid eq $PEN_OWNER_UUID;
		my $app = (defined $row->{'app'} && !ref $row->{'app'}) ? "$row->{'app'}" : '';
		$app = '' unless $app =~ /\A[a-z0-9_]{1,60}\z/;
		my $privilege = (defined $row->{'privilege'} && !ref $row->{'privilege'}) ? lc "$row->{'privilege'}" : '';
		next unless (length $app && length $self_app && $app eq $self_app)
			|| ($citizen_is_principal && $privilege eq 'citizen');
		my $name = (defined $row->{'name'} && !ref $row->{'name'}) ? "$row->{'name'}" : '';
		$name =~ s/^\s+|\s+$//g;
		my $key = length $app ? $app : $uuid;
		next if $seen{ length $app ? "app\x1f$app" : "name\x1f" . lc($name || $uuid) }++;
		$name = $key unless length $name;
		push @out, { key => $key, uuid => $uuid, app => $app, name => $name };
	}
	return [ sort { lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'key'} cmp $b->{'key'} } @out ];
}

# The person a room run speaks for when no live session carried one. A live
# session's person always wins. With none, only a room that opted in to knowing
# the principal speaks as somebody: the room's own `pen_owner` when it resolves
# to a principal person, else the house owner's person row. An anonymous room,
# or a principal room whose owner row and key both fail to resolve, names
# nobody. The websocket path passes its own `pen_person_identity`, which is the
# same live value, so this fallback is the scheduled room's only source.
sub pen_room_person {
	my ($conversation, $c) = @_;
	if (ref $c && eval { $c->can('session') }) {
		my ($uuid, $name, $relation) = &pen_person_identity($c);
		return ($uuid, $name, $relation) if defined $uuid && length $uuid;
	}
	return ('', '', '') unless ref $conversation eq 'HASH';
	return ('', '', '') unless (($conversation->{'pen_identity'} // '') eq 'principal');
	my $room_owner = $conversation->{'pen_owner'};
	if (defined $room_owner && !ref $room_owner && length $room_owner) {
		my $chosen = eval { &pen_room_owner_person($room_owner) };
		if (ref $chosen eq 'HASH') {
			my $chosen_name = (defined $chosen->{'name'} && !ref $chosen->{'name'}) ? "$chosen->{'name'}" : '';
			$chosen_name =~ s/^\s+|\s+$//g;
			return ("$chosen->{'uuid'}", $chosen_name, 'principal');
		}
	}
	# The house owner's person row is the canonical self now, not the legacy
	# fixed "owner" row: a scheduled principal room speaks as the same person the
	# live session and the People window name.
	my $row = eval { &subs::self_person() };
	return ('', '', '') unless ref $row eq 'HASH';
	return ('', '', '') unless defined $row->{'uuid'} && !ref $row->{'uuid'} && length "$row->{'uuid'}";
	my $name = (defined $row->{'name'} && !ref $row->{'name'}) ? "$row->{'name'}" : '';
	$name =~ s/^\s+|\s+$//g;
	my $relation = eval { &subs::the_jawn_relation_for({ person => $row }) } || '';
	return ('', '', '') unless $relation eq 'principal';
	return ("$row->{'uuid'}", $name, $relation);
}

# The live session person a room bar may name, or undef. Only a person the
# relation calls the principal resolves: an unknown row or a guest names nobody,
# so the bar can never raise a stranger to the principal the cast trusts. The
# label and the page's live data share this one derivation.
sub pen_room_live_person {
	my ($c) = @_;
	return undef unless ref $c && eval { $c->can('session') };
	my ($uuid, $name, $relation) = &pen_person_identity($c);
	return undef unless defined $uuid && !ref $uuid && length $uuid;
	return undef unless defined $relation && !ref $relation && $relation eq 'principal';
	$name = (defined $name && !ref $name) ? "$name" : '';
	$name =~ s/^\s+|\s+$//g;
	return { uuid => "$uuid", name => $name, relation => 'principal' };
}

# The principal a room bar names: the live session's principal when one is
# present (the person the replies actually address), else a principal room's
# `pen_owner` when it resolves, else the house owner's name ("House owner" when
# that row cannot be read). An anonymous room names nobody — the cast is told it
# knows the person only as You, so the bar must not print a name there either.
# The optional second argument is the person `pen_room_live_person` resolved,
# or the session itself; with neither the bar describes the room that is
# scheduled, not the person looking at it, so a caller that wants the old
# scheduled-only label can keep calling with one argument.
sub pen_room_owner_label {
	my ($conversation, $live) = @_;
	return '' unless ref $conversation eq 'HASH';
	return '' unless (($conversation->{'pen_identity'} // '') eq 'principal');
	$live = &pen_room_live_person($live)
		if ref $live && eval { $live->can('session') };
	if (ref $live eq 'HASH'
		&& (($live->{'relation'} // '') eq 'principal')
		&& defined $live->{'uuid'} && !ref $live->{'uuid'} && length "$live->{'uuid'}") {
		my $live_name = (defined $live->{'name'} && !ref $live->{'name'}) ? "$live->{'name'}" : '';
		$live_name =~ s/^\s+|\s+$//g;
		return &subs::format_name($live_name) if length $live_name;
	}
	my $key = (defined $conversation->{'pen_owner'} && !ref $conversation->{'pen_owner'}) ? "$conversation->{'pen_owner'}" : '';
	$key =~ s/^\s+|\s+$//g;
	if (length $key) {
		my $chosen = eval { &pen_room_owner_person($key) };
		if (ref $chosen eq 'HASH') {
			my $chosen_name = (defined $chosen->{'name'} && !ref $chosen->{'name'}) ? "$chosen->{'name'}" : '';
			$chosen_name =~ s/^\s+|\s+$//g;
			return &subs::format_name($chosen_name) if length $chosen_name;
			return &subs::format_name($key);
		}
	}
	my $row = eval { &subs::self_person() };
	if (ref $row eq 'HASH') {
		my $name = (defined $row->{'name'} && !ref $row->{'name'}) ? "$row->{'name'}" : '';
		$name =~ s/^\s+|\s+$//g;
		return &subs::format_name($name) if length $name;
	}
	return &subs::ui('House owner');
}

# Kick one scheduled room: file the topic as the opening line and run a
# round under the same caps and stamps as a written one (a free-run room runs
# its free loop instead of one bounded round). The tick owns the due
# arithmetic; this owns the turn.
sub pen_room_kick {
	my ($uuid) = @_;
	$uuid = (defined $uuid && !ref $uuid) ? "$uuid" : '';
	return 0 unless length $uuid;
	# A scheduled kick is autonomous: it starts only while a Pen window is on
	# screen. The tick asks too, but the guard here keeps any other caller
	# from opening a room into a hidden app.
	return 0 unless &pen_room_visible();
	my $settings = eval { &subs::pen_settings() } || {};
	my $conversations = eval { decode_json($settings->{'chatbot_conversations'} || '{}') } || {};
	my $conv = (ref $conversations eq 'HASH') ? $conversations->{$uuid} : undef;
	return 0 unless ref $conv eq 'HASH';
	my $participants = eval { &pen_room_participants($conv) } || [];
	return 0 unless scalar @{$participants};
	my $senses = eval { &pen_room_senses($conv) } || [];
	my $topic = (defined $conv->{'chatbot_topic'} && length $conv->{'chatbot_topic'}) ? "$conv->{'chatbot_topic'}" : '';
	my $text = length $topic ? 'Discuss: ' . $topic : 'Continue the room discussion.';
	my $suds = eval { &subs::suds_grabber() };
	return 0 unless defined $suds && length "$suds";
	my ($owner_uuid, $owner_name, $owner_relation) = &pen_room_person($conv);
	my $stamp = eval { &subs::rightNow() } || 0;
	my $row_uuid = &subs::random_string_creator(25);
	my $me_file = eval { &subs::manager_file_maker('') } || '';
	my $body = eval { &subs::note_encrypter($suds, $text) };
	return 0 unless defined $body && length $body;
	my %opening = (
		uuid => $row_uuid,
		timestamp => $stamp,
		server_time => $stamp,
		body => $body,
		manager_file => $me_file,
		status => 'sent',
		contact => 'pen',
		conversation_uuid => $uuid,
	);
	if (length $owner_uuid) {
		$opening{'person'} = $owner_uuid;
		$opening{'app'} = $PEN_PERSON_ROW_MARK;
	}
	my $inserted = eval {
		&subs::db_insert('pen_messages', \%opening);
		1;
	};
	return 0 unless $inserted;
	my $schedule = &pen_room_schedule($text, $participants, { max_turns => $conv->{'pen_max_turns'}, senses => $senses });
	my $controller = eval { &subs::c_maker() };
	my $result = &pen_room_run({
		conversation_uuid => $uuid,
		conversation => $conv,
		participants => $participants,
		senses => $senses,
		targets => $schedule->{'targets'},
		addressed => $schedule->{'addressed'},
		msg => $text,
		msg_uuid => $row_uuid,
		start_stamp => $stamp,
		controller => (ref $controller ? $controller : undef),
		me => $me_file,
		max_turns => $conv->{'pen_max_turns'},
		rounds => $conv->{'pen_rounds'},
		chair_key => $conv->{'pen_chair'},
		media_cap => $conv->{'pen_media_max'},
		person => $owner_uuid,
		person_name => $owner_name,
		person_relation => $owner_relation,
	});
	return ($result && $result->{'turns'}) ? $result->{'turns'} + 0 : 0;
}

# The scheduled-room tick (perl/jobs.pl): every room whose schedule is due
# and not already running speaks once, but only while a Pen window is on this
# machine's screen. A due room waits for a later tick instead of stamping its
# last run into the dark. The last-run stamp is set before the kick, so a slow
# round cannot double-fire on the next tick.
sub pen_room_tick {
	my $settings = eval { &subs::pen_settings() } || {};
	my $conversations = eval { decode_json($settings->{'chatbot_conversations'} || '{}') } || {};
	return 0 unless ref $conversations eq 'HASH';
	my $now = eval { &subs::rightNow() } || 0;
	return 0 unless $now > 0;
	my $kicked = 0;
	my $pen_visible;
	foreach my $uuid (sort keys %{$conversations}) {
		my $conv = $conversations->{$uuid};
		next unless ref $conv eq 'HASH';
		my $minutes = &pen_room_schedule_minutes($conv);
		next unless $minutes > 0;
		my $last = eval { &subs::pen_setting_get('pen_room_last_' . $uuid) };
		$last = 0 unless defined $last && !ref $last && "$last" =~ /\A\d+\z/;
		next if $last && ($now - $last) < $minutes * 60000;
		my $active = eval { &subs::pen_setting_get('pen_active_' . $uuid) };
		next if defined $active && !ref $active && "$active" =~ /\A\d+\z/ && ($now - $active) < 180000 && ($now - $active) >= 0;
		$pen_visible = &pen_room_visible() unless defined $pen_visible;
		next unless $pen_visible;
		eval { &subs::pen_setting_set('pen_room_last_' . $uuid, $now) };
		# A free run can hold the floor for its ten-minute ceiling, so the kick
		# goes off this shared slow-loop process; the room starts on the house
		# dispatcher and the other jobs keep their pace.
		$kicked++ if eval {
			&subs::subprocessor(sub { &pen_room_kick($uuid) }, { name => 'Pen Room' });
			1;
		};
	}
	return $kicked;
}

# Pen's picker rows, from the shared catalogue: every chat-capable model from
# every configured provider, peer Ollamas included. The catalogue is grouped by
# provider, and each row keeps that group's label so a picker can draw the
# provider header and list the model under it. The value is the id the wire reads
# back - a bare Ollama name, @cf/..., @device/model, or provider:model - left
# exactly as the catalogue stamped it; the first of a repeated id wins, so a
# model both a provider list and a peer advertises appears once. `name` is the
# full "provider · model" label (a flat select keeps its context), `short` the
# model alone (a grouped one takes the provider from the header).
sub pen_model_choices {
	my ($catalogue) = @_;
	return [] unless ref $catalogue eq 'ARRAY';
	my (@choices, %seen);
	foreach my $group ( @{$catalogue} ) {
		next unless ref $group eq 'HASH' && ref $group->{'models'} eq 'ARRAY';
		my $label = $group->{'label'} || $group->{'id'} || '';
		# Ai2 writes a peer's label with the middle dot as a literal \x{00b7}
		# escape; a picker row shows the character, not the escape.
		$label =~ s/\\x\{00b7\}/\x{00b7}/g;
		foreach my $m ( @{ $group->{'models'} } ) {
			next unless ref $m eq 'HASH';
			my $value = $m->{'value'};
			next unless defined $value && length $value;
			next if $seen{$value}++;
			my $name = $m->{'name'};
			$name = $value unless defined $name && length $name;
			my $full = ($label && $label ne $name) ? $label . " \x{00b7} " . $name : $name;
			push @choices, { model => $value, name => $full, short => $name, group => $label, trial => ($m->{'trial'} ? 1 : 0),
				caps => [ @{ ref $m->{'caps'} eq 'ARRAY' ? $m->{'caps'} : [] } ],
				paid => ($m->{'paid'} ? 1 : 0),
				bucket => ($m->{'bucket'} // '') };
		}
	}
	return \@choices;
}

sub pen_model_list {
	# A provider probe must not hold a worker open: the old client had no bound,
	# so a host that accepted the connection and stalled could miss the prefork
	# heartbeat. A refused connection (no Ollama) still answers at once.
	my $ua = Mojo::UserAgent->new(connect_timeout => 2, inactivity_timeout => 5, request_timeout => 8);
	my $url = 'http://localhost:11434/api/tags';

	# Fetch the list of models from Ollama synchronously. A machine with no Ollama
	# daemon (the server, for one) is a normal state: a refused connection must
	# leave an empty list and a note in the log, never take the Plat page down.
	my $tx = eval { $ua->get($url) };

	my $models_list = [];
	my $res = $tx ? eval { $tx->result } : undef;
	if ($res) {
		if ($res->is_success) {
			# Parse the JSON response safely
			my $data = eval { decode_json($res->body) };
			if (!$@ && $data && ref $data->{'models'} eq 'ARRAY') {
				foreach my $model_info (@{$data->{'models'}}) {
					# Push just the model string identifier (e.g., 'qwen2.5-coder:7b')
					push @{$models_list}, $model_info;
				}
			}
		} else {
			$log->error('Ollama connection failed with status: ' . $res->code);
		}
	} else {
		my $err = $tx ? eval { $tx->error } : undef;
		$log->error('Ollama API request failed: ' . (($err && $err->{'message'}) || $@ || 'no response'));
	}
	$log->info(Dumper $models_list);
	return $models_list;
}

sub cloudflare_model_list {

	# A model-list poll is a background nicety, not a reason for a worker to
	# miss the 200 s prefork heartbeat: bound the connect and the whole request.
	my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 8, request_timeout => 12);
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_token', 'cloudflare_account'] });
  my $cloudflare_account = $settings->{'cloudflare_account'};
  my $cloudflare_token = &subs::note_decrypter(&subs::suds_grabber(), $settings->{'cloudflare_token'}); # or cf_token
	$log->info('doing the cloudflare model list');
	if ($cloudflare_account && $cloudflare_token) {
		$log->info('got the account and token');
		my $url = 'https://api.cloudflare.com/client/v4/accounts/'. $cloudflare_account . '/ai/models/search?page=1&per_page=1000';


		# Fetch the list of Cloudflare models synchronously. The same rule as the
		# Ollama probe: an unreachable API leaves an empty list, not a dead page.
		my $tx = eval { $ua->get($url => {
		    'Authorization' => "Bearer $cloudflare_token",
		    'Content-Type'  => 'application/json'
		}) };

		my $models_list = [];
		$log->info($url);
		my $res = $tx ? eval { $tx->result } : undef;
		if ($res) {
			if ($res->is_success) {
				# Parse the JSON response safely
				my $data = eval { decode_json($res->body) };
				if (!$@ && $data && ref $data->{'result'} eq 'ARRAY') {
					foreach my $model_info (@{$data->{'result'}}) {
						$model_info->{'model'} = $model_info->{'name'};
						foreach my $p ( @{$model_info->{'properties'}} ) {
							if ($p->{'property_id'} eq 'price') {
								$model_info->{'price'} = $p->{'value'}->[0]->{'price'};
							}
						}



						push @{$models_list}, $model_info;
					}
				}
			} else {
				$log->error('Cloudflare connection failed with status: ' . $res->code);
			}
		} else {
			my $err = $tx ? eval { $tx->error } : undef;
			$log->error('Cloudflare API request failed: ' . (($err && $err->{'message'}) || $@ || 'no response'));
		}
		$log->info(Dumper $models_list);
		return $models_list;
	}
	else { return []; }
}

# The Help window's model dropdown is house-wide and normally changes only when
# a provider adds or removes a model. It offers every chat model from every
# provider that can answer here (a key entered, or the models the local Ollama
# reported), grouped by provider. The probe is cached, keyed by the provider
# set, so adding a provider shows at once and an unchanged list opens instantly.
sub help_model_list {
	my $sig = &subs::ai_catalogue_signature();
	my $context = 'help_models_' . $sig;
	my $cached = &subs::cache_get({ app => 'mail', context => $context });
	return $cached if ref $cached eq 'ARRAY';
	my $catalogue = &subs::ai_model_catalogue('chat');
	my @ready = grep {
		my $id = $_->{'id'} || '';
		($id eq 'ollama' || $id =~ /^ollama:/)
			? scalar @{ $_->{'models'} || [] }
			: &subs::ai_provider_ready($id)
	} @{ ref $catalogue eq 'ARRAY' ? $catalogue : [] };
	my $choices = &pen_model_choices(\@ready);
	&subs::cache_set({ app => 'mail', context => $context, warranty => '-10m' }, $choices);
	return $choices;
}

1;
