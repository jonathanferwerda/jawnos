#!/usr/bin/perl
# Build engine/crates/jawn-video and stage it as perl/video/jawn-video.
#
# The video engine is optional, exactly like perl/audio/jawn-audio: a machine
# with no Rust toolchain simply has no video engine, and every caller falls back
# to the browser path (docs/video-engine.md). The source is tracked; the staged
# binary is not.
#
#   perl scripts/build_video.pl                   # serve, plus gst when present
#   perl scripts/build_video.pl --features gst    # ask for extra features
#   LITERT_LIB_DIR=/path perl scripts/build_video.pl --features vision
#   perl scripts/build_video.pl --check           # report whether it is staged
#   perl scripts/build_video.pl --if-stale        # build only when the crate changed
#   perl scripts/build_video.pl --debug           # build without --release
#   perl scripts/build_video.pl --out PATH        # stage somewhere else
#
# `serve` is always built: it is the JSON-line control surface the manager
# speaks (docs/video-engine.md §4.5). `gst` is added when the GStreamer
# development packages are installed. Without them the engine still decodes
# through ffmpeg, so their absence is not a failure.
#
# --if-stale is what a pull and a supervisor start may call: the staged binary
# is a build artifact, and a tree that moved must not boot the previous engine.
# It answers `fresh:` (exit 0) when the binary is at least as new as every file
# that affects it (the workspace manifest and lock, and crates/jawn-video and
# crates/jawn-video-core).
#
# $ENV{CARGO} names the toolchain (default `cargo` on PATH), and
# $ENV{CARGO_TARGET_DIR} is honoured so a test can build into a scratch folder.
use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempfile);
use Fcntl qw(:flock);
use FindBin;

