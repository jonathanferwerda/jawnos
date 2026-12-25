# tests-for: lib/JawnOS/AuthPolicy.pm perl/hooks.pl lib/JawnOS/Manager/Part30.pm lib/JawnOS/Manager/Part33.pm
# covers:    one table now answers both gate questions, proven against the two
#            old lists; the CSRF decision no longer trusts a loopback address;
#            the login verdict is acted on; and the padlock/session/error
#            helpers round-trip.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOS::AuthPolicy;

my $root = "$FindBin::Bin/..";

# --- the two old lists, copied verbatim as the reference ---------------------
# These are the functions the change replaces. The sweep below asks both the
# old answer and the new one for every literal and every pattern in them.
sub ref_app_public {
	my $path = shift;
	return 0 unless defined $path;
	return 1 if $path eq '/' || $path eq '/homepage' || $path eq '/index.html';
	return 1 if $path eq '/house/logo.png';
	return 1 if $path =~ m{^/store(?:/|$)};
	return 1 if $path eq '/apps/list';
	return 1 if $path eq '/apps/icon';
	return 1 if $path =~ m{^/(?:css|js|images|icons|sounds|fonts|public|i18n)/};
	return 1 if $path =~ m{^/(?:favicon\.ico|manifest\.json|service_worker\.js|robots\.txt|privacy|mugshot|payment|play|file_open|denial)$};
	return 1 if $path eq '/manager/thumbs';
	return 1 if $path =~ m{^/(?:manager/)?box_office(?:/|$)};
	return 1 if $path =~ m{^/public_view(?:/|$)};
	return 1 if $path =~ m{^/pay(?:/|$)};
	return 1 if $path eq '/sesh_check' || $path eq '/gate';
	return 1 if $path eq '/manager/health';
	return 1 if $path =~ m{^/invite(?:/|$)};
	return 1 if $path eq '/manager/configure/join_request';
	return 1 if $path eq '/manager/health_report';
	return 1 if $path eq '/manager/available';
	return 1 if $path eq '/manager/clock/alarm';
	return 1 if $path eq '/manager/address_report';
	return 1 if $path eq '/manager/address_directory';
	return 1 if $path eq '/manager/address_lookup';
	return 1 if $path =~ m{^/passkey(?:/|$)};
	return 1 if $path eq '/manager/ws' || $path eq '/manager/tunnel/ws';
	return 1 if $path eq '/manager/remote_input' || $path eq '/manager/remote_input/ws';
	return 1 if $path eq '/manager/tunnel/alive'
		|| $path eq '/manager/configure/remote_machine/tunnel/request'
		|| $path eq '/manager/configure/remote_machine/tunnel/confirm'
		|| $path eq '/manager/configure/remote_machine/tunnel/close';
	return 1 if $path =~ m{^/manager/security/(?:padlock_|fingerprint_unlock|biometric_)};
	return 1 if $path eq '/manager/silence/peer';
	return 1 if $path eq '/manager/relay/hold';
	return 1 if $path eq '/manager/security/gate_peer';
	return 1 if $path eq '/manager/phone/greeting_peer';
	return 1 if $path =~ m{^/manager/device(?:/|$)};
	return 1 if $path =~ m{^/manager/app_release(?:/|$)};
	return 1 if $path =~ m{^/manager/app_download(?:/|$)};
	return 1 if $path eq '/manager/crew/state' || $path eq '/manager/crew/job';
	return 1 if $path =~ m{^/crest(?:/|$)};
	return 1 if $path eq '/manager/crest/cosign';
	return 1 if $path =~ m{^/(?:watch|teletype|embedded|device)(?:/|$)};
	return 0;
}

