# tests-for: scripts/build_engine.pl engine/
# covers:    P1 (docs/studio-audio-roadmap.md): the engine is optional, so its build script must say
#            "missing" rather than fail, must name a missing toolchain instead of a shell error, and
#            must stage a binary that runs the null device and passes the crate's own tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Errno qw(ETXTBSY);
use Fcntl qw(O_WRONLY);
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
my $script = "$root/scripts/build_engine.pl";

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

# Run a copy of the script under its own root: the script resolves the
# repository from its own path, so a tempdir copy can be asked both ways
# without ever staging into the checkout.
sub run_in {
	my ( $dir, @args ) = @_;
	return capture( $^X, "$dir/scripts/build_engine.pl", @args );
}

sub fixture {
	my $dir = tempdir( CLEANUP => 1 );
	make_path( "$dir/scripts", "$dir/engine/tests", "$dir/perl/audio" );
	copy( $script, "$dir/scripts/build_engine.pl" ) or die "copy: $!";
	copy( "$root/engine/tests/sherpa_abi_probe.c", "$dir/engine/tests/sherpa_abi_probe.c" )
		or die "copy probe: $!";
	open( my $man, '>', "$dir/engine/Cargo.toml" ) or die "$dir/engine/Cargo.toml: $!";
	print {$man} "[package]\nname = \"fixture\"\nversion = \"0.0.0\"\nedition = \"2021\"\n";
	close $man;
	open( my $vfh, '>', "$dir/VERSION" ) or die "$dir/VERSION: $!";
	print {$vfh} "0.1.7777\n";
	close $vfh;
	return $dir;
}

# The ABI facts engine/tests/sherpa_abi_probe.c prints for v2.0.3 on a 64-bit
# host. The probe is the authority; this copy lets a fake compiler answer
# without a real header or a real C compiler.
my %ABI_EXPECTED = (
	'feature_config.size'                          => 8,
	'feature_config.sample_rate'                   => 0,
	'feature_config.feature_dim'                   => 4,
	'transducer.size'                              => 24,
	'transducer.encoder'                           => 0,
	'transducer.decoder'                           => 8,
	'transducer.joiner'                            => 16,
	'model_config.size'                            => 136,
	'model_config.transducer'                      => 0,
	'model_config.tokens'                          => 48,
	'model_config.num_threads'                     => 56,
	'model_config.provider'                        => 64,
	'recognizer_config.size'                       => 272,
	'recognizer_config.feat_config'                => 0,
	'recognizer_config.model_config'               => 8,
	'recognizer_config.decoding_method'            => 144,
	'recognizer_config.max_active_paths'           => 152,
	'recognizer_config.enable_endpoint'            => 156,
	'recognizer_config.rule1_min_trailing_silence' => 160,
	'recognizer_config.rule2_min_trailing_silence' => 164,
	'recognizer_config.rule3_min_utterance_length' => 168,
	'recognizer_config.hotwords_score'             => 184,
);

# A compiler stand-in: it never reads the header. It writes a shell script at
# the `-o` path that prints `key<TAB>value` lines, so the gate's comparison can
# be exercised with no real C compiler and no real asset.
sub fake_cc {
	my ( $dir, $values ) = @_;
	my %facts = ( %ABI_EXPECTED, %{ $values || {} } );
	my $data = "$dir/abi-output.txt";
	open( my $out, '>', $data ) or die "$data: $!";
	print {$out} map { "$_\t$facts{$_}\n" } sort keys %facts;
	close $out;

	my $path = "$dir/fake-cc";
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} <<"SH";
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
	if [ "\$1" = "-o" ]; then
		shift
		out="\$1"
	fi
	shift
done
[ -n "\$out" ] || exit 2
printf '#!/bin/sh\ncat "%s"\n' "$data" > "\$out" || exit 1
chmod 0755 "\$out" || exit 1
exit 0
SH
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $path;
}

# A cargo stand-in: it never compiles anything. `--version` answers, and
# `build` drops a runnable shell script where cargo would put the binary, so a
# test can exercise staging without paying for a real Rust build.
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
if [ "$1" = "test" ]; then
	exit 0
