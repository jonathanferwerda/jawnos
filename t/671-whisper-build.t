# tests-for: scripts/whisper_build.pl docs/whisper-vulkan.md
# covers:    the Vulkan/iGPU build script: option parsing, source and build-dir
#            resolution (never build/), missing-dependency reporting, the marker
#            JSON contract, the Vulkan device parser, a safe fake-toolchain build,
#            a failed compile that leaves the CPU build untouched, and a source
#            that lacks the GGML_VULKAN CMake option.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/whisper_build.pl";
my $perl   = abs_path($^X) || $^X;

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

# A fake command is a small Perl program with an absolute shebang, so a fixture
# can run with PATH set to nothing but that fixture and still not need a shell.
sub write_fake {
	my ( $path, $body ) = @_;
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} "#!$perl\nuse strict;\nuse warnings;\n$body\n";
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

# The pure helpers are safe to load: JAWNOS_WHISPER_BUILD_LIB returns before
# main() reads a command line or touches a toolchain.
my $loaded;
{
	local $ENV{'JAWNOS_WHISPER_BUILD_LIB'} = 1;
	package WhisperBuild;
	$loaded = do $script;
}
is( $@, '', 'the build script loads as a library' );
ok( $loaded, 'and stops before main' );

sub parse_quiet {
	my (@args) = @_;
	local $SIG{'__WARN__'} = sub { };
	return WhisperBuild::parse_args(@args);
}

# --- options -----------------------------------------------------------------
{
	my ( $opt, $err ) = parse_quiet();
	is( $err, '', 'no options is accepted' );
	is( $opt->{jobs}, 4, 'the default is four jobs' );
	ok( !$opt->{jobs_capped}, 'and nothing was capped' );

	( $opt, $err ) = parse_quiet( '--jobs', '2' );
	is( $err, '', '--jobs 2 is accepted' );
	is( $opt->{jobs}, 2, 'and honoured' );

	( $opt, $err ) = parse_quiet( '--jobs', '8' );
	is( $err, '', 'a large --jobs is accepted' );
	is( $opt->{jobs}, 4, 'and capped at four (house rule)' );
	ok( $opt->{jobs_capped}, 'and says it was capped' );

	( $opt, $err ) = parse_quiet( '--jobs', '0' );
	ok( !$opt, '--jobs 0 is refused' );
	like( $err, qr/positive integer/, 'with an actionable error' );

	( $opt, $err ) = parse_quiet( '--bench', 'clip.mkv' );
	is( $err, '', '--bench is accepted' );
	is( $opt->{bench}, 'clip.mkv', 'and takes the file' );
	is( $opt->{threads}, 4, 'the benchmark thread count defaults to four' );

	( $opt, $err ) = parse_quiet( '--threads', '3' );
	is( $err, '', '--threads 3 is accepted' );
	is( $opt->{threads}, 3, 'and honoured' );

	( $opt, $err ) = parse_quiet( '--threads', '8' );
	is( $err, '', 'a large --threads is accepted' );
	is( $opt->{threads}, 4, 'and capped at four (house rule)' );
	ok( $opt->{threads_capped}, 'and says it was capped' );

	( $opt, $err ) = parse_quiet( '--threads', '0' );
	ok( !$opt, '--threads 0 is refused' );
	like( $err, qr/positive integer/, 'with an actionable error' );

	( $opt, $err ) = parse_quiet( '--model', '/models/ggml-small.en-q5_1.bin' );
	is( $err, '', '--model is accepted' );
	is( $opt->{model}, '/models/ggml-small.en-q5_1.bin', 'and takes the path' );

	( $opt, $err ) = parse_quiet('--if-stale');
	is( $err, '', '--if-stale is accepted' );
	ok( $opt->{if_stale}, 'and sets the stale check' );

	( $opt, $err ) = parse_quiet( '--help' );
	is( $err, '', '--help is accepted' );
	ok( $opt->{help}, 'and is recognised' );

	( $opt, $err ) = parse_quiet( '--bogus' );
	ok( !$opt, 'an unknown option is refused' );

	( $opt, $err ) = parse_quiet('leftover');
	ok( !$opt, 'a stray argument is refused' );
	like( $err, qr/unexpected/, 'and named' );
}

