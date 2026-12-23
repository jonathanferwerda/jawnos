# tests-for: scripts/runtime_engine_part.pl scripts/app_build.pl scripts/app_publish.pl scripts/install_update.pl
# covers:    the Android engine runtime part (libjawn_audio.so + libjawn_ui.so)
#            is packed as a normal runtime part, pinned in the runtime manifest,
#            and staged so the app can update its native engines without an APK
#            reinstall.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Copy qw(copy);
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Archive::Zip qw(:ERROR_CODES);

my $root = "$FindBin::Bin/..";
my $tmp  = tempdir( CLEANUP => 1 );
my $tree = "$tmp/tree";
my $app  = "$tmp/app";
make_path( "$tree/scripts", "$tree/releases", "$tree/docs/licenses/runtime",
	"$app/app/src/main/assets", "$tmp/libs" );

copy( "$root/scripts/runtime_engine_part.pl", "$tree/scripts/runtime_engine_part.pl" )
	or die "copy runtime_engine_part.pl: $!";
copy( "$root/scripts/runtime_zip.pl", "$tree/scripts/runtime_zip.pl" )
	or die "copy runtime_zip.pl: $!";
open( my $vf, '>', "$tree/VERSION" ) or die $!;
print {$vf} "0.1.7000\n";
close $vf;

for my $lib (qw(libjawn_audio.so libjawn_ui.so)) {
	open( my $fh, '>', "$tmp/libs/$lib" ) or die $!;
	print {$fh} "fixture-$lib\n";
	close $fh;
}

my $base = {
	abi => {
		aarch64 => { file => 'jawnrt-aarch64-0.1.5382.zip', sha256 => 'a' x 64,
			size => 100, version => '0.1.5382' },
	},
	parts => {
		aarch64 => {
			video => { file => 'jawnrt-aarch64-video-0.1.5382.zip', sha256 => 'b' x 64,
				size => 200, version => '0.1.5382', min_core => '0.1.5382',
				optional => JSON::PP::true, provides => ['usr/lib/libavcodec.so'],
				bins => ['bin/ffmpeg'] },
		},
	},
};
my $base_json = JSON::PP->new->canonical->pretty->encode($base);
for my $path ( "$app/app/src/main/assets/jawnrt.json" ) {
	open( my $fh, '>', $path ) or die $!;
	print {$fh} $base_json;
	close $fh;
}

sub run_script {
	my (@args) = @_;
	my $out = qx{$^X '$tree/scripts/runtime_engine_part.pl' @args 2>&1};
	return ( $? >> 8, $out );
}

my $out_zip = "$tree/releases/jawnrt-aarch64-engine-0.1.7000.zip";
my ( $code, $out ) = run_script( '--so-dir', "$tmp/libs", '--app-repo', $app );
is( $code, 0, 'the engine part builds' ) or diag($out);
ok( -f $out_zip, 'and writes the part archive' );
ok( -f "$out_zip.json", 'and its sidecar manifest' );

my $zip = Archive::Zip->new;
is( $zip->read($out_zip), AZ_OK, 'the engine part is a valid zip' );
my @names = sort $zip->memberNames;
is_deeply( \@names, [ 'lib/libjawn_audio.so', 'lib/libjawn_ui.so' ],
	'and carries the two engine libs under lib/' );

my $side = JSON::PP->new->decode(
	do { open( my $fh, '<', "$out_zip.json" ) or die $!; local $/; <$fh> } );
is( $side->{part}, 'engine', 'the sidecar names the engine part' );
is( $side->{min_core}, '0.0.0', 'and does not require a matching core version' );
is_deeply( $side->{provides},
	[ 'usr/lib/libjawn_audio.so', 'usr/lib/libjawn_ui.so' ],
	'with the prefix-relative provides list' );

for my $pin_path ( "$app/app/src/main/assets/jawnrt.json", "$tree/releases/jawnrt.json" ) {
	ok( -f $pin_path, "manifest written: $pin_path" );
	my $pin = JSON::PP->new->decode(
		do { open( my $fh, '<', $pin_path ) or die $!; local $/; <$fh> } );
	my $engine = $pin->{parts}{aarch64}{engine} || {};
	is( $engine->{file}, 'jawnrt-aarch64-engine-0.1.7000.zip', 'the engine pin names the archive' );
	is( $engine->{sha256}, sha256_hex( do {
		open( my $fh, '<', $out_zip ) or die $!; binmode $fh; local $/; <$fh>;
	} ), 'with its sha256' );
	is_deeply( $pin->{parts}{aarch64}{video}{provides},
		[ 'usr/lib/libavcodec.so' ], 'and leaves the other parts alone' );
	is( $pin->{abi}{aarch64}{version}, '0.1.5382', 'and the core pin alone' );
}

# A missing library is a clear failure, and writes no pin.
unlink "$tmp/libs/libjawn_ui.so" or die "unlink: $!";
( $code, $out ) = run_script( '--so-dir', "$tmp/libs", '--app-repo', $app,
	'--out', "$tmp/missing.zip" );
isnt( $code, 0, 'a missing engine lib fails' );
like( $out, qr/libjawn_ui\.so is missing/, 'and names the missing library' );
ok( !-e "$tmp/missing.zip", 'and writes no archive' );

# --runtime-only publishes the runtime manifest and parts with no APK at all.
my $publish = "$root/scripts/app_publish.pl";
{
	my $dir = "$tmp/publish-releases";
	make_path($dir);
	copy( $out_zip, "$dir/jawnrt-aarch64-engine-0.1.7000.zip" ) or die $!;
	my $pin = JSON::PP->new->decode(
		do { open( my $fh, '<', "$app/app/src/main/assets/jawnrt.json" ) or die $!; local $/; <$fh> } );
	# A stand-in core archive so the normal pin preflight passes.
	open( my $cf, '>', "$dir/jawnrt-aarch64-0.1.5382.zip" ) or die $!;
	print {$cf} "core fixture\n";
	close $cf;
	$pin->{abi}{aarch64}{sha256} = sha256_hex("core fixture\n");
	$pin->{abi}{aarch64}{size} = length("core fixture\n");
	$pin->{parts}{aarch64}{video}{sha256} = 'b' x 64;
	open( my $pf, '>', "$app/app/src/main/assets/jawnrt.json" ) or die $!;
	print {$pf} JSON::PP->new->canonical->pretty->encode($pin);
	close $pf;
	my $gh_bin = "$tmp/gh-bin";
	make_path($gh_bin);
	open( my $gh, '>', "$gh_bin/gh" ) or die $!;
	print {$gh} "#!/bin/sh\nexit 0\n";
	close $gh;
	chmod 0755, "$gh_bin/gh";
	local $ENV{'PATH'} = "$gh_bin:$ENV{'PATH'}";
	my $o = qx{$^X '$publish' --dir '$dir' --app-repo '$app' --runtime-only 2>&1};
	is( $? >> 8, 0, '--runtime-only publishes with no APK staged' ) or diag($o);
	like( $o, qr/jawnrt-aarch64-engine-0\.1\.7000\.zip/, 'and names the engine part' );
}

done_testing();
