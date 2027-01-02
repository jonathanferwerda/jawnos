#!/usr/bin/perl
# tests-for: android/app/src/main/java/com/jawnos/app/JawnVpnRoster.java android/app/src/main/java/com/jawnos/app/JawnVpnJoin.java android/app/src/main/java/com/jawnos/app/JawnVpnController.java android/app/src/main/java/com/jawnos/app/JawnVpnService.java android/app/src/test/java/com/jawnos/app/JawnVpnRosterTest.java android/scripts/t/sensors.t android/app/build.gradle docs/home-vpn-engine.md docs/house-dns.md docs/tailnet-parity.md t/2389-android-vpn-join.t
# covers:    job 00001382 - the Android house VPN roster join: each peer's
#            identity from its pinned Ed25519 pubkey, its house VPN address and
#            UDP endpoint, the exit-node grant from the exit row, the house
#            resolver as DNS (none for a guest), the local roster read and the
#            join before a start.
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
my $roster = slurp("$dir/JawnVpnRoster.java");
my $join = slurp("$dir/JawnVpnJoin.java");
my $controller = slurp("$dir/JawnVpnController.java");
my $service = slurp("$dir/JawnVpnService.java");
my $test = slurp("$root/android/app/src/test/java/com/jawnos/app/JawnVpnRosterTest.java");

ok(-f "$dir/JawnVpnRoster.java", 'the pure roster row parser is in the app source');
ok(-f "$dir/JawnVpnJoin.java", 'the Android roster join is in the app source');
ok(-f "$root/android/app/src/test/java/com/jawnos/app/JawnVpnRosterTest.java",
	'with a plain JVM test for the row parsing');

# --- the parser is pure: a JVM test may call it --------------------------------
unlike($roster, qr/^import\s+android\./m, 'the row parser has no Android import (runs on a plain JVM)');
unlike($roster, qr/org\.json/, 'and no org.json stub call');
like($roster, qr/public static String peerIdHex\(String pubkeyPem\)/,
	'the j-vpn identity comes from the row pubkey');
like($roster, qr/public static String vpnAddress\(String vpnIp, String tailnetIp\)/,
	'the address is vpn_ip else the legacy tailnet_ip');
like($roster, qr/public static String endpoint\(String lanIp, String vpnIp\)/,
	'the UDP endpoint is the LAN ip else the VPN address');
like($roster, qr/public static Peer parseRow\(String\[\] row, String selfSignatorial\)/,
	'one roster row parses into a peer');
like($roster, qr/public static List<Peer> peers\(String\[\]\[\] rows, String selfSignatorial\)/,
	'a list of rows parses into the peers');
like($roster, qr/public static String resolverAddress\(List<Peer> peers, String resolverName\)/,
	'the resolver row answers DNS');
like($roster, qr/public static String exitAddress\(List<Peer> peers, String chosenExit, String exitName\)/,
	'the exit row carries the grant');
like($roster, qr/public static String peersJson\(List<Peer> peers, String exitIp\)/,
	'and the plan JSON is built for the controller');
like($roster, qr/VPN_PORT = 41820/, 'the UDP port is the house VPN transport port');
like($roster, qr/EPOCH = 1/, 'the key epoch starts at 1');
like($roster, qr/!selfSignatorial\.isEmpty\(\) && signatorial\.equals\(selfSignatorial\)/,
	'this device row is skipped as a peer');
like($roster, qr/der\.length != 44/, 'only an Ed25519 SPKI key becomes an identity');
like($roster, qr/private static String json\(String value\)/, 'the plan JSON escapes its strings');

# --- the join reads the local roster read-only ---------------------------------
like($join, qr/SQLiteDatabase\.OPEN_READONLY/, 'the roster database is opened read-only');
like($join, qr/FROM remote_machines/, 'the roster table is remote_machines');
like($join, qr/rosterRows\(Context context\)/, 'the join reads the rows from the house database');
like($join, qr/signatorial\(Context context\)/, 'and this device signatorial from config.json');
like($roster, qr/public static Join resolve\(List<Peer> peers, String address, String chosenExit\)/, 'the join decisions (exit, DNS, route, guest) are a pure helper too');
like($join, qr/JawnVpnController\.setPlan\(context, plan, join\.dns, join\.route, join\.guest\)/,
	'the join stores the plan through the controller');
like($join, qr/JawnVpnController\.setAddress\(context, join\.address\)/,
	'and stores this device house VPN address');
like($join, qr/JawnVpnController\.setExitNode\(context, exit\)/,
	'the exit grant is stored as the chosen exit node');

# --- the controller and the service --------------------------------------------
like($controller, qr/public static void setAddress\(Context context, String address\)/,
	'the controller stores the joined address');
like($service, qr/JawnVpnJoin\.join\(this\)/, 'the service joins the roster before a start');

# --- the JVM test is registered with the app unit runner ----------------------
my $runner = slurp("$root/android/scripts/t/sensors.t");
like($runner, qr/JawnVpnRoster\.java/, 'the JVM runner compiles the pure parser');
like($runner, qr/com\.jawnos\.app\.JawnVpnRosterTest/, 'and runs its test class');
like($test, qr/class JawnVpnRosterTest/, 'the test class is JawnVpnRosterTest');
like($test, qr/peerIdIsTheRowsEd25519Key/, 'it pins the peer id from the row key');
like($test, qr/theResolverRowAnswersDnsAndTheExitRowCarriesTheGrant/,
	'the resolver DNS and the exit grant');
like($test, qr/theSelfRowAndRowsWithoutAUsableKeyOrAddressAreSkipped/,
	'and the skipped rows');

# --- the docs record the join ---------------------------------------------------
my $doc = slurp("$root/docs/home-vpn-engine.md");
like($doc, qr/JawnVpnRoster/, 'docs/home-vpn-engine.md names the roster join classes');
like($doc, qr/41820/, 'and the house VPN transport port');
my $dns = slurp("$root/docs/house-dns.md");
like($dns, qr/VpnService.*resolver|resolver row|JawnVpnJoin/i,
	'docs/house-dns.md records the Android VpnService DNS wiring');
my $parity = slurp("$root/docs/tailnet-parity.md");
like($parity, qr/JawnVpnJoin|roster join/, 'docs/tailnet-parity.md records the join');

done_testing();