# --- source and build-dir resolution ----------------------------------------
{
	my $dir = tempdir( CLEANUP => 1 );
	my $home = "$dir/home";
	make_path( $home, "$dir/src" );
	open( my $fh, '>', "$dir/src/CMakeLists.txt" ) or die $!;
	print {$fh} "project(whisper.cpp VERSION 1.9.4 LANGUAGES C CXX)\n";
	print {$fh} "option(GGML_VULKAN \"ggml: use Vulkan\" OFF)\n";
	close $fh;

	local $ENV{'HOME'} = $home;
	local $ENV{'JAWNOS_WHISPER_SRC'} = undef;
	my ( $src, $err ) = WhisperBuild::resolve_source_root( source => undef );
	ok( !$src, 'a missing default source is refused' );
	like( $err, qr/\Q$home\/whisper.cpp\E/, 'and names ~/whisper.cpp' );

	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	( $src, $err ) = WhisperBuild::resolve_source_root( source => undef );
	is( $err, '', 'JAWNOS_WHISPER_SRC resolves' );
	is( $src, abs_path("$dir/src"), 'to its absolute path' );

	( $src, $err ) = WhisperBuild::resolve_source_root( source => "$dir/nope" );
	ok( !$src, 'an explicit missing source is refused' );
	like( $err, qr/does not exist/, 'and says so' );

	make_path("$dir/empty");
	( $src, $err ) = WhisperBuild::resolve_source_root( source => "$dir/empty" );
	ok( !$src, 'a directory that is not whisper.cpp is refused' );
	like( $err, qr/CMakeLists\.txt/, 'and names the missing file' );

	ok( WhisperBuild::source_has_vulkan("$dir/src"), 'the fixture advertises GGML_VULKAN' );
	is( WhisperBuild::source_version("$dir/src"), '1.9.4', 'the version comes from project()' );

	my $abs = abs_path("$dir/src");
	my ( $build, $build_err ) = WhisperBuild::resolve_build_dir( source => $abs );
	is( $build_err, '', 'the default build directory resolves' );
	is( $build, "$abs/build-vulkan", 'and is build-vulkan, beside build/' );

	( $build, $build_err ) = WhisperBuild::resolve_build_dir( source => $abs, build_dir => "$abs/build" );
	ok( !$build, 'the CPU build/ directory is refused' );
	like( $build_err, qr/refusing to build into/, 'with a refusal' );

	( $build, $build_err ) = WhisperBuild::resolve_build_dir( source => $abs, build_dir => "$abs/build/vulkan" );
	ok( !$build, 'a directory inside the CPU build is refused' );
	like( $build_err, qr/CPU build directory/, 'and named' );

	( $build, $build_err ) = WhisperBuild::resolve_build_dir( source => $abs, build_dir => "$dir/elsewhere/build" );
	ok( !$build, 'any directory named build is refused' );
	like( $build_err, qr/refusing/, 'with a refusal' );

	( $build, $build_err ) = WhisperBuild::resolve_build_dir( source => $abs, build_dir => "$dir/elsewhere/build-vulkan" );
	ok( $build, 'another build-vulkan directory is accepted' );
	is( $build_err, '', 'with no error' );

	( $build, $build_err ) = WhisperBuild::resolve_build_dir( source => $abs, build_dir => $abs );
	ok( !$build, 'the source root is refused' );
	like( $build_err, qr/source root/, 'and named' );
}

