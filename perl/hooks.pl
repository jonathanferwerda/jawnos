#!/usr/bin/env perl;

use strict;
no warnings;
use IO::Compress::Gzip qw(gzip);
use Data::Dumper;
use JawnOS::Platform::Process ();

require "./perl/subroutines.pl";
our $config_file = read_file(&subs::config_path());
our $config = decode_json $config_file;
our $logfile = &subs::home($config->{'logfile'});
write_file($logfile, '') if not -e $logfile;
our $log = Mojo::Log->new(path => $logfile);
# One UUID generator per worker. A fresh Data::UUID object per request costs far
# more than the ids it makes (create_str on a kept object is sub-microsecond),
# and hooks.pl makes two or three ids on every request.
our $uuid_generator;


Manager::app->hook(before_dispatch => sub {
	my ($c) = @_;
	# a fresh settings memo for this request (see subroutines::setting_grabber)
	%subs::setting_memo = ();
	$subs::setting_memo_on = 1;
	# The canonical-self resolver likewise (see Domain/People.pm).
	%subs::self_identity_cache = ();
	# The active agent-tool lists are derived from those settings; scope their
	# cache to the request too, so one turn cannot see a previous turn's view.
	%subs::agent_tool_active_cache = ();
	%subs::jawncode_index_cache = ();
	# The screen this request speaks for, and the request-scoped visibility
	# caches that read it. A private fingerprint grant is keyed by the paired
	# device uuid, not the machine's device kind, so record the browser's own
	# uuid here (the same precedence media_unlock_device uses).
	$subs::request_device_uuid = $c->session('device_uuid') || $c->param('device_uuid') || $c->session('app_device') || '';
	$subs::request_device_uuid = '' unless $subs::request_device_uuid =~ /^[A-Za-z0-9]{8,64}$/;
	&subs::visibility_cache_clear();
	$c->inactivity_timeout(300); 
	# A handheld's workers grow their Perl heap over uptime until Android's
	# low-memory killer reaps the tree. Log each worker's own RSS with its
	# PURPOSE (readable only from inside the process) once every few minutes,
	# so the worker that grows can be named rather than guessed.
	if (&subs::device_setter() eq 'mobile') {
		my $now = &subs::rightNow();
		if (!defined $subs::worker_mem_at || $now - $subs::worker_mem_at > 60000) {
			$subs::worker_mem_at = $now;
			my $pid = $$;
			my $rss = JawnOS::Platform::Process::rss_kib($pid);
			$log->info('worker mem purpose=' . ($ENV{PURPOSE} || '?') . " pid=$pid rss=" . (defined $rss ? $rss : '?') . 'kB');
		}
	}
	my $path = $c->req->url->path->to_string;
	# A poll reading that a POST can change must not outlive the write. The
	# readings a page polls are shared for a few seconds each (subs::poll_snapshot);
	# a write under an app drops its own reading here, so the refresh the page asks
	# for right after the write is the new answer, not the one the cache was built
	# from. On a machine with no such file this is one failed unlink.
	if (($c->req->method // '') eq 'POST') {
		my ($poll_group) = $path =~ m{^/manager/(network|power|sound)(?:/|$)};
		&subs::poll_snapshot_drop($poll_group . '_status') if $poll_group;
	}
	# Tell the worker supervisor (President.pl) that this worker is inside a
	# request. Static assets are skipped: they are microseconds long, and a burst
	# of them must not look like a full pool. A pool only asks for this when its
	# ceiling is above its resting count; a fixed pool pays no file write. The
	# flag on the stash keeps the matching decrement in after_dispatch even when
	# a hook renders early.
	if ($ENV{'JAWNOS_WORKER_AUTOSCALE'} && $path !~ m{^/(?:js|css|images|icons|sounds|fonts)/}) {
		$c->stash('request_busy' => 1);
		&subs::request_busy_change(1);
	}
	# A relayed request carries a relay_id. If this machine has already handled
	# that id, the copy arrived via another path through the mesh: acknowledge it
	# and stop here, before the route handler can apply the change a second time.
	if ($c->param('relay_id') && !&subs::relay_fresh($c->param('relay_id'))) {
		$c->render(text => 'ok');
		return;
	}
	my $local_address = $c->tx->local_address;
	my $remote_address = $c->tx->remote_address;

	$c->session('reject_count', 0) unless $c->session('reject_count');
	if ($gb::database_holder->{'db'} && $local_address ne $remote_address) {
	#	my $nl = &subs::db_query('select * from neighbour_link where initiator=? and initiated=? order by server_time desc limit 1', $remote_address, $local_address)->hashes;
		if ($c->param('my_name') && $c->param('signatorial')) {
		#	my $nlrq = $c->render_to_string(
		#		template => 'configure/neighbour_link_request',
		#		local_address => $local_address,
		#		remote_address => $remote_address,
		#		my_name => $c->param('my_name'),
		#		signatorial => $c->param('signatorial')
		#	);
			#$c->render(template => 'guest_layouts/pending', message => '... hold on!');
			#$c->session('authentication' => 'pending');
			#$c->rendered;
			#}
	#		&Websocket::send('server', { alert => $nlrq });
		}

	}
	# A denial session - or one carrying a blacklisted privilege, however it was
	# minted - is refused every path, public pages and static assets included.
	if ($c->session('authentication') eq 'denial' || $c->session('privilege') eq 'blacklisted') {
		my $denial = $c->render(template => 'guest_layouts/denial', message => '... access denied.');
		$c->session('authentication' => 'denial');
		$c->rendered;
		return;
	#	$c->continue;		
	}
	if ($c->session('authentication') ne 'approved') {
		my $total_upload = 0;
		my @uploads = @{$c->req->uploads};
		foreach my $u ( @uploads ) {
			$total_upload += $u->size;
		}
		if ($total_upload > 10000000 || $c->session('authentication') eq 'denied') {
			$c->stash('no' => 1);
			my $denial = $c->render(template => 'guest_layouts/denial', message => '... access denied.');
			$c->session('authentication' => 'denied');
			&subs::say_it('Upload denied');
			$c->rendered;
		}
	}

	# CSRF: a cookie-authenticated state change must come from the house's own
	# page. SameSite=Lax is the first line; this is the second, for a WebView that
	# ignores SameSite. A peer's signed request, an embedded board's token and a
	# direct loopback caller are not browsers; the three beacon posts cannot set a
	# header. An Origin naming another host is refused even with
	# X-Requested-With, because a cross-origin page cannot set that header.
	#
	# A few routes mutate on GET (the legacy ticket and watch controls). They are
	# named here so a cross-site top-level navigation is checked the same way;
	# their own UI reaches them by XHR from the house page.
	my %csrf_get = map { $_ => 1 } qw(
		/manager/delete_ticket /manager/suspend_ticket
		/manager/renew_ticket /manager/reinstate_ticket
		/manager/say_it
		/manager/budget /manager/qrcode_generator
		/manager/volume_control /manager/torch
	);
	my $csrf_method = $c->req->method // '';
	my $csrf_path = $c->req->url->path->to_string;
	my $csrf_mutating = $csrf_method =~ /^(?:POST|PUT|PATCH|DELETE)$/
		|| ($csrf_method eq 'GET' && $csrf_get{$csrf_path});
	if ($csrf_mutating
		&& ($c->session('authentication') || '') eq 'approved'
		&& ($c->tx->remote_address ne $c->tx->local_address
			|| $c->req->headers->header('X-Forwarded-For')
			|| $c->req->headers->header('Forwarded'))
		&& !$c->req->headers->header('X-Peer-Signature')
		&& !$c->req->headers->header('X-Jawn-Authorization')) {
		my $csrf_source = ($c->req->headers->header('Origin') // '')
			|| ($c->req->headers->header('Referer') // '');
		my $csrf_ok = $csrf_path =~ m{^/manager/(?:debrief|js_error|security/media_lock)$}
			|| &subs::http_origin_ok($csrf_source, [
				$c->req->url->base->host, $config->{'domain'},
				&subs::public_origin_host(), &subs::local_domain(),
				'127.0.0.1', 'localhost', '::1'
			], ($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i);
		unless ($csrf_ok) {
			$log->info('csrf: refused ' . $csrf_method . ' ' . $csrf_path . ' from ' . ($c->tx->remote_address // '?') . ' source=' . ($csrf_source || '-'));
			$c->res->code(403);
			$c->render(text => 'forbidden');
			return;
		}
	}

	# A websocket upgrade is a GET, so the block above does not see it. A browser
	# always sends Origin; a foreign one is refused. A peer or embedded caller
	# carries its own proof and is allowed through (the socket route verifies it).
	if (($c->req->headers->header('Upgrade') // '') =~ /websocket/i
		&& !$c->req->headers->header('X-Peer-Signature')
		&& !$c->req->headers->header('X-Jawn-Authorization')) {
		my $ws_origin = $c->req->headers->header('Origin') // '';
		if (length $ws_origin
			&& !&subs::http_origin_ok($ws_origin, [
				$c->req->url->base->host, $config->{'domain'},
				&subs::public_origin_host(), &subs::local_domain(),
				'127.0.0.1', 'localhost', '::1'
			], 0)) {
			$log->info('ws: refused upgrade from ' . ($c->tx->remote_address // '?') . ' origin=' . $ws_origin);
			$c->res->code(403);
			$c->render(text => 'forbidden');
			return;
		}
	}


#	&subs::log_writer($remote_address . ' ' . $path);


	#if ($port eq $ENV{PORT_MAIN} && ($path ne '/') && $path !~ /^\/images\/jbuttons/ && $path ne '/css/store.css' && $path ne '/css/universal.css' && $path ne '/images/decipherable/envelope.png' && $path ne "/images/decipherable/gift.png" && $path ne '/payment' && $path ne '/play' && $path ne '/images/make%20believe/cancel_button.png'  && $path ne '/box_office/ticket_request') {
	#	$c->stash('no' => 1);
	#}
	if ($c->session('authentication') ne 'approved' && $ENV{PURPOSE} eq 'locker' && 
			$path ne '/css/store.css' && 
			$path ne '/public_view' && 
			$path ne '/css/universal.css' && 
			$path ne '/manifest.json' &&
			# the mark every public page and the lock screen names as its favicon
			$path ne '/house/logo.png' &&
			$path ne '/denial' && 
			$path !~ /^\/images\/jbuttons/ && 
			# the gate's own pictures resolve through the selected icon set (and the
			# hand-drawn originals for the handdrawn set); these are drawn icons, no
			# more personal than the gate's own frame
			$path !~ m{^/icons/(?:sets|original)/} &&
			$path ne '/manager/gate' && 
			$path ne '/manager/say_it' && 
			$path ne '/images/decipherable/envelope.png' && 
			$path ne "/images/decipherable/gift.png" && 
			$path ne '/images/make%20believe/cancel_button.png' && 
			$path ne '/payment' && 
			$path ne '/play' && 
			$path ne '/box_office/ticket_request' &&
			$path !~ m{^/i18n/} &&
			$path ne '/js/translate.js' &&
			$path ne '/privacy' &&
			# a browser enrollment page and its two calls are a way in, like the
			# box office: the link itself is the credential, and it is spent once
			$path ne '/passkey' &&
			$path !~ m{^/passkey/} &&
			# the customer's invite is redeemed with no session on any worker
			$path !~ m{^/invite(?:/|$)} &&
			$path !~ m{^/manager/webauthn/login/}) {
		$c->stash('no' => 1);
	}

	# The tier check. A path's required privilege comes from subs::tier_required;
	# a session that falls short is refused here, before the route runs, rather
	# than relying on every handler to guard itself. Two carve-outs keep a rail
	# that authenticates itself working: the device/padlock/box-office routes
	# already answer to a device key or a peer signature (app_public_path is the
	# same list the app gate uses), and the media-lock poll is the locked
	# screen's own heartbeat, which a guest-privileged phone still needs.
	# Rendering here (not stash('no')) leaves the session alone: a resident who
	# follows a citizen link is refused this request, not logged out.
	my $privilege = $c->session('privilege') || '';
	if ($privilege && &subs::tier_denied($path, $privilege)
		&& !&app_public_path($path)
		&& $path ne '/manager/security/media_lock') {
		$c->render(template => 'guest_layouts/denial', layout => undef,
			message => '... access denied.', status => 403);
		return;
	}

	# The scope check. A resident's pass names roles, and a role names the app
	# surfaces it reaches; the tier gate above only says the rung. A citizen is
	# never scoped, and the rails that authenticate themselves are the same
	# carve-outs the tier check uses. A linked machine that proved its pinned key
	# is the house calling, not a person using a resident pass: its surfaces come
	# from the roster grant, and the resident roles on a relay's stored cookie are
	# stale bookkeeping. Without this carve-out the scope check answered a signed
	# relay with the denial page - and the relay's status-blind POST took that as
	# delivered, so a task completion reached the peers only at the next sync.
	# A plain resident browser has no peer signature, so it is still scoped. The
	# denial names the missing surface so the person can ask for the right role
	# instead of guessing.
	my $peer_call = ($privilege eq 'resident') ? &app_peer_ok($c) : 0;
	if ($privilege eq 'resident'
		&& !&app_public_path($path)
		&& !$peer_call
		&& $path ne '/manager/security/media_lock') {
		# `stash('key')` is a plain call, not an lvalue: `||=` on it dies with
		# "Can't modify non-lvalue subroutine call" on the first resident request.
		# Every peer rail that carried a stored resident session then answered 500,
		# so rows stopped moving between the machines (2026-11-16).
		my $roles = $c->stash('session_roles') || &subs::session_role_keys($c);
		$c->stash('session_roles' => $roles);
		my $missing = &subs::access_scope_missing($path, $privilege, $roles);
		if (defined $missing) {
			my $label = $missing eq 'unclassified' ? 'this surface' : ucfirst join(' ', split(/_/, $missing));
			$c->render(template => 'guest_layouts/denial', layout => undef,
				message => '... this pass does not include ' . $label . '.', status => 403);
			return;
		}
	}

	my $ug = $uuid_generator ||= Data::UUID->new;
	unless ($c->param('browser_tab_id') || $c->session('browser_tab_id')) {
		my $uuid = $ug->create_str();
		$c->stash('browser_tab_id' => $uuid );
		$c->session('browser_tab_id' => $uuid );
		$c->stash('website' => '');
	}
	else {
		my $uuid = $ug->create_str();
		$c->stash('browser_tab_id' => $c->session('browser_tab_id'));
		$c->session('browser_tab_id' => $uuid);
	}

	unless ($c->param('browser_tab')) {
		my $uuid = $ug->create_str();
		$c->stash('browser_tab' => $uuid );
		$c->session('browser_tab' => $uuid );
	}
	else {
		$c->stash('browser_tab' => '2');
	}

	unless ($path eq '/icons/logos/WelcomeLogo.png' || 
		$path eq "/image/make%20believe/crown.png" ||
		$path eq "/images/make%20believe/lock.png" ||
		$path eq '/images/make%20believe/cancel_button.png' ||
		$path eq "/images/make%20believe/up.png" ||
		$path eq "/images/decipherable/gift.png" ||
		$path eq "/images/decipherable/envelope.png" ||
		# the gate wears the selected icon set's welcome picture and its upload arrow,
		# or the hand-drawn originals when that set is chosen
		$path =~ m{^/icons/(?:sets|original)/} ||
		$path =~ '^/images/jbuttons' ||
		$path eq '/sesh_check' || 
		$path eq '/gate' ||
		$path eq '/js/gate.js' ||
		$path eq '/js/jquery.js' ||
		$path eq '/js/numeral.min.js' ||
		# universal.js is an index plus public/js/universal/ parts now. The gate and
		# the public layouts load every one of them with no session, so the whole
		# folder has to pass this same branch as the index or the login gate breaks.
		$path eq '/js/universal.js' ||
		$path =~ m{^/js/universal/} ||
		$path eq '/js/screensaver.js' ||
		# the cast's environments ride with the screensaver on the locked page
		$path eq '/js/character_environments.js' ||
		$path eq '/manifest.json' ||
		# the service worker script is fetched with no session cookie (the
		# register fetch is not a document request), so gating it would answer
		# with the gate AND revoke the session, logging the page straight out
		$path eq '/service_worker.js' ||
		$path eq '/css/universal.css' ||
		$path eq '/css/store.css' ||
		$path eq '/js/homepage.js' ||
		$path eq '/teletype/information' ||
		# a teletype pulls the house's running database onto its SD card; a device
		# has no session, so the route identifies its caller itself (see Manager.pl)
		$path eq '/embedded/teletype/backup' ||
		$path =~ '^/box_office' ||
		# the customer's standalone agent has no session and no JawnOS: the launcher
		# redeems a short one-time invite code for the switch room and pass. The code
		# is the credential, so the login gate steps aside for the route's own check.
		$path =~ m{^/invite(?:/|$)} ||
		$path eq '/denial' ||
		$path eq '/js/jquery.ui.touch-punch.min.js' ||
		$path eq '/play' || $path eq '/file_open' ||
		# the tunnel websocket authorizes itself (signatorial vs remote_machines)
		# and a websocket upgrade cannot carry the gate's session or ws_auth
		$path eq '/manager/tunnel/ws' ||
		# the embedded output bus: a board holds /device/ws open and presents the
		# rotated Now Me pair, exactly like /watch. A websocket upgrade cannot
		# carry a session cookie, and the route runs embedded_authorizer before
		# it reads a frame; without this the gate answered the Pico's upgrade
		# with the Gate page and the socket never attached.
		$path eq '/device/ws' ||
		# an output command relayed from a non-homebase machine (peer-signed)
		$path eq '/manager/device_ws' ||
		# the audio stream is opened by a browser on this machine (approved
		# session) and by a peer's manager (pinned peer signature); the route
		# checks whichever role the connection names. A peer has no session, so
		# the gate must step aside for it to reach that check.
		$path eq '/manager/music/stream' ||
		# the video rail has the same three roles (this machine's browser, a
		# peer's manager, and the peer's own receiver screen). A peer has no
		# session, so the gate must step aside for the route's peer_verify - the
		# same reason the audio path above is exempt.
		$path eq '/manager/music/video' ||
		# the MSE stream is opened by this machine's browser, and the route
		# checks its approved session itself. A websocket upgrade cannot carry
		# the gate's session, so the gate must step aside for that check.
		$path eq '/manager/music/video/mse' ||
		# the Studio remote rail: a controller reads the target's state and device
		# list, moves its monitor or starts a stream for the controller. A peer
		# has no session on the target, so the login gate must step aside for the
		# route's own studio_remote_peer_ok (a pinned peer signature, never a bare
		# `remoted=yes`). Without these entries the relay got the Gate page, which
		# decodes as "that machine did not answer" and the controller never left
		# its own machine. remote_publish and remote_target are deliberately
		# absent: publish refuses a relayed request, target is local-only.
		$path eq '/manager/studio/remote_state' ||
		$path eq '/manager/studio/remote_command' ||
		$path eq '/manager/studio/remote_devices' ||
		$path eq '/manager/studio/remote_device' ||
		$path eq '/manager/studio/monitor_stream' ||
		# the tunnel control calls come from a peer's supervisor. A peer whose
		# session cookie lapsed must still reserve and confirm its ports (the
		# request would otherwise get the Gate page and the tunnel never form);
		# each route verifies the caller's session or pinned peer signature.
		$path eq '/manager/configure/remote_machine/tunnel/request' ||
		$path eq '/manager/configure/remote_machine/tunnel/confirm' ||
		$path eq '/manager/configure/remote_machine/tunnel/close' ||
		# a utility schedule set for another machine is handed to that machine at
		# once. The door peer_verifies the sender against the roster and keeps the
		# sender's stamp, so a peer with no session still receives it and the
		# per-key merge has one change time to compare.
		$path eq '/manager/configure/utility_controller/peer' ||
		$path eq '/payment' ||
		$path eq '/box_office/ticket_request' ||
		# a machine logs itself in before it has a session, and the script that
		# does it must load on the gate (the routes check the roster themselves)
		$path =~ '^/manager/device' ||
		$path eq '/js/device.js' ||
		# the padlock's device door authenticates itself: the phone signs a
		# single-use nonce with its paired key, so it works even when the phone's
		# session has lapsed while the screen sat asleep
		$path eq '/manager/security/padlock_challenge' ||
		$path eq '/manager/security/padlock_unlock' ||
		# the phone's own biometric key verifies the same way: the signature
		# comes from the Keystore-bound EC key, so it needs no session cookie
		$path eq '/manager/security/biometric_challenge' ||
		$path eq '/manager/security/biometric_unlock' ||
		# the same verified open, relayed to the machine that holds the lock;
		# the route authenticates the caller by its pinned peer signature
		$path eq '/manager/security/padlock_open_peer' ||
		# A spoke hands the hub a priority item it cannot reach the device for;
		# the hub's copy is signed and checked against the roster like the rest.
		$path eq '/manager/relay/hold' ||
		# The gate's peer half: the same on/off written without a session, by a
		# trusted machine whose signature the route verifies itself.
		$path eq '/manager/security/gate_peer' ||
		# The away greeting's peer half: the same house setting, applied by a
		# trusted machine without a session.
		$path eq '/manager/phone/greeting_peer' ||
		# the same signed rail carries "send the unlock page" to the other
		# machines in the house, where it is broadcast to their screens
		$path eq '/manager/security/padlock_key_show_peer' ||
		# the silence relay: a machine that started or stopped the house's
		# silence hands the same state to its peers, signed and verified here
		$path eq '/manager/silence/peer' ||
		# a machine with no session and no key asks a linked machine for the house
		# key; the route authenticates by peer signature and pinned key itself
		$path eq '/manager/vault_share' ||
		# a trusted machine vouches for a controller it just joined, so the hub
		# files the board directly; peer_verify and the trusted grant are the gate
		$path eq '/manager/controller_admit' ||
		# a board that joined under an older flow asks the same machine to make
		# it a direct hub peer and hand it a tailnet key, without a new token;
		# its pinned row and trusted grant are the gate, as on the admit above
		$path eq '/manager/controller_readmit' ||
		# and the same machine asks for a short-lived tailnet preauth key, sealed
		# to its one-time secret, so the board can join the VPN on first boot
		$path eq '/manager/tailnet_key' ||
		# the same bare signed rail carries a rotated key push, the old-seal
		# sweep, and the security candidates a machine's history no longer holds
		# between linked machines, and none of those has a session either
		# (key_push_one, legacy_reseal_peer_one and legacy_keys_peer send no
		# cookie) - peer_verify is the gate on all of them, exactly as it is on
		# vault_share
		$path eq '/manager/key_push' ||
		$path eq '/manager/legacy_reseal' ||
		$path eq '/manager/legacy_keys' ||
		# a Now Me rotation pushes the device's operator_door row to every linked
		# machine over the signed rail, so a device that falls back to another
		# House machine can authenticate at once; the route peer_verifies
		$path eq '/manager/operator_door' ||
		# the handshake at the head of the peer rail: it authenticates by signature
		# against the roster (peer_verify), so a peer whose session cookie has
		# lapsed can still handshake and reconnect
		$path eq '/manager/remote_auth_test' ||
		# the tunnel liveness ping rides the same bare signed rail, and the hub's
		# reply to it (the peer's remote_auth_test callback) is the same handshake -
		# so a tunnelled peer whose session lapsed must still reach it. The route
		# peer_verifies the sig against the roster itself (see Manager.pl).
		$path eq '/manager/tunnel/alive' ||
		# a headless server's health read: monitoring and the server itself poll it
		# with no manager UI and no login. The route authorizes a loopback caller,
		# a session, or a peer signature itself (see Manager.pl).
		$path eq '/manager/health' ||
		$path eq '/manager/health/page' ||
		# a peer's scheduled wake pushes its own row here; health_allowed at the
		# route is the gate (loopback, an approved session, or a signed peer),
		# so a sessionless machine can reach that check
		$path eq '/manager/health_report' ||
		# a peer's scheduled wake announces that it is briefly up and its rows have
		# moved; this machine's own sync pass decides and pulls over the same rail
		$path eq '/manager/available' ||
		# a machine being introduced has no session and no pinned key yet; the
		# route records only a ten-minute pending request (and its forward), and
		# grants nothing until a citizen accepts the code on this house
		$path eq '/manager/configure/join_request' ||
		# the QA readiness, schedule and reports cards ask a linked machine what it
		# has, which timers it holds and which runs it finished. Their *_for
		# helpers deliberately drop the stored cookie, so the request arrives with
		# no session and the signed rail is its only proof. Every route
		# peer_verify's the caller against the roster; without this entry the peer
		# got the Gate page, the JSON decode failed, and the card answered "did not
		# answer" even though the machine was up and holding the run.
		$path eq '/manager/configure/qa_device_ready' ||
		$path eq '/manager/configure/qa_schedule' ||
		$path eq '/manager/configure/qa_reports' ||
		# the landing queue card on a machine that is not the authority asks the
		# QA nightly machine for the queue over the same bare signed rail; the
		# route peer_verifies the caller and answers from the queue it reached
		$path eq '/manager/agent_tools/landing_queue' ||
		# the house address book: a machine reports where it is when it boots,
		# changes network or wakes, a relay carries a signed notice for a peer that
		# cannot reach the server, and a machine asks where a peer is now. All three
		# routes peer_verify the caller themselves (see Manager.pl).
		$path eq '/manager/address_report' ||
		$path eq '/manager/address_directory' ||
		$path eq '/manager/address_lookup' ||
		# a computer's manual navigation button asks a same-LAN phone for its
		# current fix. The route peer_verifies the caller against the roster and
		# checks the source is on one of this machine's physical subnets itself
		# (see Manager.pl); a peer has no session, and a gated reply would look
		# like a silent "no fix" and send the button down its browser fallback.
		$path eq '/manager/navigation/position' ||
		# the sync rail: a peer asks this machine for a backup (backup_now), pulls
		# its archive (backup_serve) and confirms it (backup/confirm) over the same
		# bare signed rail. The session cookie these once relied on lapses, and a
		# gated reply - the Gate page, not JSON - silently stalled the merge (the
		# decode failed and the pull did nothing), which is how a machine fell
		# behind. The routes take a session OR a peer signature (see Manager.pl).
		$path eq '/manager/configure/backup_now' ||
		# the same rail carries the build's progress and its ready reply
		$path eq '/manager/configure/backup_status' ||
		$path eq '/manager/backup_serve' ||
		$path eq '/manager/backup/confirm' ||
		# the v3 row stream: the same signed rail, with no snapshot to build
		$path eq '/manager/sync_rows' ||
		# and its durable deletion log, which a puller reads after a row merge so
		# a machine out of its hub's handshake range still drops deleted rows
		$path eq '/manager/sync_tombstones' ||
		# the row stream's band map: the peer asks where a table moved before it
		# reads. Same signed rail and the same route-side check; without this
		# entry a peer's map request met the Gate page and every repair fell back
		# to the whole-table read it was meant to avoid.
		$path eq '/manager/sync_buckets' ||
		# a peer holding the accurate copy of a session closes this machine's
		# stale open row over the same bare signed rail; the route peer_verifies
		# the caller against the roster and only repairs a row that is here
		$path eq '/manager/records/repair' ||
		# the signed pull-now lever: a peer with a lapsed cookie asks this
		# machine to pull from it, and the route peer_verifies the caller
		$path eq '/manager/configure/remote_upgrade' ||
		# the deploy lever: a linked machine asks this one to pull, reinstall
		# and restart. The request rides the same signed rail with no session,
		# and the route peer_verifies it; without this entry the app gate
		# answered with the Gate page and the deploy silently did nothing.
		# the document-number rail: a device asks the house hub for the next
		# invoice/quote number, or reserves a block to use while offline. A peer
		# has no session, and both routes peer_verify the caller first.
		$path eq '/manager/store/number_mint' ||
		$path eq '/manager/store/number_block' ||
		$path eq '/manager/self_deploy' ||
		# the restart half of the deploy rail: a peer asks this machine to
		# reboot its tree after a code sync. The route peer_verifies the caller
		# and only acts on command=restart (the unauthenticated
		# /manager/president/restart stays behind the gate).
		$path eq '/manager/president' ||
		# the archive machine-to-machine routes: a sending machine probes,
		# uploads, discards a stale partial and appends its manifest over the
		# bare signed rail. A transfer has no session on the archive machine, so
		# the login gate must step aside for the route's archive_peer_allowed
		# check (an app-keyed session or a pinned peer key). Same reason as the
		# remote_upgrade lever above. `discard` was missing and answered with the
		# Gate page, which a transfer reports as a failed machine.
		$path =~ m{^/manager/folders/archive/(?:probe|receive|locate|discard|manifest(?:/append|/rescan)?)$} ||
		# CloudSync rides that same archive rail. The space probe asks a device
		# how much room its copy would have, then the file probe, the upload, the
		# discard and the register/unregister/delete the mesh keeps on each
		# member all run with no session on the receiver. Every one of them calls
		# archive_peer_allowed, so the login gate steps aside for that check;
		# without these entries the receiver answered the Gate page, which the
		# job reports as "the archive machine answered 200" and the folder never
		# synced (the phone, 2026-11-10).
		$path =~ m{^/manager/folders/cloud/(?:space|probe|receive|discard|register|unregister|delete)$} ||
		# the games rail: a machine reads a peer's shelf and asks for one game.
		# Both routes require and verify the caller's own peer signature against
		# the roster (peer_verify, no trust-on-first-contact), and a machine that
		# asks for a game has no session on the machine that holds it. Without
		# these entries the answer was the Gate page, which the catalogue read as
		# a peer with no games.
		$path eq '/manager/games/peer_library' ||
		$path eq '/manager/games/serve' ||
		# the code-sync rail: rsync_pack serves the code tree and rsync_unpack
		# receives one. Both require a pinned peer key (peer_verify, no
		# trust-on-first-contact) and only accept the jawnos folder with the
		# secret/large paths excluded (see Manager.pl), so a sessionless peer
		# can sync without the gate's cookie.
		$path eq '/manager/rsync_pack' ||
		$path eq '/manager/rsync_unpack' ||
		# the APK rail: app_release lists what this machine holds and app_download
		# serves the blob, both to a peer that has no session. Their routes verify
		# the caller's peer signature (a signatorial alone is public), so a peer
		# reaches the check without the gate's cookie. Without this the peer got
		# the Gate page and the sync logged "did not answer with JSON", falling
		# back to GitHub at the phone's ~24 KB/s (a 25-minute download).
		$path eq '/manager/app_release' ||
		$path eq '/manager/app_download' ||
		# the Crew rail: a machine reads a peer's abilities and dispatches a job
		# with no session on the receiver. Both routes verify the caller's pinned
		# signature against the roster themselves (see Manager.pl), and the job
		# route also checks the caller's grant because it runs work. A gated reply
		# was the Gate page, which advert_sync decodes as "no peer answered" and
		# the Network toggle's dispatch as no capable machine.
		$path eq '/manager/crew/state' ||
		$path eq '/manager/crew/job' ||
		# a crest lookup is house to house: the caller presents its own signed
		# crest and the route verifies that signature itself, so there is no
		# session cookie to carry
		$path =~ m{^/crest(?:/|$)} ||
		# a member machine hands over its crest cosignature on the peer rail; the
		# route requires and verifies the machine's own signature
		$path eq '/manager/crest/cosign' ||
		# the ticket desk rides the same bare signed rail: a linked machine reads
		# the desk from, or answers a request held on, a neighbour's database, so
		# its routes take a session OR a peer signature. Each checks the roster and
		# the pinned key itself (Manager::ticket_desk_allowed), so the gate here is
		# skipped only to let a sessionless peer reach that check.
		$path eq '/manager/box_office' ||
		$path eq '/manager/box_office/approve' ||
		$path eq '/manager/box_office/decline' ||
		$path eq '/manager/box_office/blacklist' ||
		$path eq '/manager/box_office/blacklist/remove' ||
		$path eq '/manager/box_office/policy' ||
		$path eq '/manager/qrcode_generator' ||
		$path eq '/manager/ticket_privilege' ||
		$path eq '/manager/delete_ticket' ||
		$path eq '/manager/suspend_ticket' ||
		$path eq '/manager/renew_ticket' ||
		$path eq '/manager/reinstate_ticket' ||
		# the homepage shows the mugshot to visitors, so it is served without a login
		$path eq '/mugshot' ||
		$path =~ '^/public_view' ||
		# the public invoice's pay buttons and the providers' return pages carry
		# no session; each route reads the provider's own record before it writes
		$path =~ m{^/pay(?:/|$)} ||
		# the privacy notice is linked from the public homepage and the store, and
		# a visitor must be able to read it before asking for a ticket
		$path eq '/privacy' ||
		# the LoRaWAN network server's uplink webhook: no browser session, and the
		# route checks its own task token against the saved one
		$path eq '/watch/lorawan' ||
		# the generated UI/help catalogs and the dependency-free DOM translator are
		# static assets on the public pages too
		$path =~ m{^/i18n/} ||
		$path eq '/js/translate.js' ||
		# the enrollment page and the passkey sign-in routes are ways in, like
		# the box office: no session exists yet when they are used
		$path =~ m{^/passkey(?:/|$)} ||
		$path =~ m{^/manager/webauthn/login/(?:begin|finish)$} ||
		# the clock alarm rail: a peer pushes an alarm edit and its confirmation, or
		# a dismiss/snooze stop, with no session cookie. The route authenticates the
		# caller against the roster (peer_verify) before it writes anything.
		$path eq '/manager/clock/alarm' ||
		# the launcher's JawnOS row is drawn before a session exists, and the
		# catalog carries only app names and icon paths. The start list is the
		# same data, extracted from the start menu's own app markup.
		$path eq '/apps/list' ||
		$path eq '/apps/icon' ||
		$path eq '/apps/start' ||
		# every public page and the lock screen name the house's mark as their
		# favicon; it is one settings row, not a door, and the route only reads it
		$path eq '/house/logo.png' ||
		$path eq '/', ) {

		my $device = &subs::device_setter();
		$Manager::random_caching_string = &subs::jawn_version();
		$c->stash('device' => $device);
		$c->stash('string' => $Manager::random_caching_string);
		if ($c->param('ws_auth') && $remote_address ne $local_address) {
			my $success = 0;
			my $wsa = $c->param('ws_auth');
			my $pa = &subs::setting_grabber({ app => '__president', setting => 'ws_pa' });
			my @ws_auth = (defined $pa && length $pa) ? split($gb::universal_splitter, &subs::decrypter_strict($pa, $wsa)) : ();
			if ($remote_address eq $ws_auth[0] && $ws_auth[1] eq &subs::signatorial_designer()) {
					$c->session('authentication' => 'approved');
				#	$c->session('suds' => $c->param('suds'));
				#	$c->session('server_time' => &subs::rightNow());
					$success = 1;
			}
			if ($success == 0) {
				&authentication_passer($c)
			}

		}
		else {
			my $man = &authentication_passer($c);
		}

	}
});

Manager::app->hook(before_render => sub {
	my ($c, $args) = @_;
	no warnings 'uninitialized';
});

Manager::app->hook(after_render => sub  {
	my ($c, $output, $format) = @_;
  # Check if "gzip => 1" has been set in the stash
  return unless $c->stash->{gzip};

  # Check if user agent accepts gzip compression
  return unless ($c->req->headers->accept_encoding // '') =~ /gzip/i;
  $c->res->headers->append(Vary => 'Accept-Encoding');

  # Compress content with gzip
  $c->res->headers->content_encoding('gzip');

  gzip $output, \my $compressed;
  	$$output = $compressed;

  });

  # Every page this app serves carries one Content-Security-Policy, set in this
  # one place so no route has to remember it. It goes only on a text/html page
  # response and never over a header a route set itself (JawnOS::csp_applies
  # decides); JSON, assets and media are left alone. The policy text and the
  # reasoning live in lib/JawnOS.pm (content_security_policy), beside the gzip
  # helpers, because it is pure and testable without booting the app. The
  # policy is enforced, not report-only: see its comment for what 'unsafe-inline'
  # does and does not buy, and why a nonce is the next step.
  Manager::app->hook(after_dispatch => sub {
	my ($c) = @_;
	JawnOS::apply_csp($c->res->headers, $c->req->url->path->to_string // '');
	JawnOS::apply_hsts($c->res->headers, $c->req->is_secure);
  });

  # gzip text-ish responses on the way out. This is the one chokepoint that sees
  # both static assets (Mojolicious::Static calls $c->rendered, so after_dispatch
  # fires for them too) and dynamic responses. Binary hazards are avoided two ways:
  # an allowlist of compressible content types, and a skip for /file_open, where
  # rock_and_roll serves raw image/video/relay bytes under the default text/html.
  # A body already carrying a Content-Encoding (the after_render hook above) is
  # left alone, so the two never double-encode.
  Manager::app->hook(after_dispatch => sub {
  	my ($c) = @_;
  	my $res = $c->res;

  	return unless ($res->code // 0) == 200;
  	return if $res->headers->content_encoding;
  	return if $c->req->headers->range;
  	return unless (($c->req->method // '') =~ /^(?:GET|HEAD)$/);
  	return unless (($c->req->headers->accept_encoding // '') =~ /\bgzip\b/i);

  	my $type = lc($res->headers->content_type // '');
  	return unless $type =~ m{^text/(?:html|css|plain|xml|javascript)|^application/(?:json|javascript|xml)|^image/svg\+xml};

  	return if ($c->req->url->path->to_string // '') eq '/file_open';

  	my $body = $res->body;
  	return unless defined $body && !ref $body && length($body) >= 512;

  	gzip \$body, \my $gz;
  	return unless defined $gz && length($gz) && length($gz) < length($body);

  	$res->headers->content_encoding('gzip');
  	$res->headers->append(Vary => 'Accept-Encoding');
  	$res->headers->remove('Accept-Ranges');
  	$res->body($gz);
  	$res->headers->content_length(length $gz);
  });

  # A static asset fetched without a session - WebKit fetches the service-worker
  # script cookielessly, and any cookieless <img>/<link> does it too - used to
  # make the session hooks mint a brand-new session and set it on the response,
  # overwriting the browser's authenticated cookie, so the page was logged out on
  # its very next request. Static assets never need a session, so drop the cookie
  # they would set. A request that did carry a session keeps its refresh. This
  # runs around the dispatch because Mojolicious stores the session cookie after
  # the after_dispatch hooks, so it cannot be undone from one of those.
  Manager::app->hook(around_dispatch => sub {
  	my ($next, $c) = @_;
  	$next->();
  	my $path = $c->req->url->path->to_string // '';
  	return unless $path =~ m{^/(?:js|css|images|icons|sounds)/}
  		|| $path eq '/manifest.json'
  		|| $path eq '/service_worker.js';
  	return if $c->req->cookie($ENV{cookie_name} || 'president');
  	$c->res->headers->remove('Set-Cookie');
  });

  	# The settings memo lives for one request only.
	Manager::app->hook(after_dispatch => sub {
		my ($c) = @_;
		&subs::request_busy_change(-1) if $c->stash('request_busy');
		%subs::setting_memo = ();
		$subs::setting_memo_on = 0;
		%subs::self_identity_cache = ();
		%subs::agent_tool_active_cache = ();
		%subs::jawncode_index_cache = ();
		# Work outside a request (a background sub, a worker between jobs) must
		# not inherit the screen a previous request spoke for.
		$subs::request_device_uuid = '';
		$subs::appointment_source = '';
		%subs::clothesline_number_cache = ();
		&subs::visibility_cache_clear();
	});

  Manager::app->hook(after_dispatch => sub {
  	my ($c) = @_;
  	if ($c->res->code == 500) {

		# a request that died before any log line was recorded has no history to
		# walk: that is a missing record, not a reason to take the tree down with it
		my $history = eval { $c->stash('mojo.log')->{'parent'}->{'history'} } || [];
		foreach my $h (reverse sort @{$history} ) {
			if (eval { $h->[3]->{'message'} }) {
				my $errors = eval { decode_json &subs::setting_grabber({ app => 'terminal', setting => 'errors' }) } || [];
				my $uuid = &subs::random_string_creator(12);
				my $error = { timestamp => &subs::rightNow, code => $c->res->code, msg => substr($c->req->url->path . '<br>' . $h->[3]->{'message'}, 0, 8000), uuid => $uuid };
				push @{$errors}, $error;
				# A log that only ever grows turns the reader into an archive: keep the
				# newest entries and let the count at the top say how many there are.
				splice @{$errors}, 0, scalar(@{$errors}) - 300 if scalar(@{$errors}) > 300;
				my $jerror = encode_json $errors;

				&subs::setting_setter({ app => 'terminal', setting => 'errors', value => $jerror });
				&Websocket::send('server', { view => 'errors', console => $error, error => $uuid });
			}
		}
	}
});
1;
