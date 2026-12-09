package subs;

# Pay2: extracted from subroutines.pl (package subs). Loaded on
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
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use JawnOS::Platform::Process ();
use JawnOS::Platform::Audio ();
use JawnOS::Platform::Paths ();
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our %clock_long_alarm_files;
# ---------------------------------------------------------------------------
# The Clock app: alarms, timers, and the little that has to live server-side.
#
# Alarms and timers are rows in the `settings` table under app 'clock' so they
# survive a restart and ride the house's usual per-device sync. They are small
# JSON arrays, capped at ten each. Every read-modify-write takes one flock so a
# web worker saving an alarm cannot lose the alarm the firing loop just marked,
# and the firing loop itself runs from Alarm.pl.
# ---------------------------------------------------------------------------
our @clock_sound_files;
our $device;
our $log;
our %m;

# The provider sends the customer back here. Nothing the browser says is
# trusted: the provider's own record is read and that is what is recorded.
sub pay_return_handle {
	my ($provider, $c) = @_;
	$provider = lc($provider || '');
	my $base = &pay_public_base($c);
	my $cid = $c->param('cid') || '';
	my ($cid_uuid, $cid_cx) = split /\|/, $cid, 2;
	$cid_uuid =~ s/[?&].*$// if defined $cid_uuid;
	$cid_cx =~ s/[?&].*$// if defined $cid_cx;
	my $back = sub {
		my ($uuid, $cx) = @_;
		return length($uuid || '') ? $base . '/public_view/invoice/' . url_escape($uuid) . '/' . url_escape($cx || '') : '';
	};
	if ($provider eq 'stripe') {
		my $id = $c->param('session_id') || '';
		if (!length $id && length($cid_uuid || '')) {
			my $saved = &pay_session_find('stripe', $cid_uuid);
			$id = $saved->{'session_id'} if $saved;
		}
		my $session = &pay_stripe_session_read($id);
		return { ok => 0, pending => 1, message => 'Stripe has not confirmed this payment yet. Refresh this page in a moment; the invoice will update when the confirmation arrives.' } unless $session;
		my $meta = ref $session->{'metadata'} eq 'HASH' ? $session->{'metadata'} : {};
		my $uuid = $meta->{'invoice_uuid'} || $cid_uuid || '';
		my $cx = $meta->{'cx'} || $cid_cx || '';
		if (($session->{'payment_status'} || '') ne 'paid') {
			return { ok => 0, pending => 1, uuid => $uuid, cx => $cx, invoice_url => $back->($uuid, $cx), message => 'Stripe is still processing this payment. Refresh this page in a moment; the invoice will update when it is confirmed.' };
		}
		my $out = &pay_record_payment({
			uuid => $uuid, cx => $cx, provider => 'stripe', ref => ($session->{'id'} || $id),
			amount => &pay_major(($session->{'amount_total'} || 0), uc($session->{'currency'} || '')), currency => uc($session->{'currency'} || ''),
			note => 'Stripe checkout',
		});
		$out->{'invoice_url'} = $back->($uuid, $cx);
		return $out;
	}
	if ($provider eq 'square') {
		my $order_id = $c->param('orderId') || $c->param('order_id') || '';
		my $uuid = $cid_uuid || $c->param('uuid') || '';
		my $cx = $cid_cx || $c->param('cx') || '';
		my $saved = &pay_session_find('square', $uuid);
		$order_id = $saved->{'order_id'} if !length $order_id && $saved;
		my $order = length $order_id ? &pay_square_order_read($order_id) : undef;
		return { ok => 0, pending => 1, uuid => $uuid, cx => $cx, invoice_url => $back->($uuid, $cx), message => 'Square has not confirmed this payment yet. Refresh this page in a moment; the invoice will update when the confirmation arrives.' } unless $order;
		my $meta = ref $order->{'metadata'} eq 'HASH' ? $order->{'metadata'} : {};
		$uuid = $meta->{'invoice_uuid'} || $order->{'reference_id'} || $uuid;
		$cx = $meta->{'cx'} || $cx;
		my $tender = ref $order->{'tenders'} eq 'ARRAY' ? ($order->{'tenders'}->[0] || {}) : {};
		if (uc($order->{'state'} || '') ne 'COMPLETED' || !$tender->{'payment_id'}) {
			return { ok => 0, pending => 1, uuid => $uuid, cx => $cx, invoice_url => $back->($uuid, $cx), message => 'Square is still processing this payment. Refresh this page in a moment; the invoice will update when it is confirmed.' };
		}
		my $money = ref $tender->{'amount_money'} eq 'HASH' ? $tender->{'amount_money'} : (ref $order->{'total_money'} eq 'HASH' ? $order->{'total_money'} : {});
		my $out = &pay_record_payment({
			uuid => $uuid, cx => $cx, provider => 'square', ref => $tender->{'payment_id'},
			amount => &pay_major(($money->{'amount'} || 0), ($money->{'currency'} || '')), currency => ($money->{'currency'} || ''),
			note => 'Square checkout',
		});
		$out->{'invoice_url'} = $back->($uuid, $cx);
		return $out;
	}
	if ($provider eq 'paypal') {
		my $order_id = $c->param('token') || '';
		my $uuid = $cid_uuid || $c->param('uuid') || '';
		my $cx = $cid_cx || $c->param('cx') || '';
		if (!length $order_id && length($uuid || '')) {
			my $saved = &pay_session_find('paypal', $uuid);
			$order_id = $saved->{'order_id'} if $saved;
		}
		my $order = length $order_id ? &pay_paypal_order_read($order_id) : undef;
		return { ok => 0, pending => 1, uuid => $uuid, cx => $cx, invoice_url => $back->($uuid, $cx), message => 'PayPal has not confirmed this payment yet. Refresh this page in a moment; the invoice will update when the confirmation arrives.' } unless $order;
		my $unit = ref $order->{'purchase_units'} eq 'ARRAY' ? ($order->{'purchase_units'}->[0] || {}) : {};
		$uuid = $unit->{'reference_id'} || $uuid;
		if (uc($order->{'status'} || '') eq 'APPROVED') {
			my $cap = &pay_paypal_capture($order_id);
			if ($cap->{'ok'}) { $order = $cap->{'data'}; }
		}
		if (uc($order->{'status'} || '') ne 'COMPLETED') {
			return { ok => 0, pending => 1, uuid => $uuid, cx => $cx, invoice_url => $back->($uuid, $cx), message => 'PayPal is still processing this payment. Refresh this page in a moment; the invoice will update when it is confirmed.' };
		}
		my $out = &pay_paypal_capture_record($order, 'PayPal checkout');
		$out->{'invoice_url'} = $back->($uuid, $cx);
		return $out;
	}
	return { ok => 0, message => 'That payment method is not available.' };
}