# --- missing dependencies ----------------------------------------------------
{
	my $dir = tempdir( CLEANUP => 1 );
	my $bin = "$dir/bin";
	make_path($bin);
	write_fake( "$bin/cmake", "exit 0;\n" );
	write_fake( "$bin/cc",    "exit 0;\n" );
	write_fake( "$bin/c++",   "exit 0;\n" );

	local $ENV{'PATH'}       = $bin;
	local $ENV{'VULKAN_SDK'} = "$dir/absent-sdk";
	my $deps = WhisperBuild::inspect_dependencies();
	my %missing = map { $_ => 1 } @{ $deps->{missing} };

	ok( !exists $missing{'cmake'}, 'cmake is found' );
	ok( !exists $missing{'a C compiler (cc/gcc/clang)'}, 'the C compiler is found' );
	ok( !exists $missing{'a C++ compiler (c++/g++/clang++)'}, 'the C++ compiler is found' );
	ok( exists $missing{'glslc or shaderc (glslc/shaderc)'}, 'glslc/shaderc is missing' );
	ok( exists $missing{'Vulkan headers (vulkan-headers)'}, 'the Vulkan headers are missing' );
	ok( exists $missing{'SPIR-V headers (spirv-headers)'}, 'the SPIR-V headers are missing' );
	ok( exists $missing{'vulkaninfo (vulkan-tools)'}, 'vulkaninfo is missing' );

	my $line = WhisperBuild::missing_dependency_report( $deps->{missing} );
	unlike( $line, qr/\n/, 'the report is one actionable line' );
	like( $line, qr/pacman -S --needed/, 'with an install command' );
	for my $package (qw(vulkan-headers spirv-headers shaderc glslc vulkan-icd-loader vulkan-intel vulkan-tools)) {
		like( $line, qr/\b\Q$package\E\b/, "and names $package" );
	}
}

# --- missing SPIR-V headers stop before configure ---------------------------
{
	my $dir = fixture();
	unlink("$dir/sdk/include/spirv/unified1/spirv.h") or die "unlink: $!";
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture( $perl, "$dir/scripts/whisper_build.pl" );
	isnt( $status, 0, 'missing SPIR-V headers fail' );
	like( $out . $err, qr/SPIR-V headers \(spirv-headers\)/, 'and are named' );
	like( $out . $err, qr/pacman -S --needed .*spirv-headers/,
		'with an install line that names the package' );
	ok( !-e "$dir/src/build-vulkan", 'and configure never starts' );
}

# --- a complete dependency set and a device ---------------------------------
{
	my $dir = tempdir( CLEANUP => 1 );
	my $bin = "$dir/bin";
	make_path( $bin, "$dir/sdk/include/vulkan", "$dir/sdk/include/spirv/unified1" );
	write_fake( "$bin/cmake", "exit 0;\n" );
	write_fake( "$bin/cc",    "exit 0;\n" );
	write_fake( "$bin/c++",   "exit 0;\n" );
	write_fake( "$bin/glslc", "exit 0;\n" );
	my $summary = <<'OUT';
Devices:
========
GPU0:
	vendorID = 0x8086
	deviceID = 0x46a8
	deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
	deviceName = Intel(R) Iris(R) Xe Graphics
	driverInfo = Mesa 26.2.2
OUT
	write_fake( "$bin/vulkaninfo", "print <<'OUT';\n" . $summary . "OUT\n" );
	open( my $fh, '>', "$dir/sdk/include/vulkan/vulkan.h" ) or die $!;
	print {$fh} "/* fixture */\n";
	close $fh;
	open( my $sp, '>', "$dir/sdk/include/spirv/unified1/spirv.h" ) or die $!;
	print {$sp} "/* fixture */\n";
	close $sp;

	local $ENV{'PATH'}       = $bin;
	local $ENV{'VULKAN_SDK'} = "$dir/sdk";
	my $deps = WhisperBuild::inspect_dependencies();
	is_deeply( $deps->{missing}, [], 'all dependencies and a device are found' );
	is( $deps->{device}{deviceName}, 'Intel(R) Iris(R) Xe Graphics', 'the device name is parsed' );
	is( WhisperBuild::vulkan_gpu_id( $deps->{device} ), '8086:46a8', 'the gpu id is vendor:device' );
}

