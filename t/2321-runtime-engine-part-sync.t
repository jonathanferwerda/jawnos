#!/usr/bin/perl
# tests-for: scripts/runtime_engine_part_sync.pl scripts/runtime_zip.pl scripts/restage_engines.pl docs/runtime-parts.md docs/AGENTS-restart.md
# covers:    the Android engine runtime part install a phone runs after a pull:
#            the published jawnrt.json engine pin is installed into the runtime
#            prefix when it differs from the installed marker, fresh when it
#            matches, --check reports without installing, a checksum failure
#            exits nonzero, a non-Android host is a skip, and the shared
#            restager runs it as its android engine part entry.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/runtime_engine_part_sync.pl";
my $packer = "$root/scripts/runtime_zip.pl";

sub write_bytes {
	my ( $path, $bytes ) = @_;
	open( my $fh, '>:raw', $path ) or die "$path: $!";
	print {$fh} $bytes;
	close $fh;
}

sub read_bytes {
	my ($path) = @_;
	open( my $fh, '<:raw', $path ) or return undef;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

sub capture_env {
	my ( $dir, %env ) = @_;
	my @args = @{ delete $env{'ARGS'} || [] };
	my $pid = open( my $fh, '-|' );
	die "fork: $!" unless defined $pid;
	if ( !$pid ) {
		chdir $dir or exit 127;
		for my $k (qw(JAWNOS_ANDROID_PREFIX PREFIX JAWNOS_ANDROID_ABI JAWNOS_JAWNRT_MANIFEST JAWNOS_JAWNRT_BASE)) {
			delete $ENV{$k} unless exists $env{$k};
		}
		$ENV{$_} = $env{$_} for keys %env;
		open STDERR, '>&', \*STDOUT or exit 127;
		exec $^X, $script, @args;
		exit 127;
	}
	local $/;
	my $text = <$fh>;
	close $fh;
	return ( $? >> 8, defined $text ? $text : '' );
}

# --- fixture: a prefix, a packed engine archive and its manifest ------------
my $tmp = tempdir( CLEANUP => 1 );
make_path( "$tmp/prefix/lib", "$tmp/files", "$tmp/dl", "$tmp/stage/lib", "$tmp/nohome" );
write_bytes( "$tmp/prefix/.jawnrt-version", "version=0.1.8200\nsha256=feed\n" );
write_bytes( "$tmp/stage/lib/libjawn_audio.so", "AUDIO-ENGINE-ALL\n" );
write_bytes( "$tmp/stage/lib/libjawn_ui.so", "UI-ENGINE-ALL\n" );
my $zip_name = 'jawnrt-aarch64-engine-0.1.8231.zip';
my $zip_path = "$tmp/dl/$zip_name";
is( system( $^X, $packer, "$tmp/stage", $zip_path ), 0, 'runtime_zip packs the fixture engine part' );
my $zip_sha = sha256_hex( read_bytes($zip_path) );

my %engine = (
	file     => $zip_name,
	sha256   => $zip_sha,
	size     => -s $zip_path,
	version  => '0.1.8231',
	min_core => '0.0.0',
	optional => JSON::PP::true,
	provides => [ 'usr/lib/libjawn_audio.so', 'usr/lib/libjawn_ui.so' ],
	bins     => [],
);
my $manifest_path = "$tmp/jawnrt.json";
write_bytes( $manifest_path,
	JSON::PP->new->canonical->encode( { parts => { aarch64 => { engine => \%engine } } } ) );

my %env = (
	JAWNOS_ANDROID_PREFIX   => "$tmp/prefix",
	JAWNOS_ANDROID_ABI      => 'aarch64',
	JAWNOS_JAWNRT_MANIFEST  => $manifest_path,
	JAWNOS_JAWNRT_BASE      => "$tmp/dl",
	HOME                    => "$tmp/nohome",
	PREFIX                  => '',
);

# 1. a stale prefix installs the published part.
my ( $code, $out ) = capture_env( $tmp, %env );
is( $code, 0, 'the sync installs and exits 0' ) or diag($out);
is( $out, "built: $tmp/prefix/lib/libjawn_audio.so\n", 'and prints the built lib' );
is( read_bytes("$tmp/prefix/lib/libjawn_audio.so"), "AUDIO-ENGINE-ALL\n", 'the audio engine lib landed' );
is( read_bytes("$tmp/prefix/lib/libjawn_ui.so"), "UI-ENGINE-ALL\n", 'the UI engine lib landed' );
my $marker = read_file("$tmp/prefix/.jawnrt-part-engine");
like( $marker, qr/^version=0\.1\.8231$/m, 'the part marker carries the version' );
like( $marker, qr/^sha256=\Q$zip_sha\E$/m, 'and the sha256' );
like( $marker, qr/^path=usr\/lib\/libjawn_audio\.so$/m, 'and the provided paths' );

# 2. a second run is a fresh no-op.
( $code, $out ) = capture_env( $tmp, %env );
is( $code, 0, 'a second sync exits 0' );
like( $out, qr/^fresh: \Q$tmp\E\/prefix\/lib\/libjawn_audio\.so$/m, 'and reports fresh' );

# 3. --check reports the stale pin without installing.
unlink "$tmp/prefix/.jawnrt-part-engine";
( $code, $out ) = capture_env( $tmp, %env, ARGS => ['--check'] );
is( $code, 0, '--check exits 0' );
like( $out, qr/^stale: engine part 0\.1\.8231 \(installed none\)$/m, 'and names the stale pin' );
ok( !-e "$tmp/prefix/.jawnrt-part-engine", '--check installs nothing' );

# 4. a checksum mismatch is refused.
my %bad = ( %env, JAWNOS_JAWNRT_MANIFEST => "$tmp/bad.json" );
my %bad_engine = ( %engine, sha256 => '0' x 64 );
write_bytes( "$tmp/bad.json",
	JSON::PP->new->canonical->encode( { parts => { aarch64 => { engine => \%bad_engine } } } ) );
( $code, $out ) = capture_env( $tmp, %bad );
isnt( $code, 0, 'a bad sha256 exits nonzero' );
like( $out, qr/^build failed: engine part \Q$zip_name\E failed its sha256/m,
	'and says which checksum failed' );
ok( !-e "$tmp/prefix/.jawnrt-part-engine", 'and writes no marker' );

# 5. a non-Android host is a skip.
( $code, $out ) = capture_env( $tmp,
	HOME             => "$tmp/nohome",
	PREFIX           => '',
	JAWNOS_JAWNRT_MANIFEST => $manifest_path );
is( $code, 0, 'a non-Android host exits 0' );
like( $out, qr/^skip: not an Android runtime prefix$/m, 'and skips' );

# 6. the shared restager runs it.
my $restage = read_file("$root/scripts/restage_engines.pl");
like( $restage, qr/runtime_engine_part_sync\.pl', '--if-stale'/, 'the restager runs the android engine part sync' );
like( $restage, qr/label => 'android engine part'/, 'as its android engine part entry' );

done_testing();
