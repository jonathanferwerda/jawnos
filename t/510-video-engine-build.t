# tests-for: scripts/build_video.pl
# covers:    docs/video-engine.md §8 Phase 1: the video engine is optional, so its build
#            script must stage a `jawn-video` binary with `serve`, add `gst` only when
#            the GStreamer development headers are present, and answer `--check` and
#            `--if-stale` without a real toolchain or a real Rust build.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/build_video.pl";

# Run a command, capturing both streams. The third handle must be a real glob
# (an undef lexical reads as false, which makes open3 merge stderr and never
# create it), and both pipes are drained together so a chatty child cannot fill
# one and block.
sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3( my $in, my $out, $err, @cmd );
	close $in;
	my $select = IO::Select->new( $out, $err );
	my $stdout = '';
	my $stderr = '';
	while ( $select->count ) {
		my @ready = $select->can_read(60);
		last unless @ready;
		for my $handle (@ready) {
			my $read = sysread( $handle, my $chunk, 65536 );
			if ( !defined $read || $read == 0 ) { $select->remove($handle); next }
			if ( fileno($handle) == fileno($out) ) { $stdout .= $chunk }
			else { $stderr .= $chunk }
		}
	}
	close $out;
	close $err;
	waitpid( $pid, 0 );
	return ( $? >> 8, $stdout, $stderr );
}

sub run_in {
	my ( $dir, @args ) = @_;
	return capture( $^X, "$dir/scripts/build_video.pl", @args );
}

# The script resolves the repository from its own path, so a tempdir copy is a
# complete fixture. It only needs the paths its --if-stale scan and manifest
# check touch; a fake cargo supplies the rest.
sub fixture {
	my $dir = tempdir( CLEANUP => 1 );
	make_path( "$dir/scripts", "$dir/engine/crates/jawn-video/src", "$dir/engine/crates/jawn-video-core/src", "$dir/perl/video" );
	copy( $script, "$dir/scripts/build_video.pl" ) or die "copy: $!";
	for my $path ( "$dir/engine/Cargo.toml", "$dir/engine/Cargo.lock" ) {
		open( my $fh, '>', $path ) or die "$path: $!";
		close $fh;
	}
	open( my $vfh, '>', "$dir/VERSION" ) or die "$dir/VERSION: $!";
	print {$vfh} "0.1.7777\n";
	close $vfh;
	open( my $src, '>', "$dir/engine/crates/jawn-video/src/lib.rs" ) or die $!;
	print {$src} "// fixture\n";
	close $src;
	open( my $core, '>', "$dir/engine/crates/jawn-video-core/src/lib.rs" ) or die $!;
	print {$core} "// core fixture\n";
	close $core;
	return $dir;
}

# A cargo stand-in: records --features and drops a runnable binary where cargo
# would, so the test never pays for a Rust build.
sub fake_cargo {
	my ($dir) = @_;
	my $path = "$dir/fake-cargo";
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} <<'SH';
#!/bin/sh
if [ "$1" = "--version" ]; then
	echo "cargo 0.0.0 (fake)"
	exit 0
fi
if [ "$1" = "build" ]; then
	profile=debug
	features=""
	prev=""
	for arg in "$@"; do
		[ "$arg" = "--release" ] && profile=release
		if [ "$prev" = "--features" ]; then features="$arg"; fi
		prev="$arg"
	done
	if [ -z "$CARGO_TARGET_DIR" ]; then
		echo "fake cargo: CARGO_TARGET_DIR is unset" >&2
		exit 1
	fi
	printf '%s\n' "$features" > "$CARGO_TARGET_DIR/features.txt" || exit 1
	mkdir -p "$CARGO_TARGET_DIR/$profile" || exit 1
	bin="$CARGO_TARGET_DIR/$profile/jawn-video"
	printf '#!/bin/sh\necho "fake-video-%s"\n' "$profile" > "$bin" || exit 1
	chmod 0755 "$bin" || exit 1
	exit 0
