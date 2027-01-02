#!/usr/bin/perl
# Bump the JawnOS Android app and build+stage the next APK, in one step.
#
#   perl scripts/app_build.pl [--repo DIR] [--no-build] [--debug] [--no-engine] [--no-tinyasr]
#                            [--channel stable|working] [--no-index | --index-only]
#
# It:
# 1. bumps versionCode (+1) and the patch segment of versionName in
#    app/build.gradle,
# 2. makes sure local.properties points at an Android SDK,
# 3. rebuilds the Android engine libraries (libjawn_audio.so and libjawn_ui.so)
#    with scripts/build_engine.pl --android into the app's jniLibs, so the APK
#    ships this tree's engines rather than the last hand-staged ones, and the
#    app's offline tinyasr library (libjawn_tinyasr.so, scripts/tinyasr_build.pl
#    --android beside the NDK); --no-engine and --no-tinyasr skip those steps,
# 4. builds the signed release APK (the default whenever the android/ tree carries
#    keystore.properties, which names the tree's .secrets/jawnos-release.jks),
#    or a debug APK with --debug. --channel working builds the release-signed
#    ":app:assembleWorking" variant instead, a second channel of the same
#    applicationId for testing the tree you are on,
# 5. stages it with scripts/app_release.pl on that channel's product, replacing
#    the old build of that product so every peer's next app_release_sync
#    carries it. The stable and working channels never replace each other,
# 5. starts the app's semantic index refresh (scripts/code_index.pl --build
#    --if-due) in the background, best effort: the app now lives in this tree
#    under android/, so landing follows the house queue; this is still the index
#    step every APK change takes. Detached because a release that changed source
#    can embed for minutes on a shared machine and the APK is already staged; a
#    stale index only warns the next query. --no-index skips it; --index-only
#    refreshes without building. An unchanged source tree is a one-second no-op:
#    the version bump above is not an indexed file. The refresh probes the embed
#    endpoint first and starts the local ollama service when it is down.
#
# The bump is what makes the in-app updater offer the build: it compares the
# staged APK's versionCode against the installed one, so a rebuild must be
# numbered above the last release. --no-build stops after the bump.
#
# The signing key is the app's identity. A device that already runs a
# release-signed build refuses a debug-signed APK with SIGNATURE_MISMATCH, and
# the in-app updater cannot fall back: 0.118.296 went out that way on
# 2026-11-06 - correctly numbered, published, and uninstallable everywhere. So a
# release build is the default and its certificate is compared against the
# keystore's before anything is staged.
#
# The repo is left dirty on purpose: this script only builds and stages.
# Commit app/build.gradle afterwards.
#
# Only one app is built now. The retired API app (com.termux.api) is not a
# product: its BLE bridge and permission screens moved into this APK in M1.
# "Product" below means a release channel of this one app: stable (the default,
# product "app") and working (product "working", its own staged file and
# manifest).

use strict;
use warnings;
use FindBin;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use HTTP::Tiny ();

my $root = abs_path("$FindBin::Bin/..");
my $home = $ENV{'HOME'};
my $dir = "$root/android";
my $build = 1;
my ($no_index, $index_only, $no_engine, $no_tinyasr);
my $release;    # undef means: decide from the key, below
my $channel = 'stable';
while ( defined(my $arg = shift @ARGV) ) {
	if ($arg eq '--repo')     { $dir = shift @ARGV; next; }
	if ($arg eq '--no-build') { $build = 0; next; }
	if ($arg eq '--release')  { $release = 1; next; }
	if ($arg eq '--debug')    { $release = 0; next; }
	if ($arg eq '--channel')  { $channel = shift @ARGV; next; }
	if ($arg eq '--no-index') { $no_index = 1; next; }
	if ($arg eq '--index-only') { $index_only = 1; next; }
	if ($arg eq '--no-engine') { $no_engine = 1; next; }
	if ($arg eq '--no-tinyasr') { $no_tinyasr = 1; next; }
	die "usage: app_build.pl [--repo DIR] [--no-build] [--debug] [--no-engine] [--no-tinyasr] [--channel stable|working] [--no-index | --index-only]\n";
}
$channel = 'stable' if $channel eq 'app';
die "usage: app_build.pl: unknown --channel $channel (stable|working)\n"
	unless $channel eq 'stable' || $channel eq 'working';
die "$dir: no such directory\n" unless -d $dir;
die "app: --no-index and --index-only are opposites\n" if $no_index && $index_only;

