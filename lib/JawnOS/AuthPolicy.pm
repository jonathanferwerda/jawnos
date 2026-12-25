package JawnOS::AuthPolicy;

# The authorisation decisions that used to be open-coded in two drifting lists.
#
# The login gate in perl/hooks.pl decided whether to run its pass with one giant
# `unless (...)` of paths; the app gate in lib/JawnOS/Manager/Part30.pm had its
# own `app_public_path` list. They answered two different questions - "may this
# path skip the login pass?" and "may this path skip the app gate?" - and a path
# could be on one and not the other with nothing recording why. This module is
# the one table: each row names a matcher, the gate(s) it exempts, and the
# reason. A row may set either flag alone; that is deliberate, because the two
# gates are not the same question.
#
# The module is pure: no database, no request, no Mojo. A test copies the two
# old lists and proves the flags answer exactly as they did for every literal
# and every pattern.

use strict;
use warnings;

# row flags: app => the app gate (Manager::app_public_path);
#            session => the login gate in perl/hooks.pl.
sub _rows {
	my ($why, $flags, @matchers) = @_;
	my @rows;
	foreach my $matcher (@matchers) {
		my %row = (%{$flags}, why => $why);
		if (ref $matcher eq 'Regexp') { $row{'re'} = $matcher }
		else                          { $row{'eq'} = $matcher }
		push @rows, \%row;
	}
	return @rows;
}