# --- the Vulkan device parser ------------------------------------------------
{
	my $text = <<'OUT';
Devices:
========
GPU0:
	deviceType = PHYSICAL_DEVICE_TYPE_CPU
	deviceName = llvmpipe (LLVM 17.0.6, 256 bits)
	vendorID = 0x10005
	deviceID = 0x0000
GPU1:
	deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
	deviceName = Intel(R) Iris(R) Xe Graphics (TGL GT2)
	vendorID = 0x8086
	deviceID = 0x46a8
OUT
	my $devices = WhisperBuild::parse_vulkaninfo_summary($text);
	is( scalar @$devices, 2, 'both GPUs are parsed' );
	my $picked = WhisperBuild::pick_vulkan_device($devices);
	is( $picked->{deviceName}, 'Intel(R) Iris(R) Xe Graphics (TGL GT2)',
		'the integrated GPU is chosen over the CPU device' );
	is( WhisperBuild::vulkan_gpu_id($picked), '8086:46a8', 'its id is vendor:device' );

	my $cpu_only = WhisperBuild::parse_vulkaninfo_summary(
		"GPU0:\n\tdeviceType = PHYSICAL_DEVICE_TYPE_CPU\n\tdeviceName = llvmpipe\n"
	);
	ok( !WhisperBuild::pick_vulkan_device($cpu_only),
		'a software-only Vulkan device is not used' );
}

# --- the marker contract -----------------------------------------------------
{
	my $dir = tempdir( CLEANUP => 1 );
	my $payload = WhisperBuild::marker_payload(
		path     => '/opt/whisper/bin/whisper-cli',
		device   => 'Intel(R) Iris(R) Xe Graphics',
		gpu      => '8086:46a8',
		built_at => '2026-12-06T04:05:06Z',
		commit   => 'a664346e',
	);
	is_deeply(
		[ sort keys %$payload ],
		[ sort qw(path device gpu built_at commit) ],
		'the marker has exactly the five contract fields'
	);
	is( $payload->{built_at}, '2026-12-06T04:05:06Z', 'built_at is carried through' );

	my $marker = WhisperBuild::marker_path( home => $dir );
	is(
		$marker,
		File::Spec->catfile( $dir, '.local', 'share', 'jawnos', 'whisper', 'whisper-vulkan.json' ),
		'the marker path is the documented one'
	);

	my ( $ok, $err ) = WhisperBuild::write_marker( $payload, $marker );
	ok( $ok, 'the marker is written' ) or diag($err);
	ok( -f $marker, 'and the file exists' );

	open( my $fh, '<', $marker ) or die $!;
	my $json = do { local $/; <$fh> };
	close $fh;
	my $decoded = eval { JSON::PP->new->decode($json) };
	is( $@, '', 'the marker is valid JSON' );
	is_deeply( $decoded, $payload, 'and round-trips' );
}

# --- per-model bench records ------------------------------------------------
{
	is( WhisperBuild::bench_key('/models/ggml-base.bin'), 'ggml-base.bin',
		'the bench key is the model file name' );
	is( WhisperBuild::bench_key(''), '', 'no model, no key' );

	my $payload = {};
	WhisperBuild::record_bench( $payload, { model => '/models/ggml-base.bin', faster => 'vulkan' } );
	is( $payload->{bench}{faster}, 'vulkan', 'the latest bench is kept' );
	is( $payload->{benches}{'ggml-base.bin'}{faster}, 'vulkan', 'and filed under its model' );
	WhisperBuild::record_bench( $payload, { model => '/other/ggml-small.en-q5_1.bin', faster => 'cpu' } );
	is( scalar keys %{ $payload->{benches} }, 2, 'a second model keeps both answers' );
	is( $payload->{bench}{faster}, 'cpu', 'while bench is the latest run' );

	my $carried = { commit => 'abc' };
	WhisperBuild::carry_benches( $carried,
		{ commit => 'abc', benches => { 'ggml-base.bin' => { faster => 'vulkan' } } } );
	is( $carried->{benches}{'ggml-base.bin'}{faster}, 'vulkan',
		'a same-commit rebuild keeps the map' );

	my $legacy = { commit => 'abc' };
	WhisperBuild::carry_benches( $legacy,
		{ commit => 'abc', bench => { model => '/models/ggml-base.bin', faster => 'vulkan' } } );
	is( $legacy->{benches}{'ggml-base.bin'}{faster}, 'vulkan',
		'a single legacy bench is folded into the map' );

	my $changed = { commit => 'def' };
	WhisperBuild::carry_benches( $changed,
		{ commit => 'abc', benches => { 'ggml-base.bin' => { faster => 'vulkan' } } } );
	ok( !$changed->{benches}, 'a different commit starts clean' );
}