# Refresh the app's semantic index and nothing else. A by-hand `gradlew` build
# skips app_build's refresh, so this is the one-liner that puts the index back on
# the tip the coding agent branches from; the release path runs the same helper
# in the background.
if ($index_only) {
	exit(run_app_index($dir) ? 0 : 1);
}

# A worktree has no gitignored build inputs of its own: link the release key,
# the Tailscale AAR and releases/native-bins from the primary checkout.
sync_build_inputs($dir);

# The APK a phone installs is always the signed release build. Build it
# whenever this tree holds the key; --debug is the deliberate dev escape, and
# it says out loud what the artifact cannot do.
$release = -f "$dir/keystore.properties" ? 1 : 0 unless defined $release;
# The working channel is the same app signed with the same release key; only the
# build type differs, so it is never the debug escape. --debug builds
# assembleDebug and belongs to neither channel.
if ($channel eq 'working') {
	die "app: --debug is the dev build, not a channel; drop --channel working\n"
		if defined $release && !$release;
	die "$dir/keystore.properties is missing; the working channel is release-signed like stable\n"
		unless -f "$dir/keystore.properties";
	$release = 1;
	print "app: building the working channel (release-signed, product working)\n";
}
if ($release && !-f "$dir/keystore.properties") {
	die "$dir/keystore.properties is missing; the release build would be unsigned\n";
}
if (!$release && $build) {
	print "app: building the debug variant; this APK cannot install over a release-signed app\n";
}
my $gradle = "$dir/app/build.gradle";
die "$gradle: missing\n" unless -f $gradle;

# 1. bump
my $text = read_file($gradle);
my ($old_vc) = $text =~ /versionCode\s+(\d+)/;
die "no versionCode in $gradle\n" unless defined $old_vc;
my ($maj, $min, $pat) = $text =~ /versionName\s+"(\d+)\.(\d+)\.(\d+)"/;
die "no semantic versionName in $gradle\n" unless defined $pat;
my $new_vc = $old_vc + 1;
my $new_vn = "$maj.$min." . ($pat + 1);
$text =~ s/versionCode\s+\d+/versionCode $new_vc/;
$text =~ s/versionName\s+"\d+\.\d+\.\d+"/versionName "$new_vn"/;
write_file($gradle, $text);
print "app: app/build.gradle: versionCode $old_vc -> $new_vc, versionName $maj.$min.$pat -> $new_vn\n";

# 2. the SDK location gradle needs (local.properties is gitignored)
my $props = "$dir/local.properties";
unless (-f $props && (read_file($props) =~ /sdk\.dir\s*=/)) {
	my $sdk = $ENV{'ANDROID_SDK_ROOT'} || $ENV{'ANDROID_HOME'} || "$home/android-sdk";
	die "$sdk: no Android SDK found (set ANDROID_SDK_ROOT, or write $props)\n" unless -d $sdk;
	write_file($props, "sdk.dir=$sdk\n");
	print "wrote $props (sdk.dir=$sdk)\n";
}

exit 0 unless $build;

# 3. the M5 exec model. releases/native-bins/ (written by whoever builds the
# runtime) holds the executables as native libraries and a runtime-bins.txt
# naming each prefix path that wants one. Copy the manifest over the checked-in
# empty placeholder so the APK always has the asset, and point gradle at the
# directory so it can pack the libraries. The merged manifest covers the core
# and every optional part (scripts/runtime_native_bins.pl --zip PART=FILE);
# its side file names which part unlocks each entry. The directory is absent on
# a machine that has not built native bins: nothing to do, and the app keeps its
# old layout.
my $native_bins = "$root/releases/native-bins";
my @gradle_props;
# A release APK is what every phone installs, and every files/usr/bin entry on
# a device is a symlink into its lib/arm64-v8a. Built without the bins it ships
# no runtime at all: 0.118.294 was staged that way and every phone that took it
# stopped at "starting" with a dangling perl. A worktree has no releases/ (the
# directory is gitignored), so this is the shape the mistake takes.
die "app: $native_bins is missing; a release APK built without it ships no runtime, "
	. "and every install stops at 'starting'. Build the native bins on this checkout first.\n"
	if $release && !-d $native_bins;
