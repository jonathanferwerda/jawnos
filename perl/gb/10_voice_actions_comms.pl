package gb;
use strict;
use warnings;

# Communications actions voice was missing - mail, chat/sms, the phone and the
# Music transport. Same shape as perl/gb/03_engines_and_tools.pl: an app whose
# help topic names it, a "do" the model may pick, a real route that answers
# JSON, the exact parameters that route reads, and a speech sub that reads only
# that JSON. A write carries a confirm, because the bridge proposes it before
# anything runs.
#
# Every route below returns JSON today. The phone and SMS routes take a bare
# number or a person's name (the controller resolves a known contact); the Music
# transport route lives in lib/JawnOS/Routes/voice_music_extra.pm, listed in
# JawnOS::Routes' @NAMES.

# The house's clock reading for speech: the same "YYYY-MM-DD at h:mm am" shape
# the spoken email uses, so a call and a letter are named the same way.
sub _phone_call_when {
	my ($ms) = @_;
	return '' unless defined $ms && "$ms" =~ /^\d+$/ && $ms > 0;
	my @lt = localtime(int($ms / 1000));
	return sprintf('%d-%02d-%02d at %d:%02d %s',
		$lt[5] + 1900, $lt[4] + 1, $lt[3],
		($lt[2] % 12) || 12, $lt[1], $lt[2] >= 12 ? 'pm' : 'am');
}