# --- bench controls: threads and model reach the command --------------------
{
	my $dir = tempdir( CLEANUP => 1 );
	my $log = "$dir/args.log";
	my $fake = write_fake( "$dir/whisper-cli", <<"BODY" );
open(my \$fh, '>>', '$log') or exit 1;
print {\$fh} join(' ', \@ARGV), "\\n";
close \$fh;
exit 0;
BODY
	my ( $seconds, $error ) = WhisperBuild::bench_one(
		$fake, '/models/ggml-small.en-q5_1.bin', '/tmp/sample.wav', 4
	);
	is( $error, '', 'bench_one runs the binary' );
	ok( defined $seconds, 'and measures wall time' );
	open( my $fh, '<', $log ) or die $!;
	my $argv = do { local $/; <$fh> };
	close $fh;
	like( $argv, qr/-m \/models\/ggml-small\.en-q5_1\.bin/, 'the model is passed as -m' );
	like( $argv, qr/-t 4\b/, 'the thread count is passed as -t' );
}

# --- the bench object records only measured values --------------------------
{
	my $bench = WhisperBuild::bench_payload(
		model          => '/models/ggml-small.en-q5_1.bin',
		threads        => 4,
		cpu_seconds    => 112.16,
		vulkan_seconds => 47.39,
	);
	is_deeply(
		[ sort keys %$bench ],
		[ sort qw(model threads cpu_seconds vulkan_seconds ratio faster) ],
		'the bench object has the documented fields'
	);
	is( $bench->{model}, '/models/ggml-small.en-q5_1.bin', 'the model is recorded' );
	is( $bench->{threads}, 4, 'the thread count is recorded' );
	is( $bench->{cpu_seconds}, 112.16, 'the CPU wall time is recorded' );
	is( $bench->{vulkan_seconds}, 47.39, 'the Vulkan wall time is recorded' );
	is( $bench->{ratio}, 2.37, 'the ratio is CPU / Vulkan' );
	is( $bench->{faster}, 'vulkan', 'the faster backend is named' );

	my $dir = tempdir( CLEANUP => 1 );
	my $marker = WhisperBuild::marker_path( home => $dir );
	my $payload = WhisperBuild::marker_payload( path => '/opt/whisper-cli' );
	$payload->{bench} = $bench;
	my ( $ok, $err ) = WhisperBuild::write_marker( $payload, $marker );
	ok( $ok, 'a marker with a bench object is written' ) or diag($err);
	open( my $fh, '<', $marker ) or die $!;
	my $json = do { local $/; <$fh> };
	close $fh;
	my $decoded = eval { JSON::PP->new->decode($json) };
	is( $@, '', 'the marker with bench is valid JSON' );
	is_deeply( $decoded->{bench}, $bench, 'and the bench object round-trips' );
}