if (-d $native_bins) {
	my $manifest = "$native_bins/runtime-bins.txt";
	if (-f $manifest) {
		my $assets = "$dir/app/src/main/assets";
		make_path($assets) unless -d $assets;
		copy($manifest, "$assets/runtime-bins.txt")
			or die "app: could not copy $manifest to $assets/runtime-bins.txt: $!\n";
		print "app: runtime-bins.txt <- $manifest\n";
		my $parts = "$native_bins/runtime-bins-parts.txt";
		if (-f $parts) {
			copy($parts, "$assets/runtime-bins-parts.txt")
				or die "app: could not copy $parts to $assets/runtime-bins-parts.txt: $!\n";
			print "app: runtime-bins-parts.txt <- $parts\n";
		}
	}
	else {
		print "app: $native_bins has no runtime-bins.txt; leaving the asset alone\n";
	}
	push @gradle_props, '-PjawnNativeBins=' . abs_path($native_bins);
}

# 3. a JDK 17, else the newest installed. AGP 8 requires 17: picking the
# oldest JDK first (11) was the pre-upgrade rule and fails now.
my $java = $ENV{'JAVA_HOME'};
$java = undef unless defined $java && -x "$java/bin/java";
unless ($java) {
	my @exact = grep { -x "$_/bin/java" } sort { $b cmp $a } glob("$home/jdk/jdk-17.*");
	my @any = grep { -x "$_/bin/java" } sort { $b cmp $a } glob("$home/jdk/jdk-*");
	$java = $exact[0] || $any[0];
}
die "no JDK found (set JAVA_HOME)\n" unless $java;
print "app: building with $java\n";

local $ENV{'JAVA_HOME'} = $java;
$ENV{'ANDROID_SDK_ROOT'} ||= (read_file($props) =~ /sdk\.dir\s*=\s*(\S+)/)[0];
$ENV{'TERMUX_SPLIT_APKS_FOR_DEBUG_BUILDS'} = '0';
$ENV{'TERMUX_SPLIT_APKS_FOR_RELEASE_BUILDS'} = '0';

# 4. The APK ships this tree's Android engines, not whatever .so was staged by
#    hand last. build_engine.pl --android builds libjawn_audio.so (and its
#    jawn-ui libjawn_ui.so) for arm64-v8a into the app's jniLibs; gradle packs
#    that folder unchanged (it never runs cargo). A tree without the engine
#    source keeps the staged libs, and --no-engine skips the rebuild for app-only
#    iteration.
if ( !$no_engine ) {
	my $engine_script = "$root/scripts/build_engine.pl";
	if ( -f $engine_script && -f "$root/engine/Cargo.toml" ) {
		my $jni_libs = "$dir/app/src/main/jniLibs";
		make_path($jni_libs) unless -d $jni_libs;
		print "app: building Android engine libs -> $jni_libs\n";
		my $engine_rc = system( $^X, $engine_script, '--android', '--out-dir', $jni_libs );
		die "app: Android engine build failed (exit " . ( $engine_rc >> 8 )
			. "); pass --no-engine to ship the staged jniLibs\n" if $engine_rc != 0;
		# Publishable engine runtime part: the phone can refresh its JNI libs
		# through the runtime part path without another APK install.
		my $part_script = "$root/scripts/runtime_engine_part.pl";
		if ( -f $part_script ) {
			my $part_rc = system( $^X, $part_script, '--so-dir', "$jni_libs/arm64-v8a", '--app-repo', $dir );
			die "app: engine runtime part build failed (exit " . ( $part_rc >> 8 ) . ")\n"
				if $part_rc != 0;
		}
	}
	else {
		print "app: no scripts/build_engine.pl + engine/Cargo.toml here; keeping the staged jniLibs\n";
	}
}

# 4b. The app's offline tinyasr dictation (job 00001325): the JNI bridge and
#     the tinyasr crate cross-compiled for arm64-v8a into the same jniLibs
#     folder. tinyasr_build.pl fetches its sparse source when it is missing and
#     needs the NDK, as the engine build above does; --no-tinyasr skips the step
#     (the app's Java bridge still loads and reports no library).
if ( !$no_tinyasr ) {
	my $tiny_script = "$root/scripts/tinyasr_build.pl";
	if ( -f $tiny_script && -f "$root/scripts/tinyasr_jni.c" ) {
		my $jni_libs = "$dir/app/src/main/jniLibs";
		make_path($jni_libs) unless -d $jni_libs;
		print "app: building libjawn_tinyasr.so -> $jni_libs\n";
		my $tiny_rc = system( $^X, $tiny_script, '--android', '--out-dir', $jni_libs, '--if-stale' );
		die "app: tinyasr Android build failed (exit " . ( $tiny_rc >> 8 )
			. "); pass --no-tinyasr to build the app without offline dictation\n"
			if $tiny_rc != 0;
	}
	else {
		print "app: no scripts/tinyasr_build.pl + scripts/tinyasr_jni.c here; keeping staged libjawn_tinyasr.so\n";
	}
}

