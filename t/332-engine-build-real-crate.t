# tests-for: scripts/build_engine.pl engine/
# covers:    P1 (docs/studio-audio-roadmap.md): the engine is optional, so its build script must say
#            "missing" rather than fail, must name a missing toolchain instead of a shell error, and
#            must stage a binary that runs the null device and passes the crate's own tests.
# suite: nightly
# suite: exclusive

use strict;
use warnings;

use Cwd qw(abs_path);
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
	return $dir;
}

# A scratch copy of the real crate, never the checkout's own target/.
sub copy_tree {
	my ( $from, $to ) = @_;
	make_path($to);
	opendir( my $dh, $from ) or die "$from: $!";
	my @names = sort grep { $_ ne '.' && $_ ne '..' && $_ ne 'target' } readdir $dh;
	closedir $dh;
	foreach my $name (@names) {
		my $src = "$from/$name";
		my $dst = "$to/$name";
		if ( -d $src ) { copy_tree( $src, $dst ); next }
		next unless -f $src;
		copy( $src, $dst ) or die "$src: $!";
	}
	return 1;
}

sub cargo_available {
	my $pid = open( my $fh, '-|', 'cargo', '--version' );
	return 0 unless $pid;
	<$fh>;
	close $fh;
	return $? == 0 ? 1 : 0;
}

# A shared cargo target dir: the landing train runs the suite in a fresh
# worktree, where an in-tree target/ is always cold. Reusing a stable dir makes
# the dependency build incremental across waves; cargo fingerprints the sources,
# so a warm dir cannot hide a broken build. Cargo locks the dir, and an
# unwritable cache falls back to a private tempdir.
sub cargo_target_dir {
	my ($name) = @_;
	my $base = $ENV{'JAWNOS_CARGO_TARGET_CACHE'};
	if ( !defined $base || !length $base ) {
		my $cache = $ENV{'XDG_CACHE_HOME'};
		$cache = "$ENV{'HOME'}/.cache" unless defined $cache && length $cache;
		$base = "$cache/jawnos-cargo";
	}
	my $dir = "$base/$name";
	my $ok  = eval { make_path($dir); -d $dir && -w $dir };
	return $dir if $ok;
	return tempdir( CLEANUP => 1 );
}

# The crate build and its four test targets spawn a process tree the shared pool
# cannot account for, so this whole file runs exclusive: it owns the box after the
# parallel phase instead of starving a sibling. The env caps still keep the build
# and libtest inside a sane budget.
sub cargo_jobs {
	my $jobs = $ENV{'JAWNOS_CARGO_JOBS'} // 2;
	return $jobs =~ /^\d+$/ && $jobs > 0 ? $jobs : 2;
}

# --- the real crate builds, stages and runs ---------------------------------
SKIP: {
	skip 'no cargo toolchain on this machine', 11 unless cargo_available();

	my $dir  = fixture();
	my $ware = cargo_target_dir('engine');
	copy_tree( "$root/engine", "$dir/engine" );
	local $ENV{'CARGO_TARGET_DIR'} = $ware;
	local $ENV{'CARGO_BUILD_JOBS'} = cargo_jobs();
	local $ENV{'RUST_TEST_THREADS'} = cargo_jobs();

	my ( $status, $out, $err ) = run_in($dir);
	is( $status, 0, 'the engine builds' ) or diag( $out . $err );
	ok( -x "$dir/perl/audio/jawn-audio", 'and the binary is staged executable' );
	like( $out, qr/^built: /m, 'and the script says where' );

	my $bin = "$dir/perl/audio/jawn-audio";
	my ( $ran, $text, $prose ) = capture(
		$bin, '--run', '--seconds', '0.1', '--rate', '48000', '--frames', '64',
		'--tone', '440', '--json'
	);
	is( $ran, 0, 'the null device runs' ) or diag($prose);
	like( $text, qr/"device":"null"/, 'and names the null device' );
	like( $text, qr/"blocks":75/, 'and counts its blocks' );

	# The crate's own tests are the only guard on the graph and the header, so
	# the suite runs them too rather than trusting a manual `cargo test`. The
	# timing-sensitive targets (a spawned engine, a live socket) stay on one
	# thread so they cannot starve each other; the pure ones (reverb, disk, the
	# voice crates) get cargo's default parallelism, because serialising them
	# costs wall clock and asserts nothing.
	my $manifest = "$dir/engine/Cargo.toml";
	my %groups = (
		'live timing targets' => [
			'--test', 'cli', '--test', 'socket', '--test', 'sender', '--test', 'uplink',
			'--', '--test-threads=1',
		],
		'pure integration targets' => [
			'--test', 'reverb', '--test', 'disk', '--test', 'mixer', '--test', 'bearing',
		],
		'unit and bin targets' => [ '--lib', '--bins' ],
		'voice and UI crates' => [
			'-p', 'jawn-synth', '-p', 'jawn-drums', '-p', 'jawn-video', '-p', 'jawn-ui',
			# jawn-video's control surface (serve.rs, mixer.rs) is opt-in; its
			# tests only compile with the feature the staged binary is built with.
			'--features', 'jawn-video/serve',
		],
	);
	for my $label (
		'live timing targets', 'pure integration targets', 'unit and bin targets', 'voice and UI crates'
	) {
		my @cmd = ( 'cargo', 'test', '--offline', '--manifest-path', $manifest, @{ $groups{$label} } );
		my ( $code, $text, $err ) = capture(@cmd);
		is( $code, 0, "the $label pass" ) or diag( $text . $err );
	}

	# The old --workspace ran every integration target for free; the explicit
	# lists above do not. A new engine/tests/*.rs must be added to one of them,
	# or it would silently stop running.
	my @targets = map {
		( my $n = $_ ) =~ s{.*/}{};
		$n =~ s{\.rs$}{};
		$n;
	} glob("$dir/engine/tests/*.rs");
	my %grouped = map { $_ => 1 } qw(cli socket sender uplink reverb disk mixer bearing);
	my @ungrouped = grep { !$grouped{$_} } @targets;
	is_deeply( \@ungrouped, [], 'every integration target is in a run group' );
}

done_testing();