sub ref_session_exempt {
	my $path = shift;
	return 0 unless defined $path;
	return 1 if $path eq '/icons/logos/WelcomeLogo.png' ||
		$path eq "/image/make%20believe/crown.png" ||
		$path eq "/images/make%20believe/lock.png" ||
		$path eq '/images/make%20believe/cancel_button.png' ||
		$path eq "/images/make%20believe/up.png" ||
		$path eq "/images/decipherable/gift.png" ||
		$path eq "/images/decipherable/envelope.png" ||
		$path =~ m{^/icons/(?:sets|original)/} ||
		$path =~ '^/images/jbuttons' ||
		$path eq '/sesh_check' ||
		$path eq '/gate' ||
		$path eq '/js/gate.js' ||
		$path eq '/js/jquery.js' ||
		$path eq '/js/numeral.min.js' ||
		$path eq '/js/universal.js' ||
		$path =~ m{^/js/universal/} ||
		$path eq '/js/screensaver.js' ||
		$path eq '/js/character_environments.js' ||
		$path eq '/manifest.json' ||
		$path eq '/service_worker.js' ||
		$path eq '/css/universal.css' ||
		$path eq '/css/store.css' ||
		$path eq '/js/homepage.js' ||
		$path eq '/teletype/information' ||
		$path eq '/embedded/teletype/backup' ||
		$path =~ '^/box_office' ||
		$path =~ m{^/invite(?:/|$)} ||
		$path eq '/denial' ||
		$path eq '/js/jquery.ui.touch-punch.min.js' ||
		$path eq '/play' || $path eq '/file_open' ||
		$path eq '/manager/tunnel/ws' ||
		$path eq '/device/ws' ||
		$path eq '/manager/device_ws' ||
		$path eq '/manager/music/stream' ||
		$path eq '/manager/music/video' ||
		$path eq '/manager/music/video/mse' ||
		$path eq '/manager/studio/remote_state' ||
		$path eq '/manager/studio/remote_command' ||
		$path eq '/manager/studio/remote_devices' ||
		$path eq '/manager/studio/remote_device' ||
		$path eq '/manager/studio/monitor_stream' ||
		$path eq '/manager/studio/camera' ||
		$path eq '/manager/studio/cameras' ||
		$path eq '/manager/configure/remote_machine/tunnel/request' ||
		$path eq '/manager/configure/remote_machine/tunnel/confirm' ||
		$path eq '/manager/configure/remote_machine/tunnel/close' ||
		$path eq '/manager/configure/utility_controller/peer' ||
		$path eq '/payment' ||
		$path eq '/box_office/ticket_request' ||
		$path =~ '^/manager/device' ||
		$path eq '/js/device.js' ||
		$path eq '/manager/security/padlock_challenge' ||
		$path eq '/manager/security/padlock_unlock' ||
		$path eq '/manager/security/biometric_challenge' ||
		$path eq '/manager/security/biometric_unlock' ||
		$path eq '/manager/security/padlock_open_peer' ||
		$path eq '/manager/relay/hold' ||
		$path eq '/manager/security/gate_peer' ||
		$path eq '/manager/phone/greeting_peer' ||
		$path eq '/manager/security/padlock_key_show_peer' ||
		$path eq '/manager/silence/peer' ||
		$path eq '/manager/vault_share' ||
		$path eq '/manager/controller_admit' ||
		$path eq '/manager/controller_readmit' ||
		$path eq '/manager/tailnet_key' ||
		$path eq '/manager/key_push' ||
		$path eq '/manager/legacy_reseal' ||
		$path eq '/manager/legacy_keys' ||
		$path eq '/manager/operator_door' ||
		$path eq '/manager/remote_auth_test' ||
		$path eq '/manager/tunnel/alive' ||
		$path eq '/manager/health' ||
		$path eq '/manager/health/page' ||
		$path eq '/manager/health_report' ||
		$path eq '/manager/available' ||
		$path eq '/manager/configure/join_request' ||
		$path eq '/manager/configure/qa_device_ready' ||
		$path eq '/manager/configure/qa_schedule' ||
		$path eq '/manager/configure/qa_reports' ||
		$path eq '/manager/agent_tools/landing_queue' ||
			$path eq '/manager/agent_tools/landing_queue_peer' ||
		$path eq '/manager/address_report' ||
		$path eq '/manager/address_directory' ||
		$path eq '/manager/address_lookup' ||
		$path eq '/manager/navigation/position' ||
		$path eq '/manager/configure/backup_now' ||
		$path eq '/manager/configure/backup_status' ||
		$path eq '/manager/backup_serve' ||
		$path eq '/manager/backup/confirm' ||
		$path eq '/manager/sync_rows' ||
		$path eq '/manager/sync_tombstones' ||
		$path eq '/manager/sync_buckets' ||
		$path eq '/manager/records/repair' ||
		$path eq '/manager/configure/remote_upgrade' ||
		$path eq '/manager/store/number_mint' ||
		$path eq '/manager/store/number_block' ||
		$path eq '/manager/self_deploy' ||
		$path eq '/manager/president' ||
		$path =~ m{^/manager/folders/archive/(?:probe|receive|locate|discard|manifest(?:/append|/rescan)?)$} ||
		$path =~ m{^/manager/folders/cloud/(?:space|probe|receive|discard|register|unregister|delete)$} ||
		$path eq '/manager/games/peer_library' ||
		$path eq '/manager/games/serve' ||
		$path eq '/manager/rsync_pack' ||
		$path eq '/manager/rsync_unpack' ||
		$path eq '/manager/app_release' ||
		$path eq '/manager/app_download' ||
		$path eq '/manager/crew/state' ||
		$path eq '/manager/crew/job' ||
		$path =~ m{^/crest(?:/|$)} ||
		$path eq '/manager/crest/cosign' ||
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
		$path eq '/mugshot' ||
		$path =~ '^/public_view' ||
		$path =~ m{^/pay(?:/|$)} ||
		$path eq '/privacy' ||
		$path eq '/watch/lorawan' ||
		$path =~ m{^/i18n/} ||
		$path eq '/js/translate.js' ||
		$path =~ m{^/passkey(?:/|$)} ||
		$path =~ m{^/manager/webauthn/login/(?:begin|finish)$} ||
		$path eq '/manager/clock/alarm' ||
		$path eq '/apps/list' ||
		$path eq '/apps/icon' ||
		$path eq '/apps/start' ||
		$path eq '/house/logo.png' ||
		$path eq '/';
	return 0;
}

