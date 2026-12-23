# tests-for: scripts/mobile_build.pl scripts/systemd/jawnos-mobile-build.service scripts/systemd/jawnos-mobile-build.timer scripts/runtime_engine_part.pl
# covers:    the automatic mobile builder: engine changes publish the runtime
#            engine part without an APK, app repo changes build/publish the APK,
#            and the systemd timer runs the builder from origin/working.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = "$FindBin::Bin/..";
sub slurp {
	my ($path) = @_;
	open( my $fh, '<', $path ) or die "$path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text // '';
}

my $script = slurp("$root/scripts/mobile_build.pl");
like( $script, qr/runtime_engine_part\.pl/, 'the builder packs the engine runtime part' );
like( $script, qr/app_publish\.pl["']?, '--runtime-only'/, 'and publishes it with no APK' );
like( $script, qr/app_build\.pl["']?, '--no-index'/, 'it builds the APK when the app repo moved' );
like( $script, qr/git.*push.*fork.*jawnos/s, 'pushing the app version bump' );
like( $script, qr/origin\/working/, 'the source is origin/working' );
like( $script, qr/engine_hash/, 'engine inputs are hashed to decide on a rebuild' );
like( $script, qr/state\.json/, 'state records the last built engine and app commits' );

my $svc = slurp("$root/scripts/systemd/jawnos-mobile-build.service");
like( $svc, qr/runtime_engine_part|mobile_build\.pl/, 'the service runs the builder' );
like( $svc, qr/Android_SDK_ROOT|ANDROID_SDK_ROOT/, 'with the Android SDK environment' );
like( $svc, qr/gh|\.local\/bin/, 'and the gh toolchain on PATH' );
my $timer = slurp("$root/scripts/systemd/jawnos-mobile-build.timer");
like( $timer, qr/OnUnitActiveSec=5min/, 'the timer runs every five minutes' );
like( $timer, qr/Persistent=true/, 'and catches up after a boot' );

my $out = `$^X '$root/scripts/mobile_build.pl' --help 2>&1`;
is( $? >> 8, 0, 'mobile_build.pl --help exits 0' );
like( $out, qr/--force-engine/, 'and names the engine force switch' );
like( $out, qr/--force-app/, 'and the app force switch' );

# runtime_engine_part --build accepts build_engine's arm64-v8a staging folder.
my $part = slurp("$root/scripts/runtime_engine_part.pl");
like( $part, qr/arm64-v8a\/libjawn_audio\.so/, 'the engine part builder finds the arm64-v8a output' );

done_testing();