# --- a whole fake-toolchain build -------------------------------------------
sub fixture {
	my $dir = tempdir( CLEANUP => 1 );
	make_path(
		"$dir/scripts", "$dir/bin", "$dir/home",
		"$dir/src/ggml", "$dir/src/build/bin", "$dir/src/.git",
		"$dir/sdk/include/vulkan", "$dir/sdk/include/spirv/unified1",
	);
	copy( $script, "$dir/scripts/whisper_build.pl" ) or die "copy: $!";

	open( my $cm, '>', "$dir/src/CMakeLists.txt" ) or die $!;
	print {$cm} "cmake_minimum_required(VERSION 3.20)\n";
	print {$cm} "project(whisper.cpp VERSION 1.9.4 LANGUAGES C CXX)\n";
	print {$cm} "option(WHISPER_BUILD_EXAMPLES \"build examples\" ON)\n";
	close $cm;
	open( my $gg, '>', "$dir/src/ggml/CMakeLists.txt" ) or die $!;
	print {$gg} "option(GGML_VULKAN \"ggml: use Vulkan\" OFF)\n";
	close $gg;

	# The CPU build is a sentinel: no test may overwrite it.
	open( my $cpu, '>', "$dir/src/build/bin/whisper-cli" ) or die $!;
	print {$cpu} "#!/bin/sh\necho cpu-sentinel\n";
	close $cpu;
	chmod 0755, "$dir/src/build/bin/whisper-cli";

	open( my $vh, '>', "$dir/sdk/include/vulkan/vulkan.h" ) or die $!;
	print {$vh} "/* fixture */\n";
	close $vh;
	open( my $sp, '>', "$dir/sdk/include/spirv/unified1/spirv.h" ) or die $!;
	print {$sp} "/* fixture */\n";
	close $sp;

	my $cmake = <<'PERL';
use File::Path qw(make_path);
my $build;
for (my $i = 0; $i < @ARGV; $i++) {
	$build = $ARGV[$i + 1] if $ARGV[$i] eq '-B' || $ARGV[$i] eq '--build';
}
exit 0 unless defined $build;
make_path("$build/bin");
open(my $fh, '>', "$build/bin/whisper-cli") or exit 1;
print {$fh} "#!/bin/sh\nexit 0\n";
close $fh;
chmod 0755, "$build/bin/whisper-cli";
exit 0;
PERL
	write_fake( "$dir/bin/cmake", $cmake );
	write_fake( "$dir/bin/cc",    "exit 0;\n" );
	write_fake( "$dir/bin/c++",   "exit 0;\n" );
	write_fake( "$dir/bin/glslc", "exit 0;\n" );
	write_fake( "$dir/bin/nice",  "shift \@ARGV if \@ARGV && \$ARGV[0] eq '-n';\nshift \@ARGV if \@ARGV;\nexec \@ARGV or exit 127;\n" );
	write_fake( "$dir/bin/git",   "print \"a664346e\\n\";\nexit 0;\n" );

	my $summary = <<'OUT';
Devices:
========
GPU0:
	vendorID = 0x8086
	deviceID = 0x46a8
	deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
	deviceName = Intel(R) Iris(R) Xe Graphics
	driverInfo = Mesa 26.2.2
OUT
	write_fake( "$dir/bin/vulkaninfo", "print <<'OUT';\n" . $summary . "OUT\n" );

	return $dir;
}

# --- success, marker and CPU safety -----------------------------------------
{
	my $dir = fixture();
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture( $perl, "$dir/scripts/whisper_build.pl" );
	is( $status, 0, 'a fake toolchain builds the Vulkan binary' ) or diag( $out . $err );
	like( $out, qr/device: .*Iris.*Xe Graphics/, 'the Vulkan device is printed' );

	my $bin = "$dir/src/build-vulkan/bin/whisper-cli";
	ok( -x $bin, 'the build lands in build-vulkan/bin' );

	my $marker = "$dir/home/.local/share/jawnos/whisper/whisper-vulkan.json";
	ok( -f $marker, 'the marker is written' );
	my $doc = {};
	if ( open( my $fh, '<', $marker ) ) {
		my $json = do { local $/; <$fh> };
		close $fh;
		$doc = eval { JSON::PP->new->decode($json) } || {};
	}
	is( $doc->{path}, $bin, 'the marker points at the Vulkan binary' );
	is( $doc->{device}, 'Intel(R) Iris(R) Xe Graphics', 'the marker carries the device' );
	is( $doc->{gpu}, '8086:46a8', 'and the vendor:device id' );
	is( $doc->{commit}, 'a664346e', 'and the source commit' );
	like( $doc->{built_at}, qr/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/, 'and an ISO-8601 UTC timestamp' );

	open( my $cpu, '<', "$dir/src/build/bin/whisper-cli" ) or die $!;
	my $cpu_text = do { local $/; <$cpu> };
	close $cpu;
	is( $cpu_text, "#!/bin/sh\necho cpu-sentinel\n", 'the CPU build is untouched' );
}