push @gb::app_actions, (

	# ---- Email ------------------------------------------------------------
	{
		app => 'email', do => 'send', kind => 'write',
		method => 'post', route => '/manager/mail/email/send',
		params => {
			from => 'the sending account\'s uuid from the mailbox email settings; defaults to the first active account',
			to => 'the recipient\'s email address (required)',
			subject => 'the subject line (required)',
			body => 'the letter itself (required)',
			cc => 'carbon-copy addresses, optional',
			bcc => 'blind carbon-copy addresses, optional',
			attachments => 'a JSON list of attachments, optional',
			magic_vars => 'the compose context for spoken text, optional',
			in_reply_to_uuid => 'the uuid of the letter this answers, optional',
			uuid => 'the draft uuid when sending a saved draft, optional',
			timestamp => 'the letter\'s time, optional',
			sender => 'the sending device, optional',
		},
		required => {
			to => 'the recipient',
			subject => 'the subject',
			body => 'the letter',
		},
		confirm => 'I can send that letter. Confirm it and I will.',
		desc => 'send an email letter now',
		speech => sub {
			my $raw = $_[0];
			my $r = ref $raw eq 'HASH' ? ($raw->{'result'} // '') : (defined $raw && !ref $raw ? "$raw" : '');
			return 'The letter was sent.' if $r eq 'success';
			return 'I could not send the letter' . ($r ne '' ? ': ' . $r . '.' : '.');
		},
	},
	{
		app => 'email', do => 'search', kind => 'read',
		method => 'get', route => '/manager/mail/email/search',
		params => {
			q => 'the words to look for in the subject, body, sender and copies (required)',
			folder => 'one folder to search instead of everything, optional',
		},
		required => { q => 'what to search for' },
		desc => 'find letters by their words',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $n = 0 + ($d->{'count'} // 0);
			my $q = ($p->{'q'} // '') ne '' ? $p->{'q'} : '';
			return 'I found ' . $n . ' matching letter' . ($n == 1 ? '' : 's') . '.'
				if $n;
			return 'No letters match' . ($q ne '' ? ' "' . $q . '"' : ' that') . '.';
		},
	},
	{
		app => 'email', do => 'read', kind => 'read',
		method => 'get', route => '/manager/mail/email/read_text',
		params => {
			which => 'latest for the newest letter in the folder, optional (latest by default)',
			uuid => 'one letter\'s uuid, when it is known, optional',
			search => 'words to find in the subject, body, sender or copies, optional',
			folder => 'the folder to read from, optional (inbox by default)',
		},
		desc => 'read the newest email, or one found by its words',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			return 'I could not read an email.' unless keys %{$d};
			my $result = $d->{'result'} // '';
			return 'I could not find that letter.' if $result eq 'none';
			if (($d->{'sealed'} // 0) || $result eq 'sealed') {
				return 'I found that letter, but its body is sealed and I cannot read it without the key.';
			}
			my $subject = ($d->{'subject'} // '') ne '' ? $d->{'subject'} : 'no subject';
			my $from = ($d->{'from'} // '') ne '' ? $d->{'from'} : 'someone';
			my $when = '';
			if (my $ms = ($d->{'when'} // 0)) {
				my @lt = localtime(int($ms / 1000));
				$when = sprintf('%d-%02d-%02d at %d:%02d %s',
					$lt[5] + 1900, $lt[4] + 1, $lt[3],
					($lt[2] % 12) || 12, $lt[1], $lt[2] >= 12 ? 'pm' : 'am');
			}
			my $lead = ((($p->{'uuid'} // '') ne '') || (($p->{'search'} // '') ne ''))
				? 'That email' : 'Your latest email';
			my $said = $lead . ' is from ' . $from . ', subject "' . $subject . '"';
			$said .= ', sent ' . $when if length $when;
			$said .= '.';
			my $body = $d->{'body'} // '';
			$body =~ s/\s+/ /g;
			$body =~ s/^\s+|\s+$//g;
			my $long = length($body) > 200;
			if ($long) {
				my $next = substr($body, 200, 1);
				$body = substr($body, 0, 200);
				if ($next =~ /\S/) {
					$body =~ s/\S+$//;
					$body =~ s/\s+$//;
				}
			}
			$said .= ' It says: ' . $body . ($long ? '...' : '') if length $body;
			return $said;
		},
	},

	# ---- Chat / SMS -------------------------------------------------------
	# The SMS road belongs to the Chat app's help topic (app => 'chat').
	{
		app => 'chat', do => 'send_text', kind => 'write',
		method => 'post', route => '/manager/sms/message',
		params => {
			digits => 'the phone number to text; leave it out when the person is named in "person"',
			person => 'the person to text, when the house knows their number',
			message => 'the words to send (required)',
		},
		required => { message => 'the words' },
		confirm => 'I can send that text. Confirm it and I will.',
		desc => 'send a text message (SMS) to a phone',
		speech => sub {
			my ($d, $p) = @_;
			$p = {} unless ref $p eq 'HASH';
			my $via = ref $d ? '' : (defined $d ? "$d" : '');
			my $who = ($p->{'person'} // '') ne ''
				? $p->{'person'}
				: (($p->{'digits'} // '') ne '' ? $p->{'digits'} : 'that number');
			return 'I could not send the text.' if $via eq 'none';
			return 'I sent a text to ' . $who . '.';
		},
	},

	# ---- Phone ------------------------------------------------------------
	# The route dials a bare number or a person's name the controller resolves.
	{
		app => 'phone', do => 'dial', kind => 'write',
		method => 'post', route => '/manager/phone/dial',
		params => {
			number => 'the phone number to call, digits, # and * only; leave it out when the person is named in "person"',
			person => 'the person to call, when the house knows their number',
		},
		required => {},
		confirm => 'I can place that call. Confirm it and I will.',
		desc => 'place a phone call to a number',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $p = ref $_[1] eq 'HASH' ? $_[1] : {};
			my $num = ($d->{'number'} // '') ne '' ? $d->{'number'} : 'that number';
			my $who = ($p->{'person'} // '') ne '' ? $p->{'person'} : $num;
			return 'Calling ' . $who . '.';
		},
	},
	# Recent is the same list the Phone app's pane shows; missed keeps only the
	# calls nobody answered, which the app files as a cancelled appointment.
	{
		app => 'phone', do => 'recent', kind => 'read',
		method => 'get', route => '/manager/phone/recent',
		params => {
			missed => 'yes to keep only the calls nobody answered, optional',
		},
		desc => 'read the latest calls, or the ones nobody answered',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $missed = (($d->{'missed'} // 0) || ($p->{'missed'} // 0)) ? 1 : 0;
			my $calls = ref $d->{'calls'} eq 'ARRAY' ? $d->{'calls'} : [];
			my $n = scalar @{$calls};
			return $missed ? 'You have no missed calls.' : 'There are no recent calls.' unless $n;
			my $last = $n > 3 ? 2 : $n - 1;
			my @said;
			foreach my $call ( @{$calls}[0 .. $last] ) {
				next unless ref $call eq 'HASH';
				my $who = ($call->{'name'} // '') ne '' ? $call->{'name'}
					: (($call->{'number'} // '') ne '' ? $call->{'number'} : 'someone');
				my $when = &_phone_call_when($call->{'when'});
				push @said, length $when ? $who . ' at ' . $when : $who;
			}
			return $missed ? 'You have no missed calls.' : 'There are no recent calls.' unless @said;
			if ($missed) {
				my $lead = $n == 1 ? 'You have one missed call' : 'You have ' . $n . ' missed calls';
				return $lead . '. The latest was from ' . $said[0] . '.';
			}
			return 'Your latest call was from ' . $said[0] . '.' if $n == 1;
			return 'Your latest calls were from ' . join(', ', @said) . '.';
		},
	},
	# A voicemail is the recording the reception kept, filed on the call's own
	# appointment with the Chat note that holds the words. Nothing filed answers
	# none rather than inventing a message.
	{
		app => 'phone', do => 'voicemail', kind => 'read',
		method => 'get', route => '/manager/phone/voicemail',
		params => {},
		desc => 'read the latest voicemail and its transcript',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			return 'There is no voicemail.'
				if (($d->{'result'} // '') eq 'none' || (0 + ($d->{'count'} // 0)) < 1);
			my $who = ($d->{'name'} // '') ne '' ? $d->{'name'}
				: (($d->{'number'} // '') ne '' ? $d->{'number'} : 'someone');
			my $when = &_phone_call_when($d->{'when'});
			my $said = 'The latest voicemail is from ' . $who;
			$said .= ', left ' . $when if length $when;
			$said .= '.';
			my $text = $d->{'transcript'} // '';
			$text =~ s/\s+/ /g;
			$text =~ s/^\s+|\s+$//g;
			if (length $text) {
				my $long = length($text) > 300;
				$text = substr($text, 0, 300);
				if ($long) {
					$text =~ s/\S+$//;
					$text =~ s/\s+$//;
				}
				$said .= ' It says: ' . $text . ($long ? '...' : '');
			}
			elsif ($d->{'sealed'}) {
				$said .= ' Its transcript is sealed and I cannot read it.';
			}
			return $said;
		},
	},

	# ---- Music transport --------------------------------------------------
	# The player's transport lives in the browser (musicTransportLocal); the
	# new route speaks that console command over the websocket.
	{
		app => 'music', do => 'transport', kind => 'write',
		method => 'post', route => '/manager/music/transport',
		params => {
			action => 'play, pause, next, previous or stop (required)',
		},
		required => { action => 'what the player should do' },
		confirm => 'I can control the music. Confirm it and I will.',
		desc => 'play, pause, skip or stop the music player',
		speech => sub {
			my ($d, $p) = @_;
			$p = {} unless ref $p eq 'HASH';
			my $a = (ref $d eq 'HASH' && ($d->{'action'} // '') ne '')
				? $d->{'action'}
				: (($p->{'action'} // '') ne '' ? $p->{'action'} : 'play');
			my %word = (
				play => 'Playing',
				pause => 'Paused',
				next => 'Skipping to the next track',
				prev => 'Going back a track',
				stop => 'Stopped',
			);
			return ($word{$a} || 'Sent that to the player') . '.';
		},
	},
);

1;