my $root     = File::Spec->rel2abs("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $out      = "$root/perl/video/jawn-video";
my $check    = grep { $_ eq '--check' } @ARGV;
my $if_stale = grep { $_ eq '--if-stale' } @ARGV;
my $debug    = grep { $_ eq '--debug' } @ARGV;

# `--features LIST` asks for extras; `--out PATH` stages elsewhere.
my ( $features_arg, $out_arg );
for ( my $i = 0; $i < @ARGV; $i++ ) {
	if ( $ARGV[$i] eq '--features' ) {
		die "--features wants a list, e.g. --features gst\n"
			unless defined $ARGV[ $i + 1 ];
		$features_arg = $ARGV[ ++$i ];
	}
	elsif ( $ARGV[$i] eq '--out' ) {
		die "--out wants a path, e.g. --out /tmp/jawn-video\n"
			unless defined $ARGV[ $i + 1 ];
		$out_arg = $ARGV[ ++$i ];
	}
}
$out = $out_arg if defined $out_arg;

if ($check) {
	if ( -x $out ) {
		print "built: $out\n";
		exit 0;
	}
	print "missing: $out\n";
	exit 1;
}

# The newest file that can change the staged binary. A missing source tree is 0,
# which makes --if-stale build (and then fail honestly) rather than call a
# binary that has no source fresh.
sub newest_source_mtime {
	my $newest = 0;
	my @roots = grep { -e $_ }
		( "$root/engine/Cargo.toml", "$root/engine/Cargo.lock",
		  "$root/engine/crates/jawn-video", "$root/engine/crates/jawn-video-core" );
	foreach my $path (@roots) {
		if ( -d $path ) {
			File::Find::find(
				{
					no_chdir => 1,
					wanted   => sub {
						return unless -f $_;
						return if $File::Find::name =~ m{/target/};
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

# One build per program at a time: the git watcher's restage and the video
# supervisor can both notice a stale binary, and a second cargo only waits on
# cargo's own build-dir lock while holding its memory. Taken before the
# freshness check, so the waiter sees the fresh binary its sibling staged.
my $build_lock;
{
	my $lock_dir = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
		? $ENV{'CARGO_TARGET_DIR'} : File::Spec->catdir( $root, 'engine', 'target' );
	make_path($lock_dir) unless -d $lock_dir;
	open( $build_lock, '>>', File::Spec->catfile( $lock_dir, '.build-video.lock' ) )
		or die "cannot open the video build lock: $!\n";
	flock( $build_lock, LOCK_EX );
}

if ($if_stale) {
	my $source = newest_source_mtime();
	if ( -x $out ) {
		my $staged = ( stat($out) )[9] || 0;
		if ( !$source || $staged >= $source ) {
			print "fresh: $out\n";
			exit 0;
		}
	}
}

die "no $manifest\n" unless -e $manifest;

my $cargo = ( defined $ENV{'CARGO'} && length $ENV{'CARGO'} ) ? $ENV{'CARGO'} : 'cargo';

# A desktop launch never sources a shell, so ~/.cargo/bin is often not on PATH.
# The same tree that finds the crate should find the toolchain installed for it.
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
	if ( !$pid ) {
		print "skip: no Rust toolchain ($cargo); the video engine is optional and the browser path still works\n";
		exit 0;
	}
	$banner = <$probe> // '';
	close $probe;
	if ( $? != 0 ) {
		print "skip: no Rust toolchain ($cargo); the video engine is optional and the browser path still works\n";
		exit 0;
	}
}
chomp $banner;
print "$banner\n";

# GStreamer is the first codec seam (docs/video-engine-phase0.md), but it is a
# convenience: ffmpeg is always compiled, so a machine without the development
# headers still gets a working engine.
sub gstreamer_available {
	my $pid = open( my $pkg, '-|', 'pkg-config', '--exists',
		'gstreamer-1.0', 'gstreamer-app-1.0', 'gstreamer-video-1.0' );
	return 0 unless $pid;
	close $pkg;
	return 0 unless $? == 0;

	# The engine links the libraries, so the headers are the build gate. The two
	# CLI tools are the runtime probe the dependency ledger declares: they are
	# optional, and a missing one only means ffmpeg is the decoder.
	my $inspect = `gst-inspect-1.0 --version 2>/dev/null`;
	my $inspect_ok = ( $? == 0 && $inspect =~ /GStreamer/ ) ? 1 : 0;
	my $launch = `gst-launch-1.0 --version 2>/dev/null`;
	my $launch_ok = ( $? == 0 && $launch =~ /GStreamer/ ) ? 1 : 0;
	print "gst: runtime tools "
		. ( $inspect_ok && $launch_ok ? "present" : "missing; ffmpeg remains the fallback" )
		. "\n"
		unless $inspect_ok && $launch_ok;
	return 1;
}

my @features = ('serve', 'remote');
if ( gstreamer_available() ) {
	push @features, 'gst';
}
else {
	print "gst: the GStreamer development packages are missing; the video engine still decodes through ffmpeg\n";
}
if ( defined $features_arg ) {
	push @features, grep { length } split /\s*,\s*/, $features_arg;
}
# A staged LiteRT runtime beside the engine keeps vision on across plain and
# --if-stale rebuilds: stage the library once (docs/vision-engine.md) and
# every later build links it without an env var or --features.
my $staged_litert = File::Spec->catfile( dirname($out), 'libLiteRtRuntimeCApi.so' );
if ( -f $staged_litert && !grep { $_ eq 'vision' } @features ) {
	push @features, 'vision';
	$ENV{'LITERT_LIB_DIR'} = dirname($out)
		unless defined $ENV{'LITERT_LIB_DIR'} && length $ENV{'LITERT_LIB_DIR'};
}
my %seen;
@features = grep { !$seen{$_}++ } @features;
my $features = join( ',', @features );

# TensorFlow Lite is opt-in like sherpa: `--features vision` needs a directory
# holding libLiteRtRuntimeCApi.so (once), and a missing directory stops the
# build with one sentence (docs/vision-engine.md).
my $vision_requested = scalar grep { $_ eq 'vision' } @features;
my $tflite_lib_dir;
if ($vision_requested) {
	$tflite_lib_dir = resolve_tflite_lib_dir();
}

sub run_build {
	my ($feature_list) = @_;
	my @cmd = (
		$cargo, 'build',
		'--manifest-path', $manifest,
		'-p', 'jawn-video',
		'--bin', 'jawn-video',
		'--features', $feature_list,
		'-j', build_jobs(),
	);
	push @cmd, '--release' unless $debug;
	print "build: @cmd\n";
	return system(@cmd);
}

my $status = run_build($features);
if ( $status != 0 && $features =~ /(?:^|,)remote(?:,|$)/ ) {
	# The remote transport pulls a C crypto build (aws-lc) some machines
	# cannot make. The engine is optional and the browser path still
	# works; stage the serve-only build rather than staging nothing.
	my $fallback = join( ',', grep { $_ ne 'remote' } split /,/, $features );
	print "remote: build with the remote feature failed; staging without it ($fallback)\n";
	$status = run_build($fallback);
}
die "cargo build failed (exit " . ( $status >> 8 ) . ")\n" if $status != 0;

my $target_dir = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
	? $ENV{'CARGO_TARGET_DIR'}
	: File::Spec->catdir( $root, 'engine', 'target' );
my $profile = $debug ? 'debug' : 'release';
my $suffix  = ( $^O eq 'MSWin32' ) ? '.exe' : '';
my $built   = File::Spec->catfile( $target_dir, $profile, "jawn-video$suffix" );
die "the build finished but there is no binary at $built\n" unless -f $built;

my $parent = dirname($out);
make_path($parent) unless -d $parent;
# Stage into a temp file in the same directory and rename it over the
# destination. A running jawn-video keeps its old inode, so this cannot hit
# ETXTBSY, and a reader never sees a half-written binary (the audio script
# follows the same rule).
my ( $tmp_fh, $tmp ) = tempfile( 'jawn-video.XXXXXX', DIR => $parent, UNLINK => 0 );
if ( !copy( $built, $tmp ) || !chmod( 0755, $tmp ) || !rename( $tmp, $out ) ) {
	unlink $tmp;
	die "could not stage $built at $out: $!\n";
}
print "staged: $out\n";

# A staged-build version sidecar, the same shape build_web.pl writes for the
# web host: version (the repository VERSION), channel (JAWN_VIDEO_CHANNEL,
# default working), the sha256 and size of the staged binary and the artifact
# name. A reader verifies the digest before replacing perl/video/jawn-video.
{
	my $version = '';
	if ( open my $vfh, '<', "$root/VERSION" ) {
		local $/;
		$version = <$vfh> // '';
		close $vfh;
	}
	$version =~ s/^\s+|\s+$//g;
	my $channel = ( defined $ENV{'JAWN_VIDEO_CHANNEL'} && length $ENV{'JAWN_VIDEO_CHANNEL'} )
		? $ENV{'JAWN_VIDEO_CHANNEL'} : 'working';
	if ( $version =~ /^\d+\.\d+\.\d+$/ && $channel =~ /^(stable|working)$/ ) {
		open my $bfh, '<:raw', $out or die "cannot read $out: $!\n";
		local $/;
		my $bytes = <$bfh>;
		close $bfh;
		my $digest = sha256_hex($bytes);
		my $size   = length($bytes);
		my $sidecar = "$out.update";
		my ( $sfh, $tmpm ) = tempfile(
			'jawn-video.update.XXXXXX', DIR => dirname($sidecar), UNLINK => 0 );
		print $sfh "version=$version channel=$channel sha256=$digest artifact=jawn-video size=$size\n";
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

# A vision build also stages the LiteRT shared libraries beside the binary;
# the rpath build.rs adds makes the pair independent of LD_LIBRARY_PATH.
if ( defined $tflite_lib_dir ) {
	for my $lib ( tflite_libs($tflite_lib_dir) ) {
		stage_file( File::Spec->catfile( $tflite_lib_dir, $lib ),
			File::Spec->catfile( $parent, $lib ), 0644 );
	}
	print "staged: LiteRT shared libraries beside $out\n";
}

# --- LiteRT runtime helpers -------------------------------------------------

sub tflite_libs {
	my ($dir) = @_;
	opendir( my $dh, $dir ) or return ();
	my @libs = sort grep { !/^\.\.?$/ && /\.(?:so(?:\.|$)|dylib$)/ } readdir $dh;
	closedir $dh;
	return @libs;
}

sub tflite_libs_present {
	my ($dir) = @_;
	return 0 unless defined $dir && length $dir && -d $dir;
	return scalar grep { /^libLiteRtRuntimeCApi\./ } tflite_libs($dir);
}

sub resolve_tflite_lib_dir {
	my $dir = $ENV{'LITERT_LIB_DIR'};
	die "the vision feature needs LITERT_LIB_DIR: point it at the directory "
		. "holding libLiteRtRuntimeCApi.so (docs/vision-engine.md)\n"
		unless defined $dir && length $dir;
	die "LITERT_LIB_DIR=$dir does not exist: point it at the directory "
		. "holding libLiteRtRuntimeCApi.so (docs/vision-engine.md)\n"
		unless -d $dir;
	die "LITERT_LIB_DIR=$dir has no libLiteRtRuntimeCApi.so: point it at the "
		. "directory holding the LiteRT C runtime shared library "
		. "(docs/vision-engine.md)\n"
		unless tflite_libs_present($dir);
	return $dir;
}

sub stage_file {
	my ($from, $to, $mode) = @_;
	my $dir = dirname($to);
	make_path($dir) unless -d $dir;
	my ( $fh, $tmp ) = tempfile( 'stage.XXXXXX', DIR => $dir, UNLINK => 0 );
	close $fh;
	if ( !copy( $from, $tmp ) || !chmod( $mode, $tmp ) || !rename( $tmp, $to ) ) {
		my $err = $!;
		unlink $tmp if -e $tmp;
		die "could not stage $from at $to: $err\n";
	}
}
