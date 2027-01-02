#!/usr/bin/perl
# The JawnOS side of the junderground client.
#
# The browser never holds the house key: every request to a junderground is
# signed here, with the crest key the house already keeps for its crest, over
# the junderground request message:
#
#   METHOD \n PATH?QUERY \n sha256hex(body) \n timestamp \n nonce
#
# The client only needs the switch URL and the house handle; everything else -
# registration, dialling, tokens, presence, grading - is derived from the crest
# and the house's own people/blacklist settings.
package Manager;
use strict;
use warnings;
use JSON::PP ();
use MIME::Base64;
use Digest::SHA qw(sha256_hex);
use Crypt::PK::Ed25519;
use Mojo::UserAgent;
use URI::Escape qw(uri_escape);

our $jg_json = JSON::PP->new->canonical(1);

sub jg_setting {
	my ($key, $value) = @_;
	my $device = &subs::device_setter();
	if (defined $value) {
		&subs::setting_setter({ app => 'junderground', setting => $key, device => $device, value => $value });
	}
	return &subs::setting_grabber({ app => 'junderground', setting => $key, device => $device }) || '';
}

sub jg_url {
	my $u = &jg_setting('url');
	$u =~ s{/+$}{};
	return $u;
}

sub jg_slug {
	my ($v) = @_;
	$v = lc($v // '');
	$v =~ s/[^a-z0-9._-]+/_/g;
	$v =~ s/^_+|_+$//g;
	return substr($v, 0, 63);
}

sub jg_handle {
	my ($crest) = @_;
	my $h = &jg_slug(&jg_setting('handle'));
	return $h if length $h;
	$crest ||= &subs::crest_record_read();
	$h = &jg_slug($crest->{'name'} || '');
	return $h if length $h;
	return 'house_' . substr(sha256_hex($crest->{'pubkey'} || 'x'), 0, 8);
}

sub jg_b64url {
	my ($bytes) = @_;
	my $b = encode_base64($bytes // '', '');
	$b =~ tr{+/}{-_};
	$b =~ s/=+$//;
	return $b;
}

sub jg_nonce {
	my $raw = '';
	if (open my $fh, '<', '/dev/urandom') {
		binmode $fh;
		read($fh, $raw, 12);
		close $fh;
	}
	$raw = pack('N3', time, $$, int(rand(1_000_000))) unless length $raw;
	return &jg_b64url($raw);
}

sub jg_ua {
	my $ua = Mojo::UserAgent->new(timeout => 10, max_redirects => 0);
	$ua->insecure(1) if (&jg_setting('insecure') || '') eq 'yes';
	return $ua;
}

sub jg_key {
	my ($c) = @_;
	# Sessions carry only suds_id; the suds itself is resolved server-side.
	# A crest key is either the raw 32-byte Ed25519 key (an old crest) or the
	# hybrid CK2/CK3 blob the crest now mints; both sign here.
	my $key = &subs::crest_key_read(&subs::session_suds($c));
	return (defined $key && &subs::crest_key_ok($key)) ? $key : undef;
}

# The switch names a failure (bad_signature, ...) only in its answer, so without
# a line here the code vanishes and the caller can only say "denied". One line
# per distinct failure per process: jg_remote_pending polls every 6s and the
# deployed switch 404s it, so repeats are suppressed until a restart - which is
# exactly the fresh first line a transient needs. The body, the pass, the grant
# and the key are never logged.
our %jg_failure_logged;
# One line per distinct signing problem per process (same reason as the poll
# suppression above): a broken openssl provider should be diagnosable once.
our %jg_warned;

sub jg_log_failure {
	my ($method, $path, $http, $error, $ts, $nonce) = @_;
	my $code = ref $error eq 'HASH' ? ($error->{'code'} // '') : ($error // '');
	$code = 'http ' . $http unless length $code;
	my $key = join(' ', $method, $path, $http, $code);
	return if $jg_failure_logged{$key}++;
	my $line = "switch call failed: $method $path http=$http error=$code";
	$line .= " ts=$ts nonce=$nonce" if defined $ts && defined $nonce;
	eval { &subs::log_writer($line); 1 };
	return;
}

sub jg_call {
	my ($c, $method, $path, $body, $auth) = @_;
	my $base = &jg_url();
	return { error => 'no junderground url' } unless length $base;

	my ($ts, $nonce);
	my %headers = ('content-type' => 'application/json');
	if ($auth) {
		my $priv = &jg_key($c);
		return { error => 'house key locked' } unless $priv;
		my $crest = &subs::crest_record_read();
		my $handle = &jg_handle($crest);
		return { error => 'no house handle' } unless length $handle;

		$ts = time;
		$nonce = &jg_nonce();
		my $msg = join("\n", $method, $path, sha256_hex($body // ''), $ts, $nonce);
		my $ed = &subs::crest_private_ed($priv);
		my $key = Crypt::PK::Ed25519->new;
		$key->import_key_raw($ed, 'private');
		$headers{'x-jg-handle'} = $handle;
		$headers{'x-jg-timestamp'} = $ts;
		$headers{'x-jg-nonce'} = $nonce;
		$headers{'x-jg-signature'} = encode_base64($key->sign_message($msg), '');
		# A hybrid crest key (CK2/CK3) also signs the ML-DSA half of the same
		# message; the switch verifies it against the house record's
		# pubkey_mldsa when offered. A bare Ed25519 crest sends no such header.
		my $mldsa = &subs::crest_private_mldsa($priv);
		if (defined $mldsa && length $mldsa) {
			my $md_sig = &subs::crest_mldsa_sign($mldsa, $msg);
			if (defined $md_sig && length $md_sig) {
				$headers{'x-jg-signature-mldsa'} = encode_base64($md_sig, '');
			}
			else {
				# A hybrid crest whose ML-DSA half will not sign (a broken openssl
				# provider or an unreadable PEM) would send only the Ed25519 header and
				# the switch answers bad_signature, which reads like a key mismatch.
				# Warn once per process so the cause is visible without a log flood
				# from jg_remote_pending's 6 s poll.
				unless ($jg_warned{'mldsa-sign'}++) {
					warn "junderground: crest_mldsa_sign failed for the hybrid crest key; sending no x-jg-signature-mldsa header\n";
				}
			}
		}
	}

	my $ua = &jg_ua();
	# Mojo::UserAgent->request is not in every Mojolicious the house ships (the
	# Debian package has build_tx/start only), and this switch client is its only
	# caller. Build the transaction explicitly so an old install and a new one
	# behave the same.
	my $tx = $ua->start($ua->build_tx($method => $base . $path, \%headers, ($body // '')));

	my $res = $tx->res;
	# A connection that never completed carries no response: the switch did not
	# answer, which is an error for the caller, not a crash here.
	return { error => 'the switch did not answer', http => 0 } unless $res;
	my $http = $res->code;
	my $decoded = eval { JSON::PP::decode_json($res->body) } || {};
	$decoded->{'http'} = $http;
	if ($http >= 400 && !$decoded->{'error'}) {
		$decoded->{'error'} = 'http ' . $http;
	}
	&jg_log_failure($method, $path, $http, $decoded->{'error'}, $ts, $nonce)
		if $http >= 400 || $decoded->{'error'};
	return $decoded;
}

sub jg_register {
	my ($c) = @_;
	my $priv = &jg_key($c) or return { error => 'house key locked' };
	my $crest = &subs::crest_record_read();
	my $pub = $crest->{'pubkey'} || '';
	return { error => 'this house has no crest yet' } unless length $pub;
	my $handle = &jg_handle($crest);

	# Continue the chain when the switch already has this house's head.
	my $head = &jg_call($c, 'GET', '/v1/houses/' . $handle, '', 0);
	my ($seq, $prev) = (1, undef);
	if (ref $head->{'record'} eq 'HASH' && ($head->{'record'}{'pubkey'} || '') eq $pub) {
		$seq = ($head->{'record'}{'seq'} || 0) + 1;
		$prev = $head->{'record'}{'sig'};
	}

	my $record = {
		format => 'junderground-house',
		version => 1,
		kind => 'register',
		handle => $handle,
		name => $crest->{'name'} || $handle,
		pubkey => $pub,
		seq => $seq,
		issued => time,
		routes => {},
		crest => {
			uuid => $crest->{'uuid'} || '',
			name => $crest->{'name'} || $handle,
			pubkey => $pub,
		},
	};
	$record->{'prev'} = $prev if defined $prev && length $prev;

	my $signed = &subs::crest_sign_record($record, $priv) or return { error => 'could not sign the house record' };
	return &jg_call($c, 'POST', '/v1/houses', $jg_json->encode($signed), 0);
}

sub jg_dial_query {
	my ($c, $picks) = @_;
	my @qs;
	foreach my $kind (sort keys %{$picks || {}}) {
		my $value = $picks->{$kind};
		next unless defined $value && length $value;
		utf8::encode($value) if utf8::is_utf8($value);
		push @qs, uri_escape($kind) . '=' . uri_escape($value);
	}
	my $path = '/v1/dial' . (@qs ? '?' . join('&', @qs) : '');
	return &jg_call($c, 'GET', $path, '', 0);
}

# The switch's identity for a room is a slug, and its *name* is in the
# administrator's language. A value the switch does not know comes back in
# `unknown`, so it is translated here (through the Guide's engine, cached) and
# the dial is repeated once: two houses dialling Munich in two languages then
# arrive at the same room. With no model configured the first answer stands.
sub jg_dial {
	my ($c, $picks) = @_;
	my $first = &jg_dial_query($c, $picks);
	return $first if $first->{'error'};
	return $first unless ref $first->{'unknown'} eq 'HASH' && %{ $first->{'unknown'} };

	my $target = $first->{'language'} || '';
	my $house = &subs::language();
	return $first unless length $target && $target ne $house;

	my @values = grep { defined $_ && length $_ } values %{ $first->{'unknown'} };
	return $first unless @values;

	my $engine = &subs::translate_engine({ to => $target, strings => \@values });
	return $first unless $engine->{'ok'} && ref $engine->{'translations'} eq 'HASH';

	my %next = %{ $picks || {} };
	my $changed = 0;
	foreach my $kind (keys %{ $first->{'unknown'} }) {
		my $value = $first->{'unknown'}{$kind};
		next unless defined $value && length $value;
		my $translated = $engine->{'translations'}{$value};
		next unless defined $translated && length $translated && $translated ne $value;
		$next{$kind} = $translated;
		$changed = 1;
	}
	return $first unless $changed;

	my $second = &jg_dial_query($c, \%next);
	return $second->{'error'} ? $first : $second;
}

sub jg_house {
	my ($c, $handle) = @_;
	my $h = &jg_slug($handle);
	return { error => 'no house' } unless length $h;
	return &jg_call($c, 'GET', '/v1/houses/' . $h, '', 0);
}

sub jg_room {
	my ($c, $handle, $room) = @_;
	my $h = &jg_slug($handle);
	my $r = &jg_slug($room);
	return { error => 'no room' } unless length $h && length $r;

	my %out;
	$out{'room'} = &jg_call($c, 'GET', "/v1/rooms/$h/$r", '', 0);
	$out{'rentals'} = &jg_call($c, 'GET', "/v1/rooms/$h/$r/rentals", '', 0);
	$out{'door'} = &jg_call($c, 'GET', "/v1/rooms/$h/$r/door", '', 0);
	$out{'presence'} = &jg_call($c, 'GET', "/v1/rooms/$h/$r/presence", '', 0);
	$out{'grade'} = &jg_grade($out{'presence'}{'roster'} || []);
	return \%out;
}

# A room slug is stricter than a house handle: the switch's room shape is
# ^[a-z0-9][a-z0-9._-]{0,62}$, so an underscore is not a room character even
# though jg_slug makes them.
sub jg_room_slug {
	my ($v) = @_;
	$v = lc($v // '');
	$v =~ s/[^a-z0-9._-]+/-/g;
	$v =~ s/^[^a-z0-9]+//;
	$v =~ s/-+$//;
	return substr($v, 0, 63);
}

# Register a room on the switch. A room record is signed by the house crest key,
# exactly like the house record; seq starts at 1 because a room is created under
# a fresh slug (an interview names the ticket), so there is no chain to continue
# from a public read. The room is not advertised and is invite-only: the pass is
# the only door.
sub jg_room_register {
	my ($c, $handle, $room, %opt) = @_;
	my $h = &jg_slug($handle);
	my $r = &jg_room_slug($room);
	return { error => 'no room' } unless length $h && length $r;
	my $priv = &jg_key($c) or return { error => 'house key locked' };
	my $crest = &subs::crest_record_read();
	my $pub = $crest->{'pubkey'} || '';
	return { error => 'this house has no crest yet' } unless length $pub;

	my $record = {
		format => 'junderground-room',
		version => 1,
		kind => 'register',
		handle => $h,
		room => $r,
		name => $opt{'name'} || 'Room',
		pubkey => $pub,
		seq => 1,
		issued => time,
		constructs => {},
		advertised => 'no',
		policy => $opt{'policy'} || 'invite',
		max => $opt{'max'} || 8,
		recording => 'off',
		expires => $opt{'expires'} || 0,
	};
	my $signed = &subs::crest_sign_record($record, $priv) or return { error => 'could not sign the room record' };
	my $res = &jg_call($c, 'POST', '/v1/rooms', $jg_json->encode($signed), 1);
	return $res if $res->{'error'};
	return { %$res, handle => $h, room => $r, seq => 1 };
}

# A one-use bearer pass for the room. Bearer because the applicant has no house
# identity to bind to; one use and a short expiry because the pass is the whole
# credential. The pass token is a grant, and the applicant spends it at the
# switch, never at this house.
sub jg_room_pass {
	my ($c, $handle, $room, %opt) = @_;
	my $h = &jg_slug($handle);
	my $r = &jg_room_slug($room);
	return { error => 'no room' } unless length $h && length $r;
	my $body = {
		bind => 'bearer',
		uses => $opt{'uses'} || 1,
		caps => $opt{'caps'} || [qw(join publish_audio publish_video)],
		expires => $opt{'expires'} || (time + 7200),
		meta => $opt{'meta'} || {},
	};
	my $res = &jg_call($c, 'POST', "/v1/rooms/$h/$r/passes", $jg_json->encode($body), 1);
	return $res if $res->{'error'};
	return { %$res, handle => $h, room => $r };
}

# Stop a pass or grant before its expiry. The switch revokes by the token's
# `jti`, which the mint above returns beside the ticket; the room socket then
# refuses the pass and closes any socket that presented it. Owner-only, so the
# House signs the request like every other room write.
sub jg_room_revoke {
	my ($c, $handle, $room, $jti, $expires) = @_;
	my $h = &jg_slug($handle);
	my $r = &jg_room_slug($room);
	return { error => 'no room' } unless length $h && length $r;
	return { error => 'no pass id' }
		unless defined $jti && $jti =~ /\A[A-Za-z0-9_-]{8,128}\z/;
	my $body = { jti => $jti };
	$body->{'expires'} = int($expires) if $expires;
	return &jg_call($c, 'POST', "/v1/rooms/$h/$r/revoke", $jg_json->encode($body), 1);
}

# Applications the switch holds for this house. They arrive from people who
# have no house identity, so this is the one signed read that names no person.
sub jg_applications {
	my ($c, $handle, $since) = @_;
	my $h = &jg_slug($handle);
	return { error => 'no house' } unless length $h;
	my $path = "/v1/houses/$h/applications";
	$path .= '?since=' . int($since) if defined $since && $since =~ /^\d+$/ && $since > 0;
	return &jg_call($c, 'GET', $path, '', 1);
}

# Tell the switch what the house decided, so the applicant's token can read it.
sub jg_application_decide {
	my ($c, $handle, $id, $status) = @_;
	my $h = &jg_slug($handle);
	return { error => 'no house' } unless length $h;
	return { error => 'no application' } unless defined $id && $id =~ /^[A-Za-z0-9_-]{4,64}$/;
	return { error => 'bad status' } unless defined $status && $status =~ /^(?:received|approved|declined)$/;
	return &jg_call($c, 'POST', "/v1/houses/$h/applications/$id/status",
		$jg_json->encode({ status => $status }), 1);
}

sub jg_join {
	my ($c, $handle, $room, $ticket) = @_;
	my $h = &jg_slug($handle);
	my $r = &jg_slug($room);
	return { error => 'no room' } unless length $h && length $r;

	my $body = { caps => ['join', 'publish_audio', 'subscribe'] };
	$body->{'ticket'} = $ticket if defined $ticket && length $ticket;
	my $token = &jg_call($c, 'POST', "/v1/rooms/$h/$r/token", $jg_json->encode($body), 1);
	return $token if $token->{'error'} || !$token->{'grant'};

	my $presence = &jg_call($c, 'POST', "/v1/rooms/$h/$r/presence",
		$jg_json->encode({ grant => $token->{'grant'} }), 1);
	$presence->{'grant'} = $token->{'grant'};
	$presence->{'role'} = $token->{'role'};
	$presence->{'ticketed'} = $token->{'ticketed'};
	$presence->{'grade'} = &jg_grade($presence->{'roster'} || []);
	return $presence;
}

sub jg_leave {
	my ($c, $handle, $room, $presence_id) = @_;
	my $h = &jg_slug($handle);
	my $r = &jg_slug($room);
	return { error => 'no room' } unless length $h && length $r;
	return &jg_call($c, 'POST', "/v1/rooms/$h/$r/presence/leave",
		$jg_json->encode({ presence_id => $presence_id // '' }), 1);
}

# --------------------------------------------------------------- remote access
# A Remote access code is the customer's half of a room this House already
# minted: the customer types it at thejunderground.com, receives a one-time
# download, and the downloaded agent redeems it at the switch. The code, the
# room and the one-use pass are registered here; the pass travels once, to the
# switch, and is never written to a log or a token file. Every call is
# house-signed like the other room writes.
sub jg_remote_register {
	my ($c, %info) = @_;
	my $h = &jg_slug($info{'handle'} // &jg_handle());
	return { error => 'no house' } unless length $h;
	my $code = $info{'code'} // '';
	return { error => 'no code' } unless $code =~ /\A[A-Z0-9]{8}\z/;
	my $body = {
		code => $code,
		room => $info{'room'} // '',
		pass => $info{'pass'} // '',
		expires => int($info{'expires'} || 0),
		label => $info{'label'} // '',
	};
	return &jg_call($c, 'POST', "/v1/houses/$h/remote/codes", $jg_json->encode($body), 1);
}

# The codes waiting at the switch, as the agent's redemption leaves them. A
# signed read with an empty body: the switch answers the House, never a token.
sub jg_remote_pending {
	my ($c) = @_;
	my $h = &jg_slug(&jg_handle());
	return { error => 'no house' } unless length $h;
	return &jg_call($c, 'GET', "/v1/houses/$h/remote/requests", '', 1);
}

# Tell the switch the operator accepted a waiting session, so the House may
# join the room. The code names the request; the body is {} because the switch's
# read_json rejects an empty body (its own test sends {}).
sub jg_remote_confirm {
	my ($c, $code) = @_;
	my $h = &jg_slug(&jg_handle());
	return { error => 'no house' } unless length $h;
	return { error => 'no code' } unless defined $code && $code =~ /\A[A-Z0-9]{8}\z/;
	return &jg_call($c, 'POST', "/v1/houses/$h/remote/requests/$code/confirm", $jg_json->encode({}), 1);
}

# A customer-initiated help session starts at the customer site: the customer
# mints an eight-character code there and reads it to the operator, who types it
# into this House. The House signs the redeem with its own crest, so the switch
# admits only an approved House and answers the room's viewer socket and grant.
# The code is the only customer input; the pass, the code and the grant are never
# logged here or by jg_call, which names only the method, path and error atom.
sub jg_help_redeem {
	my ($c, $code) = @_;
	$code = uc($code // '');
	$code =~ s/\s+//g;
	return { error => 'no code' } unless $code =~ /\A[A-Z0-9]{8}\z/;
	return &jg_call($c, 'POST', '/v1/remote/help/redeem',
		$jg_json->encode({ code => $code }), 1);
}

sub jg_people_key {
	my ($value) = @_;
	$value = lc($value // '');
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

# The house grades the roster; the switch never sees the relationship map.
# Relationships are numbered on the place scale - friend 1, stranger 2,
# enemy 3 - and the same numbered measure People writes is read here. The
# hand-typed lists in the Rooms panel remain as a fallback (they are the way a
# house names a handle it has not made a person yet).
sub jg_grade {
	my ($roster) = @_;
	my %rel;
	my $set = sub {
		my ($key, $rating) = @_;
		foreach my $value (split /,/, &jg_setting($key)) {
			my $k = &jg_people_key($value);
			next unless length $k;
			$rel{$k} = $rating if $rating > ($rel{$k} || 0);
		}
	};
	&$set('known', 1);
	&$set('hostile', 3);
	&$set('blacklist', 3);
	# The house's own People rows win when they are more specific (an enemy is
	# still an enemy), and a friend here is not overridden by a stale manual list.
	my $people = eval { &subs::person_relationships() } || {};
	foreach my $app ( keys %{$people} ) {
		my $rating = $people->{$app}->{'rating'} || 0;
		next unless $rating;
		foreach my $name ( $app, &subs::format_name($app) ) {
			foreach my $k ( &jg_people_key($name), &jg_slug($name) ) {
				next unless defined $k && length $k;
				$rel{$k} = $rating if $rating > ($rel{$k} || 0);
			}
		}
	}

	my @subjects = grep { defined $_ && length $_ } map { $_->{'subject'} } @{$roster || []};
	my %count = (friend => 0, stranger => 0, enemy => 0);
	my %relations;
	foreach my $subject (@subjects) {
		my $rating = $rel{&jg_people_key($subject)} || $rel{&jg_slug($subject)} || 0;
		my $value = $rating == 1 ? 'friend' : $rating == 3 ? 'enemy' : 'stranger';
		$count{$value}++;
		$relations{$subject} = { value => $value, rating => $rating || 2 };
	}

	my @flags;
	push @flags, 'enemy' if $count{'enemy'};
	push @flags, 'stranger' if $count{'stranger'};

	my $grade = 'empty';
	if (!@subjects) { $grade = 'empty' }
	elsif ($count{'enemy'}) { $grade = 'hostile' }
	elsif ($count{'stranger'} == scalar @subjects) { $grade = 'strangers' }
	elsif ($count{'stranger'}) { $grade = 'mixed' }
	elsif ($count{'friend'} == scalar @subjects) { $grade = 'known' }
	else { $grade = 'mixed' }

	return {
		grade => $grade,
		flags => \@flags,
		block => ($count{'enemy'} ? 1 : 0),
		counts => \%count,
		relations => \%relations,
		subjects => \@subjects,
	};
}

1;