# Every literal path in either old list, plus a representative match and a
# near-miss for every pattern.
my @probes = qw(
	/ /homepage /index.html /house/logo.png /apps/list /apps/icon /apps/start
	/manager/thumbs /sesh_check /gate /manager/health /manager/health/page
	/manager/health_report /manager/available /manager/configure/join_request
	/manager/clock/alarm /manager/address_report /manager/address_directory
	/manager/address_lookup /manager/ws /manager/tunnel/ws /manager/remote_input
	/manager/remote_input/ws /manager/tunnel/alive
	/manager/configure/remote_machine/tunnel/request
	/manager/configure/remote_machine/tunnel/confirm
	/manager/configure/remote_machine/tunnel/close
	/manager/configure/utility_controller/peer /manager/silence/peer
	/manager/relay/hold /manager/security/gate_peer /manager/phone/greeting_peer
	/manager/crew/state /manager/crew/job /manager/crest/cosign
	/icons/logos/WelcomeLogo.png /image/make%20believe/crown.png
	/images/make%20believe/lock.png /images/make%20believe/cancel_button.png
	/images/make%20believe/up.png /images/decipherable/gift.png
	/images/decipherable/envelope.png /js/gate.js /js/jquery.js
	/js/numeral.min.js /js/universal.js /js/screensaver.js
	/js/character_environments.js /manifest.json /service_worker.js
	/css/universal.css /css/store.css /js/homepage.js /teletype/information
	/embedded/teletype/backup /denial /js/jquery.ui.touch-punch.min.js /play
	/file_open /device/ws /manager/device_ws /manager/music/stream
	/manager/music/video /manager/music/video/mse /manager/studio/remote_state
	/manager/studio/remote_command /manager/studio/remote_devices
	/manager/studio/remote_device /manager/studio/monitor_stream
	/manager/studio/camera /manager/studio/cameras /payment
	/box_office/ticket_request /js/device.js
	/manager/security/padlock_challenge /manager/security/padlock_unlock
	/manager/security/biometric_challenge /manager/security/biometric_unlock
	/manager/security/padlock_open_peer /manager/security/padlock_key_show_peer
	/manager/vault_share /manager/controller_admit /manager/controller_readmit
	/manager/tailnet_key /manager/key_push /manager/legacy_reseal
	/manager/legacy_keys /manager/operator_door /manager/remote_auth_test
	/manager/configure/qa_device_ready /manager/configure/qa_schedule
	/manager/configure/qa_reports /manager/agent_tools/landing_queue
	/manager/agent_tools/landing_queue_peer
	/manager/navigation/position /manager/configure/backup_now
	/manager/configure/backup_status /manager/backup_serve
	/manager/backup/confirm /manager/sync_rows /manager/sync_tombstones
	/manager/sync_buckets /manager/records/repair
	/manager/configure/remote_upgrade /manager/store/number_mint
	/manager/store/number_block /manager/self_deploy /manager/president
	/manager/games/peer_library /manager/games/serve /manager/rsync_pack
	/manager/rsync_unpack /manager/app_release /manager/app_download
	/manager/box_office /manager/box_office/approve /manager/box_office/decline
	/manager/box_office/blacklist /manager/box_office/blacklist/remove
	/manager/box_office/policy /manager/qrcode_generator
	/manager/ticket_privilege /manager/delete_ticket /manager/suspend_ticket
	/manager/renew_ticket /manager/reinstate_ticket /mugshot /privacy
	/watch/lorawan /js/translate.js
	/store /store/ /store/x /storeX
	/css/x /js/x /images/x /icons/x /sounds/x /fonts/x /public/x /i18n/x /js /cssX
	/favicon.ico /robots.txt /favicon.ico/x
	/box_office /box_office/x /box_officeX /manager/box_office/x /manager/box_officeX
	/public_view /public_view/x /public_viewX
	/pay /pay/x /payX /invite /invite/x /inviteX /passkey /passkey/x /passkeyX
	/manager/security/padlock_x /manager/security/biometric_x
	/manager/security/fingerprint_unlock /manager/security/other
	/manager/device /manager/device/x /manager/deviceX /manager/device_ws
	/manager/app_release/x /manager/app_releaseX /manager/app_download/x
	/manager/app_downloadX
	/watch /watch/x /teletype /teletype/x /embedded /embedded/x /device /device/x /watchX
	/icons/sets/x /icons/original/x /icons/other/x
	/images/jbuttons /images/jbuttons/x /js/universal/x
	/manager/folders/archive/probe /manager/folders/archive/receive
	/manager/folders/archive/locate /manager/folders/archive/discard
	/manager/folders/archive/manifest /manager/folders/archive/manifest/append
	/manager/folders/archive/manifest/rescan /manager/folders/archive/nope
	/manager/folders/cloud/space /manager/folders/cloud/probe
	/manager/folders/cloud/receive /manager/folders/cloud/discard
	/manager/folders/cloud/register /manager/folders/cloud/unregister
	/manager/folders/cloud/delete /manager/folders/cloud/nope
	/i18n /i18n/x /manager/webauthn/login/begin
	/manager/webauthn/login/finish /manager/webauthn/login/other
	/crest /crest/x /crestX
);

