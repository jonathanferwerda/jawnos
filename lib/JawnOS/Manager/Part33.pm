package Manager;

# Manager helpers, part 33 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use JawnOS::AuthPolicy ();

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;
use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, %fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# Per-worker throttle for the "vault unreadable, session kept" line: one line a
# minute per caller, so a quiet failure is visible without flooding the log.
my %vault_kept_seen;

# The session gate's positive answer, held per worker for at most five seconds.
# A live tab asks the gate several times a second, and the answer - this person
# and this device are active, no padlock row, the vault key matches - does not
# change between two such requests. Keeping it turns the full pass into a memo
# hit. The bound is the security cost, and it is deliberate: a lock, a
# revocation or a vault change lands on the first request after the window
# (never on an idle screen, which is past the session's own 5.1s freshness limit
# and always takes the full pass). Only an admitted answer is stored, so a memo
# can never keep someone out; it can only admit for up to five extra seconds.
# Key: person, device, source, ticket and vault - a different trust misses it.
our %session_gate_fast_memo;

# The live snapshot gives every fiat pair and every coin in one read: a code's
# rate is the reporting currency per one unit, so the pair is the ratio of the
# two. While no snapshot exists yet, the old calculator's static formulas answer.
sub measure_currency_conversions($key, $value, $units) {
	my $snap = &subs::crypto_rates_read();
	my $table = $snap->{'rates'} || {};
	my $from = $table->{uc $key};
	my @order = ( &subs::crypto_report_currency(), qw/USD EUR GBP JPY CNY AUD CHF MXN INR BRL/,
		( @{ &subs::crypto_enabled_assets() } ),
		( map { $_->{'code'} } @{ &subs::crypto_fiat_table() } ),
		( map { $_->{'code'} } @{ &subs::crypto_assets() } ) );
	my (@codes, %seen);
	foreach my $c ( @order ) {
		next unless defined $c && length $c;
		my $code = uc $c;
		next if $seen{$code}++;
		push @codes, $code;
	}
	my ($edges, @rows);
	foreach my $to ( @codes ) {
		next if $to eq uc $key;
		my $rate;
		if ( defined $from && $from > 0 && defined $table->{$to} && $table->{$to} > 0 ) {
			$rate = $from / $table->{$to};
		}
		else {
			$edges ||= &measure_conversion_edges($units);
			$rate = &measure_conversion_factor($edges, $key, $to);
		}
		next unless defined $rate && $rate > 0 && $rate < 1e15;
		my $v = $value * $rate;
		push @rows, { unit => $to, name => &measure_unit_name($to, $units->{$to}), value => 0 + $v, text => &measure_value_text($v, $to, 1) };
		last if scalar @rows >= 30;
	}
	return \@rows;
}

