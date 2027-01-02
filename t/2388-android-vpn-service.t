#!/usr/bin/perl
# tests-for: android/app/src/main/java/com/jawnos/app/JawnVpnService.java android/app/src/main/java/com/jawnos/app/JawnVpnController.java android/app/src/main/java/com/jawnos/app/JawnVpnNetwork.java android/app/src/main/java/com/jawnos/app/JawnVpnBuilder.java android/app/src/main/java/com/jawnos/app/JawnVpnParcel.java android/app/src/main/java/com/jawnos/app/JawnVpnBridge.java android/app/src/main/java/com/jawnos/app/JawnWebBridgeHost.java android/app/src/main/AndroidManifest.xml android/app/build.gradle docs/home-vpn-engine.md t/2388-android-vpn-service.t
# covers:    job 00001381 - the house VPN Android classes (JawnVpnService
#            extends VpnService, JawnVpnController/Network/Builder/Parcel) beside
#            the Tailscale ones, the supervisor rules, the status JSON shape the
#            JawnVpnBridge answers and the bridge rewire.
use strict;
use warnings;

use FindBin ();
use Test::More;

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "$path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $dir = "$root/android/app/src/main/java/com/jawnos/app";
for my $name (qw(
	JawnVpnService.java JawnVpnController.java JawnVpnNetwork.java
	JawnVpnBuilder.java JawnVpnParcel.java JawnVpnBridge.java
)) {
	ok(-f "$dir/$name", "the house VPN class $name is in the app source");
}

my $service = slurp("$dir/JawnVpnService.java");
my $controller = slurp("$dir/JawnVpnController.java");
my $network = slurp("$dir/JawnVpnNetwork.java");
my $builder = slurp("$dir/JawnVpnBuilder.java");
my $parcel = slurp("$dir/JawnVpnParcel.java");
my $bridge = slurp("$dir/JawnVpnBridge.java");
my $host = slurp("$dir/JawnWebBridgeHost.java");

# --- the service is a VpnService and the four actions exist -------------------
like($service, qr/public class JawnVpnService extends VpnService\b/,
	'the house VPN service is a VpnService');
