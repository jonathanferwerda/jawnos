# tests-for: scripts/build_web.pl engine/crates/jawn-ui/src/bin/jawn_ui_host.rs engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web/src/bin/jawn_web_console.rs engine/crates/jawn-ui/Cargo.toml engine/crates/jawn-web/Cargo.toml engine/crates/jawn-ui/examples/coordinator.rs
# covers:    the optional host build for the web/UI engines: --check, a missing
#            toolchain, a fake cargo build of the bins with the wayland/jawnjs
#            features (including the JS console host), and --if-stale rebuilding
#            only when a crate moved.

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
my $host = "$root/engine/crates/jawn-web-host";
my $script = "$root/scripts/build_web.pl";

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
	return capture( $^X, "$dir/scripts/build_web.pl", @args );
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
if [ "\$1" = "build" ]; then
	echo "\$*" >> "$log"
	profile=debug
	for arg in "\$@"; do
		[ "\$arg" = "--release" ] && profile=release
	done
	bin=""
	while [ \$# -gt 0 ]; do
		if [ "\$1" = "--bin" ]; then shift; bin="\$1"; fi
        if [ "\$1" = "--example" ]; then shift; bin="\$1"; subdir="examples"; fi
		shift
	done
	[ -n "\$bin" ] || exit 2
	[ -n "\$CARGO_TARGET_DIR" ] || exit 2
	mkdir -p "\$CARGO_TARGET_DIR/\$profile/\$subdir" || exit 1
	path="\$CARGO_TARGET_DIR/\$profile/\$subdir/\$bin"
	printf '#!/bin/sh\\necho "fake-%s-%%s"\\n' "\$bin" "\$profile" > "\$path" || exit 1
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
	make_path(
		"$dir/scripts",
		"$dir/engine/crates/jawn-ui/src",
		"$dir/engine/crates/jawn-web/src",
		"$dir/engine/crates/jawn-web-host/src",
		"$dir/engine/crates/jawnjs/src",
	);
	copy( $script, "$dir/scripts/build_web.pl" ) or die "copy: $!";
	open( my $man, '>', "$dir/engine/Cargo.toml" ) or die $!;
	print {$man} "[package]\nname = \"fixture\"\nversion = \"0.0.0\"\nedition = \"2021\"\n";
	close $man;
	for my $crate (qw(jawn-ui jawn-web jawn-web-host jawnjs)) {
		open( my $lib, '>', "$dir/engine/crates/$crate/src/lib.rs" ) or die $!;
		print {$lib} "pub fn fixture() {}\n";
		close $lib;
	}
	return $dir;
}

# --- --check, both ways ------------------------------------------------------
{
	my $dir = fixture();
	my ( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 1, '--check says the hosts are missing when nothing is staged' );
	like( $out, qr/^missing: .*jawn-web/m, 'and names the web host' );
	like( $out, qr/^missing: .*jawn-web-console/m, 'and the JS console host' );
	like( $out, qr/^missing: .*jawn-ui-host/m, 'and the UI host' );
	ok( !-e "$dir/perl/web/jawn-web", '--check builds nothing' );
	ok( !-e "$dir/perl/web/jawn-web-console", 'and stages no console host' );

	make_path( "$dir/perl/web", "$dir/perl/ui" );
	for my $path ( "$dir/perl/web/jawn-web", "$dir/perl/web/jawn-web-console", "$dir/perl/ui/jawn-ui-host", "$dir/perl/ui/jawn-ui-coordinator" ) {
		open( my $fh, '>', $path ) or die $!;
		print {$fh} "#!/bin/sh\nexit 0\n";
		close $fh;
		chmod 0755, $path;
	}
	( $status, $out ) = run_in( $dir, '--check' );
	is( $status, 0, '--check accepts both staged hosts' );
	like( $out, qr/^built: .*jawn-ui-host/m, 'and reports the UI host' );
	like( $out, qr/^built: .*jawn-web\n/m, 'and the web host' );
	like( $out, qr/^built: .*jawn-web-console/m, 'and the JS console host' );
like( $out, qr/^built: .*jawn-ui-coordinator/m, 'and the coordinator host' );
}

# --- no toolchain is an ordinary answer -------------------------------------
{
	my $dir  = fixture();
	my $gone = File::Spec->catfile( $dir, 'no-such-cargo' );
	my ( $status, $out, $err );
	{
		local $ENV{'CARGO'} = $gone;
		( $status, $out, $err ) = run_in($dir);
	}
	is( $status, 0, 'a build with no toolchain skips instead of failing' );
	like( $out . $err, qr/skip: no Rust toolchain/, 'and says the hosts are optional' );
	ok( !-e "$dir/perl/web/jawn-web", 'and stages nothing' );
	ok( !-e "$dir/perl/web/jawn-web-console", 'and stages no console host' );
}

