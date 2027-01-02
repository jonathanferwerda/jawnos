#!/usr/bin/perl
# tests-for: engine/crates/jawn-vpn-android/Cargo.toml engine/crates/jawn-vpn-android/src/lib.rs engine/crates/jawn-vpn-android/src/abi.rs engine/crates/jawn-vpn-android/tests/android_vpn_client.rs engine/Cargo.toml android/app/src/main/cpp/JawnVpnAndroidJni.cpp android/app/src/main/java/com/jawnos/app/JawnVpnNative.java android/app/src/main/cpp/CMakeLists.txt scripts/build_engine.pl docs/home-vpn-engine.md t/2387-android-vpn-client.t
# covers:    job 00001384 - the Android VpnService native VPN client over j-vpn:
#            a TUN fd seam, direct UDP, an injected CryptoSuite, the status
#            record, the C ABI + JNI shim + Java facade and the Android build
#            staging.
use strict;
use warnings;
use Test::More;
use FindBin;

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "$path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text // '';
}

my $toml = slurp("$root/engine/crates/jawn-vpn-android/Cargo.toml");
like($toml, qr/name = "jawn-vpn-android"/, 'the Android VPN client crate exists');
like($toml, qr/crate-type = \["rlib", "cdylib"\]/, 'and builds a cdylib for the JNI shim');
like($toml, qr/j-vpn = \{ path = "\.\.\/\.\.\/\.\.\/kernel\/crates\/j-vpn" \}/, 'speaking the kernel j-vpn protocol');
like($toml, qr/jawnos-vpnd = \{ path = "\.\.\/jawnos-vpnd" \}/, 'through the Linux daemon PeerSession seam');
my $workspace = slurp("$root/engine/Cargo.toml");
like($workspace, qr/"crates\/jawn-vpn-android"/, 'the crate is an engine workspace member');

my $lib = slurp("$root/engine/crates/jawn-vpn-android/src/lib.rs");
like($lib, qr/pub trait TunIo/, 'the TUN fd seam is a trait');
like($lib, qr/pub struct FdTun/, 'with the VpnService fd adapter');
like($lib, qr/libc::O_NONBLOCK/, 'kept non-blocking');
like($lib, qr/pub struct VpnEngine/, 'an engine with poll_once');
like($lib, qr/pub struct VpnClient/, 'and a polling client with stop');
like($lib, qr/grant\.lookup\(dest\)/, 'routes by the peer capability grant');
like($lib, qr/grant\.allow_exit\(\)/, 'and honours an exit node default route');
like($lib, qr/\\"relay\\":\\"unavailable\\"/, 'reports the Tunnel relay unavailable');
like($lib, qr/\\"remote\\":\\"udp\\"/, 'over direct UDP');
like($lib, qr/VpnError::Replay/, 'refuses a replayed packet');

my $abi = slurp("$root/engine/crates/jawn-vpn-android/src/abi.rs");
like($abi, qr/pub struct VpnCryptoVtable/, 'the house CryptoSuite is an injected vtable');
like($abi, qr/pub extern "C" fn jawn_vpn_android_start\(tun_fd: c_int\) -> c_int/, 'start(tun_fd)');
like($abi, qr/pub extern "C" fn jawn_vpn_android_stop\(\) -> c_int/, 'stop()');
like($abi, qr/pub extern "C" fn jawn_vpn_android_status\(\) -> \*const c_char/, 'status()');
like($abi, qr/pub extern "C" fn jawn_vpn_android_config_peer\(/, 'peer grants config');

my $tests = slurp("$root/engine/crates/jawn-vpn-android/tests/android_vpn_client.rs");
like($tests, qr/fn tun_packet_is_sealed_to_the_peer_and_a_reply_reaches_the_tun/, 'the host tests cover the TUN-UDP round trip');
like($tests, qr/fn replayed_packet_is_refused_without_touching_the_tun/, 'replay refusal');
like($tests, qr/fn packet_no_grant_covers_is_refused_and_an_exit_node_takes_the_default_route/, 'grant and exit node');
like($tests, qr/fn abi_starts_the_client_with_an_injected_crypto_vtable_and_reports_status/, 'and the C ABI start/status/stop');

my $cpp = slurp("$root/android/app/src/main/cpp/JawnVpnAndroidJni.cpp");
like($cpp, qr/libjawn_vpn_android\.so/, 'the JNI shim dlopen()s libjawn_vpn_android.so');
like($cpp, qr/jawn_engine_lib::open\(kLibrary/, 'through the runtime-first loader');
like($cpp, qr/Java_com_jawnos_app_JawnVpnNative_nativeStart/, 'it exports nativeStart');
like($cpp, qr/Java_com_jawnos_app_JawnVpnNative_nativeStatus/, 'and nativeStatus');
my $cmake = slurp("$root/android/app/src/main/cpp/CMakeLists.txt");
like($cmake, qr/JawnVpnAndroidJni\.cpp/, 'the shim is built into libjawnaudio.so');
my $java = slurp("$root/android/app/src/main/java/com/jawnos/app/JawnVpnNative.java");
like($java, qr/public final class JawnVpnNative/, 'the Java facade exists');
like($java, qr/System\.loadLibrary\("jawnaudio"\)/, 'and loads the shim library');
like($java, qr/public static int start\(int tunFd\)/, 'wraps start(fd)');
like($java, qr/public static String status\(\)/, 'and status()');
my $build = slurp("$root/scripts/build_engine.pl");
like($build, qr/jawn-vpn-android/, 'build_engine builds the Android VPN client');
like($build, qr/libjawn_vpn_android\.so/, 'and stages it to the jniLibs dir');
my $docs = slurp("$root/docs/home-vpn-engine.md");
like($docs, qr/libjawn_vpn_android\.so/, 'the VPN engine doc records the Android client');
like($docs, qr/job 00001384/, 'with its job');

done_testing();