sub measure_unit_conversions($key, $def, $value, $units) {
	my %type = map { $_ => 1 } @{ $def->{'types'} || [] };
	my @order = qw/mm cm m km in ft mi mL L tsp tbsp cup pint gal oz g mg kg lb C F/;
	my %pref;
	my $i = 0;
	$pref{$_} = $i++ for @order;
	my @targets = grep {
		$_ ne $key && ref $units->{$_} eq 'HASH'
			&& !&currency_unit($_)
			&& grep { $type{$_} } @{ $units->{$_}->{'types'} || [] }
	} keys %{$units};
	@targets = sort { ($pref{$a} // 999) <=> ($pref{$b} // 999) || $a cmp $b } @targets;
	my $edges = &measure_conversion_edges($units);
	my $temp = $type{'temperature'} ? 1 : 0;
	my @rows;
	foreach my $to ( @targets ) {
		my $v;
		if ($temp) { $v = &measure_temperature_convert($key, $to, $value); }
		else {
			my $factor = &measure_conversion_factor($edges, $key, $to);
			$v = $value * $factor if defined $factor;
		}
		next unless defined $v && $v == $v && abs($v) < 1e15;
		push @rows, { unit => $to, name => &measure_unit_name($to, $units->{$to}), value => 0 + $v, text => &measure_value_text($v, $to, 0) };
	}
	return \@rows;
}

sub measure_conversion_rows($unit, $value) {
	my $units = &measures_all();
	my ($key, $def) = &measure_unit_resolve($unit, $units);
	if (!defined $key) {
		# a coin or a fiat code is not in the units registry, but the snapshot
		# knows both
		my $asset = &subs::crypto_asset(uc($unit || ''));
		if ($asset) {
			$key = uc $asset->{'code'};
			$def = { name => $asset->{'name'}, types => [ 'currency' ], symbol => $asset->{'symbol'} || '' };
		}
		else {
			my $fiat = &subs::crypto_fiat(uc($unit || ''));
			if ($fiat) {
				$key = uc $fiat->{'code'};
				$def = { name => $fiat->{'name'}, types => [ 'currency' ] };
			}
		}
	}
	return { ok => 0 } unless defined $key && ref $def eq 'HASH';
	$value = 0 unless defined $value && $value =~ /^-?\d/;
	my $rows = &currency_unit($key)
		? &measure_currency_conversions($key, $value, $units)
		: &measure_unit_conversions($key, $def, $value, $units);
	return { ok => 0, unit => $key } unless scalar @{$rows};
	my $type = '';
	if (&currency_unit($key)) { $type = 'currency'; }
	elsif (ref $def->{'types'} eq 'ARRAY' && scalar @{$def->{'types'}}) { $type = $def->{'types'}->[0]; }
	return {
		ok => 1,
		unit => $key,
		type => $type,
		name => &measure_unit_name($key, $def),
		value => 0 + $value,
		text => &measure_value_text($value, $key, &currency_unit($key)),
		rows => $rows,
	};
}

sub manager_file_maker($session_name = '') {
	my ($my_name,$hostname,$hostnamer,$database);
	(undef,$database) = &subs::database_grabber();
	$hostname = &subs::machine_hostname();
	$hostnamer = eval { return &subs::db_select('devices', ['name'], { hostname => $hostname } )->hash->{name} };
	$my_name = $session_name || &subs::setting_grabber({ app => 'me', setting => 'my_name' });
	# The computer segment is this machine's own name, never the mesh-synced
	# me/computer_name: a shared setting made two machines answer to one durable
	# id, so a device's stored homebase matched neither and nobody held its link.
	return &subs::machine_file_from(($my_name || $hostnamer || ''), $database, &subs::machine_name(), $hostname);

};

sub lock_screen($c) {
	if ($c) {
		my $authentication = $c->session('authentication');
		if (-e $database && $device eq 'mobile') {
		}
	}
}

sub unlock_screen($c) {
	my $authentication = $c->session('authentication');
	if (-e $database && $device eq 'mobile') {
		# The app runs BiometricPrompt (an Activity flow) and answers in
		# termux-fingerprint's shape; a cancellation is an answer, not a reason to
		# ask again.
		my $fingerprint = &subs::device_call('auth.fingerprint', { reason => 'Unlock JawnOS' }) || {};
		if (ref $fingerprint eq 'HASH') {
			if (($fingerprint->{'auth_result'} || '') eq 'AUTH_RESULT_SUCCESS') {
				$c->session('authentication' => 'approved');
			}
			else {
				$c->session('authentication' => 'rejected');
			}
		}
	}
}

sub app_gate_shadow_log {
	my ($c, $path) = @_;
	my $method = $c->req->method || 'GET';
	my $remote = $c->tx->remote_address || '?';
	my $key = $method . "\x1f" . $path . "\x1f" . $remote;
	my $now = &subs::rightNow();
	return if defined $app_gate_shadow_seen{$key} && $now - $app_gate_shadow_seen{$key} < 60000;
	# a long-lived worker must not keep a key for every path a scanner invents
	%app_gate_shadow_seen = () if keys(%app_gate_shadow_seen) > 1024;
	$app_gate_shadow_seen{$key} = $now;
	$log->info('app gate shadow: would deny ' . $method . ' ' . $path . ' from ' . $remote);
}

# A Dingaling is the house asking who is at the door, so it is news only from
# a caller the house cannot place. This machine is 'Me'; an established browser
# tab (approved, or a session this house already revoked) is a person it knows;
# and a linked machine on the signed peer rail is a house call. That last one is
# not obvious: a relay carries the caller's stored cookie, and when the audit
# left a peer's session 'rejected' (or still 'pending'), every retry fell into
# the visitor branch and rang the house on each pass - the throttle capped it at
# one per five minutes, which is still a Dingaling every few minutes for weeks.
# A rejected cookie is a reason to re-verify the peer, never a reason to treat a
# linked machine as a stranger: peer_verify proves it far better than a cookie.
sub dingaling_is_news($c, $visitor, $authentication, $peer_call) {
	return 0 if ($visitor || '') eq 'Me';
	return 0 if $peer_call;
	return 0 if $c->stash('browser_tab_id')
		&& (($authentication || '') eq 'approved' || ($authentication || '') eq 'revoked');
	return 1;
}

# A linked machine is the house's own, even when a particular request cannot
# show its key. A peer session that was minted over the signed rail is still
# that machine after its warranty lapses, and a relay whose stored cookie has
# gone stale still names a roster row by the address that row pins. Matching a
# rostered address is not authentication and grants nothing - the Dingaling is
# only an alert - but ringing the house for a machine it already enrolled is the
# false positive this test removes. An address no enrolled row knows, or a peer
# row with no pinned key, is still news.
sub dingaling_known_machine($c, $visitor) {
	$visitor = '' unless defined $visitor;
	# The durable identity of a machine is its signatorial, not the address it
	# happens to hold today: a tailnet or LAN address changes, and two machines
	# can hold one address at different times. A relay names the machine that
	# sent it (source_signatorial, and relay_from on a flood); a peer session
	# names its signer. If the request names a machine, that name decides: an
	# enrolled row places it even when the address its row last pinned is stale,
	# and a name no row knows is a stranger whatever address it arrives from.
	my $named = 0;
	if ($c) {
		# A peer session was authenticated when it was minted; an expired
		# warranty is not the machine becoming a stranger.
		if (($c->session('peer') || '') eq '1') {
			my $sig = $c->session('peer_signatorial') || '';
			if (length $sig) {
				$named = 1;
				my $self = eval { &subs::db_select('remote_machines', undef, { signatorial => $sig })->hash };
				return 1 if $self;
			}
		}
		# Read each in scalar context: a repeated param would answer a list here,
		# and the loop would then be fed somebody else's extra values.
		my $source_sig = $c->param('source_signatorial');
		my $relay_from_sig = $c->param('relay_from');
		foreach my $sig ( $source_sig, $relay_from_sig ) {
			next unless defined $sig && !ref $sig && length $sig;
			$named = 1;
			# A signatorial is a hex name, never a path or a display name.
			next unless $sig =~ /^[0-9a-f]{16,64}$/i;
			# peer_roster_row resolves a direct row or a hub mirror copy, and
			# carries the key a restore or an older sync left off the row. The
			# signatorial is the identity here; the pinned key is what auth uses,
			# and the Dingaling is only an alert - a row that lost its key still
			# names the machine, and ringing the house for it is the false
			# positive this test removes.
			my $row = eval { &subs::peer_roster_row($sig) };
			return 1 if $row;
		}
	}
	# A named caller is answered by that name alone. Falling back to the address
	# here would suppress the ding for a stranger that named itself but happens
	# to hold an enrolled machine's old address - the very reuse the signatorial
	# test exists to avoid.
	return 0 if $named;
	return 0 unless length $visitor;
	# A request that names no machine (a browser, a legacy caller) still gets the
	# old answer: the roster row that pins the address or durable name it offers.
	return &subs::peer_machine_for_address($visitor) ? 1 : 0;
}

sub authentication_passer($c) {
	my $server_time = &subs::rightNow();

	# The path is asked for by several checks below (the app gate, the bootstrap
	# door, the padlock gate), so read it once. A public path is answered by
	# app_public_path alone: the gate lets it through whatever the policy says,
	# so the two settings reads behind app_access_mode are skipped for every
	# asset and public page instead of being paid on each of them.
	my $app_path = $c->req->url->path->to_string;
	# A plain loopback WebSocket cannot carry the Secure session cookie; the
	# page-supplied ws_token restores the session before this gate reads it,
	# so the socket passes the same gate the page did.
	if ($app_path =~ m{/(?:mail|manager|observer)/ws\z}) {
		&ws_plain_auth($c);
	}
	my $app_public = &app_public_path($app_path) ? 1 : 0;
	# A live boot belongs to whoever is at the machine: its own loopback (the
	# desktop app's view) is the house, so it opens the manager without a
	# ticket or code. This is the live image only - an installed disk has the
	# flag removed, and a remote caller is never loopback.
	my $live_local = (($config->{'live'} // '') && $c->tx->local_address eq $c->tx->remote_address) ? 1 : 0;
	if ($live_local && ($c->session('authentication') || '') ne 'approved') {
		my ($ldb,$ldatabase) = &subs::database_grabber();
		if ($ldb && $ldatabase) {
			my $lsuds = eval { &subs::suds_grabber() } || '';
			$c->session('authentication' => 'approved');
			$c->session('database' => $ldatabase);
			$c->session('suds_id' => $lsuds ? &subs::suds_id($lsuds) : 'live-local');
			$c->session('warranty' => &subs::forever_warranty());
			$c->session('server_time' => &subs::rightNow());
			$c->session('name' => &subs::setting_grabber({ app => 'me', setting => 'name' }) || 'Me');
			# The person at a live machine is the house: the wrench (Configure)
			# and Security are citizen desks, and a resident session opened them
			# as a denial page, so the live image could not configure itself.
			$c->session('privilege' => 'citizen');
			$c->session('role' => 'citizen');
			$c->session('source' => 'local_ticket');
			$c->session('bootstrap' => undef);
			$c->session('peer' => undef);
		}
	}
	# The live-local session carries a forever warranty, so a cookie minted
	# before this rule would keep its old resident privilege for good. Upgrade
	# it on the same loopback: the machine in someone's hands is the house, and
	# Configure and Security are citizen desks. A denial or a blacklist is a
	# deliberate refusal and is left alone.
	if ($live_local
		&& ($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') =~ /\A(?:resident|guest)?\z/) {
		$c->session('privilege' => 'citizen');
		$c->session('role' => 'citizen');
		$c->session('source' => 'local_ticket');
	}
	# Ensure the app columns exist before anything asks for them, public path or
	# not. It is a no-op after the first call in a worker.
	&app_schema_ensure();
	my $app_mode = ($app_public || $live_local) ? 'off' : &app_access_mode();

	# The app gate runs before the login gate: a browser must not be handed the
	# manager's login page or any private route at all. The public homepage,
	# store and the embedded devices' own token rail are allowed through.
	# app_session_ok/app_peer_ok are memoised here rather than called twice: a
	# peer session's proof costs a roster read, and the bootstrap door below asks
	# the same two questions.
	my ($app_session, $app_peer);
	if ($app_mode ne 'off') {
		# The Gate is the front door for a person without an app key. A browser
		# that has not signed in must be able to see it, because the passkey is
		# the login that then admits the session (webauthn=1). An approved
		# session with no passkey is still refused, so the app-only rule holds.
		my $gate_only = ($app_path eq '/manager' && (($c->session('authentication') || '') ne 'approved')) ? 1 : 0;
		unless (($app_session = &app_session_ok($c)) || ($app_peer = &app_peer_ok($c)) || $c->session('webauthn') || $gate_only) {
			if ($app_mode eq 'enforce') {
				$c->render(template => 'app_required', layout => undef,
					device_uuid => ($c->session('device_uuid') || ''),
					signatorial => &subs::signatorial_designer());
				return;
			}
			&app_gate_shadow_log($c, $app_path);
		}
	}

	# A password-only login from off the machine is a bootstrap session: it may
	# pair a device, restore a backup or recover, but never open the manager.
	# This holds even when app_access is off, so the password cannot reopen the
	# door the app gate would otherwise leave open.
	if (($c->session('bootstrap') || '') eq '1'
		&& !$app_public
		# A live boot is the machine in someone's hands: its own loopback login
		# (the printed unlock code, or the local ticket route) may open the
		# manager. An installed disk has the live flag removed.
		&& !(($config->{'live'} // '') && $c->tx->local_address eq $c->tx->remote_address)
		&& !($app_session //= &app_session_ok($c))
		&& !($app_peer //= &app_peer_ok($c))) {
		$c->render(template => 'app_required', layout => undef,
			device_uuid => ($c->session('device_uuid') || ''),
			signatorial => &subs::signatorial_designer());
		return;
	}

	my $person_uuid = $c->session('person_uuid') || '';
	my $device_uuid = $c->session('device_uuid') || '';
	# What the memo below answers for: this person, on this device, through this
	# source, with this ticket and vault. A different trust is a different
	# question and misses the memo.
	my $gate_memo_key = join "\x1f", map { defined $_ ? $_ : '' } (
		$person_uuid, $device_uuid,
		($c->session('source') || ''), ($c->session('ticket_uuid') || ''), ($c->session('suds_id') || ''),
	);
	# The principal's two roster rows are read once: the fast path needs them to
	# admit the request, and the full pass below would otherwise read the same
	# two rows again to reach the same answer.
	my $principal_active;
	# The padlock settings the fast path may read; the full pass below reuses
	# them rather than paying for the same two rows twice.
	my $pres_settings;

	# A session that was approved and is now refused is the one event worth a
	# line: it is the lapse the refresh probe cannot see, because the Gate is a
	# different document and the probe's own script is not on it. Record why
	# here, before the cookie is rewritten to revoked, so the next lapse is
	# explainable instead of guesswork.
	my $session_was_approved = (($c->session('authentication') || '') eq 'approved') ? 1 : 0;
	my $session_server_time = $c->session('server_time') // 0;
	my $gate_reason = '';
	my $vault_unreadable_kept = 0;

	# A cookie that is present but yields no session did not necessarily fail
	# one of the checks below: an anonymous browser the Gate has already answered
	# has an empty session too. Only a cookie that will not decrypt names the
	# "different signing key, or corrupt cookie" fault, and asking Mojo's own
	# decryptor (the one load uses) is what tells the two apart. A false positive
	# here sent a laptop diagnosis down the wrong path (2026-12), so name it on
	# the page load and an XHR, not on every asset that carries the cookie.
	my $cookie_name = eval { $c->app->sessions->cookie_name } // '';
	my $present_cookie = length $cookie_name ? $c->cookie($cookie_name) : undef;
	my $cookie_readable = 0;
	if (defined $present_cookie && length $present_cookie) {
		my $method = eval { $c->app->sessions->encrypted } ? 'encrypted_cookie' : 'signed_cookie';
		my $value = eval { $c->$method($cookie_name) };
		$cookie_readable = (defined $value && length $value) ? 1 : 0;
	}
	if (!$session_was_approved && !defined $c->session('authentication')
		&& defined $present_cookie && length $present_cookie && !$cookie_readable) {
		my $xhr = (($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i) ? 1 : 0;
		if ($xhr || $app_path eq '/manager') {
			$log->info('session gate: cookie-unreadable '
				. ($c->req->method || 'GET') . ' ' . $app_path
				. ' from ' . ($c->tx->remote_address || '?')
				. ' answer=' . ($xhr ? 'xhr' : 'gate'));
		}
	}

	my $authentication = $c->session('authentication') || 'revoked';
	if ($c->session('authentication') eq 'denial' || $c->session('reject_count') > 3 || ($c->stash('no') && $c->stash('no') == 1)) {
		my $denial = $c->render(template => 'guest_layouts/denial', message => '... access denied.');
		$c->session('authentication' => 'denied');
		$authentication = 'denial';
		$c->rendered;
		return;
	}

	# The memo: a positive answer for this same trust inside the last five
	# seconds needs no reads. The session must still be alive by its own clock
	# (5.1s), so a screen that has gone quiet always takes the full pass below.
	my $gate_fresh = ($authentication eq 'approved' && $c->session('server_time') > $server_time - 5100) ? 1 : 0;
	if ($gate_fresh && &subs::session_gate_memo_fresh($session_gate_fast_memo{$gate_memo_key}, $server_time, 5000)) {
		$c->session('server_time' => $server_time)
			if &JawnOS::AuthPolicy::session_stamp_due($c->session('server_time'), $server_time);
		my $warranty_now = $c->session('warranty');
		my $warranty_next = &subs::session_warranty_slide($warranty_now, $c->session('warranty_span'), $server_time);
		$c->session('warranty' => $warranty_next)
			if defined $warranty_next && &JawnOS::AuthPolicy::session_value_changed($warranty_now, $warranty_next);
		return $authentication;
	}
	elsif ($authentication eq 'approved' && $c->session('server_time') > $server_time - 5100
		&& ($principal_active = &subs::session_principal_active($person_uuid, $device_uuid))
		&& do {
			# Read the padlock settings here, once: the full pass would read the
			# same two rows. With no 'general' context no house lock can be up, so
			# the security row need not be read at all.
			$pres_settings = &subs::settings_grabber({ app => '__president', settings => [ 'padlock_contexts', 'pl_time' ], benign => 1 });
			my $contexts = eval { decode_json $pres_settings->{'padlock_contexts'} } || [];
			!(&JawnOS::AuthPolicy::padlock_contexts_general($contexts)
				&& &JawnOS::AuthPolicy::padlock_row_cache_fetch($server_time, sub {
					return &subs::db_query('select * from security where level = ?', 'padlock')->hashes->[0];
				}))
		}) {
		# This path still consults the padlock row (through the worker's bounded
		# cache); the memo above is the one place a padlock can be up to five
		# seconds behind. It re-checks at least every five seconds, so a locked
		# screen that keeps a request in flight is no longer let through forever
		# ("I locked it and still have full access").
		$c->session('server_time' => $server_time)
			if &JawnOS::AuthPolicy::session_stamp_due($c->session('server_time'), $server_time);
		# A session in use earns a fresh warranty: the span it was minted with
		# moves the deadline forward on every request, so an active tab never
		# lapses under the person. A session minted before spans were stored has
		# none and keeps the deadline it already had.
		my $warranty_now = $c->session('warranty');
		my $warranty_next = &subs::session_warranty_slide($warranty_now, $c->session('warranty_span'), $server_time);
		$c->session('warranty' => $warranty_next)
			if defined $warranty_next && &JawnOS::AuthPolicy::session_value_changed($warranty_now, $warranty_next);
		return $authentication;
	}

	$c->session('server_time' => $server_time)
		if &JawnOS::AuthPolicy::session_stamp_due($c->session('server_time'), $server_time);
	my $dob = $c->session('database');
	my $name = $c->param('name');
	my $warranty = $c->session('warranty');

	my $visitor = $c->tx->local_address eq $c->tx->remote_address ? 'Me' : ($c->param('manager_file') || $c->tx->remote_address);
	my $string = $app_path;
	# A linked machine that proved itself on the signed peer rail is a house
	# call, whatever its stored session says. app_peer_ok is memoised on the stash
	# after the app gate, so this asks a second time only when the gate was off.
	# A roster machine whose proof is missing - an expired peer session, a stale
	# relay cookie - is placed by dingaling_known_machine below.
	my $peer_call = $c->stash('peer_verified_key') || ($app_peer // &app_peer_ok($c));
	# The Dingaling is for a visitor at the door, not the person at the machine:
	# a local session's own WebSocket and media-lock polls would otherwise ring
	# the house every few minutes. Remote visitors still get the throttled alert
	# below; a request that already carries its tab and session is not news.
	if (&dingaling_is_news($c, $visitor, $authentication, $peer_call)
		&& !&dingaling_known_machine($c, $visitor)) {
		# Not every retry deserves a Dingaling: a browser reconnecting after a
		# network change hammers this, so alert at most once per visitor per
		# few minutes. The cache row is the throttle stamp (local, unsynced).
		my ($db,$database) = &subs::database_grabber();
		my $now = &subs::rightNow();
		my $seen = $db ? &subs::db_query('select server_time from cache where context=? and uuid=? order by server_time desc limit 1', 'dingaling', $visitor)->hashes->[0] : undef;
		unless ($seen->{'server_time'} && $seen->{'server_time'} > $now - 300000) {
			if ($db) {
				&subs::db_query('delete from cache where context=? and uuid=?', 'dingaling', $visitor);
				&subs::db_query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)', $visitor, 'dingaling', '__president', $now, $now);
			}
			# Name it on the machine that rings: the notification carries the
			# visitor and the path, but only each host's own log can say *this*
			# machine is the one minting them - the fact that finally finds a
			# peer every other host already suppresses.
			$log->info('dingaling from ' . $visitor . ' ' . $string . ' auth=' . ($authentication || '-')) if $log;
			&notification_sender({ app => 'customs', role => 'citizen', type => 'authentication', title => 'Dingaling', message => $visitor . ' ' . $string, image => "/images/make believe/lock.png" },$dob);
		}
	}
	if (! -e $dob) {
		$authentication = "revoked";
		$gate_reason = 'database-missing';
	}
	else {
		my ($db,$database,$sql) = &subs::database_grabber();
		my $current_suds = eval { &subs::suds_grabber() };
		my $suds_id = $c->session('suds_id');
		# A live loopback session has no vault key to compare yet; its desk is
		# local and the encrypted features ask for the code when they need it.
		my $suds_ok = $live_local || ($current_suds && $suds_id && secure_compare($suds_id, &subs::suds_id($current_suds)));
		if (!$suds_ok) {
			if (!$current_suds && $suds_id) {
				# An unreadable vault is not a changed key. A machine whose key
				# file or home is briefly unavailable would otherwise send every
				# live session to the Gate on the next request - the fast path is
				# skipped whenever a padlock row exists, so one failed read is
				# enough. Keep the session, let the encrypted features fail on
				# their own, and record the condition below. A vault that reads
				# and differs still revokes.
				$vault_unreadable_kept = 1;
			}
			else {
				$authentication = 'revoked';
				$gate_reason ||= !$current_suds ? 'vault-unreadable'
					: !$suds_id ? 'session-has-no-suds'
					: 'vault-changed';
			}
		}
		# a device/person session lives only while its roster row does: revoking
		# either revokes the cookie at the next check. The fast path above reads
		# the same two rows, so reuse its answer instead of asking again.
		unless (defined $principal_active) {
			$principal_active = &subs::session_principal_active($person_uuid, $device_uuid);
		}
		unless ($principal_active) {
			$authentication = 'revoked';
			$gate_reason ||= 'person-inactive'
				if defined $person_uuid && length $person_uuid && !&subs::person_active($person_uuid);
			$gate_reason ||= 'device-inactive'
				if defined $device_uuid && length $device_uuid && !&subs::device_active($device_uuid);
			$gate_reason ||= 'principal-inactive';
		}
		# benign: the two values are all this needs, and the uuid ensure that
		# settings_grabber would otherwise run is a write check that also flushed
		# the per-request setting memo on every request. The fast path above may
		# already have read the same two rows; reuse that answer.
		$pres_settings ||= &subs::settings_grabber({ app => '__president', settings => [ 'padlock_contexts', 'pl_time' ], benign => 1 });
		my $padlock_sightings = eval { return decode_json $pres_settings->{'padlock_contexts'} } || [];
		my $padlock = [];
		my $padlock_time = $server_time;
		my $padlock_state;
		if ( &JawnOS::AuthPolicy::padlock_contexts_general($padlock_sightings) ) {
			# the fast path may already have read the row into the worker cache;
			# otherwise the bounded cache reads it once for this worker.
			my $padlock_row = &JawnOS::AuthPolicy::padlock_row_cache_fetch($server_time, sub {
				return &subs::db_query('select * from security where level = ?', 'padlock')->hashes->[0];
			});
			$padlock = $padlock_row ? [ $padlock_row ] : [];

			my $activity_timeout = &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) || '-2h';
			$activity_timeout = &subs::time_abbrev_translator($activity_timeout);

			# A missing stamp means this machine has never been locked since the
			# gate was set - open, not an expired lock (the same rule
			# padlock_global_locked applies). Treating undef as 0 made every
			# request look expired and started a lock out of nothing.
			my $pl_raw = $pres_settings->{'pl_time'};
			$padlock_time = (defined $pl_raw && length $pl_raw)
				? (&padlock_time_value(undef, $pl_raw) || 0)
				: $server_time;

			# What this request has already learned about the lock. The gate
			# helpers below ask the same questions; handing them this answer
			# keeps them from re-reading the row and re-decoding the contexts.
			$padlock_state = { row => $padlock->[0], contexts => $padlock_sightings };
			$c->stash('pl_time' => $padlock_time);
		}

		my $locked_now = 0;
		if ($c->session('authentication') eq 'approved' && scalar @{$padlock} > 0) {
			# the house-wide inactivity timer: only when the global stamp expired,
			# and not for a screen that was opened after a whole-house lock
			my $did_lock = 0;
			if ($server_time > $padlock_time) {
				my $dev = $device_uuid;
				my $until = $dev ? &padlock_device_until($dev) : 0;
				# An unlocked screen has its own future stamp. A screen that is
				# already locked (no stamp, or a past one) must not run the lock
				# again: the whole-house branch re-stamps pl_time = now, so the
				# very next request saw it expired and closed the same windows
				# again - a table with no fingerprint, sitting on a manager
				# page, did exactly that on every poll. Answer the gate; do not
				# re-lock what is already locked.
				my $already = ($until && $until > $server_time) ? 1 : (&padlock_locked_now($c, $dev, $padlock_state) ? 1 : 0);
				unless ($already) {
					# A lock write changes the state the cache describes; do not let
					# the next request read a stale row.
					&JawnOS::AuthPolicy::padlock_row_cache_clear();
					$did_lock = &lock_session($c);
				}
			}
			# The request that meets the expired timer is the one that locked:
			# gate it now. lock_session stamps pl_time = now, so re-checking the
			# clock a moment later could still read it as open and render the
			# page, with the lock overlay arriving after it had painted.
			$locked_now = $did_lock ? 1 : &padlock_locked_now($c, $device_uuid, $padlock_state);
			if ($locked_now) {
				my $gate_path = $app_path;
				if (!&padlock_gate_allows($gate_path)) {
					if (&padlock_gate_mode() eq 'enforce') {
						&padlock_gate_answer($c);
						return;
					}
					&padlock_gate_shadow($c);
				}
			}
		}
		if (!$locked_now && $c->session('source') eq 'ticket' && $c->session('authentication') eq 'approved') {
			my $tick = &subs::db_query('select * from tickets where uuid=?', $c->session('ticket_uuid') );
			my $ticket = $tick->hashes->[0];
			$c->stash('debriefer' => $ticket->{'debriefer'});
			if ($c->session('server_time') < $ticket->{'server_time'}) {
				# a legacy ticket may still carry the key; a retired one carries
				# nothing and the machine's vault is the key
				my $suds;
				if ($ticket->{'suds'}) {
					my $secretive = $ticket->{'secret'};
					# Decode in Perl: the row is data, and a shell would expand
					# $(...) inside the quotes (see box_office_misc).
					my $ver = url_unescape decode_base64($secretive // '');
					my $ts = &subs::note_decrypter($ticket->{'password'},$ver);
					my $sj = decode_json $ts;
					$suds = &subs::note_decrypter($sj->{'p'}, $ticket->{'suds'});
					chomp $suds if $suds;
				}
				$suds ||= eval { &subs::suds_grabber() };
				&subs::vault_seed($suds) if $suds;
				$c->session('suds_id' => &subs::suds_id($suds)) if $suds;
				$c->session('server_time' => $server_time)
					if &JawnOS::AuthPolicy::session_stamp_due($c->session('server_time'), $server_time);
				$authentication = 'approved';
			}
			if ($ticket->{'warranty'} <= $server_time || $ticket->{'status'} ne 'active') {
				$authentication = 'revoked';
				$gate_reason ||= ($ticket->{'status'} ne 'active')
					? 'ticket-' . ($ticket->{'status'} || 'missing')
					: 'ticket-warranty';
			}
			else {
				$c->session('warranty' => $ticket->{'warranty'})
					if &JawnOS::AuthPolicy::session_value_changed($c->session('warranty'), $ticket->{'warranty'});
			}

		}
		elsif ($c->session('warranty') < $server_time) {
			$authentication = 'revoked';
			$gate_reason ||= 'warranty-expired';
		}
		elsif ($authentication eq 'approved') {
			# Still inside the warranty: earn a fresh span, so a session in use
			# does not lapse at a fixed deadline. The expired case above was
			# caught and is never revived here.
			my $warranty_now = $c->session('warranty');
			my $warranty_next = &subs::session_warranty_slide($warranty_now, $c->session('warranty_span'), $server_time);
			$c->session('warranty' => $warranty_next)
				if defined $warranty_next && &JawnOS::AuthPolicy::session_value_changed($warranty_now, $warranty_next);
		}
		# Every check above passed for this trust (a device session and a ticket
		# session reach different branches): the next few seconds can take the
		# same answer without the reads. A refusal or a locked request is never
		# stored, so the memo cannot keep someone out; a lock, a revocation or a
		# vault change is at most five seconds late.
		if ($authentication eq 'approved' && !$locked_now) {
			%session_gate_fast_memo = () if keys(%session_gate_fast_memo) > 256;
			$session_gate_fast_memo{$gate_memo_key} = { at => $server_time };
		}
	}
	# An unreadable vault keeps the session, so it never reaches the lapse log
	# above; say it here, throttled per caller, or the condition would be
	# invisible on a machine that is quietly serving from a failed read.
	if ($vault_unreadable_kept && $session_was_approved) {
		my $xhr = (($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i) ? 1 : 0;
		if ($xhr || $app_path eq '/manager') {
			my $now = &subs::rightNow();
			my $key = ($c->tx->remote_address || '?') . '|' . ($c->session('device_uuid') || $c->session('person_uuid') || '');
			if (!defined $vault_kept_seen{$key} || $now - $vault_kept_seen{$key} > 60000) {
				$vault_kept_seen{$key} = $now;
				my $stale = $session_server_time ? int(($server_time - $session_server_time) / 1000) : -1;
				$log->info('session gate: vault-unreadable (kept) '
					. ($c->req->method || 'GET') . ' ' . $app_path
					. ' from ' . ($c->tx->remote_address || '?')
					. ' source=' . ($c->session('source') || '-')
					. ' stale=' . $stale . 's'
					. ' answer=' . ($xhr ? 'xhr' : 'gate'));
			}
		}
	}
	# One line per lapse, before the cookie is rewritten. Only a session that had
	# been approved is news: a cookieless request has no session to lose, and
	# logging those would bury the event (the app gate shadow already covers the
	# first visit). The detail names the failed check, the source, whether a
	# principal was carried, and how stale the session was - the four things
	# that decide which clock or row removed it.
	if ($session_was_approved && $authentication ne 'approved' && length $gate_reason) {
		my $stale = $session_server_time ? int(($server_time - $session_server_time) / 1000) : -1;
		my $answer = (($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i) ? 'xhr' : 'gate';
		$log->info('session gate: ' . $gate_reason
			. ' ' . ($c->req->method || 'GET') . ' ' . $app_path
			. ' from ' . ($c->tx->remote_address || '?')
			. ' source=' . ($c->session('source') || '-')
			. ' person=' . (defined $person_uuid && length $person_uuid ? 'yes' : 'no')
			. ' device=' . (defined $device_uuid && length $device_uuid ? 'yes' : 'no')
			. ' stale=' . $stale . 's'
			. ' answer=' . $answer);
	}
	unless ($authentication eq 'approved') {
		# A linked machine that proved its pinned key is the house calling, not a
		# person whose cookie lapsed. The app gate and the resident scope already
		# admit that proof; the login gate did not, so a relay from a peer whose
		# stored session had expired was answered with the Gate page - a 200, which
		# the status-blind relay counted as delivered, and the row waited for the
		# next sync. Let the proved machine through for this request without
		# rewriting its cookie; the tier and scope checks above still decide which
		# surfaces it reaches, and an explicit denial below still refuses.
		return 'approved' if $peer_call;
		$c->session('authentication' => 'revoked');
		$c->session('bti', $c->stash('browser_tab_id'))
			if &JawnOS::AuthPolicy::session_value_changed($c->session('bti'), $c->stash('browser_tab_id'));
		my $restore_list = [];
		$c->session('database' => undef);
		$c->session('suds_id' => undef);
		unless (-e $database) {
			if ($c->param('restore_list')) {
				my $list = $c->param('restore_list');
				$restore_list = &subs::restore_list($list);
				@{$restore_list} = grep { $_->{'filename'} =~ /enc$/gi } @{$restore_list};
			}
		}
		# An XHR that meets the gate is answered JSON, not the Gate page: a stale
		# session cookie - the cookieless request a webview sends as it wakes - that
		# came back as HTML was parsed as data and froze the viewer (appts became
		# undefined, so the poll threw and the pan threw). A 401 lets the caller see it.
		if (($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i) {
			$c->res->code(401);
			$c->render(json => { error => 'session lapsed', authentication => 'revoked' });
			$c->rendered;
			return;
		}
		if ($c->param('neighbour')) {
			$c->render(json => { name => $name, purpose => $device, 'restore_list' => $restore_list, signatorial => &subs::signatorial_designer() });
		}
		else {
			$c->render(
				template => 'gate',
				layout => 'gate',
				restore_list => $restore_list,
				webauthn_available => (scalar @{ &webauthn::credentials() } ? 1 : 0),
				# no home path on the gate: shown before anyone has signed in
				start_dir => '',
				config => { 'gate' => {'background_colour' => $config->{'gate'}->{'background_colour'} } },
			);
		}
		return $authentication;
	}
	return $authentication;
}

1;
