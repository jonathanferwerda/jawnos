#!/usr/bin/perl
# tests-for: scripts/build_jawn_utility.pl docs/AGENTS-restart.md lib/JawnOS/Domain/Git.pm
# covers:    the optional jawn-utility controller binary build: --check, a missing
#            toolchain, a fake cargo test+build that stages perl/jawn-utility/jawn-utility
#            with its .update sidecar, and --if-stale rebuilding only when a crate moved.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Slurp qw(read_file);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/build_jawn_utility.pl";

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
	return capture( $^X, "$dir/scripts/build_jawn_utility.pl", @args );
}

sub fake_cargo {
	my ($dir) = @_;
	my $path = "$dir/fake-cargo";
	my $log  = "$dir/cargo-args.log";
	open( my $fh, '>', $path ) or die "$path: $!";
	print {$fh} <<"SH";
#!/bin/sh
if [ "\$1" = "--version" ]; then
	echo "cargo 0.0.0 (fake)"
	exit 0
fi
echo "\$*" >> "$log"
if [ "\$1" = "test" ]; then
	exit 0
fi
if [ "\$1" = "build" ]; then
	profile=debug
	name=""
	while [ \$# -gt 0 ]; do
		[ "\$1" = "--release" ] && profile=release
		if [ "\$1" = "-p" ]; then shift; name="\$1"; fi
		shift
	done
	[ -n "\$name" ] || exit 2
	[ -n "\$CARGO_TARGET_DIR" ] || exit 2
	mkdir -p "\$CARGO_TARGET_DIR/\$profile" || exit 1
	path="\$CARGO_TARGET_DIR/\$profile/\$name"
	printf '#!/bin/sh\\necho "fake-%s-%s-%s"\\n' "\$name" "\$profile" "\$\$" > "\$path" || exit 1
	chmod 0755 "\$path" || exit 1
	exit 0
fi
echo "fake cargo: unsupported: \$*" >&2
exit 1
SH
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
	return $path;
}

sub fixture {
	my $dir = tempdir( CLEANUP => 1 );
	make_path( "$dir/scripts", "$dir/engine/crates/jawn-utility/src" );
	copy( $script, "$dir/scripts/build_jawn_utility.pl" ) or die "copy: $!";
	open( my $man, '>', "$dir/engine/Cargo.toml" ) or die $!;
	print {$man} "[workspace]\nmembers = [\"crates/jawn-utility\"]\n";
	close $man;
	open( my $lock, '>', "$dir/engine/Cargo.lock" ) or die $!;
	close $lock;
	open( my $cman, '>', "$dir/engine/crates/jawn-utility/Cargo.toml" ) or die $!;
	print {$cman} "[package]\nname = \"jawn-utility\"\nversion = \"0.1.0\"\n\nautoexamples = false\n\n[lib]\nname = \"jawn_utility\"\npath = \"src/lib.rs\"\n\n[[bin]]\nname = \"jawn-utility\"\npath = \"src/main.rs\"\n";
	close $cman;
	for my $file (qw(src/lib.rs src/main.rs)) {
		open( my $fh, '>', "$dir/engine/crates/jawn-utility/$file" ) or die $!;
		print {$fh} "pub fn fixture() {}\n";
		close $fh;
	}
	open( my $ver, '>', "$dir/VERSION" ) or die $!;
	print {$ver} "0.1.8159\n";
	close $ver;
	return $dir;
}

# --- static lamp: the script names the crate, out path and sidecar keys -------
{
	my $src = read_file($script);
	like( $src, qr/jawn-utility/, 'the script builds the jawn-utility crate' );
	like( $src, qr{perl/jawn-utility}, 'and stages under perl/jawn-utility' );
	like( $src, qr/use Digest::SHA qw\(sha256_hex\)/, 'it hashes the staged binary' );
	like( $src, qr/version=\$version channel=\$channel sha256=\$digest artifact=\$bin_name size=\$size/,
		'and writes the .update sidecar keys' );
	like( $src, qr/JAWN_UTILITY_CHANNEL/, 'it takes a channel from the environment' );
	for my $flag (qw(--check --if-stale --build --debug)) {
		like( $src, qr/\Q$flag\E/, "it supports $flag" );
	}
	like( $src, qr/skip: no Rust toolchain/, 'a missing toolchain prints skip:' );
	like( read_file("$root/docs/AGENTS-restart.md"), qr/build_jawn_utility\.pl/,
		'the restart doc names the utility build' );
	like( read_file("$root/scripts/restage_engines.pl"), qr/build_jawn_utility\.pl/,
		'the shared post-pull restager wires the utility build' );
	like( read_file("$root/lib/JawnOS/Domain/Git.pm"), qr/restage_engines\.pl/,
		'and the post-pull watcher runs the shared restager' );
}

# --- --check, both ways -------------------------------------------------------
{
	my $dir = fixture();
	my ( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 0, '--check accepts a present crate with no staged binary' );
	like( $out, qr/^ok: jawn-utility/m, 'and reports the crate' );
	like( $out, qr/^not staged: .*jawn-utility/m, 'and reports the binary not staged' );
	ok( !-e "$dir/perl/jawn-utility/jawn-utility", '--check builds nothing' );

	my $gone = fixture();
	unlink "$gone/engine/crates/jawn-utility/Cargo.toml";
	( $status, $out ) = run_in( $gone, '--check' );
	is( $status, 1, '--check fails only when the crate manifest is missing' );
	like( $out, qr/^missing: jawn-utility/m, 'and names the missing crate' );
}

# --- no toolchain is an ordinary answer --------------------------------------
{
	my $dir  = fixture();
	my $gone = File::Spec->catfile( $dir, 'no-such-cargo' );
	my ( $status, $out, $err );
	{
		local $ENV{'CARGO'} = $gone;
		( $status, $out, $err ) = run_in($dir);
	}
	is( $status, 0, 'a build with no toolchain skips instead of failing' );
	like( $out . $err, qr/skip: no Rust toolchain/, 'and says the utility engine is optional' );
	ok( !-e "$dir/perl/jawn-utility/jawn-utility", 'and stages nothing' );
}

# --- a fake cargo tests and builds the binary --------------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	my ( $status, $stdout, $stderr ) = run_in($dir);
	is( $status, 0, 'the default run tests then stages the binary' ) or diag( $stdout . $stderr );
	ok( -x "$dir/perl/jawn-utility/jawn-utility", 'the binary is staged executable' );
	like( $stdout, qr/^built: .*jawn-utility/m, 'and the script says where it landed' );
	ok( -f "$dir/perl/jawn-utility/jawn-utility.update", 'the .update sidecar is written' );
	my $side = read_file("$dir/perl/jawn-utility/jawn-utility.update");
	like( $side, qr/version=0\.1\.8159/, 'the sidecar carries the repo VERSION' );
	like( $side, qr/channel=working/, 'and the default working channel' );
	like( $side, qr/sha256=[0-9a-f]{64}/, 'and the sha256 of the binary' );
	like( $side, qr/artifact=jawn-utility/, 'and the artifact name' );
	like( $side, qr/size=\d+/, 'and the byte size' );

	open( my $log, '<', "$dir/cargo-args.log" ) or die $!;
	my $args = do { local $/; <$log> };
	close $log;
	like( $args, qr/^test .*-p jawn-utility/m, 'the default run tests the crate' );
	like( $args, qr/^build .*-p jawn-utility.*--release/m, 'and release-builds it' );
}

# --- --if-stale rebuilds only when a crate source moved ----------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds when nothing is staged' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and says built:' );
	my $first = read_file("$dir/perl/jawn-utility/jawn-utility");

	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale accepts the binary it just staged' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^fresh: .*jawn-utility/m, 'and says fresh:' );
	is( read_file("$dir/perl/jawn-utility/jawn-utility"), $first, 'leaving the binary in place' );

	my $future = time + 30;
	utime( $future, $future, "$dir/engine/crates/jawn-utility/src/lib.rs" ) or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale rebuilds after a crate source changes' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the new build' );
	isnt( read_file("$dir/perl/jawn-utility/jawn-utility"), $first, 'staging a new binary' );
}

done_testing();