our @TABLE = (
	# ---------------------------------------------------------------- both --
	_rows('the public homepage', { app => 1, session => 1 },
		'/'),
	_rows('the house mark and the launcher catalogs, drawn before a session exists',
		{ app => 1, session => 1 },
		'/house/logo.png', '/apps/list', '/apps/icon'),
	_rows("the gate's own session probe and login page", { app => 1, session => 1 },
		'/sesh_check', '/gate'),
	_rows('the headless health probe', { app => 1, session => 1 },
		'/manager/health'),
	_rows('a peer reporting its own row, address or liveness after a wake',
		{ app => 1, session => 1 },
		'/manager/health_report', '/manager/available',
		'/manager/address_report', '/manager/address_directory', '/manager/address_lookup'),
	_rows('a machine being introduced, before it has a key', { app => 1, session => 1 },
		'/manager/configure/join_request'),
	_rows('the clock alarm peer rail', { app => 1, session => 1 },
		'/manager/clock/alarm'),
	_rows('tunnel control and liveness on the signed peer rail', { app => 1, session => 1 },
		'/manager/tunnel/ws', '/manager/tunnel/alive',
		'/manager/configure/remote_machine/tunnel/request',
		'/manager/configure/remote_machine/tunnel/confirm',
		'/manager/configure/remote_machine/tunnel/close'),
	_rows('the peer halves of the house controls', { app => 1, session => 1 },
		'/manager/silence/peer', '/manager/relay/hold',
		'/manager/security/gate_peer', '/manager/phone/greeting_peer'),
	_rows('a peer reading or serving the app release, exact path', { app => 1, session => 1 },
		'/manager/app_release', '/manager/app_download'),
	_rows('the Crew peer rail', { app => 1, session => 1 },
		'/manager/crew/state', '/manager/crew/job'),
	_rows('the crest cosignature handoff', { app => 1, session => 1 },
		'/manager/crest/cosign'),
	_rows('the crest lookup, house to house', { app => 1, session => 1 },
		qr{^/crest(?:/|$)}),
	_rows('the one-time customer invite', { app => 1, session => 1 },
		qr{^/invite(?:/|$)}),
	_rows('the passkey enrollment and sign-in doors', { app => 1, session => 1 },
		qr{^/passkey(?:/|$)}),
	_rows('the public invoice pay buttons and provider returns', { app => 1, session => 1 },
		qr{^/pay(?:/|$)}),

	# ------------------------------------------------------------ app only --
	_rows('the public homepage aliases', { app => 1 },
		'/homepage', '/index.html'),
	_rows('the public store', { app => 1 },
		qr{^/store(?:/|$)}),
	_rows('static assets every public page loads', { app => 1 },
		qr{^/(?:css|js|images|icons|sounds|fonts|public|i18n)/}),
	_rows('public page chrome and the routes its links open', { app => 1 },
		qr{^/(?:favicon\.ico|manifest\.json|service_worker\.js|robots\.txt|privacy|mugshot|payment|play|file_open|denial)$}),
	_rows('a batch of file_open pictures the route authenticates itself', { app => 1 },
		'/manager/thumbs'),
	_rows('the box office, with or without the manager prefix', { app => 1 },
		qr{^/(?:manager/)?box_office(?:/|$)}),
	_rows('the public view, with subpaths', { app => 1 },
		qr{^/public_view(?:/|$)}),
	_rows('the manager websocket', { app => 1 },
		'/manager/ws'),
	_rows('the signed remote keyboard/mouse rail', { app => 1 },
		'/manager/remote_input', '/manager/remote_input/ws'),
	_rows('the padlock and biometric device doors, plus the fingerprint unlock',
		{ app => 1 },
		qr{^/manager/security/(?:padlock_|fingerprint_unlock|biometric_)}),
	_rows('a machine logging itself in before it has a session', { app => 1 },
		qr{^/manager/device(?:/|$)}),
	_rows('the app release and download rail, with subpaths', { app => 1 },
		qr{^/manager/app_release(?:/|$)}, qr{^/manager/app_download(?:/|$)}),
	_rows('the embedded device rails: watch, teletype, output bus', { app => 1 },
		qr{^/(?:watch|teletype|embedded|device)(?:/|$)}),

	# -------------------------------------------------------- login only ----
	_rows("the gate's own images from the selected icon set", { session => 1 },
		'/icons/logos/WelcomeLogo.png', qr{^/icons/(?:sets|original)/}),
	_rows("the gate's hand-drawn originals", { session => 1 },
		'/image/make%20believe/crown.png',
		'/images/make%20believe/lock.png',
		'/images/make%20believe/cancel_button.png',
		'/images/make%20believe/up.png',
		'/images/decipherable/gift.png',
		'/images/decipherable/envelope.png'),
	_rows("the gate's buttons", { session => 1 },
		qr{^/images/jbuttons}),
	_rows('scripts and styles the gate and public layouts load', { session => 1 },
		'/js/gate.js', '/js/jquery.js', '/js/numeral.min.js',
		'/js/universal.js', qr{^/js/universal/},
		'/js/screensaver.js', '/js/character_environments.js',
		'/js/homepage.js', '/js/device.js', '/js/translate.js',
		'/js/jquery.ui.touch-punch.min.js',
		'/css/universal.css', '/css/store.css',
		'/manifest.json', '/service_worker.js'),
	_rows('public and embedded pages that carry no session', { session => 1 },
		'/teletype/information', '/embedded/teletype/backup',
		'/denial', '/play', '/file_open', '/payment',
		'/privacy', '/mugshot', '/watch/lorawan',
		'/box_office/ticket_request'),
	_rows('the box office and its legacy manager actions', { session => 1 },
		qr{^/box_office},
		'/manager/box_office', '/manager/box_office/approve',
		'/manager/box_office/decline', '/manager/box_office/blacklist',
		'/manager/box_office/blacklist/remove', '/manager/box_office/policy',
		'/manager/qrcode_generator', '/manager/ticket_privilege',
		'/manager/delete_ticket', '/manager/suspend_ticket',
		'/manager/renew_ticket', '/manager/reinstate_ticket'),
	_rows('the i18n catalogs', { session => 1 },
		qr{^/i18n/}),
	_rows('the public view, any subpath', { session => 1 },
		qr{^/public_view}),
	_rows('the embedded device websockets', { session => 1 },
		'/device/ws', '/manager/device_ws'),
	_rows('the padlock and biometric device doors authenticate themselves', { session => 1 },
		'/manager/security/padlock_challenge', '/manager/security/padlock_unlock',
		'/manager/security/biometric_challenge', '/manager/security/biometric_unlock',
		'/manager/security/padlock_open_peer', '/manager/security/padlock_key_show_peer'),
	_rows('the music rails with their own peer or session check', { session => 1 },
		'/manager/music/stream', '/manager/music/video', '/manager/music/video/mse'),
	_rows('the Studio remote rail', { session => 1 },
		'/manager/studio/remote_state', '/manager/studio/remote_command',
		'/manager/studio/remote_devices', '/manager/studio/remote_device',
		'/manager/studio/monitor_stream',
		# The camera share rail: the page socket checks the browser session,
		# the peer socket proves a pinned peer signature, and the camera list
		# answers a signed peer read for its own machine's V4L2 devices.
		'/manager/studio/camera', '/manager/studio/cameras'),
	_rows('the utility schedule handed to a peer', { session => 1 },
		'/manager/configure/utility_controller/peer'),
	_rows('signed peer rails that verify the caller themselves', { session => 1 },
		'/manager/vault_share', '/manager/controller_admit', '/manager/controller_readmit',
		'/manager/tailnet_key', '/manager/key_push', '/manager/legacy_reseal',
		'/manager/legacy_keys', '/manager/operator_door', '/manager/remote_auth_test',
		'/manager/peer_speed', '/manager/relay/hop',
		'/manager/health/page'),
	_rows('the QA cards that read a linked machine', { session => 1 },
		'/manager/configure/qa_device_ready', '/manager/configure/qa_schedule',
		'/manager/configure/qa_reports', '/manager/agent_tools/landing_queue',
		'/manager/agent_tools/landing_queue_peer'),
	_rows('the navigation-position request', { session => 1 },
		'/manager/navigation/position'),
	_rows('the backup and sync rail', { session => 1 },
		'/manager/configure/backup_now', '/manager/configure/backup_status',
		'/manager/backup_serve', '/manager/backup/confirm',
		'/manager/sync_rows', '/manager/sync_tombstones', '/manager/sync_buckets',
		'/manager/records/repair', '/manager/configure/remote_upgrade'),
	_rows('the store number rail', { session => 1 },
		'/manager/store/number_mint', '/manager/store/number_block'),
	_rows('the deploy and restart levers', { session => 1 },
		'/manager/self_deploy', '/manager/president'),
	_rows('the games rail', { session => 1 },
		'/manager/games/peer_library', '/manager/games/serve'),
	_rows('the code-sync rail', { session => 1 },
		'/manager/rsync_pack', '/manager/rsync_unpack'),
	_rows('the archive and cloud folder rails, with their subpaths', { session => 1 },
		qr{^/manager/folders/archive/(?:probe|receive|locate|discard|manifest(?:/append|/rescan)?)$},
		qr{^/manager/folders/cloud/(?:space|probe|receive|discard|register|unregister|delete)$}),
	_rows('the device login script and its prefix', { session => 1 },
		qr{^/manager/device}),
	_rows('the passkey sign-in routes', { session => 1 },
		qr{^/manager/webauthn/login/(?:begin|finish)$}),
	_rows('the launcher start list', { session => 1 },
		'/apps/start'),
);

