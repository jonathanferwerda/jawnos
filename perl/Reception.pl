#!/usr/bin/perl

# Reception: keep the SCO gateway armed from the phone's own IVR settings.
#
# The phone decides whether a call rings (JawnPhoneBridge.ivrFlowFor); this
# worker makes sure that when the phone answers for the receptionist, there is
# a plan waiting on the other end of the Bluetooth link. It runs only on the
# machine that has the helper built, so a house with no gateway simply never
# starts it.
#
# Arming is cheap after the first call: JawnOS::Sco::Render caches each prompt
# as raw 8 kHz PCM by words and voice, so a re-arm is a file read and a spawn.
# The gateway is left alone while a call is up, and one that has finished a
# call is re-armed for the next.
use strict;
use warnings;
use lib './lib';
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use JawnOS::Log;
use File::Slurp qw(read_file);

require './perl/subroutines.pl';
require JawnOS::Sco::Client;
require JawnOS::Sco::Render;
require JawnOS::Sco::Reconnect;

my $config = -e &subs::config_path() ? eval { decode_json(read_file(&subs::config_path())) } : {};
my $log = JawnOS::Log->new(path => &subs::home(($config && $config->{'logfile'}) || '~/manager.log'));
my $raw_machines = eval { &subs::phone_ivr_grab('ivr_machines') } || '';
my $ivr_list = length $raw_machines ? eval { decode_json($raw_machines) } : undef;
my $has_list = ref $ivr_list eq 'ARRAY' ? 1 : 0;
my $self_sig = eval { &subs::signatorial_designer() } || '';
my $ivr_machine = eval { &subs::phone_ivr_grab('ivr_machine') } || '';
my $sco_named = eval { &subs::setting_grabber({ app => 'misc', setting => 'sco_gateway', device => 'all', benign => 1 }) } || '';
my ($in_list, $first_key) = (0, '');
if ($has_list) {
	foreach my $entry ( @{$ivr_list} ) {
		next unless ref $entry eq 'HASH' && $entry->{'enabled'};
		my $key = $entry->{'key'} || '';
		$key = $self_sig if $key eq 'local' && length $self_sig;
		$first_key = $key unless length $first_key;
		$in_list = 1 if length $self_sig && $key eq $self_sig;
	}
}
# Is this machine one of the gateways the house ranked? The list is the truth;
# an absent list keeps the older ivr_machine/sco_gateway arrangement, and an
# explicit empty list means no machine is a candidate.
my $is_candidate;
if (length $sco_named) { $is_candidate = 1; }
elsif ($has_list) { $is_candidate = $in_list; }
elsif (length $ivr_machine) { $is_candidate = (length $self_sig && $ivr_machine eq $self_sig) ? 1 : 0; }
else { $is_candidate = ((eval { &subs::device_setter() } || 'computer') ne 'controller') ? 1 : 0; }
# Only the first enabled candidate keeps the phone's link warm, and only while
# the phone's reception is on. With several candidates the phone owns the link at
# call time (gatewayProblem), and three machines asking the same phone to connect
# would tug it against itself.
my $prewarm;
if (length $sco_named) { $prewarm = 1; }
elsif ($has_list) { $prewarm = (length $self_sig && length $first_key && $first_key eq $self_sig) ? 1 : 0; }
else { $prewarm = $is_candidate; }
# A chosen gateway on the network is the older sco_gateway arrangement; the
# ranked list arms the gateway on this machine, its own socket.
my $client = length($sco_named)
	? JawnOS::Sco::Client->new()
	: JawnOS::Sco::Client->new(path => &subs::home('~/.president/sco.sock'));
my $helper = './perl/sco/sco_helper';
my $armed_at = 0;
my $armed_from = '';
# the phone's link, and the last thing that was said about it
my $reconnect;
my $reconnect_said = '';
$log->info('reception: this machine is not a gateway candidate; not arming')
	unless $is_candidate;
# The phone's own Bluetooth link is what carries the call. A phone that walked
# out of range comes back without it, and nothing on a quiet table retries the
# dropped ACL: the next call then has no Hands-Free audio at all. While the
# gateway waits for a call, ask the phone to connect again - but only the first
# candidate does, so a ranked list does not turn into a tug of war.
sub keep_bluetooth_ready {
	return '' unless $prewarm;
	unless ($reconnect) {
		my $peer = eval { &subs::misc_setting('sco_peer') } || '';
		return '' unless $peer;
		$reconnect = JawnOS::Sco::Reconnect->new(peer => $peer);
	}
	my $verdict = $reconnect->tick();
	return $verdict if !length $verdict || $verdict eq 'too soon';
	# one line per change: a phone that is still away is asked on a backoff and
	# must not fill the log every half minute
	if ($verdict ne $reconnect_said) {
		$reconnect_said = $verdict;
		$log->info('reception: bluetooth ' . $verdict . ' (' . $reconnect->peer . ')')
			if $verdict eq 'reconnected' || $verdict eq 'unreachable';
	}
	return $verdict;
}