my @app_mismatch;
my @session_mismatch;
foreach my $path (@probes) {
	my $old_app = ref_app_public($path);
	my $new_app = JawnOS::AuthPolicy::app_public($path) ? 1 : 0;
	push @app_mismatch, "$path old=$old_app new=$new_app" if $old_app != $new_app;
	my $old_session = ref_session_exempt($path);
	my $new_session = JawnOS::AuthPolicy::session_exempt($path) ? 1 : 0;
	push @session_mismatch, "$path old=$old_session new=$new_session" if $old_session != $new_session;
}
is_deeply(\@app_mismatch, [], 'the app flag answers exactly as app_public_path did')
	or diag(join "\n", @app_mismatch);
is_deeply(\@session_mismatch, [], 'the session flag answers exactly as the hooks unless did')
	or diag(join "\n", @session_mismatch);

ok(!JawnOS::AuthPolicy::app_public(undef), 'an undefined path is not public');
ok(!JawnOS::AuthPolicy::session_exempt(undef), 'an undefined path is not exempt');

# --- the two call sites are the table's two readers -------------------------
my $part30 = read_file("$root/lib/JawnOS/Manager/Part30.pm");
like($part30, qr/sub app_public_path\b.*?JawnOS::AuthPolicy::app_public/s,
	'app_public_path delegates to the one table');
