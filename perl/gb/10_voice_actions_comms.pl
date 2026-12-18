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

push @gb::app_actions_fallback, (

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

	# Marking a folder read is the inbox's own bulk action; the route answers how
	# many letters it changed, so the speech can say whether anything moved.
	{
		app => 'email', do => 'mark_all_read', kind => 'write',
		method => 'post', route => '/manager/mail/email/mark_read',
		params => {
			folder => 'the folder to mark read, inbox unless given',
		},
		required => {},
		confirm => 'I can mark all my mail read. Confirm it and I will.',
		desc => 'mark every letter in a folder read',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $n = 0 + ($d->{'count'} // 0);
			my $folder = ($p->{'folder'} // '') ne '' ? $p->{'folder'} : 'inbox';
			return 'Every letter in ' . $folder . ' was already read.' unless $n;
			return 'I marked ' . $n . ' letter' . ($n == 1 ? '' : 's') . ' read in ' . $folder . '.';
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
	# One number's own route sends its calls straight to voicemail. The controller
	# resolves a person's name to the number the house has for them, so the voice
	# turn can name the person and still say which number it routed.
	{
		app => 'phone', do => 'route_voicemail', kind => 'write',
		method => 'post', route => '/manager/phone/route',
		params => {
			person => 'the person whose calls should go to voicemail, when the house knows their number',
			number => 'the number whose calls should go to voicemail, when no person is named',
			flow => 'voicemail',
		},
		required => { flow => 'the route to save' },
		confirm => 'I can send their calls straight to voicemail. Confirm it and I will.',
		desc => 'send one caller\'s calls straight to voicemail',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not change that caller\'s route: ' . $err . '.' if length $err;
			return 'I could not change that caller\'s route.' unless $d->{'ok'};
			my $who = ($p->{'person'} // '') ne '' ? $p->{'person'}
				: (($d->{'number'} // '') ne '' ? $d->{'number'} : 'that caller');
			my $at = ($p->{'person'} // '') ne '' && ($d->{'number'} // '') ne ''
				? ' at ' . $d->{'number'} : '';
			return 'Calls from ' . $who . $at . ' now go straight to voicemail.';
		},
	},
	# The phone IVR settings, distinct from the receptionist's arm action: this is
	# the saved "screen every call" switch the Phone app's own pane writes.
	{
		app => 'phone', do => 'start_screening', kind => 'write',
		method => 'post', route => '/manager/phone/ivr',
		params => { enabled => '1 to start screening every call, 0 to stop' },
		required => { enabled => 'on or off' },
		confirm => 'I can start screening my calls. Confirm it and I will.',
		desc => 'turn call screening on or off',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $raw = (ref $d->{'ivr'} eq 'HASH' && exists $d->{'ivr'}{'enabled'})
				? $d->{'ivr'}{'enabled'} : ($p->{'enabled'} // '');
			return 'I changed call screening.' unless defined $raw && length $raw;
			return $raw =~ /^(?:yes|1|on)$/i
				? 'I turned on call screening.' : 'I turned off call screening.';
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
		applies => [qw(computer server mobile)],
		method => 'post', route => '/manager/music/transport',
		params => {
			action => 'play, pause, resume, toggle, next, previous, stop, seek_percent, seek_time, seek_delta, chapter_next or chapter_prev; volume or mute on a named machine (required)',
			percent => 'for seek_percent, the position in the current track, 0 to 100',
			delta => 'for seek_delta, seconds to move, positive forward or negative back',
			time => 'for seek_time, the position to jump to, in seconds or minutes:seconds',
			machine => 'the machine whose music to control, in the person\'s words ("the laptop"); leave it out for this machine',
			target => 'the machine whose music to control, by uuid; an alias for machine',
			value => 'for volume, the level 0 to 1; for mute, 1 to mute or 0 to unmute',
		},
		required => { action => 'what the player should do' },
		confirm => 'I can control the music. Confirm it and I will.',
		desc => 'play, pause, skip, stop or seek within the current track, or move to the next or previous chapter',
		verify => {
			by => 'action',
			variants => {
				play => { do => 'now_playing', field => 'playing', equals => 1,
					miss => 'the player did not start' },
				# Resume is its own transport verb (the server's intent names it,
				# not play), so it needs its own proof: the same field, the same
				# expected state, its own miss sentence.
				resume => { do => 'now_playing', field => 'playing', equals => 1,
					miss => 'the player did not resume' },
				pause => { do => 'now_playing', field => 'playing', equals => 0,
					miss => 'the player is still playing' },
				stop => { do => 'now_playing', field => 'playing', equals => 0,
					miss => 'the player is still playing' },
			},
		},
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
				resume => 'Playing',
				stop => 'Stopped',
				seek_percent => 'Seeking within the track',
				seek_delta => 'Seeking within the track',
				seek_time => 'Seeking within the track',
				chapter_next => 'Moving to the next chapter',
				chapter_prev => 'Moving to the previous chapter',
			);
			# A targeted action names the machine it reached. The route returns
			# the machine's own label; the person's words stand in when it cannot.
			my $machine = (ref $d eq 'HASH' && defined $d->{'machine'} && length $d->{'machine'})
				? $d->{'machine'}
				: ($p->{'machine'} // '');
			if (length $machine) {
				$machine =~ s/^\s+|\s+$//g;
				$machine = 'the ' . $machine unless $machine =~ /^(?:the|my|a|an)\b/i;
				my %target_word = (
					play => 'Playing ' . $machine . "'s music",
					resume => 'Playing ' . $machine . "'s music",
					pause => 'Paused ' . $machine . "'s music",
					stop => 'Stopped ' . $machine . "'s music",
					toggle => 'Toggled ' . $machine . "'s music",
					next => 'Skipping to the next track on ' . $machine,
					prev => 'Going back a track on ' . $machine,
					volume => 'Changed the volume on ' . $machine,
					mute => 'Changed the mute on ' . $machine,
					seek_percent => 'Seeking within the track on ' . $machine,
					seek_time => 'Seeking within the track on ' . $machine,
					seek_delta => 'Seeking within the track on ' . $machine,
					chapter_next => 'Moving to the next chapter on ' . $machine,
					chapter_prev => 'Moving to the previous chapter on ' . $machine,
				);
				return ($target_word{$a} || ('Sent that to ' . $machine)) . '.';
			}
			return ($word{$a} || 'Sent that to the player') . '.';
		},
	},

	# ---- Wave 3: the world beyond the house -------------------------------
	# The last missed call is the Phone app's own newest cancelled row; the
	# route re-reads it at dial time, so a call that arrived a moment ago is the
	# one that is returned. A write, because it places a call.
	{
		app => 'phone', do => 'callback_missed', kind => 'write',
		method => 'post', route => '/manager/phone/callback',
		params => {},
		confirm => 'I can call back the last missed call. Confirm it and I will.',
		desc => 'call back the newest missed call',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $who = ($d->{'name'} // '') ne '' ? $d->{'name'}
				: (($d->{'number'} // '') ne '' ? $d->{'number'} : 'the last missed caller');
			return 'Calling ' . $who . ' back.';
		},
	},
	# A branch lookup is the Travel app's slow Overpass call. It is read-only, so
	# it is a GET; the brand and the ground are the only arguments it needs.
	{
		app => 'travel', do => 'branches', kind => 'read',
		method => 'get', route => '/manager/travel/branches',
		params => {
			brand => 'the chain to look for (required)',
			lat => 'the latitude to search around (required)',
			lon => 'the longitude to search around (required)',
			radius => 'the search radius in metres, optional',
		},
		required => { brand => 'a brand', lat => 'a place', lon => 'a place' },
		desc => 'find a chain\'s branches near a place, nearest first',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $b = ref $d->{'branches'} eq 'ARRAY' ? $d->{'branches'} : [];
			return 'I could not reach the branch lookup.' unless @{$b};
			my $name = ref $b->[0] eq 'HASH' ? ($b->[0]->{'name'} // 'the nearest branch') : 'the nearest branch';
			return 'I found ' . scalar(@{$b}) . ' branches. The nearest is ' . $name . '.';
		},
	},
	# A home-plate duty names the app and what it does when the person leaves or
	# arrives. The plate route writes it beside the app's own ground.
	{
		app => 'travel', do => 'leave_duty', kind => 'write',
		method => 'post', route => '/manager/travel/plate',
		params => {
			app => 'the app the duty triggers (required)',
			action => 'start, stop or record (required)',
			placement => 'outside to act on leaving, within to act on arriving',
			latitude => 'the plate\'s latitude',
			longitude => 'the plate\'s longitude',
			radius => 'the plate radius in metres',
		},
		required => { app => 'an app', action => 'what to do' },
		confirm => 'I can set that rule on the home plate. Confirm it and I will.',
		desc => 'set a home-plate duty that runs when the person leaves or arrives',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $p = ref $_[1] eq 'HASH' ? $_[1] : {};
			my $name = ($p->{'app'} // 'it');
			$name =~ s/_/ /g;
			my $where = (($p->{'placement'} // '') eq 'outside') ? 'leave home' : 'arrive home';
			return 'When you ' . $where . ', I will ' . ($p->{'action'} // 'change') . ' ' . $name . '.';
		},
	},
	# Translation is the Guide's own model call. Text is a read; translating a
	# window is a POST batch and so is proposed first.
	{
		app => 'help', do => 'translate_text', kind => 'read',
		method => 'get', route => '/manager/translate/text',
		params => {
			text => 'the words to translate (required)',
			to => 'the language to translate into (required)',
			from => 'the source language, optional',
		},
		required => { text => 'the words', to => 'a language' },
		desc => 'translate words or a phrase into another language',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			return 'I could not translate that.' unless $d->{'ok'};
			my $to = ref $d->{'to'} eq 'HASH' ? ($d->{'to'}->{'native'} // $d->{'to'}->{'name'} // '') : ($d->{'to'} // '');
			return 'Translated into ' . $to . ': ' . ($d->{'translation'} // '') . '.';
		},
	},
	{
		app => 'help', do => 'translate_page', kind => 'write',
		method => 'post', route => '/manager/translate',
		params => {
			to => 'the language to translate the window into (required)',
			strings => 'a JSON list of the visible strings to translate',
		},
		required => { to => 'a language' },
		confirm => 'I can translate this window. Confirm it and I will.',
		desc => 'translate the visible interface into a language on demand',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			return 'I could not translate this window.' unless $d->{'ok'};
			my $to = ref $d->{'to'} eq 'HASH' ? ($d->{'to'}->{'native'} // $d->{'to'}->{'name'} // '') : ($d->{'to'} // '');
			return 'Translated the visible interface into ' . $to . '.';
		},
	},
	# The writes the Guide is holding for a yes, and the Guide thread to resume.
	{
		app => 'help', do => 'pending', kind => 'read',
		method => 'get', route => '/manager/help/pending',
		params => {},
		desc => 'list the writes the Guide is holding for a yes',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $a = ref $d->{'actions'} eq 'ARRAY' ? $d->{'actions'} : [];
			return 'I am not holding anything.' unless @{$a};
			my @l = map { ($_->{'label'} // $_->{'desc'} // 'a change') } grep { ref $_ eq 'HASH' } @{$a};
			my $n = scalar @l;
			return $n == 1 ? 'I am holding one change: ' . $l[0] . '.'
				: 'I am holding ' . $n . ' changes: ' . join('; ', @l) . '.';
		},
	},
	{
		app => 'help', do => 'resume', kind => 'read',
		method => 'get', route => '/manager/agents/resume',
		params => {},
		desc => 'resume the newest Guide conversation',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			return 'There is no conversation to resume.' unless $d->{'ok'};
			my $title = ($d->{'title'} // '') ne '' ? $d->{'title'} : (($d->{'name'} // '') ne '' ? $d->{'name'} : 'your last conversation');
			return 'Picking up where we left off: ' . $title . '.';
		},
	},
	# The Weather app's saved rules, and the Coding agent's own run snapshot.
	{
		app => 'help', do => 'weather_rules', kind => 'read',
		method => 'get', route => '/manager/weather/automations',
		params => {},
		desc => 'list the saved weather rules and automations',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $m = ref $d->{'measure_rules'} eq 'ARRAY' ? scalar @{ $d->{'measure_rules'} } : 0;
			my $r = ref $d->{'rules'} eq 'ARRAY' ? scalar @{ $d->{'rules'} } : 0;
			my $n = $m + $r;
			return 'You have no weather rules.' unless $n;
			return 'You have ' . $n . ' weather rule' . ($n == 1 ? '' : 's') . '.';
		},
	},
	{
		app => 'help', do => 'coding_status', kind => 'read',
		method => 'get', route => '/manager/coding/run',
		params => {
			conversation => 'the conversation name, optional (coding by default)',
		},
		desc => 'read what the coding agent is working on',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $state = $d->{'state'} // 'none';
			return 'The coding agent is not working on anything.' if $state eq 'none';
			my $task = ($d->{'task'} // '') ne '' ? $d->{'task'} : 'a task';
			return 'The coding agent is ' . ($state eq 'active' ? 'working on ' : $state . ' on ') . $task . '.';
		},
	},
	# A saved weather rule names the condition it watches and the app it wakes.
	# The controller matches the spoken name against that condition, so "the rain
	# rule" removes the row without the model knowing its uuid.
	{
		app => 'weather', do => 'remove_rule', kind => 'write',
		method => 'post', route => '/manager/weather/automation',
		params => {
			name => 'the rule to turn off, by its condition, such as rain',
			uuid => 'the rule\'s uuid, when it is known',
			remove => '1 to turn the rule off',
		},
		required => { remove => 'the removal switch' },
		confirm => 'I can turn that weather rule off. Confirm it and I will.',
		desc => 'turn off a saved weather automation rule',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not turn off that rule: ' . $err . '.' if length $err;
			my $removed = ref $d->{'removed'} eq 'HASH' ? $d->{'removed'} : {};
			my $match = ($removed->{'match'} // '') ne '' ? $removed->{'match'}
				: (($p->{'name'} // '') ne '' ? $p->{'name'} : 'that rule');
			my $app = ($removed->{'app_label'} // '') ne '' ? ' to ' . $removed->{'app_label'} : '';
			my $label = $match =~ /^(?:the|my|our|this|that)\b/i ? $match : 'the ' . $match . ' rule';
			return 'I turned off ' . $label . $app . '.';
		},
	},
	# Stopping the coding agent is the run's own cancel; it stops after the step
	# it is on and rolls nothing back, which the confirmation says.
	{
		app => 'agents', do => 'stop_coding', kind => 'write',
		method => 'post', route => '/manager/coding/cancel',
		params => { conversation => 'the coding conversation, coding unless given' },
		required => {},
		confirm => 'I can stop the coding agent after its current step. Confirm it and I will.',
		desc => 'stop the coding agent after its current step',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			return 'The coding agent is stopping after this step.' if $d->{'ok'};
			my $err = ($d->{'error'} // '') ne '' ? $d->{'error'} : 'there is no run to stop';
			return 'I could not stop the coding agent: ' . $err . '.';
		},
	},
	# Pen writes on request; the poem lands in the conversation and is spoken.
	{
		app => 'pen', do => 'ask', kind => 'write',
		method => 'post', route => '/manager/pen/ask',
		params => {
			prompt => 'what to ask Pen (required)',
		},
		required => { prompt => 'what to ask Pen' },
		confirm => 'I can ask Pen that. Confirm it and I will.',
		desc => 'ask Pen to write, explain or make something',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			return 'Pen did not answer.' unless $d->{'ok'};
			my $answer = $d->{'answer'} // '';
			$answer =~ s/\s+/ /g;
			$answer =~ s/^\s+|\s+$//g;
			my $long = length($answer) > 400;
			$answer = substr($answer, 0, 400);
			return 'Pen says: ' . $answer . ($long ? '...' : '');
		},
	},
	# The incoming-text rule: a named person's texts are read aloud as they land.
	{
		app => 'chat', do => 'read_aloud_rule', kind => 'write',
		method => 'post', route => '/manager/sms/read_aloud',
		params => {
			person => 'the person whose texts should be read aloud (required)',
			on => 'on to set the rule, off to clear it',
		},
		required => { person => 'a person' },
		confirm => 'I can read their texts out loud when they arrive. Confirm it and I will.',
		desc => 'read a named person\'s incoming texts aloud',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $p = ref $_[1] eq 'HASH' ? $_[1] : {};
			return 'I will not read texts aloud.' if (($d->{'on'} // 1) + 0) == 0;
			my $who = ($d->{'name'} // '') ne '' ? $d->{'name'} : (($p->{'person'} // '') ne '' ? $p->{'person'} : 'them');
			return 'I will read ' . $who . '\'s texts out loud when they arrive.';
		},
	},
	# The Help window's own learning surface: the readings and abilities the
	# Guide has written for itself, the rule suggestions it has learned, and the
	# two switches that accept, dismiss, forget or cancel one. Reads are direct;
	# every write is proposed first.
	{
		app => 'help', do => 'readings', kind => 'read',
		method => 'get', route => '/manager/help/readings',
		params => {},
		required => {},
		desc => 'list the page readings the Guide has learned',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			return 'I could not read what I have learned' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			my $r = ref $d->{'readings'} eq 'ARRAY' ? $d->{'readings'} : [];
			my @n = map { my $n = ($_->{'name'} // $_->{'desc'} // 'a reading'); $n =~ s/_/ /g; $n }
				grep { ref $_ eq 'HASH' } @{$r};
			return 'I have not learned any readings.' unless @n;
			my $total = scalar @n;
			my $show = join(', ', @n[0 .. ($#n > 2 ? 2 : $#n)]);
			return 'I have ' . $total . ' learned reading' . ($total == 1 ? '' : 's') . ': '
				. $show . ($total > 3 ? ', and more' : '') . '.';
		},
	},
	{
		app => 'help', do => 'abilities', kind => 'read',
		method => 'get', route => '/manager/help/abilities',
		params => {},
		required => {},
		desc => 'list the learned abilities the Guide can run',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			return 'I could not read the learned abilities' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			my $a = ref $d->{'abilities'} eq 'ARRAY' ? $d->{'abilities'} : [];
			my @n = map {
				my $n = ($_->{'name'} // $_->{'desc'} // 'an ability');
				$n =~ s/_/ /g;
				my $kind = ($_->{'kind'} // '') =~ /\S/ ? ' (' . $_->{'kind'} . ')' : '';
				$n . $kind;
			} grep { ref $_ eq 'HASH' } @{$a};
			return 'I have no learned abilities.' unless @n;
			my $total = scalar @n;
			my $show = join(', ', @n[0 .. ($#n > 2 ? 2 : $#n)]);
			return 'I have ' . $total . ' learned abilit' . ($total == 1 ? 'y' : 'ies') . ': '
				. $show . ($total > 3 ? ', and more' : '') . '.';
		},
	},
	{
		app => 'help', do => 'lessons', kind => 'read',
		method => 'get', route => '/manager/help/lessons',
		params => {
			topic => 'the topic to focus the lessons on, optional',
			keywords => 'words to find related lessons, optional',
		},
		required => {},
		desc => 'read the lessons and rule suggestions the Guide has learned',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			return 'I could not read the lessons' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			my $text = defined $d->{'lessons'} ? "" . $d->{'lessons'} : '';
			$text =~ s/\s+/ /g;
			$text =~ s/^\s+|\s+$//g;
			if (length $text) {
				$text = substr($text, 0, 240) . '...' if length($text) > 240;
				return $text =~ /[.!?]$/ ? $text : $text . '.';
			}
			my $c = ref $d->{'candidates'} eq 'ARRAY' ? scalar @{ $d->{'candidates'} } : 0;
			return 'I have no lessons yet.' unless $c;
			return 'I have ' . $c . ' rule suggestion' . ($c == 1 ? '' : 's') . ' for you.';
		},
	},
	{
		app => 'help', do => 'lesson_accept', kind => 'write',
		method => 'post', route => '/manager/help/lesson/accept',
		params => {
			match => 'the words that should call up the rule (required)',
			rule => 'the rule in one short sentence (required)',
			app => 'the app the rule belongs to, optional',
			when => 'when the rule should apply, optional',
		},
		required => { match => 'the words', rule => 'the rule' },
		confirm => 'I can keep that rule. Confirm it and I will.',
		desc => 'keep a suggested rule so the Guide uses it',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			return 'I could not keep that rule' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			my $text = $d->{'text'} // '';
			$text =~ s/\s+/ /g;
			$text =~ s/^\s+|\s+$//g;
			return $text =~ /[.!?]$/ ? $text : $text . '.' if length $text;
			my $rule = $d->{'rule'} // '';
			$rule =~ s/\s+/ /g;
			$rule =~ s/^\s+|\s+$//g;
			return 'I will use that rule' . (length $rule ? ': ' . $rule : '') . '.';
		},
	},
	{
		app => 'help', do => 'lesson_dismiss', kind => 'write',
		method => 'post', route => '/manager/help/lesson/dismiss',
		params => {
			signature => 'the suggestion\'s signature, optional',
			match => 'the words that call up the suggestion, optional',
		},
		required => {},
		confirm => 'I can stop suggesting that rule. Confirm it and I will.',
		desc => 'stop offering a suggested rule',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			return 'I could not dismiss that suggestion' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			return 'I will stop suggesting that rule.';
		},
	},
	{
		app => 'help', do => 'forget', kind => 'write',
		method => 'post', route => '/manager/agent_tools/disable',
		params => {
			uuid => 'the ability\'s id (required)',
		},
		required => { uuid => 'the ability id' },
		confirm => 'I can forget that learned ability. Confirm it and I will.',
		desc => 'forget a learned ability',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			$err = $err eq 'not_found' ? 'I could not find that ability' : $err;
			return 'I could not forget that ability' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			return 'I forgot that learned ability.';
		},
	},
	{
		app => 'help', do => 'pending_cancel', kind => 'write',
		method => 'post', route => '/manager/help/pending/cancel',
		params => {
			id => 'the held change\'s id, optional',
		},
		required => {},
		confirm => 'I can cancel that held change. Confirm it and I will.',
		desc => 'cancel a change the Guide is holding for a yes',
		speech => sub {
			my $d = ref $_[0] eq 'HASH' ? $_[0] : {};
			my $err = ($d->{'error'} // '') =~ /\S/ ? $d->{'error'} : '';
			return 'I could not cancel that held change' . ($err ? ': ' . $err : '') . '.'
				unless $d->{'ok'};
			return 'I cancelled that held change.';
		},
	},

);

1;
