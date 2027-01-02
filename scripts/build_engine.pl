#!/usr/bin/perl
# Build engine/, the native audio engine, and stage it as perl/audio/jawn-audio.
#
# The engine is optional, exactly like perl/sco/sco_helper: a machine with no
# Rust toolchain simply has no engine, and every caller falls back to the
# browser's WebAudio path (docs/studio-audio-roadmap.md). The source is tracked;
# the staged binary is not.
#
#   perl scripts/build_engine.pl                  # device backends if possible
#   perl scripts/build_engine.pl --features alsa  # exactly these features
#   perl scripts/build_engine.pl --check          # report whether it is staged
#   perl scripts/build_engine.pl --if-stale      # build only when engine/ is newer
#   perl scripts/build_engine.pl --kernel-vpn    # J kernel image + VPN crates only
#   perl scripts/build_engine.pl --debug         # build without --release
#   perl scripts/build_engine.pl --android [--ndk PATH] [--out-dir DIR]
#                                                # cross-compile libjawn_audio.so
#                                                # for arm64-v8a (API 26)
#
# --if-stale is what a pull and a supervisor start call: the staged binary is a
# build artifact, and a tree that moved must not boot the previous engine. It
# answers `fresh:` (exit 0) when the binary is at least as new as every file
# that affects the binary (Cargo.toml, Cargo.lock, build.rs, engine/src and
# the path crates engine/crates/jawn-synth, jawn-drums, jawn-audio-core and
# jawn-audio-dsp it links), and
# otherwise builds exactly as a normal run does. tests do not affect the
# binary and are not compared.
#
# The default feature set is `alsa,jack`. A build that cannot find the headers
# or library for one of them is not fatal: the script retries with no features,
# and says plainly that the staged binary has no device backend. That keeps a
# machine without libjack or ALSA development files on the null device rather
# than without an engine. Only those two hardware backends may be dropped: a
# requested `sherpa` build that cannot link fails loudly (docs/engine-asr.md).
#
# `sherpa` also stages `perl/audio/jawn-asr` and the shared libraries it loads,
# with an `$ORIGIN` rpath so the pair moves together.
#
# $ENV{CARGO} names the toolchain (default `cargo` on PATH), and
# $ENV{CARGO_TARGET_DIR} is honoured so a test can build into a scratch folder.
#
# The J kernel image and the VPN engine crates (job 00001350) are built and
# staged beside the audio engine whenever the kernel workspace exists: the
# j-boot EFI image for x86_64-unknown-uefi as perl/kernel/jawn-kernel.efi and
# each VPN crate that has landed (j-vpn, j-dns, j-vpn-l3) as a host rlib under
# perl/vpn/, each with the same .update sidecar shape. --kernel-vpn builds only
# those two targets (scripts/restage_engines.pl runs it as its own program so a
# machine without the audio gate still restages them after a pull); --if-stale
# and --check cover them too. Both cargo calls are --offline and capped -j.
#
# Windows is not a target: the house hears sound through the browser there
# (docs/platform-roadmap.md), so a Windows run says so once and stages nothing.
use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use File::Basename ();
use File::Copy qw(copy);
use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempfile tempdir);
use Fcntl qw(:flock);
use FindBin;