my $hooks = read_file("$root/perl/hooks.pl");
like($hooks, qr/unless \(&JawnOS::AuthPolicy::session_exempt\(\$path\)\)/,
	'the login pass asks the one table');
unlike($hooks, qr/unless \(\$path eq '\/icons\/logos\/WelcomeLogo\.png'/,
	'the old inline allowlist is gone');
like($hooks, qr/use warnings;/, 'hooks.pl compiles with warnings on');
unlike($hooks, qr/^no warnings;$/m, 'and no longer turns them all off');
unlike($hooks, qr/IO::Compress::Gzip/, 'the duplicate gzip import is gone');
unlike($hooks, qr/Manager::app->hook\(after_render/, 'the after_render gzip hook is gone');
unlike($hooks, qr/gzip \\\$body, \\my \$gz/, 'the after_dispatch gzip hook is gone');
unlike($hooks, qr/Manager::app->hook\(before_render/, 'the empty before_render hook is gone');

# --- CSRF -------------------------------------------------------------------
my %csrf = (mutating => 1, authentication => 'approved');
ok(JawnOS::AuthPolicy::csrf_allowed(%csrf, peer_signature => 'sig', origin_ok => 0),
	'a pinned peer signature is proof enough');
ok(JawnOS::AuthPolicy::csrf_allowed(%csrf, app_authorization => 'key', origin_ok => 0),
	'an app-key signature is proof enough');
ok(JawnOS::AuthPolicy::csrf_allowed(%csrf, ws_token => 1, origin_ok => 0),
	'a validated ws token is proof enough');
ok(JawnOS::AuthPolicy::csrf_allowed(%csrf, origin_ok => 1, xhr => 1,
	source => 'https://127.0.0.1:3000/manager/x'),
	'a same-origin XHR passes');
ok(!JawnOS::AuthPolicy::csrf_allowed(%csrf, origin_ok => 0, xhr => 1,
	source => 'https://evil.example/x'),
	'a cross-origin request is refused');
ok(JawnOS::AuthPolicy::csrf_allowed(%csrf, origin_ok => 1, xhr => 1, source => ''),
	'a missing Origin on an XHR keeps its documented carve-out');
ok(!JawnOS::AuthPolicy::csrf_allowed(%csrf, origin_ok => 0,
	remote_address => '127.0.0.1', local_address => '127.0.0.1'),
	'a loopback address is not a CSRF proof (the tunnel case)');
ok(JawnOS::AuthPolicy::csrf_allowed(%csrf, origin_ok => 0, beacon => 1),
	'the three beacons pass without a header');
ok(JawnOS::AuthPolicy::csrf_allowed(mutating => 0, authentication => 'approved', origin_ok => 0),
	'a read is outside the CSRF question');
ok(JawnOS::AuthPolicy::csrf_allowed(mutating => 1, authentication => 'revoked', origin_ok => 0),
	'a non-approved session is not CSRF-gated here');
like($hooks, qr/JawnOS::AuthPolicy::csrf_allowed/, 'hooks.pl asks the pure CSRF decision');
unlike($hooks, qr/remote_address ne \$c->tx->local_address\n\s*\|\|/, 
	'the old loopback/Forwarded bypass is gone');

# --- the login verdict ------------------------------------------------------
ok(JawnOS::AuthPolicy::gate_required('revoked', 0), 'a refusal that rendered nothing must be answered');
ok(JawnOS::AuthPolicy::gate_required(undef, 0), 'a missing verdict is a refusal');
ok(!JawnOS::AuthPolicy::gate_required('revoked', 1), 'a refusal that already rendered is left alone');
ok(!JawnOS::AuthPolicy::gate_required('approved', 0), 'an approval needs no gate');
like($hooks, qr/JawnOS::AuthPolicy::gate_required\(\$verdict, \$c->stash\('mojo\.rendered'\)\)/,
	'hooks.pl acts on authentication_passer\'s verdict without finishing the response');

# --- session writes ---------------------------------------------------------
ok(JawnOS::AuthPolicy::session_stamp_due(undef, 10_000), 'no stamp is due');
ok(JawnOS::AuthPolicy::session_stamp_due('nope', 10_000), 'a non-numeric stamp is due');
ok(!JawnOS::AuthPolicy::session_stamp_due(10_000, 10_000), 'the same millisecond is not rewritten');
ok(!JawnOS::AuthPolicy::session_stamp_due(10_000, 10_999), 'under a second is not rewritten');
ok(JawnOS::AuthPolicy::session_stamp_due(10_000, 11_000), 'a second is due');
ok(!JawnOS::AuthPolicy::session_stamp_due(10_000, 9_000), 'a clock stepped backwards is not due');
ok(JawnOS::AuthPolicy::session_stamp_due(10_000, 10_500, 500), 'the caller may name the floor');
ok(!JawnOS::AuthPolicy::session_value_changed('same', 'same'), 'an unchanged value is not written');
ok(JawnOS::AuthPolicy::session_value_changed('old', 'new'), 'a changed value is written');
ok(JawnOS::AuthPolicy::session_value_changed(undef, 'new'), 'a first value is written');
ok(!JawnOS::AuthPolicy::session_value_changed('old', undef), 'an undefined value is not');
is(JawnOS::AuthPolicy::durable_tab_id('seed', sub { 'new' }), 'seed', 'a stored browser id wins');
is(JawnOS::AuthPolicy::durable_tab_id(undef, sub { 'new' }), 'new', 'an absent browser id is minted');
is(JawnOS::AuthPolicy::durable_tab_id('', sub { 'new' }), 'new', 'an empty browser id is minted');
my $tab_mints = 0;
is(JawnOS::AuthPolicy::durable_tab_id('seed', sub { $tab_mints++; 'new' }), 'seed',
	'the stored browser id costs no mint');
is($tab_mints, 0, 'and the mint was not called');
like($hooks, qr/JawnOS::AuthPolicy::durable_tab_id\(\s*\$c->session\('browser_tab'\)/s,
	'hooks.pl seeds browser_tab through the durable helper');
like($hooks, qr/\$c->session\('browser_tab' => \$browser_tab\)\s*\n\s*if &JawnOS::AuthPolicy::session_value_changed/,
	'and writes browser_tab only when it changes');
like($hooks, qr/\$c->stash\('browser_tab' => '2'\)/,
	'a client that already carries browser_tab is still noted');
unlike($hooks, qr/unless \(\$c->param\('browser_tab'\)\) \{\s*\n\s*my \$uuid = \$ug->create_str\(\);\s*\n\s*\$c->stash\('browser_tab' => \$uuid \);\s*\n\s*\$c->session\('browser_tab' => \$uuid \);/,
	'browser_tab is no longer rotated on every request');
my $part33 = read_file("$root/lib/JawnOS/Manager/Part33.pm");
like($part33, qr/JawnOS::AuthPolicy::session_stamp_due/, 'Part33 uses the stamp helper');
like($part33, qr/JawnOS::AuthPolicy::session_value_changed/, 'Part33 writes a value only when it changes');
like($part33, qr/JawnOS::AuthPolicy::padlock_row_cache_fetch/, 'Part33 uses the bounded padlock cache');
like($part33, qr/JawnOS::AuthPolicy::padlock_row_cache_clear/, 'and clears it at a lock write');

# --- the padlock row cache --------------------------------------------------
JawnOS::AuthPolicy::padlock_row_cache_clear();
my $calls = 0;
my $row = { uuid => 'padlock-row' };
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(1_000, sub { $calls++; return $row; }, 5_000),
	$row, 'the first fetch returns the fetched row');
is($calls, 1, 'and calls the fetcher once');
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(2_000, sub { $calls++; return $row; }, 5_000),
	$row, 'a fresh cache hit returns the same row');
is($calls, 1, 'without another database read');
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(7_000, sub { $calls++; return undef; }, 5_000),
	undef, 'past the ttl the fetcher is asked again');
is($calls, 2, 'the ttl bounds the copy');
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(7_500, sub { $calls++; return $row; }, 5_000),
	undef, 'an absent answer is cached too');
is($calls, 2, 'so a house with no padlock row stops reading it');
JawnOS::AuthPolicy::padlock_row_cache_clear();
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(7_600, sub { $calls++; return $row; }, 5_000),
	$row, 'clearing forces a fresh read');