# Keep the names a screened call left, where the house can find them after the
# call is over: the gateway's own recordings directory is pruned, and the index
# beside it is what the pane and a later filing read.
sub keep_new_recordings {
	my $status = $client->call({ cmd => 'status' });
	return unless $status && $status->{'ok'};
	my ($newest) = @{ $status->{'recordings'} || [] };
	&keep_recording($newest) if $newest && $newest->{'file'} && -s $newest->{'file'};
	# A message is filed onto the appointment the phone writes for the call, and
	# the phone logs the call a little after the gateway finishes recording. So
	# every pass also picks up a message that is already in the kept index.
	&file_pending_voicemails();
	return 1;
}

sub keep_recording {
	my ($newest) = @_;
	my $dir = &subs::home('~/.president/sco/kept');
	mkdir $dir unless -d $dir;
	my $id = $newest->{'call_id'} || 'call';
	$id =~ s/[^A-Za-z0-9_-]//g;
	return unless length $id;
	my $kind = ($newest->{'kind'} || 'name') eq 'voicemail' ? 'voicemail' : 'name';
	my $kept = "$dir/" . ($kind eq 'voicemail' ? 'message-' : '') . "$id.wav";
	my $index = "$dir/index.jsonl";
	return if -e $kept;
	my $copy = eval {
		open(my $in, '<', $newest->{'file'}) or die "open: $!";
		open(my $out, '>', $kept) or die "open: $!";
		binmode $in;
		binmode $out;
		local $/;
		print {$out} <$in>;
		close $out;
		close $in;
		1;
	};
	return unless $copy;
	# the name in words: base and the CLI, not the warm server's tiny model - tiny
	# reads a narrowband name as "Listen strong." where base reads "This is John."
	my $name = '';
	my $heard = '';
	my $person = '';
	my $bytes = '';
	if (open(my $rf, '<', $kept)) {
		local $/;
		$bytes = <$rf> // '';
		close $rf;
	}
	if (length $bytes && $kind eq 'name') {
		$heard = eval { &subs::whisper_name_transcribe($bytes, 'auto') } || '';
		$heard =~ s/^\s+|\s+$//g;
		$name = &subs::name_from_transcript($heard);
		# the words are matched against the people the house knows: an 8 kHz
		# link turns a surname into something close, a first name usually holds
		$person = eval { &subs::person_name_match(length $name ? $name : $heard) } || '';
	}
	# A kept name is the caller's own voice: when the words matched a living
	# person, its acoustic half is the `call` prosody source. A voicemail, an
	# unknown caller, or a clip with no words is not the caller's name.
	if ($kind eq 'name' && length $person) {
		eval {
			&subs::health_call_prosody($bytes, {
				ts => ($newest->{'at'} ? $newest->{'at'} * 1000 : &subs::rightNow()),
				person => $person,
			});
		};
	}
	# A voicemail is the same caller's voice, but its words are a message, not a
	# name: it is never transcribed or matched. The call's kept name already
	# named the caller, so the message is attributed to that person. A call whose
	# name named no one leaves no row, and the prosody writer drops a person who
	# is not living.
	if ($kind eq 'voicemail' && length $bytes) {
		$person = &subs::health_call_person_from_index($index, $id);
		if (length $person) {
			eval {
				&subs::health_call_prosody($bytes, {
					ts => ($newest->{'at'} ? $newest->{'at'} * 1000 : &subs::rightNow()),
					person => $person,
				});
			};
		}
	}
	if (open(my $fh, '>>', $index)) {
		print {$fh} encode_json({
			call_id => $id,
			kind => $kind,
			at => $newest->{'at'} || time,
			ms => $newest->{'ms'} || 0,
			peer => $newest->{'peer'} || '',
			file => $kept,
			name => $name,
			# the house's own person, when the words match one of them
			person => $person,
			# the words as heard: a surname over an 8 kHz link is often only
			# close, and the raw line is what a person checks the clip against
			heard => $heard,
		}) . "\n";
		close $fh;
	}
	$log->info("reception: kept $kept" . (length $name ? " - \"$name\"" : '')
		. (length $person ? " ($person)" : '')
		. (length $heard && $heard ne $name ? " (heard \"$heard\")" : ''));
	# a hundred names is plenty; older ones go
	my @kept = sort { (stat($a))[9] <=> (stat($b))[9] } glob("$dir/*.wav");
	if (@kept > 100) {
		unlink $_ for @kept[ 0 .. @kept - 101 ];
	}
	return 1;
}