fi
echo "fake cargo: unsupported: $*" >&2
exit 1
SH
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $path;
}

# A pkg-config stand-in under the fixture root. The caller prepends the
# directory to PATH; FAKE_GST=1 makes the GStreamer probe fail.
sub fake_pkg_config {
	my ($dir) = @_;
	my $path = "$dir/pkg-config";
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} "#!/bin/sh\nexit \"\${FAKE_GST:-0}\"\n";
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $dir;
}

sub features_of {
	my ($ware) = @_;
	open( my $fh, '<', "$ware/features.txt" ) or die "$ware/features.txt: $!";
	my $text = <$fh>;
	close $fh;
	chomp $text;
	return $text;
}

# --- --check, both ways -------------------------------------------------------
{
	my $dir = fixture();
	my ( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 1, '--check says the video engine is missing when it is not staged' );
	like( $out, qr/^missing: .*perl\/video\/jawn-video/m, 'and names the path it expects' );
	ok( !-e "$dir/perl/video/jawn-video", '--check builds nothing' );

	open( my $stage, '>', "$dir/perl/video/jawn-video" ) or die $!;
	print {$stage} "#!/bin/sh\nexit 0\n";
	close $stage;
	chmod( 0755, "$dir/perl/video/jawn-video" );

	( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 0, '--check accepts a staged binary' );
	like( $out, qr/^built: /m, 'and reports it as built' );
}

# --- no toolchain is an ordinary skip ----------------------------------------
{
	my $dir = fixture();
	local $ENV{'CARGO'} = File::Spec->catfile( $dir, 'no-such-cargo' );
	my ( $status, $out, $err ) = run_in($dir);
	is( $status, 0, 'a build with no toolchain is a skip, not a failure' );
	like( $out . $err, qr/no Rust toolchain/, 'and says the engine is optional' );
	ok( !-e "$dir/perl/video/jawn-video", 'and stages nothing' );
}

# --- gst is added only when pkg-config finds the headers ----------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	fake_pkg_config($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;
	local $ENV{'PATH'}             = "$dir:$ENV{'PATH'}";
	local $ENV{'FAKE_GST'}         = 0;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--debug' );
	is( $status, 0, '--debug builds with the GStreamer headers present' )
		or diag( $stdout . $stderr );
	ok( -x "$dir/perl/video/jawn-video", 'and stages a binary' );
	like( $stdout, qr/^staged: /m, 'and says staged: with the path' );

	my $sidecar = "$dir/perl/video/jawn-video.update";
	ok( -f $sidecar, 'and stages the update manifest sidecar' );
	my $manifest = do {
		open( my $mh, '<', $sidecar ) or die "$sidecar: $!";
		local $/;
		<$mh>;
	};
	my $staged_bytes = do {
		open( my $bh, '<:raw', "$dir/perl/video/jawn-video" ) or die $!;
		local $/;
		<$bh>;
	};
	my $digest = sha256_hex($staged_bytes);
	my $size   = length $staged_bytes;
	like( $manifest,
		qr/^version=0\.1\.7777 channel=working sha256=\Q$digest\E artifact=jawn-video size=$size$/m,
		'the sidecar names the version, channel, digest, artifact and size' );
	like( $stdout, qr/^update-manifest: .*jawn-video\.update/m,
		'and reports the manifest it staged' );

	my $features = features_of($ware);
	like( $features, qr/(?:^|,)serve(?:,|$)/, 'serve is always built' );
	like( $features, qr/(?:^|,)gst(?:,|$)/, 'gst is added when pkg-config finds it' );

	my ( $ran, $text ) = capture("$dir/perl/video/jawn-video");
	is( $ran, 0, 'the staged binary runs' );
	like( $text, qr/fake-video-debug/, 'and came from the debug profile' );
}