# A small, honest check from the panel: the key works and the provider answers.
sub pay_test_provider {
	my ($provider) = @_;
	$provider = lc($provider || '');
	if ($provider eq 'stripe') {
		my $secret = &pay_secret_read('stripe_secret');
		return { ok => 0, message => 'No secret key is set.' } unless length $secret;
		my $res = eval { &pay_ua()->get('https://api.stripe.com/v1/balance' => { Authorization => 'Bearer ' . $secret })->result };
		my $json = ($res && $res->body) ? (eval { decode_json($res->body) } || {}) : {};
		return { ok => ($res && $res->is_success) ? 1 : 0, message => ($res && $res->is_success) ? 'Stripe answered. The key works.' : ('Stripe: ' . ($json->{'error'}->{'message'} || 'no answer')) };
	}
	if ($provider eq 'square') {
		my $token = &pay_secret_read('square_access_token');
		return { ok => 0, message => 'No access token is set.' } unless length $token;
		my $res = eval { &pay_ua()->get(&pay_square_base() . '/v2/locations' => { Authorization => 'Bearer ' . $token })->result };
		my $json = ($res && $res->body) ? (eval { decode_json($res->body) } || {}) : {};
		if ($res && $res->is_success) {
			my $locations = ref $json->{'locations'} eq 'ARRAY' ? scalar @{ $json->{'locations'} } : 0;
			return { ok => 1, message => 'Square answered with ' . $locations . ' location' . ($locations == 1 ? '' : 's') . '.' };
		}
		my $why = ref $json->{'errors'} eq 'ARRAY' && @{ $json->{'errors'} } ? ($json->{'errors'}->[0]->{'detail'} || '') : 'no answer';
		return { ok => 0, message => 'Square: ' . $why };
	}
	if ($provider eq 'paypal') {
		my ($token, $err) = &pay_paypal_token();
		return { ok => $token ? 1 : 0, message => $token ? 'PayPal answered. The client id and secret work.' : ('PayPal: ' . ($err || 'no answer')) };
	}
	if ($provider eq 'interac') {
		my $email = &pay_setting('interac_email', '');
		return { ok => length $email ? 1 : 0, message => length $email ? 'Interac payments go to ' . $email . '.' : 'No Interac email is set.' };
	}
	return { ok => 0, message => 'Unknown payment method.' };
}

# ---- Interac e-Transfer -----------------------------------------------------
# There is no consumer API for an e-Transfer. The notification letter is the
# source of truth, so JawnOS reads the ones already arriving in the mailbox, or
# accepts the same facts from a bank/aggregator that can forward them. A letter
# is staged for a person unless the house has said auto-record, and even then
# only when one invoice is an unmistakable match.
sub pay_interac_token {
	my $t = &pay_secret_read('interac_hook_token');
	return $t if length $t && $t =~ /^[A-Za-z0-9]{20,}$/;
	$t = &random_string_creator(40);
	my $sealed = eval { &note_encrypter(&suds_grabber(), $t) };
	return '' unless defined $sealed && length $sealed;
	&setting_setter({
		app => 'pay', setting => 'interac_hook_token',
		value => $sealed, device => 'all',
	});
	return $t;
}

sub pay_interac_currency {
	my $c = uc(&pay_setting('interac_currency', 'CAD'));
	$c = 'CAD' unless $c =~ /^[A-Z]{3}$/;
	return $c;
}

sub pay_interac_looks_like {
	my ($email, $subject, $body) = @_;
	my $from = lc($email || '');
	return 1 if $from =~ /\@(?:[a-z0-9-]+\.)*interac\.ca\b/;
	my $text = lc(($subject || '') . ' ' . ($body || ''));
	return 1 if $text =~ /interac\s*e-?transfer/;
	return 1 if $text =~ /transfert\s*(?:electronique|électronique)/;
	return 0;
}