my $root     = File::Spec->rel2abs("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $out      = "$root/perl/audio/jawn-audio";
my $KERNEL_MANIFEST = File::Spec->catfile( $root, 'kernel', 'Cargo.toml' );
my $KERNEL_STAGE    = File::Spec->catdir( $root, 'perl', 'kernel' );
my $KERNEL_IMAGE    = File::Spec->catfile( $KERNEL_STAGE, 'jawn-kernel.efi' );
my $VPN_STAGE       = File::Spec->catdir( $root, 'perl', 'vpn' );
my @VPN_CRATES      = qw(j-vpn j-dns j-vpn-l3);
my ( $uefi_checked, $uefi_ok ) = ( 0, 0 );
my $check    = grep { $_ eq '--check' } @ARGV;
my $if_stale = grep { $_ eq '--if-stale' } @ARGV;
my $debug    = grep { $_ eq '--debug' } @ARGV;
my $android  = grep { $_ eq '--android' } @ARGV;
my $kernel_only = grep { $_ eq '--kernel-vpn' } @ARGV;

# --kernel-vpn builds only the J kernel image and the VPN engine crates, the
# restager's own production entry for them beside the audio engine gate.
if ($kernel_only) {
	exit kernel_vpn_main( $check, $if_stale, $debug );
}

my ( $ndk_arg, $out_dir_arg );
for ( my $i = 0; $i < @ARGV; $i++ ) {
	if ( $ARGV[$i] eq '--ndk' ) {
		die "--ndk wants a path to an Android NDK\n" unless defined $ARGV[ $i + 1 ];
		$ndk_arg = $ARGV[ ++$i ];
	}
	elsif ( $ARGV[$i] eq '--out-dir' ) {
		die "--out-dir wants a path, e.g. app/src/main/jniLibs\n"
			unless defined $ARGV[ $i + 1 ];
		$out_dir_arg = $ARGV[ ++$i ];
	}
}

# `--features LIST` overrides the default; an empty list asks for no features.
my $features;
for ( my $i = 0; $i < @ARGV; $i++ ) {
	if ( $ARGV[$i] eq '--features' ) {
		die "--features wants a list, e.g. --features alsa,jack\n"
			unless defined $ARGV[ $i + 1 ];
		$features = $ARGV[ ++$i ];
	}
}
my $build_features = defined $features ? $features : 'alsa,jack';

# A staged sherpa runtime beside the engine keeps the recogniser and the
# speaker embedder rebuilding on a change: stage the shared libraries once
# (docs/engine-asr.md, docs/voice-speaker.md) and the default/--if-stale build
# links them without an env var or --features, mirroring build_video.pl's
# staged LiteRT rule. An explicit --features list stays exact.
my $staged_sherpa_dir = File::Spec->catdir( $root, 'perl', 'audio' );
# The caller's explicit sherpa directory, captured before the staged host
# runtime below may fill SHERPA_ONNX_LIB_DIR: the Android build adopts sherpa
# only from an explicit variable pointing at an Android aarch64 asset, never
# from the host x86_64 libraries staged beside the desktop engine.
my $explicit_sherpa_dir = ( defined $ENV{'SHERPA_ONNX_LIB_DIR'}
	&& length $ENV{'SHERPA_ONNX_LIB_DIR'} ) ? $ENV{'SHERPA_ONNX_LIB_DIR'} : undef;
my $auto_sherpa = 0;
if ( !defined $features && sherpa_libs_present($staged_sherpa_dir) ) {
	$auto_sherpa = 1;
	$ENV{'SHERPA_ONNX_LIB_DIR'} = $staged_sherpa_dir
		unless defined $ENV{'SHERPA_ONNX_LIB_DIR'} && length $ENV{'SHERPA_ONNX_LIB_DIR'};
	$build_features .= ',sherpa';
}

# The feature list is kept apart so a retry can drop only `alsa` or `jack`.
# `sherpa` is never dropped: build.rs links the C libraries from
# SHERPA_ONNX_LIB_DIR, and a link failure must be loud (docs/engine-asr.md).
my @build_feature_list = grep { length } split /\s*,\s*/, $build_features;
my $sherpa_requested = scalar grep { $_ eq 'sherpa' } @build_feature_list;
my $sherpa_lib_dir;

# The one sherpa-onnx release the hand-written declarations in
# engine/src/sherpa.rs were transcribed from. The asset's own
# bin/sherpa-onnx-version must agree, and its header layout must match the
# probe in engine/tests/sherpa_abi_probe.c (docs/engine-asr.md).
my $SHERPA_PINNED_VERSION = '2.0.3';

# key -> byte value, measured by engine/tests/sherpa_abi_probe.c against the
# v2.0.3 header on a 64-bit host, for the structs and the fields Recognizer::new
# populates. A mismatch means the asset is not the release this code binds to.
my %SHERPA_ABI_EXPECTED = (
	'feature_config.size'                            => 8,
	'feature_config.sample_rate'                     => 0,
	'feature_config.feature_dim'                     => 4,
	'transducer.size'                                => 24,
	'transducer.encoder'                             => 0,
	'transducer.decoder'                             => 8,
	'transducer.joiner'                              => 16,
	'model_config.size'                              => 136,
	'model_config.transducer'                        => 0,
	'model_config.tokens'                            => 48,
	'model_config.num_threads'                       => 56,
	'model_config.provider'                          => 64,
	'recognizer_config.size'                         => 272,
	'recognizer_config.feat_config'                  => 0,
	'recognizer_config.model_config'                 => 8,
	'recognizer_config.decoding_method'              => 144,
	'recognizer_config.max_active_paths'             => 152,
	'recognizer_config.enable_endpoint'              => 156,
	'recognizer_config.rule1_min_trailing_silence'   => 160,
	'recognizer_config.rule2_min_trailing_silence'   => 164,
	'recognizer_config.rule3_min_utterance_length'   => 168,
	'recognizer_config.hotwords_score'               => 184,
);

# Windows has no engine: the sound there is the browser's. Say so once instead
# of failing inside cargo, and keep --check honest - a machine that cannot
# stage the binary reports it missing. --android still cross-compiles, since
# that is the phone's library, not this machine's engine.
if ( $^O eq 'MSWin32' && !$android ) {
	if ($check) {
		print "missing: the audio engine is not built on Windows\n";
		exit 1;
	}
	print "skip: the audio engine is not built on Windows; the browser plays the sound\n";
	exit 0;
}

if ($check) {
	my $audio_ok = 0;
	if ( -x $out ) {
		print "built: $out\n";
		$audio_ok = 1;
	}
	else {
		print "missing: $out\n";
	}
	my $kv_rc = 0;
	if ( !$android && kernel_workspace() ) {
		$kv_rc = kernel_vpn_main( 1, 0, $debug );
	}
	exit( $audio_ok && $kv_rc == 0 ? 0 : 1 );
}

# The newest file that can change the staged binary. A missing source tree is 0,
# which makes --if-stale build (and then fail honestly) rather than call a
# binary that has no source fresh.
sub newest_source_mtime {
	my $newest = 0;
	my @roots = grep { -e $_ }
		( "$root/engine/Cargo.toml", "$root/engine/Cargo.lock",
		  "$root/engine/build.rs", "$root/engine/src",
		  "$root/engine/crates/jawn-synth", "$root/engine/crates/jawn-drums",
		  "$root/engine/crates/jawn-audio-core", "$root/engine/crates/jawn-audio-dsp" );
	foreach my $path (@roots) {
		if ( -d $path ) {
			File::Find::find(
				{
					no_chdir => 1,
					wanted   => sub {
						return unless -f $_;
						my $mtime = ( stat($_) )[9];
						$newest = $mtime if defined $mtime && $mtime > $newest;
					},
				},
				$path
			);
		}
		else {
			my $mtime = ( stat($path) )[9];
			$newest = $mtime if defined $mtime && $mtime > $newest;
		}
	}
	return $newest;
}

# Cap parallel rustc jobs by the machine's memory: cargo's default (one per
# core) or -j 4 thrashed a 1.8 GB board into the OOM killer while the engine
# and the video engine built. $ENV{JAWNOS_BUILD_JOBS} overrides the guess.
sub build_jobs {
	my $env = $ENV{'JAWNOS_BUILD_JOBS'};
	return $env if defined $env && $env =~ /\A[1-9][0-9]*\z/;
	my $kb = 0;
	if ( open my $mf, '<', '/proc/meminfo' ) {
		local $/;
		my $text = <$mf> // '';
		close $mf;
		$kb = $1 if $text =~ /^MemTotal:\s+(\d+)\s+kB/m;
	}
	return 4 if $kb >= 4_000_000;
	return 2 if $kb >= 2_000_000;
	return 1 if $kb > 0;
	return 4;
}

# One build per program at a time: the git watcher's restage and the audio
# supervisor can both notice a stale binary, and a second cargo only waits on
# cargo's own build-dir lock while holding its memory. Taken before the
# freshness check, so the waiter sees the fresh binary its sibling staged.
my $build_lock;
{
	my $lock_dir = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
		? $ENV{'CARGO_TARGET_DIR'} : File::Spec->catdir( $root, 'engine', 'target' );
	make_path($lock_dir) unless -d $lock_dir;
	open( $build_lock, '>>', File::Spec->catfile( $lock_dir, '.build-engine.lock' ) )
		or die "cannot open the engine build lock: $!\n";
	flock( $build_lock, LOCK_EX );
}

if ($if_stale) {
	my $source = newest_source_mtime();
	my $audio_fresh = 0;
	if ( -x $out ) {
		my $staged = ( stat($out) )[9] || 0;
		$audio_fresh = ( !$source || $staged >= $source ) ? 1 : 0;
		if ( $audio_fresh && $auto_sherpa ) {
			for my $name (qw(jawn-asr jawn-speaker)) {
				my $path = File::Spec->catfile( $root, 'perl', 'audio', $name );
				if ( !-x $path || ( ( stat($path) )[9] || 0 ) < $source ) {
					$audio_fresh = 0;
					last;
				}
			}
		}
	}
	if ($audio_fresh) {
		my $kv_fresh = kernel_workspace() ? kernel_vpn_fresh() : 1;
		if ($kv_fresh) {
			print "fresh: $out\n";
			for my $line ( kernel_vpn_fresh_lines() ) { print "$line\n"; }
			exit 0;
		}
		print "fresh: $out\n";
		exit kernel_vpn_main( 0, $if_stale, $debug );
	}
}

die "no $manifest\n" unless -e $manifest;

my $cargo = ( defined $ENV{'CARGO'} && length $ENV{'CARGO'} ) ? $ENV{'CARGO'} : 'cargo';

# A desktop launch (an .desktop entry or the app) never sources a shell, so
# ~/.cargo/bin is often not on PATH. The same tree that finds the engine's
# source should find the toolchain the person installed for it.
if ( $cargo eq 'cargo' ) {
	my $on_path = grep { -x File::Spec->catfile( $_, 'cargo' ) } File::Spec->path;
	my $local   = ( defined $ENV{'HOME'} && length $ENV{'HOME'} )
		? "$ENV{'HOME'}/.cargo/bin/cargo" : '';
	$cargo = $local if !$on_path && length $local && -x $local;
}

# Probe the toolchain before building. A machine without Rust is the ordinary
# case, not an error in the house: say so in a sentence rather than letting the
# shell report a missing command in the middle of a build.
my $banner = '';
{
	my $pid = open( my $probe, '-|', $cargo, '--version' );
	die "no cargo ($cargo): the engine is optional, and everything falls back to the browser\n"
		unless $pid;
	$banner = <$probe> // '';
	close $probe;
	die "no cargo ($cargo): the engine is optional, and everything falls back to the browser\n"
		unless $? == 0;
}
chomp $banner;
print "$banner\n";

# --- the Android library -----------------------------------------------------
# The app loads `libjawn_audio.so`; the house machines keep `jawn-audio`. The
# NDK's clang is the linker and the C++ compiler oboe-sys needs, so the script
# drives it directly through the environment instead of requiring cargo-ndk
# (docs/studio-oboe-slice.md §2.7, §4).
if ($android) {
	my $ndk = resolve_ndk($ndk_arg);
	if ( !defined $ndk || !-d $ndk ) {
		die "no Android NDK"
			. ( defined $ndk ? " at $ndk" : '' )
			. ": pass --ndk PATH or set ANDROID_NDK_HOME; the engine is optional\n";
	}
	my $host_bin = ndk_host_bin($ndk);
	my $api      = 26;    # the app's minSdk (docs/studio-oboe-slice.md §2.7)
	my $clang    = File::Spec->catfile( $host_bin, "aarch64-linux-android$api-clang" );
	my $clangxx  = File::Spec->catfile( $host_bin, "aarch64-linux-android$api-clang++" );
	my $ar       = File::Spec->catfile( $host_bin, 'llvm-ar' );
	for my $tool ( $clang, $clangxx, $ar ) {
		die "the NDK at $ndk has no $tool; the engine is optional\n" unless -x $tool;
	}

	my $out_dir = $out_dir_arg;
	if ( !defined $out_dir ) {
		$out_dir = File::Spec->catdir( $root, 'app', 'src', 'main', 'jniLibs' );
		die "no --out-dir, and $out_dir does not exist: pass --out-dir DIR\n"
			unless -d $out_dir;
	}

	# The recogniser joins the app only when the shared libraries it links are
	# already staged: SHERPA_ONNX_LIB_DIR must name the Android aarch64 `lib/`
	# directory, not the host's. No directory means plain oboe, not a failure
	# (docs/engine-asr.md).
	my $android_features = 'oboe';
	my $android_sherpa_dir;
	if ( defined $explicit_sherpa_dir && sherpa_libs_present( $explicit_sherpa_dir ) ) {
		$android_sherpa_dir = $explicit_sherpa_dir;
		$android_features .= ',sherpa';
	}

	local $ENV{'ANDROID_NDK_HOME'} = $ndk;
	local $ENV{'CC_aarch64-linux-android'}   = $clang;
	local $ENV{'CXX_aarch64-linux-android'}  = $clangxx;
	local $ENV{'AR_aarch64-linux-android'}   = $ar;
	local $ENV{'CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER'} = $clang;

	# The cdylib statically links Oboe's C++ but leaves the runtime symbols to
	# the loader. Name libc++_shared in its own link so those symbols come from
	# its dependency graph; System.loadLibrary does not put the STL in the
	# global scope, and a preload cannot promote an already-loaded library.
	my $android_rustflags = ( defined $ENV{'CARGO_ENCODED_RUSTFLAGS'} && length $ENV{'CARGO_ENCODED_RUSTFLAGS'} )
		? $ENV{'CARGO_ENCODED_RUSTFLAGS'} : '';
	local $ENV{'CARGO_ENCODED_RUSTFLAGS'} = join("\x1f",
		( length $android_rustflags ? $android_rustflags : () ),
		'-C', 'link-arg=-Wl,--no-as-needed',
		'-C', 'link-arg=-lc++_shared');

	my $target = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
		? $ENV{'CARGO_TARGET_DIR'}
		: File::Spec->catdir( $root, 'engine', 'target' );
	my $profile = $debug ? 'debug' : 'release';

	my @cmd = (
		$cargo, 'build', '--manifest-path', $manifest, '--lib', '--target',
		'aarch64-linux-android', '--features', $android_features, '-j', '4'
	);
	push @cmd, '--release' unless $debug;
	print "+ @cmd\n";
	die "cargo build (Android) failed\n" unless system(@cmd) == 0;

	my $library = File::Spec->catfile(
		$target, 'aarch64-linux-android', $profile, 'libjawn_audio.so'
	);
	die "cargo reported success but $library is missing\n" unless -f $library;

	my $abi_dir = File::Spec->catdir( $out_dir, 'arm64-v8a' );
	make_path($abi_dir);
	my $staged = File::Spec->catfile( $abi_dir, 'libjawn_audio.so' );
	my ( $tmp_fh, $tmp ) = tempfile( 'libjawn_audio.XXXXXX', DIR => $abi_dir, UNLINK => 0 );
	close $tmp_fh;
	if ( !copy( $library, $tmp ) || !chmod( 0644, $tmp ) || !rename( $tmp, $staged ) ) {
		my $err = $!;
		unlink $tmp if -e $tmp;
		die "cannot stage $staged: $err\n";
	}
	print "built: $staged\n";

	# The UI engine's first native screen ships as a second cdylib the app's
	# JNI shim dlopen()s (JawnNativeUiJni.cpp).
	my @ui_cmd = (
		$cargo, 'build', '--manifest-path', $manifest, '--lib', '--target',
		'aarch64-linux-android', '--features', 'android', '-p', 'jawn-ui', '-j', '4'
	);
	push @ui_cmd, '--release' unless $debug;
	print "+ @ui_cmd\n";
	die "cargo build (Android UI) failed\n" unless system(@ui_cmd) == 0;

	my $ui_library = File::Spec->catfile(
		$target, 'aarch64-linux-android', $profile, 'libjawn_ui.so'
	);
	die "cargo reported success but $ui_library is missing\n" unless -f $ui_library;
	my $ui_staged = File::Spec->catfile( $abi_dir, 'libjawn_ui.so' );
	stage_file( $ui_library, $ui_staged, 0644 );
	print "built: $ui_staged\n";

	# The web engine's Android host: SurfaceView presentation, touch/IME,
	# lifecycle and the existing Java JNI bridge contract (A8). The app shim
	# dlopen()s libjawn_web_android.so beside libjawn_ui.so.
	my @web_cmd = (
		$cargo, 'build', '--manifest-path', $manifest, '--lib', '--target',
		'aarch64-linux-android', '-p', 'jawn-web-android', '-j', '4'
	);
	push @web_cmd, '--release' unless $debug;
	print "+ @web_cmd\n";
	die "cargo build (Android web host) failed\n" unless system(@web_cmd) == 0;

	my $web_library = File::Spec->catfile(
		$target, 'aarch64-linux-android', $profile, 'libjawn_web_android.so'
	);
	die "cargo reported success but $web_library is missing\n" unless -f $web_library;
	my $web_staged = File::Spec->catfile( $abi_dir, 'libjawn_web_android.so' );
	stage_file( $web_library, $web_staged, 0644 );
	print "built: $web_staged\n";

	# The Android VpnService native VPN client (job 00001384): j-vpn sessions
	# over the VpnService TUN fd with direct UDP; the app's JNI shim
	# (JawnVpnAndroidJni.cpp) dlopen()s libjawn_vpn_android.so beside the web host.
	my @vpn_cmd = (
		$cargo, 'build', '--manifest-path', $manifest, '--lib', '--target',
		'aarch64-linux-android', '-p', 'jawn-vpn-android', '-j', '4'
	);
	push @vpn_cmd, '--release' unless $debug;
	print "+ @vpn_cmd\n";
	die "cargo build (Android VPN client) failed\n" unless system(@vpn_cmd) == 0;

	my $vpn_library = File::Spec->catfile(
		$target, 'aarch64-linux-android', $profile, 'libjawn_vpn_android.so'
	);
	die "cargo reported success but $vpn_library is missing\n" unless -f $vpn_library;
	my $vpn_staged = File::Spec->catfile( $abi_dir, 'libjawn_vpn_android.so' );
	stage_file( $vpn_library, $vpn_staged, 0644 );
	print "built: $vpn_staged\n";

	# The content-process guest binary (A8.2): the app spawns it from its
	# native library directory as `libjawn_web_host.so` so a page runs in a
	# separate content process and its frames bind back into the SurfaceView.
	my @guest_cmd = (
		$cargo, 'build', '--manifest-path', $manifest, '--bin', 'jawn-web-content',
		'--target', 'aarch64-linux-android', '-p', 'jawn-web-android', '-j', '4'
	);
	push @guest_cmd, '--release' unless $debug;
	print "+ @guest_cmd\n";
	die "cargo build (Android content guest) failed\n" unless system(@guest_cmd) == 0;

	my $guest_binary = File::Spec->catfile(
		$target, 'aarch64-linux-android', $profile, 'jawn-web-content'
	);
	die "cargo reported success but $guest_binary is missing\n" unless -f $guest_binary;
	my $guest_staged = File::Spec->catfile( $abi_dir, 'libjawn_web_host.so' );
	stage_file( $guest_binary, $guest_staged, 0755 );
	print "built: $guest_staged\n";

	# The app's loader resolves DT_NEEDED by soname from the same native
	# library directory, so the sherpa `.so`s sit beside libjawn_audio.so.
	if ( defined $android_sherpa_dir ) {
		for my $lib ( sherpa_libs($android_sherpa_dir) ) {
			stage_file( File::Spec->catfile( $android_sherpa_dir, $lib ),
				File::Spec->catfile( $abi_dir, $lib ), 0644 );
		}
		print "staged: sherpa-onnx shared libraries beside libjawn_audio.so\n";
	}
	exit 0;
}

my $target = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
	? $ENV{'CARGO_TARGET_DIR'}
	: File::Spec->catdir( $root, 'engine', 'target' );
my $profile = $debug ? 'debug' : 'release';

# A requested sherpa build is resolved before cargo runs: a missing variable
# or library dies here in one line, and the recogniser's siblings are found
# through the `$ORIGIN` rpath when it runs from perl/audio (docs/engine-asr.md).
if ($sherpa_requested) {
	$sherpa_lib_dir = resolve_sherpa_lib_dir();
	verify_sherpa_asset($sherpa_lib_dir);
	add_rustflag( '-C', 'link-arg=-Wl,-rpath,$ORIGIN' );
}

my @base = ( $cargo, 'build', '--manifest-path', $manifest, '-j', build_jobs() );
push @base, '--release' unless $debug;

# A machine with libasound but no libjack is the normal case (the house's
# audio interfaces do not need JACK at all), so drop the two hardware
# backends one at a time before giving up: ALSA alone still records, monitors
# and plays. Everything else the person asked for stays in every attempt; a
# requested `sherpa` that cannot link is a loud failure, not a smaller engine
# (docs/engine-asr.md).
my $has_alsa = grep { $_ eq 'alsa' } @build_feature_list;
my @keep = grep { $_ ne 'alsa' && $_ ne 'jack' } @build_feature_list;
my @attempts = ( join( ',', @build_feature_list ) );
push @attempts, join( ',', ( @keep, 'alsa' ) ) if $has_alsa;
push @attempts, ( @keep ? join( ',', @keep ) : '' );
my %seen;
@attempts = grep { !$seen{$_}++ } @attempts;

my $built = 0;
my $attempt = '';
for my $candidate (@attempts) {
	$attempt = $candidate;
	my @cmd = @base;
	push @cmd, ( '--features', $attempt ) if length $attempt;
	print "+ @cmd\n";
	$built = system(@cmd) == 0;
	last if $built;
	print "note: the build failed with features `"
		. ( length $attempt ? $attempt : 'none' ) . "`;\n";
}

die "cargo build failed\n" unless $built;
$build_features = $attempt;
print "note: no device backend in the staged binary (null only)\n"
	unless $build_features =~ /(?:^|,)(?:alsa|jack)(?:,|$)/;

my $binary = File::Spec->catfile( $target, $profile, 'jawn-audio' );
die "cargo reported success but $binary is missing\n" unless -x $binary;

my $audio_dir = File::Spec->catdir( $root, 'perl', 'audio' );
make_path($audio_dir);

# A running engine holds its own image on disk, so writing straight into $out
# fails with ETXTBSY. Stage into a temp file in the same directory and rename
# it over the destination: rename swaps the inode, the process that is already
# running keeps the old binary, and the next spawn gets the new one.
my ( $tmp_fh, $tmp ) = tempfile( 'jawn-audio.XXXXXX', DIR => $audio_dir, UNLINK => 0 );
close $tmp_fh;
if ( !copy( $binary, $tmp ) || !chmod( 0755, $tmp ) || !rename( $tmp, $out ) ) {
	my $err = $!;
	unlink $tmp if -e $tmp;
	die "cannot stage $out: $err\n";
}
print "built: $out\n";

# A staged-build version sidecar, the same shape build_web.pl writes for the
# web host: version (the repository VERSION), channel (JAWN_AUDIO_CHANNEL,
# default working), the sha256 and size of the staged binary and the artifact
# name. A reader verifies the digest before replacing perl/audio/jawn-audio.
{
	my $version = '';
	if ( open my $vfh, '<', "$root/VERSION" ) {
		local $/;
		$version = <$vfh> // '';
		close $vfh;
	}
	$version =~ s/^\s+|\s+$//g;
	my $channel = ( defined $ENV{'JAWN_AUDIO_CHANNEL'} && length $ENV{'JAWN_AUDIO_CHANNEL'} )
		? $ENV{'JAWN_AUDIO_CHANNEL'} : 'working';
	if ( $version =~ /^\d+\.\d+\.\d+$/ && $channel =~ /^(stable|working)$/ ) {
		open my $bfh, '<:raw', $out or die "cannot read $out: $!\n";
		local $/;
		my $bytes = <$bfh>;
		close $bfh;
		my $digest = sha256_hex($bytes);
		my $size   = length($bytes);
		my $sidecar = "$out.update";
		my ( $sfh, $tmpm ) = tempfile(
			'jawn-audio.update.XXXXXX', DIR => File::Basename::dirname($sidecar), UNLINK => 0 );
		print $sfh "version=$version channel=$channel sha256=$digest artifact=jawn-audio size=$size\n";
		close $sfh;
		if ( !rename( $tmpm, $sidecar ) ) {
			my $err = $!;
			unlink $tmpm if -e $tmpm;
			die "could not stage $sidecar: $err\n";
		}
		print "update-manifest: $sidecar (version=$version channel=$channel sha256=",
			substr( $digest, 0, 12 ), " size=$size)\n";
	}
}

# A sherpa build also stages the recogniser, the speaker embedder and the
# shared libraries they load. The `$ORIGIN` rpath added before the build makes
# the siblings independent of the caller's LD_LIBRARY_PATH; a manual cargo build
# needs that variable instead (docs/engine-asr.md, docs/voice-speaker.md).
if ( defined $sherpa_lib_dir ) {
	my $asr = File::Spec->catfile( $target, $profile, 'jawn-asr' );
	die "cargo reported success but $asr is missing: sherpa was requested\n"
		unless -x $asr;
	my $staged_asr = File::Spec->catfile( $audio_dir, 'jawn-asr' );
	stage_file( $asr, $staged_asr, 0755 );
	print "built: $staged_asr\n";
	my $speaker = File::Spec->catfile( $target, $profile, 'jawn-speaker' );
	die "cargo reported success but $speaker is missing: sherpa was requested\n"
		unless -x $speaker;
	my $staged_speaker = File::Spec->catfile( $audio_dir, 'jawn-speaker' );
	stage_file( $speaker, $staged_speaker, 0755 );
	print "built: $staged_speaker\n";
	for my $lib ( sherpa_libs($sherpa_lib_dir) ) {
		stage_file( File::Spec->catfile( $sherpa_lib_dir, $lib ),
			File::Spec->catfile( $audio_dir, $lib ), 0644 );
	}
	print "staged: sherpa-onnx shared libraries beside jawn-asr and jawn-speaker\n";
}

# The J kernel image and the VPN engine crates are built and staged beside the
# audio engine whenever the kernel workspace exists (job 00001350). Their
# failure is reported but does not undo a staged audio engine.
if ( kernel_workspace() ) {
	my $kv_rc = kernel_vpn_main( 0, $if_stale, $debug );
	exit $kv_rc if $kv_rc;
}
exit 0;

# --- the J kernel workspace and the VPN engine crates -------------------------
# The kernel image (j-boot for x86_64-unknown-uefi, what scripts/j_kernel.pl
# boots) stages as perl/kernel/jawn-kernel.efi; each VPN crate that has landed
# in kernel/crates (j-vpn, j-dns, j-vpn-l3) builds for the host and stages as
# perl/vpn/<crate>.rlib. Both carry a .update sidecar (version, channel,
# sha256, size, artifact), are gitignored per machine like perl/audio, and
# --if-stale compares them against kernel/Cargo.toml, kernel/Cargo.lock,
# kernel/crates and services (the net-service asm j-core embeds). A missing
# kernel workspace, cargo or uefi rust target is an ordinary note, never fatal
# to the audio engine.

sub kernel_workspace {
	return -f $KERNEL_MANIFEST ? 1 : 0;
}

sub vpn_crates {
	my @found;
	for my $crate (@VPN_CRATES) {
		my $manifest = File::Spec->catfile( $root, 'kernel', 'crates', $crate, 'Cargo.toml' );
		push @found, $crate if -f $manifest;
	}
	return @found;
}

sub vpn_staged_path {
	my ($crate) = @_;
	return File::Spec->catfile( $VPN_STAGE, "$crate.rlib" );
}

# The newest kernel/VPN source file. kernel/target is build output.
sub kernel_source_mtime {
	my $newest = 0;
	my @roots = grep { -e $_ } (
		$KERNEL_MANIFEST,
		File::Spec->catfile( $root, 'kernel', 'Cargo.lock' ),
		File::Spec->catdir( $root, 'kernel', 'crates' ),
		File::Spec->catdir( $root, 'services' ),
	);
	for my $path (@roots) {
		if ( -d $path ) {
			File::Find::find(
				{
					no_chdir => 1,
					wanted   => sub {
						return if $File::Find::name =~ m{/target(?:/|$)};
						return unless -f $_;
						my $mtime = ( stat($_) )[9];
						$newest = $mtime if defined $mtime && $mtime > $newest;
					},
				},
				$path
			);
		}
		else {
			my $mtime = ( stat($path) )[9];
			$newest = $mtime if defined $mtime && $mtime > $newest;
		}
	}
	return $newest;
}

sub kernel_cargo {
	my $c = ( defined $ENV{'CARGO'} && length $ENV{'CARGO'} ) ? $ENV{'CARGO'} : 'cargo';
	if ( $c eq 'cargo' ) {
		for my $dir ( File::Spec->path ) {
			my $p = File::Spec->catfile( $dir, 'cargo' );
			return $p if -x $p;
		}
		if ( defined $ENV{'HOME'} && length $ENV{'HOME'} ) {
			my $p = File::Spec->catfile( $ENV{'HOME'}, '.cargo', 'bin', 'cargo' );
			return $p if -x $p;
		}
		return '';
	}
	return -x $c ? $c : '';
}

sub kernel_cargo_works {
	my ($bin) = @_;
	return 0 unless defined $bin && length $bin;
	my $pid = open( my $fh, '-|', $bin, '--version' );
	return 0 unless $pid;
	my $line = <$fh> // '';
	close $fh;
	return $? == 0 ? 1 : 0;
}

# Whether the uefi target the kernel image needs is installed for the cargo
# toolchain we found (the sibling rustc, or RUSTC).
sub uefi_target_installed {
	return $uefi_ok if $uefi_checked;
	$uefi_checked = 1;
	my @dirs;
	my $c = kernel_cargo();
	push @dirs, $1 if length $c && $c =~ m{^(.*)[/\\]cargo$};
	push @dirs, File::Spec->catfile( $ENV{'HOME'}, '.cargo', 'bin' )
		if defined $ENV{'HOME'} && length $ENV{'HOME'};
	my $rustc = ( defined $ENV{'RUSTC'} && length $ENV{'RUSTC'} ) ? $ENV{'RUSTC'} : '';
	if ( !length $rustc ) {
		for my $dir ( @dirs, File::Spec->path ) {
			next unless defined $dir && length $dir;
			my $p = File::Spec->catfile( $dir, 'rustc' );
			if ( -x $p ) { $rustc = $p; last; }
		}
	}
	return 0 unless length $rustc;
	my $sysroot = '';
	if ( open( my $fh, '-|', $rustc, '--print', 'sysroot' ) ) {
		$sysroot = <$fh> // '';
		close $fh;
	}
	$sysroot =~ s/\s+\z//;
	$uefi_ok = 1 if length $sysroot
		&& -d File::Spec->catdir( $sysroot, 'lib', 'rustlib', 'x86_64-unknown-uefi' );
	return $uefi_ok;
}

# The staged artifacts this machine can build: the kernel image (when the uefi
# target is installed) and each VPN crate that has landed.
sub kernel_vpn_targets {
	my @targets;
	if ( uefi_target_installed() ) {
		push @targets, { kind => 'kernel', name => 'jawn-kernel', staged => $KERNEL_IMAGE };
	}
	for my $crate ( vpn_crates() ) {
		push @targets, { kind => 'vpn', name => $crate, crate => $crate, staged => vpn_staged_path($crate) };
	}
	return @targets;
}

sub kernel_vpn_fresh {
	return 1 unless kernel_workspace();
	my $source = kernel_source_mtime();
	for my $target ( kernel_vpn_targets() ) {
		return 0 unless -f $target->{'staged'};
		my $staged = ( stat( $target->{'staged'} ) )[9] || 0;
		return 0 if $source && $staged < $source;
	}
	return 1;
}

sub kernel_vpn_fresh_lines {
	my @lines;
	for my $target ( kernel_vpn_targets() ) {
		push @lines, "fresh: $target->{'staged'}" if -f $target->{'staged'};
	}
	return @lines;
}

# Stage one artifact and write its .update sidecar (the build_jawnql.pl /
# build_engine.pl manifest shape): version, channel, sha256, artifact and size.
sub write_update_sidecar {
	my ( $artifact, $name, $channel_env ) = @_;
	my $version = '';
	if ( open my $vfh, '<', "$root/VERSION" ) {
		local $/;
		$version = <$vfh> // '';
		close $vfh;
	}
	$version =~ s/^\s+|\s+$//g;
	my $channel = ( defined $ENV{$channel_env} && length $ENV{$channel_env} )
		? $ENV{$channel_env} : 'working';
	return 0 unless $version =~ /^\d+\.\d+\.\d+$/ && $channel =~ /^(stable|working)$/;
	my $bytes = '';
	if ( open my $bfh, '<:raw', $artifact ) {
		local $/;
		$bytes = <$bfh>;
		close $bfh;
	}
	$bytes = '' unless defined $bytes;
	my $digest = sha256_hex($bytes);
	my $size   = length($bytes);
	my $sidecar = "$artifact.update";
	my ( $sfh, $tmpm ) = tempfile(
		'jawn-update.XXXXXX', DIR => File::Basename::dirname($sidecar), UNLINK => 0 );
	print $sfh "version=$version channel=$channel sha256=$digest artifact=$name size=$size\n";
	close $sfh;
	if ( !rename( $tmpm, $sidecar ) ) {
		my $err = $!;
		unlink $tmpm if -e $tmpm;
		die "could not stage $sidecar: $err\n";
	}
	print "update-manifest: $sidecar (version=$version channel=$channel sha256=",
		substr( $digest, 0, 12 ), " size=$size)\n";
	return 1;
}

# Build/stage (or with $check_mode report) the J kernel image and the VPN
# crates. Returns 0 on success (or an honest skip), nonzero on a failed build
# or a missing staged artifact under --check.
sub kernel_vpn_main {
	my ( $check_mode, $if_stale_mode, $debug ) = @_;
	return 0 unless kernel_workspace();
	my @targets = kernel_vpn_targets();
	my $uefi = uefi_target_installed();
	my $cargo_bin = kernel_cargo();

	if ($check_mode) {
		my $missing = 0;
		if ( !$uefi && !-f $KERNEL_IMAGE ) {
			print "note: the uefi rust target is not installed; the J kernel image is not staged\n";
		}
		for my $target ( @targets, ( !$uefi && -f $KERNEL_IMAGE
			? { kind => 'kernel', name => 'jawn-kernel', staged => $KERNEL_IMAGE } : () ) ) {
			if ( -f $target->{'staged'} ) {
				print "built: $target->{'staged'}\n";
			}
			else {
				print "missing: $target->{'staged'}\n";
				$missing = 1;
			}
		}
		return $missing ? 1 : 0;
	}

	if ( $if_stale_mode && kernel_vpn_fresh() ) {
		for my $line ( kernel_vpn_fresh_lines() ) { print "$line\n"; }
		return 0;
	}

	unless ( kernel_cargo_works($cargo_bin) ) {
		print "note: no cargo ($cargo_bin); the J kernel image and VPN crates are not built\n";
		return 0;
	}

	my $target = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
		? $ENV{'CARGO_TARGET_DIR'}
		: File::Spec->catdir( $root, 'kernel', 'target' );
	my $profile = $debug ? 'debug' : 'release';
	my @jobs = ( '-j', build_jobs() );
	my $fail = 0;

	if ($uefi) {
		my @cmd = ( $cargo_bin, 'build', '--offline', '--manifest-path', $KERNEL_MANIFEST,
			'-p', 'j-boot', '--target', 'x86_64-unknown-uefi', @jobs );
		push @cmd, '--release' unless $debug;
		print "+ @cmd\n";
		if ( system(@cmd) != 0 ) {
			print "note: the J kernel image build failed\n";
			return 1;
		}
		my $built = File::Spec->catfile( $target, 'x86_64-unknown-uefi', $profile, 'j-boot.efi' );
		if ( !-f $built ) {
			print "note: cargo reported success but $built is missing\n";
			return 1;
		}
		make_path($KERNEL_STAGE);
		stage_file( $built, $KERNEL_IMAGE, 0644 );
		write_update_sidecar( $KERNEL_IMAGE, 'jawn-kernel', 'JAWN_KERNEL_CHANNEL' );
		print "built: $KERNEL_IMAGE\n";
	}
	else {
		print "note: the uefi rust target is not installed; the J kernel image is not staged\n";
	}

	for my $crate ( vpn_crates() ) {
		my @cmd = ( $cargo_bin, 'build', '--offline', '--manifest-path', $KERNEL_MANIFEST,
			'-p', $crate, @jobs );
		push @cmd, '--release' unless $debug;
		print "+ @cmd\n";
		if ( system(@cmd) != 0 ) {
			print "note: the $crate crate build failed\n";
			$fail = 1;
			next;
		}
		(my $lib = $crate) =~ s/-/_/g;
		my $rlib = File::Spec->catfile( $target, $profile, "lib$lib.rlib" );
		if ( !-f $rlib ) {
			print "note: cargo reported success but $rlib is missing\n";
			$fail = 1;
			next;
		}
		make_path($VPN_STAGE);
		my $staged = vpn_staged_path($crate);
		stage_file( $rlib, $staged, 0644 );
		write_update_sidecar( $staged, $crate, 'JAWN_VPN_CHANNEL' );
		print "built: $staged\n";
	}
	return $fail ? 1 : 0;
}

# The NDK a cross-build uses: an explicit --ndk, then the conventional
# environment variables, then the newest NDK under a known SDK root. Nothing
# here starts a download; an absent NDK is an ordinary "engine is optional".
sub resolve_ndk {
	my ($given) = @_;
	return $given if defined $given && length $given;
	for my $var (qw(ANDROID_NDK_HOME NDK_HOME ANDROID_NDK_ROOT)) {
		my $value = $ENV{$var};
		return $value if defined $value && length $value;
	}
	my @roots;
	for my $base (qw(ANDROID_SDK_ROOT ANDROID_HOME)) {
		push @roots, File::Spec->catdir( $ENV{$base}, 'ndk' )
			if defined $ENV{$base} && length $ENV{$base};
	}
	push @roots, File::Spec->catdir( $ENV{'HOME'}, 'android-sdk', 'ndk' )
		if defined $ENV{'HOME'} && length $ENV{'HOME'};
	for my $root (@roots) {
		next unless -d $root;
		opendir( my $dh, $root ) or next;
		my @versions = sort grep { !/^\.\.?$/ && -d File::Spec->catdir( $root, $_ ) } readdir $dh;
		closedir $dh;
		return File::Spec->catdir( $root, $versions[-1] ) if @versions;
	}
	return undef;
}

# --- sherpa-onnx helpers -----------------------------------------------------

# The `.so` files in a prebuilt asset's lib/ directory. Versioned names
# (`libfoo.so.1`) count; symlinks are copied by content when staged.
sub sherpa_libs {
	my ($dir) = @_;
	opendir( my $dh, $dir ) or return ();
	my @libs = sort grep { !/^\.\.?$/ && /\.so(?:\.|$)/ } readdir $dh;
	closedir $dh;
	return @libs;
}

# The two libraries build.rs links. A directory that lacks either is not a
# sherpa-onnx shared asset.
sub sherpa_libs_present {
	my ($dir) = @_;
	return 0 unless defined $dir && length $dir && -d $dir;
	my @libs = sherpa_libs($dir);
	return 0 unless grep { /^libsherpa-onnx-c-api\.so/ } @libs;
	return 0 unless grep { /^libonnxruntime\.so/ } @libs;
	return 1;
}

# Resolve a requested sherpa build or die in one actionable line. Never fall
# back to a smaller engine (docs/engine-asr.md).
sub resolve_sherpa_lib_dir {
	my $dir = $ENV{'SHERPA_ONNX_LIB_DIR'};
	die "the sherpa feature needs SHERPA_ONNX_LIB_DIR: point it at the lib/ "
		. "directory of a sherpa-onnx-v2.0.3 shared asset (docs/engine-asr.md)\n"
		unless defined $dir && length $dir;
	die "SHERPA_ONNX_LIB_DIR=$dir does not exist: point it at the lib/ "
		. "directory of a sherpa-onnx-v2.0.3 shared asset (docs/engine-asr.md)\n"
		unless -d $dir;
	die "SHERPA_ONNX_LIB_DIR=$dir has no libsherpa-onnx-c-api.so and "
		. "libonnxruntime.so: point it at the lib/ directory of a "
		. "sherpa-onnx-v2.0.3 shared asset (docs/engine-asr.md)\n"
		unless sherpa_libs_present($dir);
	return $dir;
}

# A requested sherpa build is gated on the release it was written for: the
# asset's own version binary must say $SHERPA_PINNED_VERSION, and its header
# must measure exactly the layouts engine/src/sherpa.rs declares. Either gate is
# skipped with a `note:` when the asset cannot answer (no version binary, no
# include/ directory, no C compiler), because the engine is optional; a gate
# that does answer and disagrees stops the build before anything is staged
# (docs/engine-asr.md).
sub verify_sherpa_asset {
	my ($lib_dir) = @_;
	my $asset = File::Basename::dirname($lib_dir);
	verify_sherpa_version($asset);
	verify_sherpa_abi($asset);
}

sub verify_sherpa_version {
	my ($asset) = @_;
	my $version_bin = File::Spec->catfile( $asset, 'bin', 'sherpa-onnx-version' );
	if ( !-x $version_bin ) {
		print "note: no $version_bin; could not verify the sherpa-onnx version "
			. "is $SHERPA_PINNED_VERSION\n";
		return;
	}

	my $first = '';
	if ( open( my $fh, '-|', $version_bin ) ) {
		$first = <$fh> // '';
		close $fh;
	}
	$first =~ s/\s+$//;
	my ($found) = $first =~ /(\d+\.\d+\.\d+)/;
	$found = $first unless defined $found && length $found;
	if ( !length $found ) {
		print "note: $version_bin printed no version; could not verify the "
			. "sherpa-onnx version is $SHERPA_PINNED_VERSION\n";
		return;
	}

	return if $found eq $SHERPA_PINNED_VERSION;
	return if sherpa_version_override();
	die "sherpa-onnx reports version $found, not the pinned "
		. "$SHERPA_PINNED_VERSION: set JAWNOS_ALLOW_SHERPA_VERSION=1 to build "
		. "against it anyway (docs/engine-asr.md)\n";
}

sub sherpa_version_override {
	return defined $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'}
		&& length $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'}
		&& $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'} ne '0';
}

# The C compiler that measures the asset's header. $ENV{CC} wins; otherwise
# the conventional names in PATH, in the order the house machines use them.
sub find_c_compiler {
	my $given = $ENV{'CC'};
	return $given if defined $given && length $given;
	for my $name (qw(cc gcc clang)) {
		for my $dir ( File::Spec->path ) {
			my $candidate = File::Spec->catfile( $dir, $name );
			return $candidate if -x $candidate;
		}
	}
	return undef;
}

sub verify_sherpa_abi {
	my ($asset) = @_;
	my $include = File::Spec->catdir( $asset, 'include' );
	if ( !-d $include ) {
		print "note: no $include; could not verify the sherpa-onnx ABI\n";
		return;
	}

	my $cc = find_c_compiler();
	if ( !defined $cc ) {
		print "note: no C compiler (CC, cc, gcc, clang); could not verify "
			. "the sherpa-onnx ABI\n";
		return;
	}

	my $probe = File::Spec->catfile( $root, 'engine', 'tests', 'sherpa_abi_probe.c' );
	die "no $probe: the sherpa-onnx ABI probe is missing from the tree\n"
		unless -f $probe;

	my $dir = tempdir( CLEANUP => 1 );
	my $exe = File::Spec->catfile( $dir, 'sherpa_abi_probe' );
	my @compile = ( $cc, '-I', $include, $probe, '-o', $exe );
	if ( system(@compile) != 0 ) {
		die "the sherpa-onnx ABI probe did not compile: @compile failed "
			. "(docs/engine-asr.md)\n";
	}

	open( my $fh, '-|', $exe )
		or die "cannot run the sherpa-onnx ABI probe $exe: $!\n";
	my %found;
	while ( my $line = <$fh> ) {
		chomp $line;
		my ( $key, $value ) = split /\t/, $line, 2;
		next unless defined $key && defined $value;
		$found{$key} = $value;
	}
	close $fh;

	for my $key ( sort keys %SHERPA_ABI_EXPECTED ) {
		my $expected = $SHERPA_ABI_EXPECTED{$key};
		my $got      = exists $found{$key} ? $found{$key} : '(missing)';
		next if $got eq $expected;
		die "sherpa-onnx ABI mismatch: $key is $got, expected $expected: "
			. "the header in $asset does not match engine/src/sherpa.rs "
			. "(docs/engine-asr.md)\n";
	}
	for my $key ( sort keys %found ) {
		next if exists $SHERPA_ABI_EXPECTED{$key};
		die "sherpa-onnx ABI mismatch: the probe reported unexpected "
			. "$key=$found{$key} (docs/engine-asr.md)\n";
	}

	print "note: sherpa-onnx ABI matches v$SHERPA_PINNED_VERSION\n";
}

# Append rustc flags to the encoded environment cargo already reads. Values
# containing spaces must stay one flag, hence the \x1f separator.
sub add_rustflag {
	my (@flags) = @_;
	my $existing = ( defined $ENV{'CARGO_ENCODED_RUSTFLAGS'}
		&& length $ENV{'CARGO_ENCODED_RUSTFLAGS'} )
		? $ENV{'CARGO_ENCODED_RUSTFLAGS'} : '';
	$ENV{'CARGO_ENCODED_RUSTFLAGS'} = join( "\x1f",
		( length $existing ? $existing : () ), @flags );
}

# Stage over a destination with a rename: a running image keeps its inode,
# and a sibling shared library is never half-written.
sub stage_file {
	my ( $src, $dst, $mode ) = @_;
	my $dir = File::Basename::dirname($dst);
	my ( $fh, $tmp ) = tempfile( 'jawn-stage.XXXXXX', DIR => $dir, UNLINK => 0 );
	close $fh;
	if ( !copy( $src, $tmp ) || !chmod( $mode, $tmp ) || !rename( $tmp, $dst ) ) {
		my $err = $!;
		unlink $tmp if -e $tmp;
		die "cannot stage $dst: $err\n";
	}
}

# The NDK ships one prebuilt toolchain per build host (linux-x86_64 here).
sub ndk_host_bin {
	my ($ndk) = @_;
	my $prebuilt = File::Spec->catdir( $ndk, 'toolchains', 'llvm', 'prebuilt' );
	die "the NDK at $ndk has no toolchains/llvm/prebuilt; the engine is optional\n"
		unless -d $prebuilt;
	opendir( my $dh, $prebuilt ) or die "cannot read $prebuilt: $!\n";
	my @hosts = sort grep { !/^\.\.?$/ && -d File::Spec->catdir( $prebuilt, $_ ) } readdir $dh;
	closedir $dh;
	die "the NDK at $ndk has no prebuilt toolchain; the engine is optional\n"
		unless @hosts;
	return File::Spec->catdir( $prebuilt, $hosts[0], 'bin' );
}