# --- missing headers: still build, through ffmpeg, and dedupe --features ------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	fake_pkg_config($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;
	local $ENV{'PATH'}             = "$dir:$ENV{'PATH'}";
	local $ENV{'FAKE_GST'}         = 1;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--features', 'serve' );
	is( $status, 0, 'a missing GStreamer development package still builds' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/ffmpeg/, 'and says the ffmpeg path still works' );

	my $features = features_of($ware);
	unlike( $features, qr/(?:^|,)gst(?:,|$)/, 'gst is omitted when the probe fails' );
	my @parts = split /,/, $features;
	is( scalar( grep { $_ eq 'serve' } @parts ), 1,
		'a repeated serve is deduplicated' );
}

# --- --if-stale builds only when the crate moved -----------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	fake_pkg_config($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	my $out   = "$dir/perl/video/jawn-video";
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;
	local $ENV{'PATH'}             = "$dir:$ENV{'PATH'}";
	local $ENV{'FAKE_GST'}         = 0;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds when nothing is staged' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^staged: /m, 'and says staged: with the path' );
	ok( -x $out, 'and stages a binary' );
	my $first = ( stat $out )[1];

	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale accepts the binary it just staged' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^fresh: /m, 'and says fresh: rather than building again' );
	is( ( stat $out )[1], $first, 'and leaves the same binary in place' );

	my $future = time + 30;
	utime( $future, $future, "$dir/engine/crates/jawn-video-core/src/lib.rs" )
		or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds after a core crate source changes' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^staged: /m, 'and reports the new build after a core change' );
	isnt( ( stat $out )[1], $first, 'and stages a new binary for a core change' );
	my $second = ( stat $out )[1];
	utime( $future + 60, $future + 60, "$dir/engine/crates/jawn-video/src/lib.rs" )
		or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds after a crate source changes' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^staged: /m, 'and reports the new build' );
	isnt( ( stat $out )[1], $second, 'and stages a new binary' );
}

# --- vision is opt-in and stages its LiteRT library -------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	fake_pkg_config($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	my $libs  = tempdir( CLEANUP => 1 );
	open( my $lib, '>', "$libs/libLiteRtRuntimeCApi.so" ) or die $!;
	print {$lib} "not a real library\n";
	close $lib;
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;
	local $ENV{'PATH'}             = "$dir:$ENV{'PATH'}";
	local $ENV{'FAKE_GST'}         = 0;
	local $ENV{'LITERT_LIB_DIR'}   = $libs;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--features', 'vision' );
	is( $status, 0, 'vision builds with LITERT_LIB_DIR present' )
		or diag( $stdout . $stderr );
	my $features = features_of($ware);
	like( $features, qr/(?:^|,)vision(?:,|$)/, 'the vision feature reaches cargo' );
	ok( -f "$dir/perl/video/libLiteRtRuntimeCApi.so",
		'and the LiteRT runtime library is staged beside the binary' );
	like( $stdout, qr/LiteRT shared libraries/, 'and says it staged them' );

	local $ENV{'LITERT_LIB_DIR'} = "$dir/no-such-litert";
	( $status, $stdout, $stderr ) = run_in( $dir, '--features', 'vision' );
	isnt( $status, 0, 'a vision build with a missing LITERT_LIB_DIR fails' );
	like( $stdout . $stderr, qr/LITERT_LIB_DIR/, 'and names the variable to set' );

	my $empty = tempdir( CLEANUP => 1 );
	local $ENV{'LITERT_LIB_DIR'} = $empty;
	( $status, $stdout, $stderr ) = run_in( $dir, '--features', 'vision' );
	isnt( $status, 0, 'a vision build with no LiteRT runtime library fails' );
	like( $stdout . $stderr, qr/libLiteRtRuntimeCApi\.so/,
		'and names the library it needs' );

	delete $ENV{'LITERT_LIB_DIR'};
	( $status, $stdout, $stderr ) = run_in( $dir );
	is( $status, 0, 'a plain rebuild keeps vision when the runtime is staged' )
		or diag( $stdout . $stderr );
	like( features_of($ware), qr/(?:^|,)vision(?:,|$)/,
		'and links the staged runtime again' );
}

done_testing();
