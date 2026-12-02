# tests-for: remote/agent/
# covers:    docs/remote-desktop-protocol.md — the agent's pure half (hello/welcome,
#            the 16-byte Motion JPEG header, clamps, key specs and the injection plan)
#            must pass on the build host, and --check must print the conformance vector.
# suite: nightly

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root     = "$FindBin::Bin/..";
my $manifest = "$root/remote/agent/Cargo.toml";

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

# Two jobs for the crate build: the suite already runs six jobs on this box, and
# an unbounded cargo build starves the other tests (and itself) under load.
sub cargo_jobs {
	my $jobs = $ENV{'JAWNOS_CARGO_JOBS'} // 2;
	return $jobs =~ /^\d+$/ && $jobs > 0 ? $jobs : 2;
}

# Drain both pipes together: cargo puts progress on stderr and test output on
# stdout, and a chatty child must not fill one while the other is read.
sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3( my $in, my $out, $err, @cmd );
	close $in;
	my $select = IO::Select->new( $out, $err );
	my ( $stdout, $stderr ) = ( '', '' );
	while ( $select->count ) {
		my @ready = $select->can_read(300);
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
	return ( $? >> 8, $stdout . $stderr );
}

sub tail_of {
	my ($text) = @_;
	my @lines = split /\n/, $text;
	my @tail = @lines > 40 ? @lines[ -40 .. -1 ] : @lines;
	return join "\n", @tail;
}

plan skip_all => 'cargo is not installed' unless cargo_available();

my $jobs = cargo_jobs();
local $ENV{'CARGO_TARGET_DIR'} = cargo_target_dir('remote-agent');
local $ENV{'CARGO_BUILD_JOBS'} = $jobs;

my ( $status, $output ) =
	capture( 'cargo', 'test', '-j', $jobs, '--manifest-path', $manifest );
if ( $status != 0 ) {
	diag( tail_of($output) );
}
is( $status, 0, 'cargo test passes for remote/agent' );
like( $output, qr/^test result: ok/m, 'and every unit test reports ok' );

my ( $check_status, $check_output ) =
	capture( 'cargo', 'run', '--quiet', '--manifest-path', $manifest, '--', '--check' );
if ( $check_status != 0 ) {
	diag( tail_of($check_output) );
}
is( $check_status, 0, '--check runs without a network or a Windows host' );
like(
	$check_output,
	qr/^header 44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00$/m,
	'--check prints the contract frame vector for media 12.5 and seq 2'
);
like( $check_output, qr/^hello \{"type":"hello"/m, '--check prints the hello' );
like( $check_output, qr/^input 5 events ok /m, '--check parses and validates the sample batch' );
my $expected_caps = qr/"caps":\["jpeg","input","clipboard"\]/;
like(
	$check_output,
	$expected_caps,
	'--check prints the full contract hello, text clipboard included'
);

# §9/§10.4 --selftest: the pure conformance checks run on any host; only the
# capture timing half needs Windows.
my ( $selftest_status, $selftest_output ) =
	capture( 'cargo', 'run', '--quiet', '--manifest-path', $manifest, '--', '--selftest', '--frames', '1' );
if ( $selftest_status != 0 ) {
	diag( tail_of($selftest_output) );
}
is( $selftest_status, 0, '--selftest runs the pure conformance checks without a Windows host' );
like( $selftest_output, qr/^selftest: [1-9]\d* checks ok$/m, '--selftest prints its summary' );
like( $selftest_output, qr/^ok frame-header$/m, 'the frame header vector is checked' );
like( $selftest_output, qr/^ok input-batch$/m, 'the input batch vector is checked' );
like( $selftest_output, qr/^ok chunk-json$/m, 'the JSON chunk vector is checked' );
like( $selftest_output, qr/^ok chunk-picture$/m, 'the picture chunk vector is checked' );
like( $selftest_output, qr/44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00/,
	'--selftest prints the §9 header' );
like( $selftest_output, qr/4A 52 43 31 00 07 00 00 00 00 00 01 00/,
	'--selftest prints the §10.4 JSON header' );
like( $selftest_output, qr/4A 52 43 31 01 08 00 00 00 00 00 02 00/,
	'--selftest prints the §10.4 picture header' );

SKIP: {
	skip q{the non-Windows refusal does not apply on Windows}, 1 if $^O eq q{MSWin32};
	my ( $serve_status, $serve_output ) = capture( q{cargo}, q{run}, q{--quiet}, q{--manifest-path}, $manifest, q{--}, q{--serve} );
	isnt( $serve_status, 0, q{--serve without --jpeg exits non-zero off Windows} );
	like( $serve_output, qr/live screen capture needs a Windows host/, q{and says why} );
}

# An explicit prompt on a host with no desktop is refused before dialing, so a
# Linux run is deterministic and names the flag that makes it headless.
SKIP: {
	skip q{the Windows prompt is real on Windows}, 1 if $^O eq q{MSWin32};
	my ( $prompt_status, $prompt_output ) = capture(
		q{cargo}, q{run}, q{--quiet}, q{--manifest-path}, $manifest, q{--},
		q{--consent=prompt},
		q{--room}, q{wss://house.example/v1/rooms/house/lobby/ws},
		q{--pass}, q{test-pass},
	);
	isnt( $prompt_status, 0, '--consent=prompt off Windows exits non-zero' );
	like( $prompt_output, qr/consent prompt needs a Windows desktop/,
		'and says why' );
	unlike( $prompt_output, qr/test-pass/, 'without ever printing the pass' );
}

my ( $bogus_status, $bogus_output ) = capture(
	q{cargo}, q{run}, q{--quiet}, q{--manifest-path}, $manifest, q{--},
	q{--consent=maybe}, q{--check},
);
isnt( $bogus_status, 0, 'an unknown --consent value is refused' );
like( $bogus_output, qr/unknown --consent value/,
	'and the value is named as the mistake' );

done_testing();