# --- a fake cargo builds and stages both hosts -------------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	my ( $status, $stdout, $stderr ) = run_in($dir);
	is( $status, 0, 'the default build stages both hosts' ) or diag( $stdout . $stderr );
	ok( -x "$dir/perl/ui/jawn-ui-host", 'the UI host is staged executable' );
    ok( -x "$dir/perl/ui/jawn-ui-coordinator", 'the coordinator host is staged executable' );
	ok( -x "$dir/perl/web/jawn-web", 'the web host is staged executable' );
	ok( -x "$dir/perl/web/jawn-web-console", 'the JS console host is staged executable' );
	like( $stdout, qr/^built: .*jawn-ui-host/m, 'and the script says where the UI host landed' );
	like( $stdout, qr/^built: .*jawn-web/m, 'and the web host' );
	like( $stdout, qr/^built: .*jawn-web-console/m, 'and the JS console host' );

	open( my $log, '<', "$dir/cargo-args.log" ) or die $!;
	my $args = do { local $/; <$log> };
	close $log;
	like( $args, qr/-p jawn-ui --bin jawn-ui-host --features wayland/,
		'the UI host builds with the wayland feature' );
    like( $args, qr/-p jawn-ui --example coordinator --features wayland/, 'the coordinator example builds with the wayland feature' );
	like( $args, qr/-p jawn-web --bin jawn-web --features wayland,jawnjs(?:,x11)?/,
		'the web host builds with the wayland feature and the jawnjs backend' );
	like( read_file($script), qr/features => \$web_features/,
		'the web host feature list adds x11 when libX11 is available' );
	like( $args, qr/-p jawn-web --bin jawn-web-console --features jawnjs/,
		'the JS console host builds with the jawnjs backend' );
}

# --- --if-stale rebuilds only when a crate moved -----------------------------
{
	my $dir   = fixture();
	my $cargo = fake_cargo($dir);
	my $ware  = tempdir( CLEANUP => 1 );
	local $ENV{'CARGO'}            = $cargo;
	local $ENV{'CARGO_TARGET_DIR'} = $ware;

	my ( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale builds when nothing is staged' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and says built:' );
	my $web_first = ( stat "$dir/perl/web/jawn-web" )[1];
	my $console_first = ( stat "$dir/perl/web/jawn-web-console" )[1];
	my $ui_first  = ( stat "$dir/perl/ui/jawn-ui-host" )[1];

	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale accepts the hosts it just staged' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^fresh: .*jawn-web/m, 'and says fresh: for the web host' );
	like( $stdout, qr/^fresh: .*jawn-web-console/m, 'and fresh: for the JS console host' );
	like( $stdout, qr/^fresh: .*jawn-ui-host/m, 'and the UI host' );
	is( ( stat "$dir/perl/web/jawn-web" )[1], $web_first, 'leaving the web host in place' );
	is( ( stat "$dir/perl/web/jawn-web-console" )[1], $console_first, 'leaving the JS console host in place' );
	is( ( stat "$dir/perl/ui/jawn-ui-host" )[1], $ui_first, 'and the UI host' );

	my $future = time + 30;
	utime( $future, $future, "$dir/engine/crates/jawn-web-host/src/lib.rs" ) or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale rebuilds after a jawn-web source changes' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the new build' );
	isnt( ( stat "$dir/perl/web/jawn-web" )[1], $web_first, 'staging a new web host' );
	isnt( ( stat "$dir/perl/web/jawn-web-console" )[1], $console_first, 'and a new JS console host' );
	isnt( ( stat "$dir/perl/ui/jawn-ui-host" )[1], $ui_first, 'and a new UI host' );

	# A jawnjs runtime change is linked into the web host (feature jawnjs), so
	# it must make the staged hosts stale too (job 00000447).
	my $web_js = ( stat "$dir/perl/web/jawn-web" )[1];
	utime( $future, $future, "$dir/engine/crates/jawnjs/src/lib.rs" ) or die "utime: $!";
	( $status, $stdout, $stderr ) = run_in( $dir, '--if-stale' );
	is( $status, 0, '--if-stale rebuilds after a jawnjs source changes' ) or diag( $stdout . $stderr );
	like( $stdout, qr/^built: /m, 'and reports the jawnjs rebuild' );
	isnt( ( stat "$dir/perl/web/jawn-web" )[1], $web_js, 'staging a new web host for the runtime change' );
}

done_testing();