my $task = $channel eq 'working' ? ':app:assembleWorking'
	: $release ? ':app:assembleRelease' : ':app:assembleDebug';
my $flavour = $channel eq 'working' ? 'working'
	: $release ? 'release' : 'debug';
my $rc = system("$dir/gradlew", "-p", $dir, @gradle_props, $task, "--no-daemon", "--max-workers=4");
die "app: build failed (exit $rc)\n" if $rc != 0;

# 5. the universal build is the biggest APK in the output
my @apks = grep { -f } glob("$dir/app/build/outputs/apk/$flavour/*.apk");
die "app: no $flavour APK under $dir/app/build/outputs/apk/$flavour\n" unless @apks;
my ($apk) = sort { (-s $b) <=> (-s $a) } @apks;
print "app: apk $apk (" . (-s $apk) . " bytes)\n";
# Check the artifact itself, not only the inputs: a release that cannot start
# must never reach releases/ (and so never reach a phone's updater).
if ($release) {
	my $listing = `unzip -l "$apk" 2>/dev/null`;
	unless ($listing =~ m{libbin_perl\.so} && $listing =~ m{runtime-bins\.txt}) {
		die "app: $apk carries no libbin_perl.so / runtime-bins.txt; "
			. "a release without the runtime cannot start. Not staging it.\n";
	}
}
# The signature is the identity, not just "signed". A debug-signed build is a
# valid APK and still cannot install over the release build on every phone, so
# the certificate the artifact carries must be the one in the configured
# keystore. Checked before staging so a wrong-identity build never rides the
# mesh or GitHub.
if ($release) {
	my ($apk_digest, $apk_why) = apk_signer_sha256($apk);
	die "app: $apk_why; not staging $apk\n" unless $apk_digest;
	my ($key_digest, $key_why) = keystore_signer_sha256($dir, $java);
	die "app: $key_why\n" unless $key_digest;
	die "app: $apk is signed by $apk_digest, not the release key $key_digest. "
		. "A device running a release build refuses that APK (SIGNATURE_MISMATCH). Not staging it.\n"
		if $apk_digest ne $key_digest;
	print "app: signed with the release key (" . substr($apk_digest, 0, 16) . ")\n";
}
system('perl', "$root/scripts/app_release.pl", '--product', $channel, $apk) == 0 or die "app: app_release.pl failed\n";

# The app's semantic index follows the source that was just built. The app
# now lives in this tree under android/, so landing follows the house queue; this
# keeps android/run/code_index.db on the tip. Without this step the index stays on
# the previous tip until someone runs the build by hand (2026-12-16: it was one
# commit behind at 883c051c). It starts in the background: the APK is already
# staged, and a release that changed source can embed for minutes on a shared
# machine. Best effort - a missing script or a failed embed is a note in the log,
# never a failed release.
if ($no_index) {
	print "app: --no-index: the code index was not refreshed\n";
}
else {
	start_app_index($dir);
}

print "next: commit the bumped app/build.gradle, then run perl scripts/app_publish.pl"
	. ($channel eq 'working' ? " --channel working" : '') . "\n";

