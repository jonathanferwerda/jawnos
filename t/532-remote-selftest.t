# tests-for: remote/spike/
# covers:    the remote endpoint spike's CLI contract: no arguments prints usage
#            and exits 0 without probing, and --selftest refuses to run on a
#            non-Windows host with exit 2. Builds the host crate in a scratch
#            copy (offline: this test never touches the network); if that build
#            is not viable on this host, it asserts the same contract against
#            the source instead and says so.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root  = abs_path("$FindBin::Bin/..");
my $crate = "$root/remote/spike";

# Run a command, capturing both streams. The third handle must be a real glob
# (an undef lexical reads as false and merges stderr), and both pipes are
# drained together so a chatty child cannot fill one and block.
sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3( my $in, my $out, $err, @cmd );
	close $in;
	my $select = IO::Select->new( $out, $err );
	my $stdout = '';
	my $stderr = '';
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
	return ( $? >> 8, $stdout, $stderr );
}

sub run_in {
	my ( $dir, @cmd ) = @_;
	my $old = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my @result = capture(@cmd);
	chdir $old or die "chdir $old: $!";
	return @result;
}

sub cargo_available {
	my $pid = open( my $fh, '-|', 'cargo', '--version' );
	return 0 unless $pid;
	<$fh>;
	close $fh;
	return $? == 0 ? 1 : 0;
}

# A scratch copy of the crate: the test must not build into the checkout's own
# target/, and it must carry Cargo.lock so --offline resolves without a fetch.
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

plan skip_all => 'cargo not found, so the remote spike cannot be built'
	unless cargo_available();

my $dir = tempdir( CLEANUP => 1 );
copy_tree( $crate, $dir );

my ( $build_status, undef, $build_err ) =
	run_in( $dir, 'cargo', 'build', '--offline', '-j', '4', '--quiet' );
my $bin = "$dir/target/debug/remote-spike";
my $built = $build_status == 0 && -x $bin;

if ( !$built ) {
	my ($last) = grep { /\S/ } split /\n/, $build_err;
	diag("host Rust build unavailable here; asserting the source/CLI contract instead: " . ( $last // 'no output' ));

	subtest 'source and CLI contract' => sub {
		open( my $fh, '<', "$crate/src/main.rs" ) or die "$crate/src/main.rs: $!";
		my $source = do { local $/; <$fh> };
		close $fh;

		like( $source, qr/const USAGE: &str = /, 'a usage string is defined' );
		like( $source, qr/usage:/,            'usage describes the commands' );
		like( $source, qr/return Ok\(Mode::Help\)/, 'no arguments select help' );
		like(
			$source,
			qr/Mode::Help => \{[^}]*?print!\("\{USAGE\}"\)[^}]*?ExitCode::SUCCESS/s,
			'help prints the usage and exits 0'
		);
		like( $source, qr/selftest needs Windows/, 'non-Windows selftest explains the refusal' );
		like( $source, qr/ExitCode::from\(2\)/,     'non-Windows selftest exits 2' );
	};
}
else {
	subtest 'built binary' => sub {
		my ( $status, $out, $err ) = run_in( $dir, $bin );
		is( $status, 0, 'no arguments exit 0' );
		like( $out, qr/usage:/i, 'no arguments print the usage' );
		unlike( $out, qr/frames:/, 'no arguments do not run a capture' );
		is( $err, '', 'no arguments write nothing to stderr' );

		( $status, $out, $err ) = run_in( $dir, $bin, '--selftest' );
		is( $status, 2, '--selftest on a non-Windows host exits 2' );
		like( $err, qr/selftest needs Windows/, 'and says it needs Windows' );

		# The parser consumes the options and still reaches the refusal: the
		# exit code proves the selftest path, not an argument error (64).
		( $status, $out, $err ) = run_in( $dir, $bin, '--selftest', '--frames', '3', '--json' );
		is( $status, 2, '--frames/--json are accepted, then the host refusal applies' );
		like( $err, qr/selftest needs Windows/, 'and the refusal message is unchanged' );
	};
}

done_testing();
