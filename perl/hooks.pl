#!/usr/bin/env perl;

use strict;
use warnings;
no warnings 'once';
use Data::Dumper;
use Mojo::JSON qw(decode_json encode_json);
use JawnOS::Platform::Process ();
use JawnOS::AuthPolicy ();
use JawnOS::Log;

require "./perl/subroutines.pl";
our $config_file = read_file(&subs::config_path());
our $config = decode_json $config_file;
our $logfile = &subs::home($config->{'logfile'});
write_file($logfile, '') if not -e $logfile;
our $log = JawnOS::Log->new(path => $logfile);
# One UUID generator per worker. A fresh Data::UUID object per request costs far
# more than the ids it makes (create_str on a kept object is sub-microsecond),
# and hooks.pl makes two or three ids on every request.
our $uuid_generator;


Manager::app->hook(before_dispatch => sub {
	my ($c) = @_;
	# The CSP nonce for this page. It is one per session, not one per response:
	# a window, the start menu and every other fragment is fetched as its own
	# response, and its inline scripts run under the document's policy. A fresh
	# value per response could never match the page that inserts the fragment;
	# the session value is random and travels in the encrypted cookie, and a new
	# session gets a new one. The CSP hook clears the global after use so a
	# background render cannot inherit it.
	$subs::csp_nonce = $c->session('csp_nonce') // '';
	unless (length $subs::csp_nonce) {
		$subs::csp_nonce = JawnOS::csp_nonce_value();
		$c->session(csp_nonce => $subs::csp_nonce);
	}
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
	if (($c->session('authentication') || '') eq 'denial' || ($c->session('privilege') || '') eq 'blacklisted') {
		my $denial = $c->render(template => 'guest_layouts/denial', message => '... access denied.');
		$c->session('authentication' => 'denial');
		$c->rendered;
		return;
	#	$c->continue;		
	}
	if (($c->session('authentication') || '') ne 'approved') {
		my $total_upload = 0;
		my @uploads = @{$c->req->uploads};
		foreach my $u ( @uploads ) {
			$total_upload += $u->size;
		}
		if ($total_upload > 10000000 || ($c->session('authentication') || '') eq 'denied') {
			$c->stash('no' => 1);
			my $denial = $c->render(template => 'guest_layouts/denial', message => '... access denied.');
			$c->session('authentication' => 'denied');
			&subs::say_it('Upload denied');
			$c->rendered;
		}
	}

	# CSRF: a cookie-authenticated state change must come from the house's own
	# page. SameSite=Lax is the first line; this is the second, for a WebView that
	# ignores SameSite. A peer's signed request, an app-keyed caller and a caller
	# that proved a plain-WebSocket token are not browsers; the three beacon posts
	# cannot set a header. Address equality is deliberately NOT a proof: a tunnel
	# proxy can make a remote browser look loopback, which was the old carve-out.
	# An Origin naming another host is refused even with X-Requested-With,
	# because a cross-origin page cannot set that header.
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
		/mail/homepage_form
	);
	my $csrf_method = $c->req->method // '';
	my $csrf_path = $c->req->url->path->to_string;
	my $csrf_mutating = $csrf_method =~ /^(?:POST|PUT|PATCH|DELETE)$/
		|| ($csrf_method eq 'GET' && $csrf_get{$csrf_path});
	my $csrf_source = ($c->req->headers->header('Origin') // '')
		|| ($c->req->headers->header('Referer') // '');
	my $csrf_xhr = (($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i) ? 1 : 0;
	# A ws token is a bearer credential the page holds, not a guessable param.
	# Validate it here (ws_plain_auth restores the session from its cache row) so
	# a forged ?ws_token= cannot stand in for an Origin.
	my $csrf_ws_token = 0;
	if ($csrf_mutating && defined $c->param('ws_token')) {
		$csrf_ws_token = &ws_plain_auth($c) ? 1 : 0;
	}
	my @csrf_hosts = (
		$c->req->url->base->host, $config->{'domain'},
		&subs::public_origin_host(), &subs::local_domain(),
		'127.0.0.1', 'localhost', '::1'
	);
	my $csrf_ok = &JawnOS::AuthPolicy::csrf_allowed(
		mutating => $csrf_mutating,
		authentication => $c->session('authentication'),
		peer_signature => $c->req->headers->header('X-Peer-Signature'),
		app_authorization => $c->req->headers->header('X-Jawn-Authorization'),
		ws_token => $csrf_ws_token,
		beacon => ($csrf_path =~ m{^/manager/(?:debrief|js_error|security/media_lock)$}) ? 1 : 0,
		xhr => $csrf_xhr,
		source => $csrf_source,
		origin_ok => &subs::http_origin_ok($csrf_source, \@csrf_hosts, $csrf_xhr),
	);
	unless ($csrf_ok) {
		$log->info('csrf: refused ' . $csrf_method . ' ' . $csrf_path . ' from ' . ($c->tx->remote_address // '?') . ' source=' . ($csrf_source || '-'));
		$c->res->code(403);
		$c->render(text => 'forbidden');
		return;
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
	if (($c->session('authentication') || '') ne 'approved' && $ENV{PURPOSE} eq 'locker' && 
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
	# A tab's own id lives in its sessionStorage and rides each request as the
	# `browser_tab_id` param; that param is the tab signal. The session seed is
	# written once, when absent, and never rotated: rotating wrote the session on
	# every request and left the cookie one id ahead of the page. A document with
	# no tab signal is a new tab (or a reload the browser already holds an id for),
	# so it gets a fresh stash-only id; two tabs therefore never share one.
	my $tab_id = $c->param('browser_tab_id');
	if (!defined $tab_id || !length $tab_id) {
		$tab_id = $ug->create_str();
		unless (length($c->session('browser_tab_id') // '')) {
			$c->session('browser_tab_id' => $tab_id);
			$c->stash('website' => '');
		}
	}
	$c->stash('browser_tab_id' => $tab_id);

	# The browser's durable id (localStorage, not a tab) is seeded once. A
	# document without the param is normal, so this never rotates it; a client
	# that already carries it is only noted, as the watchdog sends it back.
	if ($c->param('browser_tab')) {
		$c->stash('browser_tab' => '2');
	}
	else {
		my $browser_tab = &JawnOS::AuthPolicy::durable_tab_id(
			$c->session('browser_tab'), sub { $ug->create_str() });
		$c->session('browser_tab' => $browser_tab)
			if &JawnOS::AuthPolicy::session_value_changed($c->session('browser_tab'), $browser_tab);
		$c->stash('browser_tab' => $browser_tab);
	}

	unless (&JawnOS::AuthPolicy::session_exempt($path)) {

		my $device = &subs::device_setter();
		$Manager::random_caching_string = &subs::jawn_version();
		$c->stash('device' => $device);
		$c->stash('string' => $Manager::random_caching_string);
		my $verdict;
		if ($c->param('ws_auth') && $remote_address ne $local_address) {
			my $success = 0;
			my $wsa = $c->param('ws_auth');
			my $pa = &subs::setting_grabber({ app => '__president', setting => 'ws_pa' });
			my @ws_auth = (defined $pa && length $pa) ? split($gb::universal_splitter, &subs::decrypter_strict($pa, $wsa)) : ();
			if (defined $ws_auth[0] && defined $ws_auth[1]
				&& $remote_address eq $ws_auth[0] && $ws_auth[1] eq &subs::signatorial_designer()) {
					$c->session('authentication' => 'approved');
				#	$c->session('suds' => $c->param('suds'));
				#	$c->session('server_time' => &subs::rightNow());
					$success = 1;
			}
			$verdict = $success ? 'approved' : &authentication_passer($c);
		}
		else {
			$verdict = &authentication_passer($c);
		}
		# `$c->rendered` is NOT a getter: it finishes the transaction (sets
		# mojo.finished, emits after_dispatch, sends the response). Calling it here
		# to ask whether a render happened therefore finalized an empty 200 on every
		# approved request before the route could render - the authenticated Manager
		# was a blank page (2026-12-17). `mojo.rendered` is the non-mutating flag the
		# dispatcher itself checks after before_dispatch.
		if (&JawnOS::AuthPolicy::gate_required($verdict, $c->stash('mojo.rendered'))) {
			# authentication_passer normally renders the Gate (or a 401 for an
			# XHR). If it returned a refusal without rendering, the route must not
			# run: answer the caller here rather than serving a private page.
			if ((($c->req->headers->header('X-Requested-With') // '') =~ /XMLHttpRequest/i)) {
				$c->res->code(401);
				$c->render(json => { error => 'session lapsed', authentication => 'revoked' });
			}
			else {
				$c->res->code(401);
				$c->render(template => 'gate', layout => 'gate',
					restore_list => [],
					webauthn_available => 0,
					start_dir => '',
					config => { 'gate' => { 'background_colour' => $config->{'gate'}->{'background_colour'} } },
				);
			}
			return;
		}

	}
});


  # Every page this app serves carries one Content-Security-Policy, set in this
  # one place so no route has to remember it. It goes only on a text/html page
  # response and never over a header a route set itself (JawnOS::csp_applies
  # decides); JSON, assets and media are left alone. The policy text and the
  # reasoning live in lib/JawnOS.pm (content_security_policy), beside the gzip
  # helpers, because it is pure and testable without booting the app. The
  # enforced value names this session's nonce and allows no inline script: a
  # page and every fragment it inserts carry the same value, so an injected
  # <script> or on*= handler is refused.
  Manager::app->hook(after_dispatch => sub {
	my ($c) = @_;
	JawnOS::apply_csp($c->res->headers, $c->req->url->path->to_string // '', $subs::csp_nonce);
	# The session keeps the value for the next response; the worker must not
	# hold it between requests.
	$subs::csp_nonce = '';
	JawnOS::apply_hsts($c->res->headers, $c->req->is_secure);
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
		# The session's own cookie name, not a guess from the environment: an app
		# configured with another name must still be recognised. Part33 reads it
		# the same way when it diagnoses an unreadable cookie.
		my $cookie_name = eval { $c->app->sessions->cookie_name } // '';
		return if length $cookie_name && $c->req->cookie($cookie_name);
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

	# The 500 page reads the app logger's recent history. Mojolicious' public
	# accessor is $app->log->history; the old code reached into the private
	# `mojo.log` stash handle's parent hash, which can move between releases. Each
	# entry is [time, level, @lines]; the error hook records a structured line whose
	# `message` is the text to show. Kept behind one helper so a history change is
	# one edit.
	sub _mojo_error_messages {
		my ($c) = @_;
		my $history = eval { $c->app->log->history } || [];
		return () unless ref $history eq 'ARRAY';
		my @messages;
		foreach my $entry ( reverse @{$history} ) {
			next unless ref $entry eq 'ARRAY';
			my $line = $entry->[3];
			my $message = (ref $line eq 'HASH') ? $line->{'message'} : undef;
			push @messages, $message if defined $message && length $message;
		}
		return @messages;
	}

	Manager::app->hook(after_dispatch => sub {
		my ($c) = @_;
		return unless ($c->res->code // 0) == 500;
		my @messages = _mojo_error_messages($c);
		return unless @messages;
		# One read of the row for the whole pass, one write at the end: the old
		# loop read and rewrote terminal/errors once per message.
		my $errors = eval { decode_json &subs::setting_grabber({ app => 'terminal', setting => 'errors' }) } || [];
		my @new;
		foreach my $message ( @messages ) {
			my $uuid = &subs::random_string_creator(12);
			push @new, { timestamp => &subs::rightNow, code => $c->res->code, msg => substr($c->req->url->path . '<br>' . $message, 0, 8000), uuid => $uuid };
		}
		# A log that only ever grows turns the reader into an archive: keep the
		# newest entries and let the count at the top say how many there are.
		$errors = &JawnOS::AuthPolicy::errors_append($errors, \@new, 300);
		&subs::setting_setter({ app => 'terminal', setting => 'errors', value => encode_json $errors });
		# Notify only after the row is written, so a reader that opens the console
		# sees the entry the notification names.
		foreach my $error ( @new ) {
			&Websocket::send('server', { view => 'errors', console => $error, error => $error->{'uuid'} });
		}
	});
1;