# The app index embeds through JAWNOS_OLLAMA_URL (then the house name
# JAWNOS_OLLAMA_EMBED_URL), defaulting to the local daemon. A release that finds
# it down starts ollama.service instead of leaving an index that cannot catch
# up; a remote endpoint (the embed hub) is the caller's to run.
sub embed_endpoint {
	my $url = $ENV{'JAWNOS_OLLAMA_URL'} // $ENV{'JAWNOS_OLLAMA_EMBED_URL'}
		// 'http://127.0.0.1:11434/api/embed';
	my ($base) = $url =~ m{^(https?://[^/]+)};
	return $base // '';
}

sub embed_awake {
	my ($base) = @_;
	return 0 unless length $base;
	my $res = HTTP::Tiny->new(timeout => 2)->get("$base/api/version");
	return ($res->{'success'} && (($res->{'content'} // '') =~ /version/)) ? 1 : 0;
}

# True when an embedder answers at the endpoint, starting the local one when it
# is this machine's to start. Never dies: the caller skips the refresh and says
# so. JAWNOS_EMBED_START_WAIT bounds the wait for a started daemon (15s).
sub ensure_embed_daemon {
	my $base = embed_endpoint();
	return 1 unless length $base;
	return 1 if embed_awake($base);
	unless ($base =~ m{^https?://(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?$}) {
		print "app: the embed endpoint $base is down; it is not one this machine starts\n";
		return 0;
	}
	print "app: the embed daemon at $base is down; starting ollama\n";
	my $rc = system('sudo', '-n', 'systemctl', 'start', 'ollama');
	$rc = system('systemctl', 'start', 'ollama') if $rc != 0 && $> == 0;
	unless ($rc == 0) {
		print "app: could not start ollama (sudo -n systemctl start ollama failed)\n";
		return 0;
	}
	my $wait = int($ENV{'JAWNOS_EMBED_START_WAIT'} // 15);
	$wait = 0 if $wait < 0;
	my $deadline = time + $wait;
	while (1) {
		return 1 if embed_awake($base);
		last if time >= $deadline;
		select(undef, undef, undef, 0.5);
	}
	print "app: ollama did not answer at $base after ${wait}s\n";
	return 0;
}

# The app's own code index, on the tip this build came from: one canonical index
# serves every checkout and worktree (android/run/code_index.db). The child's
# --if-due makes a build with nothing new a one-second no-op, and its own lock
# turns a second build into a skip instead of a second writer.
sub linked_worktree {
	my $primary = primary_root();
	return (defined $primary && length $primary && abs_path($primary) ne abs_path($root)) ? 1 : 0;
}

# The monorepo carries the house code index (scripts/code_index.pl) whose
# default surface includes android/; the app's own index is redundant there.
sub house_code_index {
	return (-f "$root/scripts/code_index.pl" && -f "$root/lib/JawnOS/Domain/Loader.pm") ? 1 : 0;
}

sub app_index_paths {
	my ($repo) = @_;
	return ("$repo/scripts/code_index.pl", "$repo/run/code_index.log");
}

# The primary checkout that owns this worktree's git common dir, or undef.
sub primary_root {
	my $common = `git -C "$root" rev-parse --git-common-dir 2>/dev/null`;
	chomp $common if defined $common;
	return undef unless defined $common && length $common;
	$common = "$root/$common" unless $common =~ m{^(?:/|[A-Za-z]:)};
	$common = abs_path($common) // $common;
	return $common =~ m{^(.*)/\.git$} ? $1 : $root;
}

sub sync_build_inputs {
	my ($app_dir) = @_;
	my $primary = primary_root();
	return unless defined $primary && length $primary;
	my $app_abs = abs_path($app_dir) // $app_dir;
	my $primary_app = abs_path("$primary/android") // "$primary/android";
	if ($app_abs ne $primary_app) {
		for my $rel ('keystore.properties', 'app/libs/libtailscale.aar') {
			my $to = "$app_dir/$rel";
			next if -e $to || -l $to;
			my $from;
			for my $cand ("$primary/android/$rel",
				(($ENV{'HOME'} || '') . "/jawnos-app/termux-app/$rel")) {
				if (-e $cand) { $from = $cand; last; }
			}
			next unless defined $from;
			make_path(dirname($to));
			symlink($from, $to) or print "app: could not link $to -> $from: $!\n";
		}
	}
	my $native_to = "$root/releases/native-bins";
	if (!-e $native_to && -d "$primary/releases/native-bins") {
		make_path("$root/releases") unless -d "$root/releases";
		symlink("$primary/releases/native-bins", $native_to)
			or print "app: could not link $native_to: $!\n";
	}
}

# --index-only: run it here, streaming its progress and its one-line result.
sub run_app_index {
	my ($repo) = @_;
	my ($script) = app_index_paths($repo);
	unless (-f $script) {
		print "app: no $script; the code index was not refreshed\n";
		return 0;
	}
	if (linked_worktree()) {
		print "app: linked worktree: code index refresh skipped (the house code index follows the landed trunk)\n";
		return 1;
	}
	if (house_code_index()) {
		print "app: the house code index covers android/; app index refresh skipped\n";
		return 1;
	}
	unless (ensure_embed_daemon()) {
		print "app: the code index was not refreshed (no embed daemon)\n";
		return 0;
	}
	print "app: refreshing the code index (only changed source embeds)\n";
	return system('perl', $script, '--build', '--if-due') == 0;
}

# The release path: start it and return. The child takes the index's lock, does
# the fingerprint check itself, and exits when the source is unchanged; its
# progress and JSON result land in the log, never on this terminal.
sub start_app_index {
	my ($repo) = @_;
	my ($script, $log) = app_index_paths($repo);
	unless (-f $script) {
		print "app: no $script; the code index was not refreshed\n";
		return;
	}
	# A linked worktree's app index is deleted with the worktree and a detached
	# refresh can outlive it, embedding the whole app against the local daemon
	# for no reader. The house index covers android/ and follows the landed
	# trunk; a worktree build does not need its own refresh.
	if (linked_worktree()) {
		print "app: linked worktree: code index refresh skipped (the house code index follows the landed trunk)\n";
		return;
	}
	if (house_code_index()) {
		print "app: the house code index covers android/; app index refresh skipped\n";
		return;
	}
	unless (ensure_embed_daemon()) {
		print "app: the code index was not refreshed (no embed daemon)\n";
		return;
	}
	make_path(dirname($log)) unless -d dirname($log);
	my $cmd = '( cd ' . shq($repo) . ' && perl ' . shq($script)
		. ' --build --if-due >> ' . shq($log) . ' 2>&1 < /dev/null & )';
	unless (system('sh', '-c', $cmd) == 0) {
		print "app: could not start the code index refresh; run perl $script --build --if-due by hand\n";
		return;
	}
	print "app: code index refresh started in the background (log: $log)\n";
}

sub shq {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/'/'\\''/g;
	return "'$text'";
}

# The SDK tool of that name, newest build-tools first; undef when the SDK does
# not have one.
sub sdk_tool {
	my ($name) = @_;
	my $sdk = $ENV{'ANDROID_SDK_ROOT'};
	return undef unless $sdk;
	my @found;
	foreach my $p ( glob("$sdk/build-tools/*/$name") ) {
		next unless -x $p;
		my ($v) = $p =~ m{/build-tools/([^/]+)/};
		my @n = split /\./, ( $v || '0' );
		push @found, [ ($n[0] || 0) * 1_000_000 + ($n[1] || 0) * 1_000 + ($n[2] || 0), $p ];
	}
	return undef unless @found;
	@found = sort { $b->[0] <=> $a->[0] } @found;
	return $found[0][1];
}

# The APK's signer as lowercase hex, or the reason it could not be read.
sub apk_signer_sha256 {
	my ($apk) = @_;
	my $apksigner = sdk_tool('apksigner');
	return (undef, 'no apksigner in the Android SDK build-tools')
		unless $apksigner;
	my $out = `"$apksigner" verify --print-certs "$apk" 2>&1`;
	return (undef, 'apksigner does not verify the APK as signed') if $? != 0;
	my ($hex) = $out =~ /certificate SHA-256 digest:\s*([0-9a-fA-F]+)/;
	return (undef, 'apksigner printed no signer certificate') unless $hex;
	$hex = lc $hex;
	$hex =~ s/[^0-9a-f]//g;
	return ($hex);
}

# The release key's certificate as lowercase hex, or the reason it could not be
# read. keystore.properties is gitignored and names the store, password and
# alias the gradle release signingConfig uses.
sub keystore_signer_sha256 {
	my ($repo, $java) = @_;
	my $props = "$repo/keystore.properties";
	my %p;
	foreach my $line (split /\n/, read_file($props)) {
		next unless $line =~ /^\s*([^=:#\s]+)\s*[=:]\s*(.*?)\s*$/;
		$p{$1} = $2;
	}
	return (undef, "$props names no storeFile") unless length($p{'storeFile'} || '');
	my $store = $p{'storeFile'};
	$store = "$repo/$store" unless $store =~ m{^/};
	return (undef, "$store: no such keystore") unless -f $store;
	my $keytool = "$java/bin/keytool";
	return (undef, "$keytool: no keytool in the JDK") unless -x $keytool;
	my @args = ($keytool, '-list', '-v', '-keystore', $store, '-storepass', $p{'storePassword'} || '');
	push @args, ('-alias', $p{'keyAlias'}) if length($p{'keyAlias'} || '');
	open(my $fh, '-|', @args) or return (undef, "could not run $keytool: $!");
	my $out = do { local $/; <$fh> };
	close $fh;
	my ($hex) = $out =~ /SHA256:\s*([0-9A-Fa-f:]+)/;
	return (undef, "$store: could not read the certificate for " . ($p{'keyAlias'} || 'the key'))
		unless $hex;
	$hex = lc $hex;
	$hex =~ s/[^0-9a-f]//g;
	return ($hex);
}