# --- --if-stale accepts a fresh binary and rebuilds after a source change ----
{
	my $dir = fixture();
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my $build_script = "$dir/scripts/whisper_build.pl";
	my $bin          = "$dir/src/build-vulkan/bin/whisper-cli";

	my ( $status, $out, $err ) = capture( $perl, $build_script, '--if-stale' );
	is( $status, 0, '--if-stale builds when no Vulkan binary exists' ) or diag( $out . $err );
	ok( -x $bin, 'and stages the Vulkan binary' );

	( $status, $out, $err ) = capture( $perl, $build_script, '--if-stale' );
	is( $status, 0, '--if-stale accepts the build it just made' ) or diag( $out . $err );
	like( $out, qr/whisper-vulkan: fresh: /, 'and says fresh: with the binary' );
	unlike( $out, qr/building /, 'without rebuilding' );

	my $future = time + 30;
	utime( $future, $future, "$dir/src/ggml/CMakeLists.txt" ) or die "utime: $!";
	( $status, $out, $err ) = capture( $perl, $build_script, '--if-stale' );
	is( $status, 0, '--if-stale rebuilds after a whisper.cpp source changes' )
		or diag( $out . $err );
	like( $out, qr/whisper-vulkan: rebuilding: source is newer/, 'and names the source staleness' );
	like( $out, qr/whisper-vulkan: built: /, 'then builds the Vulkan binary' );
}

# --- a bench run records threads, model and measured times in the marker ----
{
	my $dir = fixture();
	write_fake( "$dir/bin/ffmpeg", <<'BODY' );
my $out = $ARGV[-1];
open(my $fh, '>', $out) or exit 1;
print {$fh} "\0" x 3200;
close $fh;
exit 0;
BODY
	make_path("$dir/models");
	my $model = "$dir/models/ggml-small.en-q5_1.bin";
	open( my $mf, '>', $model ) or die $!;
	print {$mf} "model fixture\n";
	close $mf;
	my $media = "$dir/episode.mkv";
	open( my $ef, '>', $media ) or die $!;
	print {$ef} "media fixture\n";
	close $ef;

	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture(
		$perl, "$dir/scripts/whisper_build.pl",
		'--bench', $media, '--threads', '3', '--model', $model,
	);
	is( $status, 0, 'a bench run with --threads and --model succeeds' ) or diag( $out . $err );
	like( $out, qr/threads 3/, 'the run reports the chosen thread count' );
	like( $out, qr/measured wall time/, 'and the measured wall times' );

	my $marker = "$dir/home/.local/share/jawnos/whisper/whisper-vulkan.json";
	my $doc = {};
	if ( open( my $fh, '<', $marker ) ) {
		my $json = do { local $/; <$fh> };
		close $fh;
		$doc = eval { JSON::PP->new->decode($json) } || {};
	}
	ok( $doc->{bench}, 'the marker carries a bench object' );
	is( $doc->{bench}{threads}, 3, 'with the requested threads' );
	is( $doc->{bench}{model}, abs_path($model), 'and the requested model' );
	like( $doc->{bench}{cpu_seconds}, qr/^\d+(?:\.\d+)?$/, 'and measured CPU seconds' );
	like( $doc->{bench}{vulkan_seconds}, qr/^\d+(?:\.\d+)?$/, 'and measured Vulkan seconds' );
	ok( defined $doc->{bench}{ratio}, 'and a measured ratio' );
	like( $doc->{bench}{faster}, qr/^(?:cpu|vulkan)$/, 'and the faster backend' );
	ok( $doc->{benches}, 'the marker carries a per-model bench map' );
	is( $doc->{benches}{'ggml-small.en-q5_1.bin'}{faster}, $doc->{bench}{faster},
		'keyed by the model file name' );
}