# File a kept message onto the call's appointment, the way a capture is filed:
# one entry appended to the appointment's `file` column, the tree sealed, and
# the note's uuid written back so the pane can open the words beside the clip.
# The appointment is found by its moment - the phone writes the row after the
# call ends, and its account is the caller's number.
sub file_kept_voicemail {
	my ($e) = @_;
	my $at = $e->{'at'} || 0;
	my $file = $e->{'file'} || '';
	return unless $at && length $file && -f $file;
	# `at` is the moment the recording finished, so it is the call's end for
	# the note the phone writes when it logs the call.
	my $ended_ms = $at * 1000;
	# A gateway call is one at a time, so the phone appointment that started
	# before this recording and had not stopped before it is the call.
	my $rows = &subs::db_query(
		'select uuid, app, account, timestamp, stop_timestamp, server_time, file from appointments where subtype=? and server_time >= ? order by server_time desc limit 80',
		'phone', ($at - 3600) * 1000,
	)->hashes || [];
	my ($pick, $best);
	foreach my $row ( @{$rows} ) {
		my $started = &subs::phone_call_epoch($row->{'timestamp'});
		next unless $started && $started <= $at + 5;
		next if $at - $started > 3600;
		my $stopped = &subs::phone_call_epoch($row->{'stop_timestamp'});
		next if $stopped && $stopped + 5 < $at;
		if (!defined $best || $started > $best) { $best = $started; $pick = $row; }
	}
	return unless $pick;
	my $app = $pick->{'app'} || 'phone';
	my $note_uuid = eval { &subs::voicemail_note_uuid($pick->{'account'} || '', $ended_ms) } || '';
	# The transcript is written by the same request that writes the appointment;
	# if the row is only a moment old the note may still be on its way, and the
	# next pass (three seconds) catches it.
	if (!length $note_uuid
		&& ($pick->{'server_time'} || 0) > &subs::rightNow() - 60000) {
		return;
	}
	my $entry = &subs::voicemail_file($file, app => $app, note_uuid => $note_uuid, timestamp => $at);
	return unless $entry;
	my $appt = &subs::db_select('appointments', undef, { uuid => $pick->{'uuid'} })->hashes->[0];
	return unless $appt;
	my $files = eval { decode_json($appt->{'file'}) } || [];
	$files = [$files] if ref $files eq 'HASH';
	push @{$files}, $entry;
	&subs::db_update('appointments', {
		encryption_standard => undef,
		file => encode_json($files),
		server_time => &subs::rightNow(),
	}, { uuid => $pick->{'uuid'} });
	eval { &subs::file_encrypter({ app => $app }) };
	my %mark = (
		appt_uuid => $pick->{'uuid'},
		filed_file => $entry->{'f'},
		filed_at => &subs::rightNow(),
	);
	$mark{'note_uuid'} = $note_uuid if length $note_uuid;
	$log->info('reception: filed voicemail ' . $file . (length $note_uuid ? " (note $note_uuid)" : ''));
	return \%mark;
}

# The kept index outlives this process, so a message kept while the phone had
# not logged its call yet is filed here, by whoever asks next. A line carries
# `appt_uuid` once it is filed; the rewrite is atomic so a half-written index
# cannot lose the messages beside it.
sub file_pending_voicemails {
	my $index = &subs::home('~/.president/sco/kept/index.jsonl');
	return unless -s $index;
	my @lines;
	my $changed = 0;
	if (open(my $in, '<', $index)) {
		while (my $line = <$in>) {
			my $e = eval { decode_json($line) };
			my $touched = 0;
			if (ref $e eq 'HASH' && ($e->{'kind'} || '') eq 'voicemail'
				&& !$e->{'appt_uuid'} && length($e->{'file'} || '') && -f $e->{'file'}) {
				my $mark = &file_kept_voicemail($e);
				if ($mark) {
					$e->{$_} = $mark->{$_} for keys %{$mark};
					$touched = 1;
					$changed = 1;
				}
			}
			push @lines, $touched ? encode_json($e) . "\n" : $line;
		}
		close $in;
	}
	return unless $changed;
	my $tmp = $index . '.tmp';
	if (open(my $out, '>', $tmp)) {
		print {$out} @lines;
		close $out;
		rename $tmp, $index or unlink $tmp;
	}
}