fi
if [ "$1" = "build" ]; then
	profile=debug
	target=""
	bin_name=""
	prev=""
	for arg in "$@"; do
		[ "$arg" = "--release" ] && profile=release
		case "$prev" in
		--target) target="$arg" ;;
		--bin) bin_name="$arg" ;;
		esac
		prev="$arg"
	done
	case " $* " in
	*sherpa*)
		if [ -n "$FAKE_CARGO_REJECT_SHERPA" ]; then
			echo "fake cargo: refusing --features sherpa" >&2
			exit 1
		fi
		;;
	esac
	if [ -z "$CARGO_TARGET_DIR" ]; then
		echo "fake cargo: CARGO_TARGET_DIR is unset" >&2
		exit 1
	fi
	if [ -n "$target" ]; then
		out="$CARGO_TARGET_DIR/$target/$profile"
		mkdir -p "$out" || exit 1
		case " $* " in
		*" --bin "*) printf '#!/bin/sh\necho "fake-guest-%s"\n' "$profile" > "$out/$bin_name" ;;
		*" -p jawn-ui "*) printf '#!/bin/sh\nexit 0\n' > "$out/libjawn_ui.so" ;;
		*" -p jawn-vpn-android "*) printf '#!/bin/sh\nexit 0\n' > "$out/libjawn_vpn_android.so" ;;
		*" -p jawn-web-android "*) printf '#!/bin/sh\nexit 0\n' > "$out/libjawn_web_android.so" ;;
		*) printf '#!/bin/sh\nexit 0\n' > "$out/libjawn_audio.so" ;;
		esac
		chmod 0755 "$out"/* 2>/dev/null
		exit 0
	fi
	mkdir -p "$CARGO_TARGET_DIR/$profile" || exit 1
	bin="$CARGO_TARGET_DIR/$profile/jawn-audio"
	printf '#!/bin/sh\necho "fake-engine-%s"\n' "$profile" > "$bin" || exit 1
	chmod 0755 "$bin" || exit 1
	case " $* " in
	*sherpa*)
		asr="$CARGO_TARGET_DIR/$profile/jawn-asr"
		printf '#!/bin/sh\necho "fake-asr-%s"\n' "$profile" > "$asr" || exit 1
		chmod 0755 "$asr" || exit 1
		speaker="$CARGO_TARGET_DIR/$profile/jawn-speaker"
		printf '#!/bin/sh\necho "fake-speaker-%s"\n' "$profile" > "$speaker" || exit 1
		chmod 0755 "$speaker" || exit 1
		;;
	esac
	exit 0
fi
echo "fake cargo: unsupported: $*" >&2
exit 1
SH
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $path;
}

# --- --check, both ways ------------------------------------------------------
{
	my $dir = fixture();
	my ( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 1, '--check says the engine is missing when it is not staged' );
	like( $out, qr/^missing: .*jawn-audio/m, 'and names the path it expects' );
	ok( !-e "$dir/perl/audio/jawn-audio", '--check builds nothing' );

	open( my $stage, '>', "$dir/perl/audio/jawn-audio" ) or die $!;
	print {$stage} "#!/bin/sh\nexit 0\n";
	close $stage;
	chmod( 0755, "$dir/perl/audio/jawn-audio" );

	( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 0, '--check accepts a staged binary' );
	like( $out, qr/^built: /m, 'and reports it as built' );
}

# --- no toolchain is an ordinary answer, not a shell error -------------------
{
	my $dir  = fixture();
	my $gone = File::Spec->catfile( $dir, 'no-such-cargo' );
	my ( $status, $out, $err );
	{
		local $ENV{'CARGO'} = $gone;
		( $status, $out, $err ) = run_in($dir);
	}
	isnt( $status, 0, 'a build with no toolchain fails' );
	like( $out . $err, qr/no cargo/, 'and says the engine is optional' );
	ok( !-e "$dir/perl/audio/jawn-audio", 'and stages nothing' );
}

# --- --debug stages the unoptimised profile ---------------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--debug' );
	is( $status, 0, '--debug builds' ) or diag( $stdout . $stderr );
	ok( -x "$dir/perl/audio/jawn-audio", 'and stages a binary' );
	like( $stdout, qr/^built: /m, 'and says built: with the path' );

	my $sidecar = "$dir/perl/audio/jawn-audio.update";
	ok( -f $sidecar, 'and stages the update manifest sidecar' );
	my $manifest = do {
		open( my $mh, '<', $sidecar ) or die "$sidecar: $!";
		local $/;
		<$mh>;
	};
	my $staged_bytes = do {
		open( my $bh, '<:raw', "$dir/perl/audio/jawn-audio" ) or die $!;
		local $/;
		<$bh>;
	};
	my $digest = sha256_hex($staged_bytes);
	my $size   = length $staged_bytes;
	like( $manifest,
		qr/^version=0\.1\.7777 channel=working sha256=\Q$digest\E artifact=jawn-audio size=$size$/m,
		'the sidecar names the version, channel, digest, artifact and size' );
	like( $stdout, qr/^update-manifest: .*jawn-audio\.update/m,
		'and reports the manifest it staged' );

	my ( $ran, $text ) = capture("$dir/perl/audio/jawn-audio");
	is( $ran, 0, 'the staged binary runs' );
	like( $text, qr/fake-engine-debug/, 'and came from the debug profile' );
}

# --- staging over a running engine ------------------------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	my $out   = "$dir/perl/audio/jawn-audio";

	# A real executable, not a shell script: exec'ing a script does not hold
	# the image's write lock, and ETXTBSY (the bug that hit `table`) needs an
	# executing image. sleep is tiny and everywhere; perl is the fallback.
	my $live = -x '/bin/sleep'   ? '/bin/sleep'
	         : -x '/usr/bin/sleep' ? '/usr/bin/sleep'
	         :                       $^X;
	copy( $live, $out ) or die "copy $live: $!";
	chmod( 0755, $out ) or die "chmod $out: $!";
	my $before = ( stat $out )[1];

	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ( !$pid ) {
		my @args = $live eq $^X ? ( '-e', 'select undef, undef, undef, 5' ) : ('5');
		exec { $out } $out, @args;
		exit 127;
	}

	# The image is executing exactly when open-for-write returns ETXTBSY, which
	# is the condition the old copy() died on.
	my $locked = 0;
	for ( 1 .. 200 ) {
		if ( sysopen( my $fh, $out, O_WRONLY ) ) {
			close $fh;
			select( undef, undef, undef, 0.01 );
			next;
		}
		$locked = $! == ETXTBSY ? 1 : 0;
		last;
	}

	SKIP: {
		skip 'could not get the destination executing here', 7 unless $locked;

		local $ENV{'CARGO'}            = $cargo;
		local $ENV{'CARGO_TARGET_DIR'} = $ware;
		my ( $status, $stdout, $stderr ) = run_in($dir);
		is( $status, 0, 'staging over a running engine succeeds' )
			or diag( $stdout . $stderr );
		like( $stdout, qr/^built: .*jawn-audio/m, 'and still prints built: with the path' );

		my @staged = stat $out;
		is( $staged[2] & 07777, 0755, 'the staged binary keeps mode 0755' );
		isnt( $staged[1], $before, 'and is a new inode, not an in-place rewrite' );
		ok( -x $out, 'and is executable' );

		my ( $ran, $text ) = capture($out);
		is( $ran, 0, 'and runs' );
		like( $text, qr/fake-engine-release/, 'as the newly staged release build' );
	}

	kill 'TERM', $pid;
	waitpid( $pid, 0 );

	# The temp is consumed by the rename, never left beside the binary.
	opendir( my $dh, "$dir/perl/audio" ) or die "$dir/perl/audio: $!";
	my @left = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
	closedir $dh;
	is_deeply( \@left, ['jawn-audio', 'jawn-audio.update'], 'and leaves no temp file behind' );
}

# --- --if-stale builds only when engine/ moved ------------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	my $out   = "$dir/perl/audio/jawn-audio";
	make_path("$dir/engine/src");
	open( my $src, '>', "$dir/engine/src/lib.rs" ) or die $!;
	print {$src} "pub fn fixture() {}\n";
	close $src;

	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds when nothing is staged' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and says built: with the path' );
	ok( -x $out, 'and stages a binary' );
	my $first = ( stat $out )[1];

	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale accepts the binary it just staged' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^fresh: /m, 'and says fresh: rather than building again' );
	is( ( stat $out )[1], $first, 'and leaves the same binary in place' );

	my $future = time + 30;
	utime( $future, $future, "$dir/engine/src/lib.rs" ) or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds after an engine source changes' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the new build' );
	isnt( ( stat $out )[1], $first, 'and stages a new binary' );

	# The binary links the path crates, so a pull touching only one of them
	# must not read as fresh either. Reset every known source to the past,
	# establish a fresh baseline with both crates present, then touch each
	# crate in turn.
	utime( time - 100, time - 100, "$dir/engine/src/lib.rs" ) or die "utime: $!";
	make_path( "$dir/engine/crates/jawn-synth/src", "$dir/engine/crates/jawn-drums/src",
		"$dir/engine/crates/jawn-audio-core/src", "$dir/engine/crates/jawn-audio-dsp/src" );
	for my $crate ( qw(jawn-synth jawn-drums jawn-audio-core jawn-audio-dsp) ) {
		open( my $cfh, '>', "$dir/engine/crates/$crate/src/lib.rs" ) or die $!;
		print {$cfh} "pub fn fixture() {}\n";
		close $cfh;
		utime( time - 100, time - 100, "$dir/engine/crates/$crate/src/lib.rs" )
			or die "utime crate: $!";
	}
	$first = ( stat $out )[1];
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale accepts the binary with both path crates old' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^fresh: /m, 'and says fresh: with an untouched synth crate' );
	is( ( stat $out )[1], $first, 'and leaves the same binary in place' );

	utime( $future, $future, "$dir/engine/crates/jawn-synth/src/lib.rs" )
		or die "utime synth: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds after a jawn-synth source changes' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the synth-triggered build' );
	isnt( ( stat $out )[1], $first, 'and stages a new binary for the synth change' );

	utime( time - 100, time - 100, "$dir/engine/crates/jawn-synth/src/lib.rs" )
		or die "utime synth reset: $!";
	$first = ( stat $out )[1];
	utime( $future, $future, "$dir/engine/crates/jawn-drums/src/lib.rs" )
		or die "utime drums: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds after a jawn-drums source changes' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the drums-triggered build' );
	isnt( ( stat $out )[1], $first, 'and stages a new binary for the drums change' );

	utime( time - 100, time - 100, "$dir/engine/crates/jawn-drums/src/lib.rs" )
		or die "utime drums reset: $!";
	$first = ( stat $out )[1];
	utime( $future, $future, "$dir/engine/crates/jawn-audio-core/src/lib.rs" )
		or die "utime audio-core: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds after a jawn-audio-core source changes' )
		or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the audio-core-triggered build' );
	isnt( ( stat $out )[1], $first, 'and stages a new binary for the audio-core change' );
}

# --- a staged sherpa runtime keeps the recogniser and speaker rebuilt ------
# A machine that once staged the sherpa libraries beside the engine should not
# keep a stale jawn-asr or jawn-speaker after an engine change; the default and
# --if-stale builds adopt the staged runtime the way build_video.pl adopts a
# staged LiteRT. An explicit --features list stays exact.
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	make_path("$dir/engine/src");
	open( my $src, '>', "$dir/engine/src/lib.rs" ) or die $!;
	print {$src} "pub fn fixture() {}\n";
	close $src;
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$dir/perl/audio/$name" ) or die "$dir/perl/audio/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;
	local $ENV{'SHERPA_ONNX_LIB_DIR'} = '';

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, 'a default --if-stale build adopts a staged sherpa runtime' )
		or diag( $stdout . $stderr );
	ok( -x "$dir/perl/audio/jawn-asr", 'and stages the recogniser' );
	ok( -x "$dir/perl/audio/jawn-speaker", 'and the speaker embedder' );
	like( $stdout, qr/^built: .*jawn-asr/m, 'and says where the recogniser landed' );

	my $first = ( stat "$dir/perl/audio/jawn-asr" )[1];
	my $future = time + 30;
	utime( $future, $future, "$dir/engine/src/lib.rs" ) or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale rebuilds the recogniser after an engine change' )
		or diag( $stdout . $stderr );
	isnt( ( stat "$dir/perl/audio/jawn-asr" )[1], $first,
		'and stages a new recogniser, not the previous one' );

	# An explicit feature list stays exact: no sherpa is added behind the ask.
	my $explicit = fixture();
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$explicit/perl/audio/$name" ) or die $!;
		print {$fh} "fixture";
		close $fh;
	}
	( $status, $stdout, $stderr ) = run_in( $explicit, '--features', 'alsa' );
	is( $status, 0, 'an explicit --features list still builds' ) or diag( $stdout . $stderr );
	ok( !-e "$explicit/perl/audio/jawn-asr",
		'and does not adopt staged sherpa behind the explicit list' );
}

# --- a requested sherpa is staged with its libraries, or fails loudly -------
# The default build never sees this code. A sherpa request is the one place
# the script must not fall back: build.rs links `sherpa-onnx-c-api` and
# `onnxruntime`, and a link failure is a loud failure, not a smaller engine
# (docs/engine-asr.md).
{
	my $dir  = fixture();
	my $libs = "$dir/sherpa-lib";
	make_path($libs);
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$libs/$name" ) or die "$libs/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	{
		local $ENV{'SHERPA_ONNX_LIB_DIR'} = '';
		my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
		isnt( $status, 0, 'a sherpa build without SHERPA_ONNX_LIB_DIR fails' );
		like( $out . $err, qr/needs SHERPA_ONNX_LIB_DIR/,
			'and names the variable instead of building a smaller engine' );
		ok( !-e "$dir/perl/audio/jawn-asr", 'and stages no recogniser' );
		ok( !-e "$dir/perl/audio/jawn-speaker", 'and no speaker embedder' );
	}

	{
		local $ENV{'SHERPA_ONNX_LIB_DIR'} = $libs;
		my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
		is( $status, 0, 'a sherpa build with the libraries stages' )
			or diag( $out . $err );
		ok( -x "$dir/perl/audio/jawn-asr", 'the recogniser is staged executable' );
		ok( -x "$dir/perl/audio/jawn-speaker", 'the speaker embedder is staged executable' );
		ok( -f "$dir/perl/audio/libsherpa-onnx-c-api.so",
			'and its sibling libsherpa-onnx-c-api.so' );
		ok( -f "$dir/perl/audio/libonnxruntime.so",
			'and libonnxruntime.so beside it' );
		like( $out, qr/^built: .*jawn-asr/m, 'and the script says where' );
	}
}

# --- the version gate: a different release is refused, the override allows it
# The staging script is the last place a wrong sherpa-onnx release can be
# caught before a recogniser that binds the wrong C ABI is staged. The asset's
# own version binary answers; JAWNOS_ALLOW_SHERPA_VERSION=1 is the deliberate
# override.
{
	my $dir  = fixture();
	my $libs = "$dir/sherpa-lib";
	make_path( $libs, "$dir/bin" );
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$libs/$name" ) or die "$libs/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	my $version_bin = "$dir/bin/sherpa-onnx-version";
	open( my $vfh, '>', $version_bin ) or die "$version_bin: $!";
	print {$vfh} "#!/bin/sh\necho \"sherpa-onnx version : 9.9.9\"\n"
		. "echo \"sherpa-onnx Git SHA1: fixture\"\n";
	close $vfh;
	chmod( 0755, $version_bin ) or die "chmod $version_bin: $!";

	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}               = $cargo;
	local $ENV{'CARGO_TARGET_DIR'}    = $ware;
	local $ENV{'SHERPA_ONNX_LIB_DIR'} = $libs;

	{
		local $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'} = '';
		my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
		isnt( $status, 0, 'a sherpa build of version 9.9.9 is refused' );
		like( $out . $err, qr/reports version 9\.9\.9/,
			'and names the version it found' );
		like( $out . $err, qr/JAWNOS_ALLOW_SHERPA_VERSION=1/,
			'and names the override' );
		ok( !-e "$dir/perl/audio/jawn-asr", 'and stages no recogniser' );
		ok( !-e "$dir/perl/audio/jawn-speaker", 'and no speaker embedder' );
	}

	{
		local $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'} = 1;
		my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
		is( $status, 0, 'JAWNOS_ALLOW_SHERPA_VERSION=1 allows 9.9.9' )
			or diag( $out . $err );
		ok( -x "$dir/perl/audio/jawn-asr", 'and stages the recogniser' );
		ok( -x "$dir/perl/audio/jawn-speaker", 'and the speaker embedder' );
	}
}

# --- the ABI gate: the probe's measured layout must match the pinned map ----
# A fake compiler writes a script at the `-o` path that prints the probe's
# lines, so the comparison runs with no real header, compiler or asset.
{
	my $dir  = fixture();
	my $libs = "$dir/sherpa-lib";
	make_path( $libs, "$dir/include" );
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$libs/$name" ) or die "$libs/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	my $cc    = fake_cc( $dir, {} );
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}                      = $cargo;
	local $ENV{'CARGO_TARGET_DIR'}           = $ware;
	local $ENV{'SHERPA_ONNX_LIB_DIR'}        = $libs;
	local $ENV{'CC'}                         = $cc;
	local $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'} = '';

	my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
	is( $status, 0, 'a probe that matches v2.0.3 passes' ) or diag( $out . $err );
	like( $out, qr/ABI matches v2\.0\.3/, 'and the script says the ABI was verified' );
	ok( -x "$dir/perl/audio/jawn-asr", 'and stages the recogniser' );
}

{
	my $dir  = fixture();
	my $libs = "$dir/sherpa-lib";
	make_path( $libs, "$dir/include" );
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$libs/$name" ) or die "$libs/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	my $cc    = fake_cc( $dir, { 'model_config.size' => 999 } );
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}                      = $cargo;
	local $ENV{'CARGO_TARGET_DIR'}           = $ware;
	local $ENV{'SHERPA_ONNX_LIB_DIR'}        = $libs;
	local $ENV{'CC'}                         = $cc;
	local $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'} = '';

	my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
	isnt( $status, 0, 'a probe that disagrees fails the build' );
	like( $out . $err, qr/model_config\.size is 999, expected 136/,
		'and names the key, the found value and the expected value' );
	ok( !-e "$dir/perl/audio/jawn-asr", 'and stages no recogniser' );
}

# --- no C compiler is a note, not a failed sherpa build ---------------------
# The engine is optional. A host with the libraries but no compiler cannot
# measure the ABI; it says so and stages the recogniser anyway.
{
	my $dir  = fixture();
	my $libs = "$dir/sherpa-lib";
	make_path( $libs, "$dir/include" );
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$libs/$name" ) or die "$libs/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	# A PATH with the two tools the fake cargo needs and no C compiler.
	my $tools = tempdir( CLEANUP => 1 );
	for my $tool (qw(mkdir chmod)) {
		my $src;
		for my $dir ( File::Spec->path ) {
			my $candidate = File::Spec->catfile( $dir, $tool );
			if ( -x $candidate ) { $src = $candidate; last }
		}
		symlink( $src, "$tools/$tool" ) or die "symlink $tool: $!" if $src;
	}

	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}                      = $cargo;
	local $ENV{'CARGO_TARGET_DIR'}           = $ware;
	local $ENV{'SHERPA_ONNX_LIB_DIR'}        = $libs;
	local $ENV{'PATH'}                       = $tools;
	local $ENV{'CC'}                         = '';
	local $ENV{'JAWNOS_ALLOW_SHERPA_VERSION'} = '';

	my ( $status, $out, $err ) = run_in( $dir, '--features', 'sherpa' );
	is( $status, 0, 'a build with no C compiler continues' ) or diag( $out . $err );
	like( $out, qr/no C compiler .* could not verify the sherpa-onnx ABI/s,
		'and says the ABI was not verified' );
	ok( -x "$dir/perl/audio/jawn-asr", 'and still stages the recogniser' );
}

# A build that keeps failing with sherpa must die; dropping sherpa and staging
# a working no-feature engine would be the silent downgrade this guards.
{
	my $dir  = fixture();
	my $libs = "$dir/sherpa-lib";
	make_path($libs);
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$libs/$name" ) or die "$libs/$name: $!";
		print {$fh} "fixture";
		close $fh;
	}

	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}                     = $cargo;
	local $ENV{'CARGO_TARGET_DIR'}          = $ware;
	local $ENV{'SHERPA_ONNX_LIB_DIR'}       = $libs;
	local $ENV{'FAKE_CARGO_REJECT_SHERPA'}  = 1;

	my ( $status, $out, $err ) =
		run_in( $dir, '--features', 'alsa,jack,sherpa' );
	isnt( $status, 0, 'a link failure with sherpa requested fails' );
	like( $out . $err, qr/cargo build failed/, 'and says the build failed' );
	like( $out, qr/--features sherpa\n/, 'after trying sherpa alone, not dropping it' );
	ok( !-e "$dir/perl/audio/jawn-audio", 'and stages no smaller engine' );
	ok( !-e "$dir/perl/audio/jawn-asr", 'and no recogniser' );
}

# --- a monitor that underruns queues the lead again ------------------------
# The listen loop writes one block per capture read, so a recovery leaves the
# ring empty and the lead the open queued is gone. Without it every later block
# underruns too: `table` sat in that state on 2026-11-24 - hundreds of hw_ptr
# resets a minute, heard as a 500 Hz buzz (one 96-frame block is 2 ms) - and no
# gain, cable or headphone change touched it.
{
	open( my $alsa_fh, '<', "$root/engine/src/alsa_device.rs" ) or die "alsa_device.rs: $!";
	local $/;
	my $alsa = <$alsa_fh>;
	close $alsa_fh;

	like( $alsa, qr/fn prime_and_start_with\(\s*playback: &Stream,\s*io: &alsa::pcm::IO<'_, i16>,\s*device: &str,/s,
		'the lead can be queued through the IO a monitor already holds' );
	like( $alsa, qr/Ok\(\(\)\) => \{\s*xruns \+= 1;[\s\S]{0,900}?underrun = true;[\s\S]{0,80}?break;/,
		'a playback recovery marks the monitor starved' );
	like( $alsa, qr/if underrun \{\s*prime_and_start_with\(&playback, &playback_io, device\)\?;/,
		'and the next pass queues the lead again before it reads a block' );
}

# --- a Windows machine stages nothing --------------------------------------
# The engine is not a Windows target: the house hears sound through the browser
# there (docs/platform-roadmap.md, P3). The script says so rather than failing
# inside cargo, and --check still answers honestly for a binary it cannot have.
{
	open( my $script_fh, '<', $script ) or die "$script: $!";
	local $/;
	my $text = <$script_fh>;
	close $script_fh;
	like( $text, qr/\$\^O\s+eq\s+'MSWin32'/, 'the build script names Windows' );
	like( $text, qr/skip: the audio engine is not built on Windows/,
		'and skips it in a sentence' );
	like( $text, qr/missing: the audio engine is not built on Windows/,
		'while --check still answers missing' );
}

# --- the recogniser pads a take, or its first words are lost ---------------
# The streaming front-end drops the opening of a take unless silence precedes
# it, and clips the last phoneme without a tail. The pure helpers and their
# unit tests live in asr_args.rs; this pins the binary to actually use them.
{
	open( my $asr_fh, '<', "$root/engine/src/bin/jawn_asr.rs" ) or die "jawn_asr.rs: $!";
	local $/;
	my $asr = <$asr_fh>;
	close $asr_fh;

	like( $asr, qr/asr_args::lead_silence\(/, 'the file and stdin paths prepend silence' );
	like( $asr, qr/asr_args::tail_silence\(/, 'and append it, so the last word is not clipped' );
}

# --- the video vision runtime is optional and linked by env ---------------
{
	my $cargo = `cat "$root/engine/crates/jawn-video/Cargo.toml"`;
	my $build_rs = `cat "$root/engine/crates/jawn-video/build.rs"`;
	my $tflite = `cat "$root/engine/crates/jawn-video/src/tflite.rs"`;
	like( $cargo, qr/^vision = \[\]/m, 'jawn-video has an opt-in vision feature' );
	like( $build_rs, qr/LITERT_LIB_DIR/, 'build.rs reads LITERT_LIB_DIR' );
	like( $build_rs, qr/LiteRtRuntimeCApi/, 'and links the LiteRT C runtime' );
	like( $tflite, qr/LiteRtCreateModelFromFile/, 'the binding loads a model file' );
	like( $tflite, qr/LiteRtSetCpuOptionsNumThread/, 'and sets the CPU thread count' );
	like( $tflite, qr/LiteRtCreateCompiledModel/, 'and compiles a CPU model' );
	like( $tflite, qr/LiteRtRunCompiledModel/, 'and invokes the compiled model' );
	like( $tflite, qr/LiteRtCreateTensorBufferFromHostMemory/, 'and wraps host tensor buffers' );
	my $hands = `cat "$root/engine/crates/jawn-video/src/vision_hands.rs"`;
	my $hands_model = `cat "$root/engine/crates/jawn-video/src/vision_hands_model.rs"`;
	like( $hands, qr/pub fn palm_anchors/, 'the hand math builds the palm detector anchors' );
	like( $hands, qr/pub fn decode_palm_detections/, 'decodes palm detections' );
	like( $hands, qr/pub fn palm_roi/, 'turns a palm detection into a hand ROI' );
	like( $hands, qr/pub fn decode_hand_landmarks/, 'projects the 21 hand landmarks' );
	like( $hands, qr/pub fn gesture_tensor_inputs/, 'normalizes the gesture embedder inputs' );
	like( $hands, qr/pub fn decode_gesture/, 'reads the classifier labels' );
	like( $hands_model, qr/hand_detector\.tflite/, 'the hand pipeline loads the palm detector' );
	like( $hands_model, qr/gesture_embedder\.tflite/, 'and the gesture embedder' );
	like( $hands_model, qr/canned_gesture_classifier\.tflite/, 'and the canned classifier' );
	my $face = `cat "$root/engine/crates/jawn-video/src/vision_face.rs"`;
	my $face_model = `cat "$root/engine/crates/jawn-video/src/vision_face_model.rs"`;
	like( $face, qr/pub fn face_anchors/, 'the face math builds the face detector anchors' );
	like( $face, qr/pub fn decode_face_detections/, 'decodes face detections' );
	like( $face, qr/pub fn face_roi/, 'turns a face detection into a rotated ROI' );
	like( $face, qr/pub fn decode_face_landmarks/, 'projects the 478 face landmarks' );
	like( $face, qr/pub fn gaze_features/, 'reads the eye-reading gaze features' );
	like( $face_model, qr/face_detector\.tflite/, 'the face pipeline loads the face detector' );
	like( $face_model, qr/face_landmarks_detector\.tflite/, 'and the face landmark model' );
}

# --- --android adopts sherpa only from an explicit Android aarch64 asset ----
# The default build borrows the host x86_64 runtime staged beside the desktop
# engine; the Android cross-build must not link those libraries, so it uses
# sherpa only when SHERPA_ONNX_LIB_DIR explicitly holds an asset.
{
	my $dir = fixture();
	for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
		open( my $fh, '>', "$dir/perl/audio/$name" )
			or die "$dir/perl/audio/$name: $!";
		print {$fh} "host-x86-fixture";
		close $fh;
	}
	my $ndk   = "$dir/fake-ndk";
	my $tools = "$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin";
	make_path($tools);
	for my $tool ( 'aarch64-linux-android26-clang', 'aarch64-linux-android26-clang++', 'llvm-ar' ) {
		open( my $fh, '>', "$tools/$tool" ) or die "$tools/$tool: $!";
		print {$fh} "#!/bin/sh\nexit 0\n";
		close $fh;
		chmod( 0755, "$tools/$tool" ) or die "chmod $tools/$tool: $!";
	}
	my $args_log = "$dir/cargo-args.log";
	my $cargo    = "$dir/fake-cargo";
	my $base     = fake_cargo($dir);
	my $real     = "$dir/fake-cargo.real";
	rename( $base, $real ) or die "rename $base: $!";
	# The wrapper must never exec itself: an earlier version expanded a wrong
	# path and spun `fake-cargo --version` forever as an orphan (three such
	# shells held ~70% CPU each for hours on 2026-12-27). Name the real script
	# literally and fail loudly if it is not there.
	open( my $wrap, '>', $cargo ) or die "$cargo: $!";
	print {$wrap} "#!/bin/sh\n"
		. "if [ \"\$1\" = \"build\" ]; then printf '%s\\n' \"\$*\" >> \"$args_log\"; fi\n"
		. "if [ \"\$0\" = \"$real\" ]; then exit 99; fi\n"
		. "exec \"$real\" \"\$@\"\n";
	close $wrap;
	chmod( 0755, $cargo ) or die "chmod $cargo: $!";
	ok( -x $real && $real ne $cargo, 'the fake cargo wrapper execs the real script, never itself' );

	my $ware = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}             = $cargo;
	local $ENV{'CARGO_TARGET_DIR'}  = $ware;
	local $ENV{'ANDROID_NDK_HOME'}  = $ndk;
	local $ENV{'SHERPA_ONNX_LIB_DIR'} = '';
	{
		my ( $status, $out, $err ) = run_in( $dir, '--android', '--out-dir', "$dir/jniLibs" );
		is( $status, 0, '--android builds without an explicit sherpa asset' )
			or diag( $out . $err );
		my $log = -f $args_log ? do { local (@ARGV, $/) = ($args_log); <> } : '';
		like( $log, qr/--features oboe /, 'the android build asks for oboe only' );
		unlike( $log, qr/oboe,sherpa/, 'and never links the host x86_64 sherpa runtime' );
		ok( -f "$dir/jniLibs/arm64-v8a/libjawn_audio.so", 'and stages libjawn_audio.so' );
		ok( -x "$dir/jniLibs/arm64-v8a/libjawn_web_host.so",
			'and the executable content-process guest as libjawn_web_host.so' );
		ok( -f "$dir/jniLibs/arm64-v8a/libjawn_vpn_android.so",
			'and stages the Android VPN client as libjawn_vpn_android.so' );
	}
	{
		my $android_libs = "$dir/android-sherpa-lib";
		make_path($android_libs);
		for my $name ( 'libsherpa-onnx-c-api.so', 'libonnxruntime.so' ) {
			open( my $fh, '>', "$android_libs/$name" )
				or die "$android_libs/$name: $!";
			print {$fh} "android-arm64-fixture";
			close $fh;
		}
		unlink $args_log;
		local $ENV{'SHERPA_ONNX_LIB_DIR'} = $android_libs;
		my ( $status, $out, $err ) = run_in( $dir, '--android', '--out-dir', "$dir/jniLibs" );
		is( $status, 0, '--android with an explicit Android sherpa asset builds' )
			or diag( $out . $err );
		my $log = -f $args_log ? do { local (@ARGV, $/) = ($args_log); <> } : '';
		like( $log, qr/--features oboe,sherpa/, 'an explicit Android asset adds sherpa' );
		ok( -f "$dir/jniLibs/arm64-v8a/libsherpa-onnx-c-api.so",
			'and stages its libraries into jniLibs' );
	}
}

# --- the J kernel image and the VPN engine crates (job 00001350) ------------

sub fake_kernel_cargo {
	my ($dir) = @_;
	my $log = "$dir/kcalls.log";
	my $path = "$dir/fake-kcargo";
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} <<"SH";
#!/bin/sh
if [ "\$1" = "--version" ]; then
	echo "cargo 0.0.0 (fake-k)"
	exit 0
fi
if [ "\$1" = "build" ]; then
	profile=debug
	target=""
	crate=""
	prev=""
	for arg in "\$@"; do
		[ "\$arg" = "--release" ] && profile=release
		case "\$prev" in
		--target) target="\$arg" ;;
		-p) crate="\$arg" ;;
		esac
		prev="\$arg"
	done
	if [ -z "\$CARGO_TARGET_DIR" ]; then
		echo "fake-kcargo: CARGO_TARGET_DIR is unset" >&2
		exit 1
	fi
	echo "call: \$*" >> '$log'
	if [ -n "\$target" ]; then
		out="\$CARGO_TARGET_DIR/\$target/\$profile"
		mkdir -p "\$out" || exit 1
		printf 'MZfake-efi-%s' "\$profile" > "\$out/j-boot.efi" || exit 1
		exit 0
	fi
	mkdir -p "\$CARGO_TARGET_DIR/\$profile" || exit 1
	if [ -n "\$crate" ]; then
		lib=\$(printf '%s' "\$crate" | tr '-' '_')
		printf 'fake-rlib-%s-%s' "\$crate" "\$profile" > "\$CARGO_TARGET_DIR/\$profile/lib\$lib.rlib" || exit 1
		exit 0
	fi
	printf '#!/bin/sh\\nexit 0\\n' > "\$CARGO_TARGET_DIR/\$profile/jawn-audio" || exit 1
	chmod 0755 "\$CARGO_TARGET_DIR/\$profile/jawn-audio" || exit 1
	exit 0
fi
echo "fake-kcargo: unsupported: \$*" >&2
exit 1
SH
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $path;
}

sub fake_rustc {
	my ($dir) = @_;
	my $sysroot = "$dir/sysroot";
	make_path("$sysroot/lib/rustlib/x86_64-unknown-uefi");
	my $path = "$dir/fake-rustc";
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} "#!/bin/sh\necho '$sysroot'\n";
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $path;
}

sub kernel_fixture {
	my $dir = fixture();
	make_path( "$dir/kernel/crates/j-vpn/src", "$dir/kernel/crates/j-dns/src",
		"$dir/kernel/crates/j-vpn-l3/src", "$dir/services/net-service" );
	open( my $km, '>', "$dir/kernel/Cargo.toml" ) or die $!;
	print {$km} "[workspace]\nmembers = [\"crates/*\"]\n";
	close $km;
	open( my $kl, '>', "$dir/kernel/Cargo.lock" ) or die $!;
	print {$kl} "# lock\n";
	close $kl;
	for my $crate (qw(j-vpn j-dns j-vpn-l3)) {
		open( my $m, '>', "$dir/kernel/crates/$crate/Cargo.toml" ) or die $!;
		print {$m} "[package]\nname = \"$crate\"\nversion = \"0.1.0\"\nedition = \"2021\"\n";
		close $m;
		open( my $s, '>', "$dir/kernel/crates/$crate/src/lib.rs" ) or die $!;
		print {$s} "pub fn ok() {}\n";
		close $s;
	}
	open( my $svc, '>', "$dir/services/net-service/service.asm" ) or die $!;
	print {$svc} "; net service\n";
	close $svc;
	# The audio engine is already staged: a kernel-only build keeps it fresh.
	open( my $audio, '>', "$dir/perl/audio/jawn-audio" ) or die $!;
	print {$audio} "#!/bin/sh\nexit 0\n";
	close $audio;
	chmod( 0755, "$dir/perl/audio/jawn-audio" ) or die $!;
	return $dir;
}

{
	my $dir = kernel_fixture();
	my $kcargo = fake_kernel_cargo($dir);
	my $rustc = fake_rustc($dir);
	my $target = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'} = $kcargo;
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	local $ENV{'RUSTC'} = $rustc;

	my ( $status, $out ) = run_in( $dir, '--kernel-vpn', '--check' );
	is( $status, 1, '--kernel-vpn --check reports the kernel and VPN artifacts missing' );
	like( $out, qr/^missing: .*perl\/kernel\/jawn-kernel\.efi$/m, 'naming the kernel image path' );
	like( $out, qr/^missing: .*perl\/vpn\/j-vpn\.rlib$/m, 'and each VPN crate' );
	like( $out, qr/^missing: .*perl\/vpn\/j-vpn-l3\.rlib$/m, 'including j-vpn-l3' );

	( $status, $out ) = run_in( $dir, '--kernel-vpn' );
	is( $status, 0, '--kernel-vpn builds and stages' ) or diag($out);
	like( $out, qr/^built: .*perl\/kernel\/jawn-kernel\.efi$/m, 'it stages the J kernel image' );
	like( $out, qr/^built: .*perl\/vpn\/j-vpn\.rlib$/m, 'and the j-vpn rlib' );
	like( $out, qr/^built: .*perl\/vpn\/j-dns\.rlib$/m, 'and j-dns' );
	ok( -f "$dir/perl/kernel/jawn-kernel.efi", 'the kernel EFI image is staged' );
	ok( -f "$dir/perl/kernel/jawn-kernel.efi.update", 'with its .update sidecar' );
	ok( -f "$dir/perl/vpn/j-vpn.rlib.update", 'and a sidecar for each VPN rlib' );
	open( my $sc, '<', "$dir/perl/kernel/jawn-kernel.efi.update" ) or die $!;
	my $sidecar = <$sc> // '';
	close $sc;
	like( $sidecar, qr/^version=0\.1\.7777 channel=working sha256=[0-9a-f]{64} artifact=jawn-kernel size=\d+$/m,
		'the kernel sidecar carries version, channel, digest, artifact and size' );
	open( my $cl, '<', "$dir/kcalls.log" ) or die $!;
	my $vcalls = do { local $/; <$cl> } // '';
	close $cl;
	like( $vcalls, qr/build --offline --manifest-path .* -p j-boot --target x86_64-unknown-uefi -j \d+ --release/,
		'the kernel cargo build is offline, for the uefi target and job-capped' );
	like( $vcalls, qr/-p j-vpn -j \d+ --release/, 'and a VPN crate builds offline release with capped jobs' );

	unlink "$dir/kcalls.log";
	( $status, $out ) = run_in( $dir, '--kernel-vpn', '--if-stale' );
	is( $status, 0, '--kernel-vpn --if-stale succeeds' ) or diag($out);
	like( $out, qr/^fresh: .*perl\/kernel\/jawn-kernel\.efi$/m, 'and reports the kernel image fresh' );
	like( $out, qr/^fresh: .*perl\/vpn\/j-vpn\.rlib$/m, 'and the rlibs fresh' );
	ok( !-f "$dir/kcalls.log", 'without running cargo' );

	my $future = time + 30;
	utime( $future, $future, "$dir/kernel/crates/j-vpn/src/lib.rs" ) or die $!;
	( $status, $out ) = run_in( $dir, '--kernel-vpn', '--if-stale' );
	is( $status, 0, '--kernel-vpn --if-stale rebuilds after a kernel crate change' ) or diag($out);
	like( $out, qr/^built: .*perl\/kernel\/jawn-kernel\.efi$/m, 'rebuilding the kernel image' );
	ok( -f "$dir/kcalls.log", 'by running cargo again' );

	( $status, $out ) = run_in( $dir, '--kernel-vpn', '--check' );
	is( $status, 0, '--kernel-vpn --check passes once staged' );
	like( $out, qr/^built: .*perl\/vpn\/j-vpn\.rlib$/m, 'reporting the staged rlib' );

	my $later = time + 60;
	utime( $later, $later, "$dir/kernel/Cargo.toml" ) or die $!;
	unlink "$dir/kcalls.log";
	( $status, $out ) = run_in( $dir, '--if-stale' );
	is( $status, 0, 'default --if-stale builds a stale kernel beside a fresh audio engine' ) or diag($out);
	like( $out, qr/^fresh: .*perl\/audio\/jawn-audio$/m, 'the audio engine stays fresh' );
	like( $out, qr/^built: .*perl\/kernel\/jawn-kernel\.efi$/m, 'and the kernel image is rebuilt' );
	my $past = time - 100;
	utime( $past, $past, "$dir/kernel/Cargo.toml", "$dir/kernel/crates/j-vpn/src/lib.rs" ) or die $!;

	unlink "$dir/kcalls.log";
	( $status, $out ) = run_in( $dir, '--if-stale' );
	is( $status, 0, 'default --if-stale accepts the fresh run afterwards' ) or diag($out);
	like( $out, qr/^fresh: .*perl\/kernel\/jawn-kernel\.efi$/m, 'reporting the kernel image fresh' );

	local $ENV{'CARGO'} = "$dir/no-such-cargo";
	( $status, $out ) = run_in( $dir, '--kernel-vpn' );
	is( $status, 0, 'no cargo is an ordinary note for --kernel-vpn' );
	like( $out, qr/^note: no cargo .* not built$/m, 'and says so in one note' );
}

done_testing();