# --- a missing dependency fails before a build ------------------------------
{
	my $dir = fixture();
	unlink("$dir/bin/glslc") or die "unlink: $!";
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture( $perl, "$dir/scripts/whisper_build.pl" );
	isnt( $status, 0, 'a missing glslc fails' );
	like( $out . $err, qr/missing dependencies:/, 'with a missing-dependency line' );
	like( $out . $err,
		qr/pacman -S --needed vulkan-headers spirv-headers shaderc glslc vulkan-icd-loader vulkan-intel vulkan-tools/,
		'and the Arch packages' );
	ok( !-e "$dir/src/build-vulkan", 'and starts no build' );
}

# --- a source with no GGML_VULKAN stops instead of guessing -----------------
{
	my $dir = fixture();
	open( my $gg, '>', "$dir/src/ggml/CMakeLists.txt" ) or die $!;
	print {$gg} "option(GGML_CUDA \"ggml: use CUDA\" OFF)\n";
	close $gg;
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture( $perl, "$dir/scripts/whisper_build.pl" );
	isnt( $status, 0, 'a source without GGML_VULKAN is refused' );
	like( $out . $err, qr/no GGML_VULKAN CMake option/, 'and says what is missing' );
	like( $out . $err, qr/a664346e/, 'and prints the source commit' );
	like( $out . $err, qr/1\.9\.4/, 'and its version' );
	ok( !-e "$dir/src/build-vulkan", 'and starts no build' );
}

# --- a failed compile prints the tail and preserves the CPU build -----------
{
	my $dir = fixture();
	my $failing = <<'PERL';
if (grep { $_ eq '--build' } @ARGV) {
	print STDERR "CMake Error: shader compile failed\n";
	print STDERR "glslc: error: file failed\n";
	exit 1;
}
exit 0;
PERL
	write_fake( "$dir/bin/cmake", $failing );
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture( $perl, "$dir/scripts/whisper_build.pl" );
	isnt( $status, 0, 'a failed compile fails' );
	like( $out . $err, qr/CMake Error: shader compile failed/, 'and prints the compiler error tail' );
	ok( !-e "$dir/home/.local/share/jawnos/whisper/whisper-vulkan.json", 'and writes no marker' );

	open( my $cpu, '<', "$dir/src/build/bin/whisper-cli" ) or die $!;
	my $cpu_text = do { local $/; <$cpu> };
	close $cpu;
	is( $cpu_text, "#!/bin/sh\necho cpu-sentinel\n", 'and leaves the CPU build untouched' );
}

# --- --build-dir build/ is refused at the command line ----------------------
{
	my $dir = fixture();
	local $ENV{'HOME'}               = "$dir/home";
	local $ENV{'JAWNOS_WHISPER_SRC'} = "$dir/src";
	local $ENV{'VULKAN_SDK'}         = "$dir/sdk";
	local $ENV{'PATH'}               = "$dir/bin";
	my ( $status, $out, $err ) = capture(
		$perl, "$dir/scripts/whisper_build.pl",
		'--build-dir', "$dir/src/build",
	);
	isnt( $status, 0, '--build-dir build/ is refused' );
	like( $out . $err, qr/refusing to build into .*\/build/, 'and names the CPU build directory' );

	open( my $cpu, '<', "$dir/src/build/bin/whisper-cli" ) or die $!;
	my $cpu_text = do { local $/; <$cpu> };
	close $cpu;
	is( $cpu_text, "#!/bin/sh\necho cpu-sentinel\n", 'and the CPU binary is not overwritten' );
}

done_testing();