sub tick {
	return unless $is_candidate;
	&keep_new_recordings();
	my $status = $client->call({ cmd => 'status' });
	my $state = ($status && $status->{'ok'}) ? ($status->{'state'} || 'idle') : '';
	# `done` is a plan finished on a line that may still be up: the gateway puts
	# that call down itself when the line goes quiet, and only then is there a
	# gateway to arm again. Arming into a dying line spoke a second plan into it.
	return if $state eq 'in_call' || $state eq 'done';
	# the same settings the Phone app saves, defaults included. Silence is the
	# king of the phone: the reception is armed even when the person turned it
	# off, and a call that names no flow lands on the receptionist.
	my $settings = &subs::phone_ivr_broadcast_settings();
	if (eval { &subs::silence_active() }) {
		$settings->{'enabled'} = 'yes';
		$settings->{'flows'}->{'unknown'} = 'ivr'
			if ref $settings->{'flows'} eq 'HASH';
	}
	if (($settings->{'enabled'} || 'no') ne 'yes') {
		$client->call({ cmd => 'cancel' }) if $state && $state ne 'idle';
		return;
	}
	# a machine without the helper has no admission to give
	return unless -x $helper;
	# Keep the phone's link warm only while the reception will use it. A disabled
	# reception arms nothing, so prewarming its Bluetooth link only makes the
	# phone connect, reset the profile and post a desktop notification for no
	# call.
	&keep_bluetooth_ready();
	# Every flow the house saved, so the phone can name the caller's own flow
	# when it answers; the gateway runs that one and keeps the rest ready.
	my $defs = $settings->{'flow_defs'} || {};
	my %flows;
	foreach my $key ( sort keys %{$defs} ) {
		my $def = $defs->{$key};
		next unless ref $def eq 'HASH';
		my %flow = map { $_ => (defined $def->{$_} ? $def->{$_} : '') }
			qw(name voice greeting prompt voicemail voicemail_greeting thanks hold after voicemail_seconds);
		$flow{'steps'} = $def->{'steps'} if ref $def->{'steps'} eq 'ARRAY' && @{ $def->{'steps'} };
		$flows{$key} = \%flow;
	}
	# A caller nobody named follows the unknown bucket. Ring and Reject are not
	# flows at all: the phone never sends the call here, and '' keeps that so.
	my $unknown = $settings->{'flows'}->{'unknown'} || 'receptionist';
	$unknown = 'receptionist' if $unknown eq 'ivr';
	$unknown = '' if $unknown =~ /^(?:ring|reject)$/;
	$unknown = '' unless $flows{$unknown};
	# every flow, its words and the default are what the gateway was armed with:
	# changing any of them re-arms the same way changing a prompt does
	my $from = encode_json({ flows => \%flows, default => $unknown });
	# A pipe gateway waits in `waiting` (the phone has not called yet) and an
	# adapter gateway listens in `armed`; both are ready. Re-arming tears the
	# watcher down, so a ready gateway is left alone while its prompts stand.
	# (Only `armed` was checked, so pipe mode was re-armed every six seconds.)
	return if ($state eq 'armed' || $state eq 'waiting')
		&& $from eq $armed_from
		&& time - $armed_at < 300;
	# The gateway renders every flow's words itself (it is the machine with the
	# voice), so a path rendered here would only be one more thing to keep.
	my $armed = $client->call({
		cmd => 'arm',
		flows => \%flows,
		default_flow => $unknown,
		# the helper keeps the clip open until it hears a name and then a pause
		record => { ms => 20000, silence_ms => 2000, min_ms => 400 },
	});
	$armed_at = time;
	if ($armed && $armed->{'ok'}) {
		$armed_from = $from;
		$log->info('reception: armed for the next call');
	}
	else {
		$log->info('reception: could not arm - ' . (($armed && $armed->{'error'}) || 'no answer'));
	}
}

$SIG{'TERM'} = sub { Mojo::IOLoop->stop };
$SIG{'INT'} = sub { Mojo::IOLoop->stop };
Mojo::IOLoop->timer(1 => \&tick);
# often enough that a call placed just after the last one still finds a gateway
Mojo::IOLoop->recurring(3 => \&tick);
$log->info('reception started');
Mojo::IOLoop->start;
$log->info('reception stopped');