is($calls, 3, 'one more call after the clear');
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(9_000, sub { $calls++; return $row; }, 5_000),
	$row, 'a forward hit inside the ttl is served from the one slot');
is($calls, 3, 'without a new fetch');
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(7_000, sub { $calls++; return { uuid => 'other' }; }, 5_000)->{'uuid'},
	'other', 'a backwards clock forces a fresh read rather than a stale hit');
is($calls, 4, 'the backwards case read once');
is(JawnOS::AuthPolicy::padlock_row_cache_fetch(7_100, sub { $calls++; return $row; }, 5_000)->{'uuid'},
	'other', 'the cache still holds exactly one slot');
is($calls, 4, 'and does not grow a second entry');
ok(JawnOS::AuthPolicy::padlock_contexts_general([qw(general)]), 'a general context is found');
ok(!JawnOS::AuthPolicy::padlock_contexts_general([qw(phone)]), 'another context is not general');
ok(!JawnOS::AuthPolicy::padlock_contexts_general(undef), 'no contexts means no general lock');
ok(!JawnOS::AuthPolicy::padlock_contexts_general('general'), 'a non-array is not a context list');

# --- the 500 log batch ------------------------------------------------------
my $appended = JawnOS::AuthPolicy::errors_append([], [ { uuid => 1 }, { uuid => 2 } ], 300);
is_deeply($appended, [ { uuid => 1 }, { uuid => 2 } ], 'new entries append in order');
my @many = map { { uuid => $_ } } 1 .. 305;
my $capped = JawnOS::AuthPolicy::errors_append([], \@many, 300);
is(scalar @{$capped}, 300, 'the 300-entry cap holds');
is($capped->[0]->{'uuid'}, 6, 'the oldest entries are dropped');
is($capped->[-1]->{'uuid'}, 305, 'the newest is kept');
my $carried = JawnOS::AuthPolicy::errors_append([ { uuid => 'old' } ], [ { uuid => 'new' } ], 300);
is_deeply($carried, [ { uuid => 'old' }, { uuid => 'new' } ], 'an existing row is kept and extended');
is_deeply(JawnOS::AuthPolicy::errors_append('bad', 'bad', 300), [], 'non-arrays are treated as empty');
like($hooks, qr/JawnOS::AuthPolicy::errors_append/, 'hooks.pl uses the batching helper');

# --- the cookie name --------------------------------------------------------
like($hooks, qr/\$c->app->sessions->cookie_name/, 'the static-asset cookie check asks the session');
unlike($hooks, qr/\$ENV\{cookie_name\}/, 'not the environment');

# --- the rendered flag ------------------------------------------------------
# `$c->rendered` finalizes the transaction; it is not a getter. Passing it to
# the verdict check finalized an empty 200 before the route could render, so an
# approved Manager page was blank (2026-12-17). The non-mutating flag the
# dispatcher checks after before_dispatch is `mojo.rendered`.
like($hooks, qr/gate_required\([^;\n]*\$c->stash\('mojo\.rendered'\)/,
	'the verdict check reads the non-mutating rendered flag');
unlike($hooks, qr/gate_required\([^;\n]*\$c->rendered/,
	'and never calls $c->rendered to ask whether a render happened');

done_testing();