# Pull out the few facts an e-Transfer letter carries. Anything it does not
# recognise stays empty rather than guessed, so a person can still match it.
sub pay_interac_parse {
	my ($subject, $body) = @_;
	my $text = ($subject || '') . "\n" . ($body || '');
	$text =~ s/<[^>]+>/ /g;
	$text =~ s/&nbsp;/ /gi;
	$text =~ s/&amp;/&/gi;
	$text =~ s/&[a-z]+;/ /gi;
	$text =~ s/\s+/ /g;
	my $amount = '';
	if ($text =~ /(?:sent you|vous a envoyé)\s+\$?\s*([0-9][0-9.,]*[.,][0-9]{2})/i) { $amount = $1; }
	elsif ($text =~ /([0-9][0-9.,]*[.,][0-9]{2})\s*\$/) { $amount = $1; }
	elsif ($text =~ /\$([0-9][0-9,]*\.[0-9]{2})/) { $amount = $1; }
	if (length $amount) {
		if ($amount =~ /,/ && $amount =~ /\./) { $amount =~ s/,//g; }
		elsif ($amount =~ /,/) { $amount =~ s/,/./g; }
		$amount =~ s/[^0-9.]//g;
	}
	my $sender = '';
	if ($subject =~ /INTERAC\s*e-?Transfert?\s*:\s*(.+?)\s+(?:(?:has\s+)?sent you|vous a envoyé)/i) { $sender = $1; }
	elsif ($text =~ /([A-Z][A-Za-z0-9 .'-]{1,70})\s+(?:(?:has\s+)?sent you|vous a envoyé)\s+\$?[0-9]/) { $sender = $1; }
	$sender =~ s/^\s+|\s+$//g;
	my $reference = '';
	# The house's invoice numbers start at 1001, so a four-character reference is
	# valid. The label above is what keeps a year or an amount from being read as
	# one, so the floor is the label, not the length.
	$reference = $1 if $text =~ /(?:Reference|Numéro de référence)\s*(?:(?:Number|No\.?)\s*)?:?\s*((?!Number\b|No\b)[A-Z0-9]{4,})/i;
	my $memo = '';
	$memo = $1 if $text =~ /(?:Message|Memo)\s*:?\s*(.{0,200}?)(?:\s+Reference\s|\s+Numéro de référence\s|\s+To deposit\s|\s+Pour déposer\s|\s+Autodeposit\s|\s+Dépôt automatique\s|\s+You can deposit\s|$)/i;
	$memo =~ s/^\s+|\s+$//g;
	my $deposited = ($text =~ /automatically deposited|has been deposited|deposited to your account|was deposited|automatic deposit|déposé automatiquement|a été déposé|déposé dans votre compte|dépôt automatique|dépôt direct/i) ? 1 : 0;
	my $pending = ($text =~ /security question|answer the question|to deposit your money|deposit your money|claim your money|question de sécurité|répondez à la question|pour déposer votre argent/i) ? 1 : 0;
	return {
		amount => 0 + ($amount || 0),
		sender => $sender,
		reference => $reference,
		memo => $memo,
		deposited => $deposited,
		pending => $pending,
		text => substr($text, 0, 2000),
	};
}

# Open invoices that could be the one this e-transfer is for. The score is
# deliberately simple: an invoice reference in the message is strongest, the
# exact balance next, then the sender's own address and name.
sub pay_interac_candidates {
	my ($parsed) = @_;
	$parsed ||= {};
	my $currency = &pay_interac_currency();
	my $base = &pay_currency();
	my $rate = ($currency eq $base) ? 1 : &exchange_rate($currency, $base);
	my $value = defined $rate && $rate > 0 ? ($parsed->{'amount'} || 0) * $rate : ($parsed->{'amount'} || 0);
	my $rows = &db_query("select * from appointments where type = 'invoice' order by timestamp desc limit 500")->hashes;
	my $hay = lc(join(' ', ($parsed->{'memo'} || ''), ($parsed->{'reference'} || ''), ($parsed->{'sender'} || '')));
	my @out;
	foreach my $inv ( @{$rows} ) {
		my ($data, $balance) = &pay_invoice_balance($inv);
		next if $balance <= 0.005;
		my $ref = &pay_invoice_ref($data);
		my $email = &setting_grabber({ app => $inv->{'app'}, setting => 'email' }) || '';
		my $score = 0;
		$score += 100 if length($ref || '') && index($hay, lc($ref)) >= 0;
		$score += 30 if defined $value && $value > 0 && abs($balance - $value) <= 0.01;
		$score += 20 if length($email || '') && lc($email) eq lc($parsed->{'email'} || '');
		my $name = &format_name($inv->{'app'});
		$score += 10 if length($parsed->{'sender'} || '') && (index(lc($name), lc($parsed->{'sender'})) >= 0 || index(lc($parsed->{'sender'}), lc($name)) >= 0);
		next unless $score > 0;
		push @out, {
			uuid => $inv->{'uuid'},
			id => ($data->{'id'} || $inv->{'uuid'}),
			balance => $balance,
			customer => $name,
			score => $score,
		};
	}
	@out = sort { $b->{'score'} <=> $a->{'score'} || $a->{'balance'} <=> $b->{'balance'} } @out;
	return (\@out, $value);
}

# Stage one notification. Auto-record happens only when the house asked for it,
# the money is actually deposited, and exactly one invoice names the reference.
sub pay_interac_stage {
	my ($parsed) = @_;
	$parsed ||= {};
	return { staged => 0, recorded => 0, error => 'no amount was read' } unless ($parsed->{'amount'} || 0) > 0;
	my ($candidates, $value) = &pay_interac_candidates($parsed);
	my $currency = &pay_interac_currency();
	my $key = 'interac:' . &sha256_hex(join('|',
		$parsed->{'mail_uuid'} || '', $parsed->{'reference'} || '',
		$parsed->{'amount'} || '', $parsed->{'sender'} || '', $parsed->{'memo'} || ''));
	$key = 'pay_interac:' . substr($key, 0, 56);
	my $existing = &db_select('cache', undef, { context => 'pay_interac', uuid => $key })->hashes->[0];
	return { staged => 0, recorded => 0, existing => 1 } if $existing;

	my $auto = (&pay_setting('interac_auto', 'off') eq 'on') ? 1 : 0;
	my $top = $candidates->[0];
	my $unique = (scalar @{$candidates} == 1) || ($top && (! $candidates->[1] || $top->{'score'} > $candidates->[1]->{'score'}));
	if ($auto && $parsed->{'deposited'} && $top && $unique && $top->{'score'} >= 100) {
		my $out = &pay_record_payment({
			uuid => $top->{'uuid'}, provider => 'interac',
			ref => ($parsed->{'reference'} || $parsed->{'mail_uuid'} || $key),
			amount => $parsed->{'amount'}, currency => $currency,
			note => trim_text(join(' ', 'Interac e-Transfer', ($parsed->{'sender'} ? 'from ' . $parsed->{'sender'} : ''), ($parsed->{'memo'} ? '- ' . $parsed->{'memo'} : ''))),
		});
		if ($out->{'ok'}) {
			&db_query('delete from cache where context = ? and uuid = ?', 'pay_interac', $key);
			return { staged => 0, recorded => 1, result => $out };
		}
	}

	my $now = &rightNow();
	&db_insert('cache', {
		uuid => $key,
		app => 'pay_interac',
		context => 'pay_interac',
		timestamp => $now,
		server_time => $now,
		warranty => $now + (30 * 86400000),
		data => encode_json({
			amount => ($parsed->{'amount'} || 0),
			value => $value,
			currency => $currency,
			sender => ($parsed->{'sender'} || ''),
			reference => ($parsed->{'reference'} || ''),
			memo => ($parsed->{'memo'} || ''),
			deposited => $parsed->{'deposited'} ? 1 : 0,
			pending => $parsed->{'pending'} ? 1 : 0,
			email => ($parsed->{'email'} || ''),
			mail_uuid => ($parsed->{'mail_uuid'} || ''),
			text => ($parsed->{'text'} || ''),
			candidates => $candidates,
			at => $now,
		}),
	});
	return { staged => 1, recorded => 0, key => $key, candidates => $candidates };
}

sub trim_text {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub pay_interac_scan {
	return { ok => 0, error => 'Interac e-Transfer is off' } unless &pay_on && &pay_provider_ready('interac');
	return { ok => 0, error => 'watching the inbox is off' } unless &pay_setting('interac_watch', 'off') eq 'on';
	my $suds = eval { &suds_grabber() };
	return { ok => 0, error => 'the vault is locked, so the notifications cannot be read' } unless $suds;
	my $rows = &db_query("select uuid, email, subject, body, timestamp from mailbox where status in ('inbox','archive') and email is not null and lower(email) like ? order by server_time desc limit 100", '%interac%')->hashes;
	my ($found, $staged, $recorded) = (0, 0, 0);
	foreach my $row ( @{$rows} ) {
		my $seen = &db_select('cache', undef, { context => 'pay_interac_seen', uuid => $row->{'uuid'} })->hashes->[0];
		next if $seen;
		my $subject = eval { &note_decrypter($suds, $row->{'subject'} || '') } || '';
		my $body = eval { &note_decrypter($suds, $row->{'body'} || '') } || '';
		next unless &pay_interac_looks_like($row->{'email'} || '', $subject, $body);
		$found++;
		my $parsed = &pay_interac_parse($subject, $body);
		$parsed->{'mail_uuid'} = $row->{'uuid'};
		$parsed->{'email'} = $row->{'email'} || '';
		my $out = eval { &pay_interac_stage($parsed) } || {};
		$staged++ if $out->{'staged'};
		$recorded++ if $out->{'recorded'};
		# Only mark the letter read when it produced something (a staged row, a
		# recorded payment, or a row that was already there). A letter whose body
		# could not be read is left for the next pass rather than lost.
		next unless $out->{'staged'} || $out->{'recorded'} || $out->{'existing'};
		my $now = &rightNow();
		&db_insert('cache', {
			uuid => $row->{'uuid'}, app => 'pay_interac_seen', context => 'pay_interac_seen',
			timestamp => $now, server_time => $now, warranty => $now + (30 * 86400000),
		});
	}
	&setting_setter({ app => 'pay', setting => 'interac_scanned_at', value => &rightNow(), device => 'all' });
	&db_query("delete from cache where context in ('pay_interac_seen') and cast(warranty as integer) > 0 and cast(warranty as integer) < ?", &rightNow());
	return { ok => 1, found => $found, staged => $staged, recorded => $recorded };
}

# What the panel lists: staged notifications with their best invoice matches,
# newest first. A candidate whose invoice has since been paid is dropped.
sub pay_interac_receipts {
	my $rows = &db_query("select * from cache where context = 'pay_interac' order by server_time desc limit 100")->hashes;
	my @out;
	my $now = &rightNow();
	foreach my $row ( @{$rows} ) {
		my $d = eval { decode_json($row->{'data'} || '') } || {};
		next if defined $row->{'warranty'} && $row->{'warranty'} =~ /^\d+$/ && $row->{'warranty'} < $now;
		my @cands;
		foreach my $c ( @{ ref $d->{'candidates'} eq 'ARRAY' ? $d->{'candidates'} : [] } ) {
			my $inv = &db_select('appointments', undef, { uuid => $c->{'uuid'} })->hashes->[0];
			next unless $inv;
			my ($data, $balance) = &pay_invoice_balance($inv);
			next if $balance <= 0.005;
			push @cands, {
				uuid => $inv->{'uuid'},
				id => ($data->{'id'} || $inv->{'uuid'}),
				customer => &format_name($inv->{'app'}),
				balance => $balance,
				score => ($c->{'score'} || 0),
			};
		}
		@cands = sort { $b->{'score'} <=> $a->{'score'} || $a->{'balance'} <=> $b->{'balance'} } @cands;
		push @out, {
			id => $row->{'uuid'},
			at => ($d->{'at'} || $row->{'server_time'} || 0),
			amount => ($d->{'amount'} || 0),
			value => ($d->{'value'} || 0),
			currency => ($d->{'currency'} || 'CAD'),
			sender => ($d->{'sender'} || ''),
			reference => ($d->{'reference'} || ''),
			memo => ($d->{'memo'} || ''),
			deposited => ($d->{'deposited'} ? 1 : 0),
			pending => ($d->{'pending'} ? 1 : 0),
			email => ($d->{'email'} || ''),
			candidates => \@cands,
		};
	}
	return \@out;
}

sub pay_interac_record {
	my ($id, $uuid, $actor) = @_;
	return { ok => 0, error => 'no notification was named' } unless defined $id && length $id;
	my $row = &db_select('cache', undef, { context => 'pay_interac', uuid => $id })->hashes->[0];
	return { ok => 0, error => 'that notification is no longer waiting' } unless $row;
	my $d = eval { decode_json($row->{'data'} || '') } || {};
	if (!length($uuid || '')) {
		my $top = ref $d->{'candidates'} eq 'ARRAY' ? $d->{'candidates'}->[0] : undef;
		$uuid = $top ? $top->{'uuid'} : '';
	}
	return { ok => 0, error => 'choose the invoice this e-transfer settles' } unless length($uuid || '');
	my $out = &pay_record_payment({
		uuid => $uuid, provider => 'interac',
		ref => ($d->{'reference'} || $d->{'mail_uuid'} || $id),
		amount => ($d->{'amount'} || 0), currency => ($d->{'currency'} || 'CAD'),
		note => trim_text(join(' ', 'Interac e-Transfer', ($d->{'sender'} ? 'from ' . $d->{'sender'} : ''), ($d->{'memo'} ? '- ' . $d->{'memo'} : ''), ($actor ? 'recorded by ' . $actor : ''))),
	});
	if ($out->{'ok'}) {
		&db_query('delete from cache where context = ? and uuid = ?', 'pay_interac', $id);
	}
	return $out;
}

sub pay_interac_ignore {
	my ($id) = @_;
	return { ok => 0, error => 'no notification was named' } unless defined $id && length $id;
	&db_query('delete from cache where context = ? and uuid = ?', 'pay_interac', $id);
	return { ok => 1 };
}

# A bank or aggregator that can see e-Transfer notifications posts the same
# facts here. The task token is the gate, exactly like the LoRaWAN uplink.
sub pay_interac_hook {
	my ($body, $token, $c) = @_;
	$body = {} unless ref $body eq 'HASH';
	my $want = &pay_interac_token();
	return { ok => 0, error => 'bad token' } unless length($want || '')
		&& length($token || '') && &secure_compare($token, $want);
	return { ok => 0, error => 'Interac e-Transfer is off' } unless &pay_on && &pay_provider_ready('interac');
	my $parsed = {
		amount => 0 + (($body->{'amount'} || '') =~ /([0-9]+(?:\.[0-9]+)?)/ ? $1 : 0),
		sender => trim_text($body->{'sender'} || ''),
		reference => trim_text($body->{'reference'} || ''),
		memo => trim_text($body->{'memo'} || $body->{'message'} || ''),
		deposited => ($body->{'deposited'} ? 1 : 0),
		pending => ($body->{'pending'} ? 1 : 0),
		email => trim_text($body->{'email'} || ''),
		text => trim_text($body->{'text'} || ''),
	};
	return { ok => 0, error => 'the notification has no amount' } unless $parsed->{'amount'} > 0;
	if (length($body->{'invoice'} || '')) {
		$parsed->{'memo'} = trim_text($parsed->{'memo'} . ' ' . $body->{'invoice'});
	}
	my $out = &pay_interac_stage($parsed);
	return { ok => 1, %{$out} };
}

sub clock_device {
	return &device_setter();
}

# Alarms are the house's, not one machine's: they live in a single settings row
# every machine reads, and each alarm names the machines that should ring it.
# Timers stay on the machine that started them (they are a countdown in a hand).
sub clock_alarm_store_device {
	return 'house';
}

# The machines an alarm can be shared with: this machine ("Me") first, then
# every peer the mesh knows. The value is the machine's signatorial, because
# that is the identity each machine compares against its own.
sub clock_machines {
	my $self = &signatorial_designer() || '';
	my @out;
	if (length $self) {
		push @out, { value => $self, label => &lang('me'), device => &clock_device(), me => 1 };
	}
	my %seen = ($self => 1);
	my $rows = eval { &db_query('select hostname, fqdn, signatorial, device from remote_machines order by hostname')->hashes } || [];
	foreach my $r (@{ $rows || [] }) {
		my $sig = $r->{'signatorial'} || '';
		next unless length $sig;
		next if $seen{$sig}++;
		# Android answers `hostname` with 'localhost', so a phone and a tablet
		# both look like the same machine. The fqdn still says which is which.
		my $label = &device_hostname_better($r->{'hostname'}, '', $r->{'fqdn'});
		$label =~ s/^\s+|\s+$//g;
		$label = &format_name($label) if length $label;
		$label = $sig unless length $label;
		push @out, { value => $sig, label => $label, device => ($r->{'device'} || ''), me => 0 };
	}
	return \@out;
}

# Does this alarm ring on this machine? An empty list is an alarm from before
# sharing: every machine that held the row rang it, so keep that reading.
sub clock_alarm_targets_me {
	my $alarm = shift;
	my $machines = $alarm->{'machines'};
	return 1 unless ref $machines eq 'ARRAY' && scalar @{$machines};
	my $self = &signatorial_designer() || '';
	return 0 unless length $self;
	return scalar grep { defined $_ && $_ eq $self } @{$machines};
}

# Does this timer run on this machine? A plain timer is local, so always yes. A
# notification is shared like an alarm: 'all' or this machine's signatorial
# targets it, and an empty list is a row from before sharing (every machine that
# held it fired it).
sub clock_timer_targets_me {
	my $timer = shift;
	return 1 unless ref $timer eq 'HASH' && ($timer->{'kind'} // '') eq 'notification';
	my $machines = $timer->{'machines'};
	return 1 unless ref $machines eq 'ARRAY' && scalar @{$machines};
	return 1 if grep { defined $_ && $_ eq 'all' } @{$machines};
	my $self = &signatorial_designer() || '';
	return 0 unless length $self;
	return scalar grep { defined $_ && $_ eq $self } @{$machines};
}

# The notification library is the folder: any audio file dropped into
# public/sounds/notifications is offered by every picker, while the shipped
# list stays as the fallback for a machine that cannot read the folder.
my $clock_sound_ext = qr/\.(?:mp3|ogg|oga|wav|m4a|aac|opus|flac)\z/i;

# The label a picker shows for a bare filename: the name without its
# extension, its separators made into spaces, and its first letter raised.
my $clock_sound_label = sub {
	my $base = shift;
	return '' unless defined $base && length $base;
	(my $label = $base) =~ s/$clock_sound_ext//;
	$label =~ s/[-_]+/ /g;
	$label =~ s/^\s+|\s+$//g;
	return ucfirst $label;
};

# A bare filename and nothing else: a stored value may not walk out of the
# folder with a slash, a backslash or a dot-directory.
my $clock_sound_base = sub {
	my $base = shift;
	return '' unless defined $base && length $base;
	return '' if $base =~ m{[/\\]};
	return '' if $base =~ /^\./;
	return '' if $base =~ /[\x00-\x1f]/;
	return $base;
};

# Does this bare filename exist in a sound folder? The shipped list is the
# fallback when the folder is unreadable, so a known name is still accepted
# even if -f cannot see it.
my $clock_sound_present = sub {
	my ($folder, $base) = @_;
	return 0 unless defined $base && length $base;
	return 1 if -f( './public/sounds/' . $folder . '/' . $base );
	return 1 if $folder eq 'notifications' && grep { $_ eq $base } @clock_sound_files;
	return 1 if $folder eq 'alarms' && exists $clock_long_alarm_files{$base};
	return 0;
};

# The audio files in one sound folder, bare names only. An unreadable folder
# answers nothing and the caller keeps its shipped list.
my $clock_sound_list = sub {
	my $folder = shift;
	my $dir = './public/sounds/' . $folder;
	opendir(my $dh, $dir) or return ();
	my @found = grep { !/^\./ && /$clock_sound_ext/ && -f( $dir . '/' . $_ ) } readdir $dh;
	closedir $dh;
	return @found;
};

sub clock_sounds {
	my @files = ($clock_sound_list->('notifications'), @clock_sound_files);
	my %seen;
	return [ sort { lc($a) cmp lc($b) || $a cmp $b } grep { !$seen{$_}++ } @files ];
}

# The alarm picker's library: the short chimes first, then the long recordings.
sub clock_alarm_sounds {
	my @out;
	foreach my $s (@{ &clock_sounds() }) {
		push @out, { value => 'notifications/' . $s, label => $clock_sound_label->($s) };
	}
	my @alarms = ($clock_sound_list->('alarms'), keys %clock_long_alarm_files);
	my %seen;
	@alarms = grep { !$seen{$_}++ } @alarms;
	my %label = map { $_ => ($clock_long_alarm_files{$_} // $clock_sound_label->($_)) } @alarms;
	foreach my $s (sort { lc($label{$a}) cmp lc($label{$b}) || $a cmp $b } @alarms) {
		push @out, { value => 'alarms/' . $s, label => $label{$s} };
	}
	return \@out;
}

sub clock_sound_is_long {
	my $sound = shift;
	return 0 unless defined $sound && length $sound;
	return $sound =~ m{^alarms/} ? 1 : 0;
}

# A stored alarm may be a chime's bare name from before the library grew, a
# notifications/ path, or a long alarms/ path. Everything else is refused, and
# any path that tries to leave its folder is refused with it.
sub clock_valid_alarm_sound {
	my $sound = shift;
	return '' unless defined $sound && length $sound;
	$sound =~ s{^\./}{};
	$sound =~ s{^/}{};
	my ($folder, $base) = $sound =~ m{^([^/]+)/(.+)\z} ? ($1, $2) : ('notifications', $sound);
	return '' unless $folder eq 'notifications' || $folder eq 'alarms';
	$base = $clock_sound_base->($base);
	return '' unless length $base && $base =~ /$clock_sound_ext/;
	return '' unless $clock_sound_present->($folder, $base);
	return $folder . '/' . $base;
}

sub clock_valid_timer_sound {
	my $sound = shift;
	return 'notifications/chime.mp3' unless defined $sound && length $sound;
	$sound =~ s{^\./}{};
	$sound =~ s{^/}{};
	$sound =~ s{^notifications/}{};
	my $base = $clock_sound_base->($sound);
	return 'notifications/' . $base if length $base && $base =~ /$clock_sound_ext/ && $clock_sound_present->('notifications', $base);
	return 'notifications/chime.mp3';
}

sub clock_valid_sound {
	my $sound = shift;
	return '' unless defined $sound && length $sound;
	return (grep { $_ eq $sound } @clock_sound_files) ? $sound : '';
}

sub clock_sound_file {
	my $sound = shift;
	return './public/sounds/notifications/ring.mp3' unless defined $sound && length $sound;
	return './public/sounds/' . $sound;
}

sub clock_alarm_pidfile {
	my $uuid = shift || 'x';
	$uuid =~ s/[^A-Za-z0-9_\-]//g;
	my $dir = &home('~/.president');
	$dir = JawnOS::Platform::Paths::tmp_dir() unless -d $dir;
	return $dir . '/clock_alarm_' . $uuid . '.pid';
}

# ---- the machine's own volume ------------------------------------------------
# A desktop alarm is played by sox on whatever sink the machine uses. The
# alarm's Volume is the loudness the person chose, so the sink itself is set for
# the ring and the level it was on is put back when the ring ends. The backend is
# discovered once; a machine with no mixer keeps the old sox scaling.
our $clock_volume_backend;

sub clock_volume_backend {
	return $clock_volume_backend if ref $clock_volume_backend eq 'HASH';
	# the domain memo is the reset point for a test that changes PATH; keep the
	# platform probe in step with it
	JawnOS::Platform::Audio::reset_backend();
	my $found = JawnOS::Platform::Audio::backend();
	$found = undef if !$found || ($found->{'kind'} || 'none') eq 'none';
	$clock_volume_backend = $found if $found;
	return $found;
}

sub clock_system_volume_get {
	my $b = &clock_volume_backend();
	return undef unless $b;
	return JawnOS::Platform::Audio::get_volume('output');
}

sub clock_system_volume_set {
	my $percent = shift;
	return 0 unless defined $percent && "$percent" =~ /^\d+$/;
	$percent = 5 if $percent < 5;
	$percent = 100 if $percent > 100;
	my $b = &clock_volume_backend();
	return 0 unless $b;
	my $ok = JawnOS::Platform::Audio::set_volume('output', undef, $percent);
	return $ok ? 1 : 0;
}

# ---- a tap's Volume for the whole house --------------------------------------
# A watch or deck tap that is out of its homebase's range reaches the house
# through a Pico relay. The message the manager receives is:
#   { type:"volume", to:"all"|"self"|<signatorial>, id:"<unique>",
#     data:{delta:N} | data:{volume:N} }
# Apply it on this machine and carry it to the peers that should hear the same
# tap. A peer that receives the forwarded copy (relayed => 1) applies it and
# does not fan it out again, so one tap cannot loop around the mesh. The unique
# id makes the Pico's bounded retry a no-op when the first copy did land; the
# claim is a cache row, not a lexical, because the BLE bridge and the HTTP rail
# are different workers and one tap may arrive on both.
sub volume_relay {
	my ($msg, $opts) = @_;
	$opts ||= {};
	$msg = {} unless ref $msg eq 'HASH';
	my $data = ref $msg->{'data'} eq 'HASH' ? $msg->{'data'} : $msg;
	my $target = $msg->{'to'} || $msg->{'target'} || 'self';
	$target = 'self' unless defined $target && length $target;
	my $id = $msg->{'id'} || '';
	my $result = { ok => 0, target => $target };
	# delta is read against the level the room is on now, before anything moves.
	# A machine with no mixer still has a house: it cannot resolve a delta, but
	# it can forward the delta itself for a peer with a sink to apply. The phone
	# was the watch's homebase and used to return "no mixer" before the fan-out,
	# so a Vol+ never reached the laptop's mixer.
	my $current = &clock_system_volume_get();
	my $delta;
	$delta = int($data->{'delta'}) if defined $data->{'delta'} && "$data->{'delta'}" =~ /^-?\d+$/;
	my $level;
	if (defined $data->{'volume'} && "$data->{'volume'}" =~ /^\d+$/) {
		$level = int($data->{'volume'});
	}
	elsif (defined $delta && defined $current) {
		$level = int($current) + $delta;
	}
	elsif (!defined $delta) {
		$result->{'error'} = 'no volume';
		return $result;
	}
	if (defined $level) {
		$level = 5 if $level < 5;
		$level = 100 if $level > 100;
		$result->{'volume'} = $level;
	}
	if (length $id) {
		my $now = &rightNow();
		eval {
			&db_query('insert or ignore into cache (uuid, context, app, server_time, timestamp, device) values (?,?,?,?,?,?)',
				$id, 'volume_relay', '__president', $now, $now, 'relay');
		};
		# changes() is 0 when the unique uuid was already claimed: the same tap
		# arrived again (the Pico retried, or the bridge and the relay both
		# heard it), so it must not move the sink a second time.
		my ($db) = &database_grabber();
		my $changes = $db ? eval { $db->dbh->selectrow_array('select changes()') } : undef;
		if (defined $changes && "$changes" eq '0') {
			$result->{'ok'} = 1;
			$result->{'duplicate'} = 1;
			return $result;
		}
	}
	my $me = &signatorial_designer() || '';
	# Resolve the tap's target once. A relayed copy only needs to know whether
	# this machine is in the set, so it resolves against an empty roster and
	# never reads the peer list it will not fan out to.
	my %resolve_opts = ref $opts->{'target_opts'} eq 'HASH' ? %{ $opts->{'target_opts'} } : ();
	$resolve_opts{'rows'} = [] if $opts->{'relayed'} && !exists $resolve_opts{'rows'};
	# Volume is a declared app action with a declared device class; a target that
	# cannot run it is skipped and named, not sent a mixer write it cannot take.
	my $cap = eval { &help::app_action_find('sound', 'set_volume') };
	my $applies = ref $cap eq 'HASH' ? $cap->{'applies'} : undef;
	my $resolved = (ref $applies eq 'ARRAY' && @{$applies})
		? &subs::target_filter_applies($target, $applies, %resolve_opts)
		: &subs::target_resolve($target, %resolve_opts);
	$resolved = { ok => 0, scope => 'self', type => '', name => '', targets => [], skipped => [], error => 'unknown_target' }
		unless ref $resolved eq 'HASH';
	my @skipped = @{ $resolved->{'skipped'} || [] };
	my $local = 0;
	foreach my $picked ( @{ $resolved->{'targets'} || [] } ) {
		next unless ref $picked eq 'HASH';
		$local = 1 if $picked->{'local'};
	}
	my $applied = 0;
	if ($local && defined $level) {
		$applied = &clock_system_volume_set($level) ? 1 : 0;
		$result->{'local'} = $applied;
	}
	# A "self" tap names this machine, but a machine whose sink did not take the
	# level (no mixer at all, or a refused write) still has a house. Fall back to
	# the same active peers the "all" target uses and carry the tap there, with
	# the delta left unresolved for a peer that has a sink. A tap that did apply
	# locally is left alone, and a relayed copy never fans out again.
	my $scope = $resolved->{'scope'} || '';
	my $fallback = ($scope eq 'self' && !$applied && !$opts->{'relayed'}) ? 1 : 0;
	my @peers;
	unless ($opts->{'relayed'}) {
		my @picked = grep { ref $_ eq 'HASH' && !$_->{'local'} } @{ $resolved->{'targets'} || [] };
		if ($fallback) {
			my $house = &subs::target_resolve('all', %resolve_opts);
			@picked = grep { ref $_ eq 'HASH' && !$_->{'local'} }
				@{ (ref $house eq 'HASH' ? $house->{'targets'} : []) || [] };
		}
		foreach my $rm ( @picked ) {
			my $sig = $rm->{'signatorial'} || '';
			next if !$sig || $sig eq $me;
			unless ($rm->{'manager'}) {
				push @skipped, { name => $sig, reason => 'no_manager' };
				next;
			}
			push @peers, $rm;
		}
	}
	$result->{'fellback'} = 'all' if $fallback && @peers;
	if (@peers) {
		my %form = (
			id => $id,
			target => (ref $target ? ($scope eq 'type' ? ($resolved->{'type'} || 'all') : $scope) : $target),
			relayed => 'yes',
			signatorial => $me,
		);
		# A peer with a sink resolves its own level from the delta when this
		# machine could not (no mixer); otherwise every machine moves to the
		# level resolved here.
		if (defined $level) { $form{'volume'} = $level; }
		else { $form{'delta'} = $delta; }
		$result->{'forwarded'} = [ map { $_->{'signatorial'} } @peers ];
		$log->info('volume relay: target=' . (ref $target ? $scope : $target) . ' peers=' . join(',', map { $_->{'signatorial'} } @peers)) if $log;
		my $fanout = sub {
			foreach my $rm (@peers) {
				eval {
					# Probe-free and short-bound: the watch waits on this answer, and
					# one slow peer must not hold the mixer peer behind it.
					my $hop = &subs::remote_useragent_maker({ rm => $rm, signatorial => $rm->{'signatorial'}, no_probe => 1 });
					next unless $hop && $hop->{'ua'} && $hop->{'manager'};
					my $res = $hop->{'ua'}->connect_timeout(1)->inactivity_timeout(2)
						->post($hop->{'manager'} . '/manager/volume' => form => \%form)->result;
					$log->info('volume relay to ' . ($rm->{'signatorial'} || '?') . ': ' . ($res ? $res->code : 'no answer')) if $log;
				};
			}
		};
		if ($opts->{'inline'}) {
			# The BLE listener cannot leave the tap to a forked child on the phone:
			# the child was not reaching the mixer. Run it here, bounded.
			eval { $fanout->() };
			$log->error('volume relay: ' . ($@ =~ s/\s+/ /gr)) if $@ && $log;
		}
		else {
			# A tap that waits on this response is its own process on a machine
			# where the watch worker must not sit on a slow peer.
			eval {
				&subprocessor($fanout, { name => 'volume relay', warranty => '30s' });
			};
		}
	}
	$result->{'skipped'} = \@skipped if @skipped;
	$result->{'ok'} = 1 if $applied || @peers;
	unless ($result->{'ok'}) {
		if (!$resolved->{'ok'}) {
			$result->{'error'} = 'unknown_target';
		}
		elsif ($local && defined $level) {
			# A sink was here and refused the level; "no mixer" would be a lie.
			$result->{'error'} = 'the volume could not be set';
		}
		elsif ($local) {
			$result->{'error'} = 'no mixer';
		}
		else {
			$result->{'error'} = 'no target';
		}
	}
	return $result;
}

sub clock_alarm_volume_file {
	my $uuid = shift || 'x';
	$uuid =~ s/[^A-Za-z0-9_\-]//g;
	my $dir = &home('~/.president');
	eval { File::Path::make_path($dir); } unless -d $dir;
	$dir = JawnOS::Platform::Paths::tmp_dir() unless -d $dir;
	return $dir . '/clock_volume_' . $uuid . '.json';
}

# Set the machine's sink to the alarm's Volume and remember the level it was on.
# Returns 1 only when the ring can rely on the sink; a machine with no mixer
# returns 0 and the sox command keeps carrying the percentage.
sub clock_alarm_volume_raise {
	my $alarm = shift;
	return 0 unless ref $alarm eq 'HASH';
	my $uuid = $alarm->{'uuid'} || '';
	return 0 unless length $uuid;
	my $file = &clock_alarm_volume_file($uuid);
	if (-e $file) {
		# A previous ring for this alarm never put the level back (the app was
		# restarted mid-ring). Undo its raised level before saving this one.
		my $old = eval { decode_json(read_file($file)) };
		&clock_system_volume_set(int($old->{'volume'})) if ref $old eq 'HASH' && defined $old->{'volume'};
		unlink $file;
	}
	my $current = &clock_system_volume_get();
	return 0 unless defined $current;
	my $wanted = defined $alarm->{'volume'} ? int($alarm->{'volume'}) : 70;
	# Zero is the mute step the sink can still take; one notch is not silence.
	$wanted = 0 if $wanted < 0;
	$wanted = 100 if $wanted > 100;
	# Write the restore point first, so a failed set cannot leave a raised level
	# with nothing to put back.
	eval { write_file($file, encode_json({ volume => $current, wanted => $wanted, at => &rightNow() })); };
	return 0 unless -e $file;
	unless (&clock_system_volume_set($wanted)) {
		unlink $file;
		return 0;
	}
	return 1;
}

sub clock_alarm_volume_saved {
	my $uuid = shift;
	return 0 unless defined $uuid && length $uuid;
	return -e &clock_alarm_volume_file($uuid) ? 1 : 0;
}

sub clock_alarm_volume_restore {
	my $uuid = shift;
	return 0 unless defined $uuid && length $uuid;
	my $file = &clock_alarm_volume_file($uuid);
	return 0 unless -e $file;
	my $state = eval { decode_json(read_file($file)) };
	unlink $file;
	return 0 unless ref $state eq 'HASH' && defined $state->{'volume'};
	return &clock_system_volume_set(int($state->{'volume'}));
}

# A long-form track is one process; Dismiss kills it through the pid its shell
# wrote when it started. A short chime finishes on its own and has no pid file.
sub clock_alarm_stop_sound {
	my $uuid = shift;
	return 0 unless defined $uuid && length $uuid;
	my $restored = &clock_alarm_volume_restore($uuid);
	my $file = &clock_alarm_pidfile($uuid);
	return $restored unless -e $file;
	my $pid = eval { read_file($file) };
	unlink $file;
	return $restored unless defined $pid;
	$pid =~ s/\D//g;
	return $restored unless length $pid;
	# A stale pid file after a reboot must not kill whatever inherited the number.
	# The player's command line still names play and the sounds directory. An
	# unreadable command line (the process is gone) is the same refusal.
	my $cmdline = JawnOS::Platform::Process::command_line($pid);
	return $restored unless $cmdline =~ /play/ && $cmdline =~ m{public/sounds};
	JawnOS::Platform::Process::signal('TERM', $pid);
	JawnOS::Platform::Process::signal('KILL', $pid);
	return 1;
}

# A ringtone preview is the alarm's own sound, played on this machine for a
# few seconds while the person chooses. It is one process at a time, so
# auditioning the next sound ends the last one.
sub clock_preview_pidfile {
	my $dir = &home('~/.president');
	eval { File::Path::make_path($dir); } unless -d $dir;
	$dir = JawnOS::Platform::Paths::tmp_dir() unless -d $dir;
	return $dir . '/clock_preview.pid';
}

sub clock_preview_stop {
	my $file = &clock_preview_pidfile();
	if (&device_setter() eq 'mobile') {
		&clock_device_broadcast(&app_action('JAWN_CLOCK_PREVIEW'), stop => 1);
	}
	return 0 unless -e $file;
	my $pid = eval { read_file($file) };
	unlink $file;
	return 0 unless defined $pid;
	$pid =~ s/\D//g;
	return 0 unless length $pid;
	# The preview's timeout command line names the player and the sounds
	# directory; a recycled pid after a reboot does not.
	my $cmdline = JawnOS::Platform::Process::command_line($pid);
	return 0 unless $cmdline =~ /play/ && $cmdline =~ m{public/sounds};
	JawnOS::Platform::Process::signal('TERM', $pid);
	JawnOS::Platform::Process::signal('KILL', $pid);
	return 1;
}

sub clock_preview_play {
	my ($sound, $volume) = @_;
	$sound = &clock_valid_alarm_sound($sound) || 'notifications/ring.mp3';
	$volume = 70 unless defined $volume && "$volume" =~ /^\d+$/;
	$volume = 0 if $volume < 0;
	$volume = 100 if $volume > 100;
	&clock_preview_stop();
	if (&device_setter() eq 'mobile') {
		# The app plays it on the alarm channel, as it plays the ring itself.
		&clock_device_broadcast(&app_action('JAWN_CLOCK_PREVIEW'),
			uuid => 'preview',
			file => 'public/sounds/' . $sound,
			volume => $volume,
			ramp => 0,
			loop => 0,
			guard => 10000,
		);
		return 1;
	}
	my $file = &clock_sound_file($sound);
	my $level = sprintf('%.2f', $volume / 100);
	# timeout is the stop that a forgotten preview cannot outlive; the pid file
	# is what a second press, or another sound, uses to end it early.
	my $command = 'timeout 10 play -q -v ' . $level . ' ' . &subs::shell_quote($file) . ' fade t 1';
	my $pidfile = &clock_preview_pidfile();
	eval {
		&subprocessor(sub {
			system('sh', '-c', $command . ' & echo $! > ' . &subs::shell_quote($pidfile));
		}, { name => 'clock preview' });
	};
	return 1;
}

# The phone app is the only device that can wake itself from Doze and put an
# alarm in front of a locked screen. jawn hands it both the next alarm and the
# moment one rings over these short broadcasts; the app's receivers do the rest.
sub clock_device_broadcast {
	my ($action, %extra) = @_;
	return 0 unless &device_setter() eq 'mobile';
	# `am` run by an app UID defaults to user -2 (USER_ALL), which Android
	# refuses without INTERACT_ACROSS_USERS. The house lives in the phone's own
	# user, and the uid names it (u0_aXXX -> 0). Without this the ring, sync,
	# dismiss and timer broadcasts all die with a SecurityException, leaving
	# only the app's own exact wake.
	my $user = int($< / 100000);
	my $command = 'am broadcast --user ' . $user . ' -a ' . $action;
	if (defined $extra{'at'} && "$extra{'at'}" =~ /^\d+$/ && $extra{'at'} > 0) {
		$command .= ' --el at ' . int($extra{'at'});
	}
	foreach my $key ( qw/uuid label app file play nfc_action reason/ ) {
		my $value = $extra{$key};
		next unless defined $value && length $value;
		$command .= ' --es ' . $key . ' ' . &subs::shell_quote($value);
	}
	foreach my $key ( qw/volume ramp loop guard snooze nfc stop/ ) {
		my $value = $extra{$key};
		next unless defined $value && "$value" =~ /^-?\d+$/;
		$command .= ' --ei ' . $key . ' ' . int($value);
	}
	eval {
		&subprocessor(sub { `$command`; }, { name => 'clock device broadcast' });
	};
	return 1;
}

1;
