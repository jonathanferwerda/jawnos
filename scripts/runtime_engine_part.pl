#!/usr/bin/perl
# Build the Android engine runtime part (libjawn_audio.so + libjawn_ui.so) and
# update the runtime manifest, so the phone can refresh its engines through
# the runtime part path without reinstalling the APK.
#
#   perl scripts/runtime_engine_part.pl [--build] [--so-dir DIR]
#        [--app-repo DIR] [--version V] [--out FILE] [--no-app-asset]
#
# The archive is jawnrt-aarch64-engine-<version>.zip: entries lib/libjawn_audio.so
# and lib/libjawn_ui.so (the app unpacks it into $PREFIX), with a sidecar JSON
# describing the provides list. The manifest's parts.aarch64.engine entry is
# updated in releases/jawnrt.json (the published runtime manifest) and, unless
# --no-app-asset is given, in the app repo's assets/jawnrt.json.
#
# --build runs scripts/build_engine.pl --android first; app_build.pl runs the
# engine build once and then calls this script without --build.
use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Basename qw(basename dirname);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();

my $root    = abs_path("$FindBin::Bin/..");
my $version = '';
if (open(my $vf, '<', "$root/VERSION")) {
	$version = <$vf> // '';
	close $vf;
	$version =~ s/\s+//g;
}
my $app_repo = "$ENV{'HOME'}/jawnos-app/termux-app";
my $so_dir;
my $out;
my $do_build = 0;
my $app_asset = 1;
my $part_version;

while ( defined(my $arg = shift @ARGV) ) {
	if    ($arg eq '--build')       { $do_build = 1; next; }
	elsif ($arg eq '--so-dir')      { $so_dir = shift @ARGV; next; }
	elsif ($arg eq '--app-repo')    { $app_repo = shift @ARGV; next; }
	elsif ($arg eq '--version')     { $part_version = shift @ARGV; next; }
	elsif ($arg eq '--out')         { $out = shift @ARGV; next; }
	elsif ($arg eq '--no-app-asset') { $app_asset = 0; next; }
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: runtime_engine_part.pl [--build] [--so-dir DIR] [--app-repo DIR]\n"
			. "       [--version V] [--out FILE] [--no-app-asset]\n";
		exit 0;
	}
	else { die "runtime_engine_part.pl: unknown option $arg\n"; }
}

$part_version = $version unless defined $part_version && length $part_version;
die "runtime_engine_part.pl: no VERSION and no --version\n" unless length $part_version;
$so_dir ||= "$app_repo/app/src/main/jniLibs/arm64-v8a";
$so_dir = abs_path($so_dir) if -d $so_dir;
$out ||= "$root/releases/jawnrt-aarch64-engine-$part_version.zip";

if ($do_build) {
	my $builder = "$root/scripts/build_engine.pl";
	die "runtime_engine_part.pl: no $builder\n" unless -f $builder;
	my $rc = system( $^X, $builder, '--android', '--out-dir', $so_dir );
	die "runtime_engine_part.pl: Android engine build failed (exit " . ( $rc >> 8 ) . ")\n"
		if $rc != 0;
	if ( !-f "$so_dir/libjawn_audio.so" && -f "$so_dir/arm64-v8a/libjawn_audio.so" ) {
		$so_dir = "$so_dir/arm64-v8a";
	}
}
die "runtime_engine_part.pl: no such lib directory: $so_dir\n" unless -d $so_dir;
my @libs = qw(libjawn_audio.so libjawn_ui.so);
for my $lib (@libs) {
	die "runtime_engine_part.pl: $so_dir/$lib is missing (run build_engine.pl --android)\n"
		unless -f "$so_dir/$lib";
}

# Stage in prefix-relative paths (lib/...), then let runtime_zip.pl write the
# same central-directory zip the app already unpacks.
my $stage = tempdir( CLEANUP => 1 );
make_path("$stage/lib");
for my $lib (@libs) {
	copy( "$so_dir/$lib", "$stage/lib/$lib" )
		or die "runtime_engine_part.pl: copy $lib: $!\n";
}
make_path( dirname($out) ) unless -d dirname($out);
my $zip = "$root/scripts/runtime_zip.pl";
system( $^X, $zip, $stage, $out ) == 0
	or die "runtime_engine_part.pl: runtime_zip.pl failed\n";

my $size = -s $out || 0;
my $sha = sha256_hex( do {
	open(my $fh, '<', $out) or die "$out: $!\n";
	binmode $fh;
	local $/;
	<$fh>;
} );
my $provides = [ map { "usr/lib/$_" } @libs ];
my $side = {
	product  => 'runtime',
	abi      => 'aarch64',
	part     => 'engine',
	version  => $part_version,
	built    => time,
	filename => basename($out),
	sha256   => $sha,
	size     => $size,
	files    => scalar @libs,
	provides => $provides,
	bins     => [],
	min_core => '0.0.0',
	optional => JSON::PP::true,
};
my $sidecar = "$out.json";
open( my $sf, '>', $sidecar ) or die "$sidecar: $!\n";
print {$sf} JSON::PP->new->canonical->encode($side), "\n";
close $sf;

# Update the published runtime manifest and, when requested, the app asset
# (a fresh APK should pin the same engine part).
my $app_pin = "$app_repo/app/src/main/assets/jawnrt.json";
my $published = "$root/releases/jawnrt.json";
my $base_path = -f $app_pin ? $app_pin : $published;
die "runtime_engine_part.pl: no base manifest ($published or $app_pin)\n"
	unless -f $base_path;
open( my $mf, '<', $base_path ) or die "$base_path: $!\n";
my $base_text = do { local $/; <$mf> };
close $mf;
my $manifest = eval { JSON::PP->new->decode($base_text) };
die "runtime_engine_part.pl: $base_path is not a JSON manifest\n"
	unless ref $manifest eq 'HASH' && ref $manifest->{'abi'} eq 'HASH';
$manifest->{'parts'} = {} unless ref $manifest->{'parts'} eq 'HASH';
$manifest->{'parts'}{'aarch64'} = {}
	unless ref $manifest->{'parts'}{'aarch64'} eq 'HASH';
$manifest->{'parts'}{'aarch64'}{'engine'} = {
	file     => basename($out),
	sha256   => $sha,
	size     => $size,
	version  => $part_version,
	min_core => '0.0.0',
	optional => JSON::PP::true,
	provides => $provides,
	bins     => [],
};
my $json = JSON::PP->new->canonical->pretty->encode($manifest);
my @write = ($published);
push @write, $app_pin if $app_asset && -d "$app_repo/app/src/main/assets";
for my $path (@write) {
	make_path( dirname($path) ) unless -d dirname($path);
	my $tmp = "$path.tmp.$$";
	open( my $fh, '>', $tmp ) or die "$tmp: $!\n";
	print {$fh} $json;
	close $fh or die "$tmp: $!\n";
	rename( $tmp, $path ) or do { unlink $tmp; die "cannot replace $path: $!\n" };
}
print "engine part: $out ($size bytes, sha256 " . substr($sha, 0, 16) . "...)\n";
print "  sidecar: $sidecar\n";
print "  manifest: $_\n" for @write;