sub _matches {
	my ($row, $path) = @_;
	if (exists $row->{'eq'}) {
		return defined $path && $path eq $row->{'eq'} ? 1 : 0;
	}
	return $path =~ $row->{'re'} ? 1 : 0;
}

sub _allowed {
	my ($path, $flag) = @_;
	return 0 unless defined $path;
	foreach my $row ( @TABLE ) {
		next unless $row->{$flag};
		return 1 if _matches($row, $path);
	}
	return 0;
}

# May this path skip the app gate? (Manager::app_public_path delegates here.)
sub app_public {
	my ($path) = @_;
	return _allowed($path, 'app');
}

# May this path skip the login pass in perl/hooks.pl?
sub session_exempt {
	my ($path) = @_;
	return _allowed($path, 'session');
}

# --- the CSRF decision ------------------------------------------------------
# A cookie-authenticated browser that changes state must name this house in its
# Origin (or, when the browser omits Origin, its Referer). Address equality is
# deliberately not a proof: a tunnel proxy can make a remote browser look
# loopback (see app_session_ok), which is exactly the carve-out this replaces.
# A real proof - a pinned peer signature, an app-key signature, or a plain
# WebSocket token validated by the caller - is not a browser cookie and passes.
# The three beacon posts cannot set a header, so they are named explicitly.
sub csrf_allowed {
	my (%a) = @_;
	return 1 unless $a{'mutating'};
	return 1 unless (($a{'authentication'} // '') eq 'approved');
	return 1 if $a{'peer_signature'};
	return 1 if $a{'app_authorization'};
	return 1 if $a{'ws_token'};
	return 1 if $a{'beacon'};
	return $a{'origin_ok'} ? 1 : 0;
}

# --- the login verdict ------------------------------------------------------
# authentication_passer returns 'approved' or 'revoked'. A caller that ignores
# the verdict can run a route on a revoked session when the gate failed to
# render (an early return, a bug in a branch). This names the one case that must
# be answered before the route runs.
sub gate_required {
	my ($verdict, $rendered) = @_;
	return 1 if (($verdict // '') ne 'approved') && !$rendered;
	return 0;
}

# --- the padlock row cache --------------------------------------------------
# The security row at level 'padlock' is a slow-moving "a padlock exists" flag:
# the lock itself lives in the sealed pl_time setting and is read fresh. The
# gate nevertheless selected this row on every non-memo pass. Keep one worker-
# local copy for the same five seconds the gate memo uses; the row's columns are
# never read, only its presence. Every write that can add or remove the row
# clears the cache explicitly.
our $PADLOCK_ROW_TTL = 5000;
our %_padlock_row_cache;

sub padlock_row_cache_clear {
	%_padlock_row_cache = ();
}

sub padlock_row_cache_store {
	my ($now, $found, $row) = @_;
	%_padlock_row_cache = (at => $now, found => ($found ? 1 : 0), row => $row);
	return $row;
}

sub padlock_row_cache_fetch {
	my ($now, $fetcher, $ttl) = @_;
	$ttl = $PADLOCK_ROW_TTL unless defined $ttl;
	my $at = $_padlock_row_cache{'at'};
	if (defined $at && defined $now && $now >= $at && ($now - $at) <= $ttl) {
		return $_padlock_row_cache{'found'} ? $_padlock_row_cache{'row'} : undef;
	}
	my $row = $fetcher ? $fetcher->() : undef;
	padlock_row_cache_store($now, ($row ? 1 : 0), $row);
	return $row;
}

# The fast path only needs to know whether any 'general' padlock context is
# configured; without one, no house lock can be up and the row need not be read.
sub padlock_contexts_general {
	my ($contexts) = @_;
	return 0 unless ref $contexts eq 'ARRAY';
	foreach my $context ( @{$contexts} ) {
		return 1 if defined $context && $context eq 'general';
	}
	return 0;
}

# --- session writes ---------------------------------------------------------
# The gate calls a session whose liveness stamp is younger than 5.1 seconds
# live. Refreshing that stamp at most once a second keeps the answer true while
# stopping a page that polls faster than that from rewriting its session cookie
# on every request.
sub session_stamp_due {
	my ($stored, $now, $floor) = @_;
	$floor = 1000 unless defined $floor;
	return 1 unless defined $stored && $stored =~ /\A\d+\z/;
	return 1 unless defined $now && $now =~ /\A\d+\z/;
	return (($now - $stored) >= $floor) ? 1 : 0;
}

sub session_value_changed {
	my ($stored, $new) = @_;
	return 0 unless defined $new;
	return 1 unless defined $stored;
	return $stored ne $new ? 1 : 0;
}

# A durable browser id (localStorage, not a tab) is seeded once. The stored value
# wins and is never rotated: a document without the client's param is ordinary,
# not a reason to rewrite the session cookie. The mint is called only when there
# is no stored value.
sub durable_tab_id {
	my ($stored, $mint) = @_;
	return $stored if defined $stored && length $stored;
	return $mint ? $mint->() : undef;
}

# --- the 500 log batch ------------------------------------------------------
# The error page used to read, push and write the terminal/errors row once per
# message. Append a whole pass in memory and trim once, so the caller does one
# read and one write and keeps the newest $cap entries.
sub errors_append {
	my ($existing, $new, $cap) = @_;
	$cap = 300 unless defined $cap && $cap =~ /\A\d+\z/ && $cap > 0;
	my @all = (
		(ref $existing eq 'ARRAY' ? @{$existing} : ()),
		(ref $new eq 'ARRAY' ? @{$new} : ()),
	);
	splice @all, 0, scalar(@all) - $cap if scalar(@all) > $cap;
	return \@all;
}

1;