for my $action (qw(START STOP SUPERVISE RETRY)) {
	like($service, qr/ACTION_$action = "com\.jawnos\.app\.VPN_$action"/,
		"the service has its own $action action, apart from the tailnet's");
}
like($service, qr/createChannel\(CHANNEL, "JawnOS VPN"/,
	'the notification channel is the house VPN one');

# --- the supervisor rules mirror JawnTailnetService ---------------------------
like($service, qr/BACKOFF_MS = \{\s*5_000L, 15_000L, 60_000L, 5 \* 60_000L, 15 \* 60_000L\s*\}/,
	'the retry ladder is 5s, 15s, 60s, 5m, 15m');
like($service, qr/START_VERIFY_MS = 30_000L/, 'a start is leashed after 30 seconds');
like($service, qr/SLOW_RETRY_MS = 15 \* 60_000L/, 'a state a person has to fix retries in 15 minutes');
like($service, qr/NO_NETWORK_RETRY_MS = 60_000L/, 'no network retries in a minute');
like($service, qr/ALARM_FLOOR_MS = 15 \* 60_000L/, 'the alarm is a floor under the ladder');
like($service, qr/private boolean shouldWatch\(\) \{\s*return JawnVpnController\.isEnabled\(this\)\s*&& JawnVpnController\.isAutoconnect\(this\);/,
	'it chases the tunnel only while enabled and autoconnect is on');
like($service, qr/handler\.postDelayed\(retry, delayMs\)/, 'the short rungs live in a Handler');
like($service, qr/am\.setAndAllowWhileIdle\(AlarmManager\.RTC_WAKEUP, when, retryIntent\(\)\)/,
	'the same retry is mirrored into an allow-while-idle alarm');
like($service, qr/PendingIntent\.getForegroundService\(this, RETRY_REQUEST/,
	'the retry alarm starts the service in the foreground');
like($service, qr/private void onConnected\(\) \{\s*supervisorPrefs\(\)\.edit\(\)\.putInt\(KEY_ATTEMPTS, 0\)/,
	'connected resets the ladder');
like($service, qr/SUPERVISOR_PREFS = "jawn_vpn_supervisor"/,
	'the supervisor keeps its own prefs, not the tailnet one');
like($service, qr/leashUntil = System\.currentTimeMillis\(\) \+ START_VERIFY_MS/,
	'opening an attempt arms the leash');
like($service, qr/standDown\(JawnVpnController\.NO_NETWORK, NO_NETWORK_RETRY_MS\)/,
	'a missing physical network is a named state, not a slow start');
like($service, qr/VpnService\.prepare\(this\)/, 'a start without the VPN consent is refused, not left starting');
like($service, qr/if \(!nativeError\(\)\.contains\("taken and closed"\)\)/,
	'the refused start closes the TUN fd only when the native client did not take it');
like($service, qr/private static String nativeError\(\)/,
	'and reads the refusal text from the native status record');
like($service, qr/ParcelFileDescriptor\.adoptFd\(fd\)\.close\(\)/,
	'closing a fd the client left open goes through the parcel wrapper, not a raw close');

# --- the controller owns the state in its own prefs ---------------------------
like($controller, qr/PREFS = "jawn_vpn"/, 'the controller state lives in the jawn_vpn prefs');
unlike($controller, qr/getFilesDir|STATUS_DIR|STATUS_FILE/,
	'no state file is written beside the tailnet status file');
unlike($controller . $service, qr/files\/tailnet|"jawn_tailnet"/,
	'the house VPN never touches files/tailnet or the jawn_tailnet prefs');
for my $const (qw(OFF STARTING CONNECTED DISCONNECTED NEEDS_APPROVAL NEEDS_KEY NEEDS_SERVER NO_NETWORK ERROR)) {
	like($controller, qr/public static final String $const = "/,
		"the status vocabulary keeps $const");
}

# --- the status JSON keeps the keys the Network card and VPN button read -------
for my $key (qw(state online has_key attempts at backend next_retry_at available exit peers haveNodeKey)) {
	like($controller, qr/put\("$key"/, "the status JSON publishes $key");
}
like($controller, qr/if \(!isEnabled\(context\) && JawnTailnetController\.isEnabled\(context\)\) \{\s*return JawnTailnetController\.statusJson\(context\);/,
	'while the house VPN is off and Tailscale is on, the bridge still answers from the Tailscale client');
like($controller, qr/public static String setExitNode\(Context context, String ip\)/,
	'the bridge exit-node choice is the controller\'s');
like($controller, qr/JawnVpnService\.requestRetry\(context\)/,
	'a changed exit node asks the live service to re-plan');

# --- the builder: address, house route, house resolver, IPv4, guests no DNS ---
like($builder, qr/if \(!guest\) addDnsServer\(dnsServer\);/,
	'a guest gets no DNS server on the tunnel');
like($builder, qr/allowFamily\(OsConstants\.AF_INET\)/, 'the IPv4 family is allowed');
like($builder, qr/addRoute\(route, routePrefix\)/, 'the house route prefix is added');
like($builder, qr/public JawnVpnParcel establish\(\)/, 'establish() returns the parcel wrapper');
like($parcel, qr/pfd\.detachFd\(\)/, 'the parcel hands the raw fd to the native client');
like($network, qr/static Network pick\(ConnectivityManager cm\)/,
	'the underlying network picker mirrors the tailnet one');

# --- the bridge is rewired to the house VPN, the host mapping is kept ---------
like($bridge, qr/return JawnVpnController\.statusJson\(context\);/,
	'JawnVpnBridge.status() answers from the house VPN controller');
like($bridge, qr/return JawnVpnController\.setExitNode\(context, ip == null \? "" : ip\);/,
	'JawnVpnBridge.setExitNode() goes through the house VPN controller');
like($host, qr/case "JawnVpnBridge": return "JawnVPN";/,
	'the JawnVpnBridge -> JawnVPN host mapping is unchanged');

# --- the manifest declares the service beside Tailscale; Tailscale stays ------
my $manifest = slurp("$root/android/app/src/main/AndroidManifest.xml");
like($manifest, qr/android:name="\.app\.JawnVpnService"[\s\S]{0,400}?android\.net\.VpnService/,
	'the house VPN service is declared as a VpnService');
like($manifest, qr/android:name="\.app\.JawnVpnService"[\s\S]{0,900}?jawnos-vpn"/,
	'with its specialUse foreground-service subtype');
like($manifest, qr/android:name="\.app\.JawnTailnetService"/,
	'the Tailscale service stays declared until the parity gate');
my $gradle = slurp("$root/android/app/build.gradle");
like($gradle, qr/libtailscale\.aar|libtailscale/,
	'libtailscale.aar stays packaged until the parity gate');
my ($version) = $gradle =~ /versionCode\s+(\d+)/;
ok(defined $version && $version >= 1633, 'the APK version moved past the last published build (1632)');
my $doc = slurp("$root/docs/home-vpn-engine.md");
like($doc, qr/JawnVpnService/, 'docs/home-vpn-engine.md names the house VPN classes');

done_testing();
