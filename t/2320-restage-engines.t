#!/usr/bin/perl
# tests-for: scripts/restage_engines.pl scripts/jawnos_update.pl lib/JawnOS/Domain/Git.pm lib/JawnOS/Domain/Run.pm lib/JawnOS/Domain/Records2.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Domain/Loader.pm
# covers:    One shared restager (scripts/restage_engines.pl) runs each program's
#            own --if-stale builder behind the same gates every pull path uses:
#            the git watcher, the boot self-update on a version bump, Update now
#            and peer deploy. Only changed programs build, a staged-and-fresh
#            builder is a no-op, a failed or wedged build is reported and exits
#            nonzero, and a program this machine does not run is not built.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Slurp qw(read_file);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/restage_engines.pl";

sub slurp_rel { my $t = read_file("$root/$_[0]"); return defined $t ? $t : '' }

my $restage = slurp_rel('scripts/restage_engines.pl');
my $update  = slurp_rel('scripts/jawnos_update.pl');
my $git     = slurp_rel('lib/JawnOS/Domain/Git.pm');
my $run     = slurp_rel('lib/JawnOS/Domain/Run.pm');
my $records = slurp_rel('lib/JawnOS/Domain/Records2.pm');
my $misc3   = slurp_rel('lib/JawnOS/Controller/manager_misc3.pm');
my $loader  = slurp_rel('lib/JawnOS/Domain/Loader.pm');

# --- the shared list and its gates ------------------------------------------
like( $restage, qr/build_engine\.pl', '--if-stale'/, 'the restager runs the audio engine builder' );
like( $restage, qr/build_video\.pl', '--if-stale'/, 'the restager runs the video engine builder' );
like( $restage, qr/build_web\.pl', '--if-stale'/, 'the restager runs the web/UI host builder' );
like( $restage, qr/build_jawnql\.pl', '--if-stale'/, 'the restager runs the jawnql builder' );
like( $restage, qr/build_jawn_utility\.pl', '--if-stale'/, 'the restager runs the jawn-utility builder' );
like( $restage, qr/build_grep\.pl', '--if-stale'/, 'the restager runs the grep helper builder' );
like( $restage, qr/build_engine\.pl', '--if-stale', '--kernel-vpn'/, 'the restager runs the kernel and VPN builder' );
like( $restage, qr/label => 'kernel and vpn'/, 'as its own gated program beside the audio engine' );
like( $restage, qr/kernel\/Cargo\.toml/, 'gated on the kernel workspace' );
like( $restage, qr/exit 1;/, 'the restager exits nonzero when a build failed' );
like( $restage, qr/built\|fresh/, 'it prints the builder own built:/fresh: line' );
like( $restage, qr/JAWNOS_RESTAGE_TIMEOUT/, 'and bounds one build with JAWNOS_RESTAGE_TIMEOUT' );

# --- every pull path restages -----------------------------------------------
like( $git, qr/restage_engines\.pl', '--if-stale'/, 'the git watcher runs the shared restager after a pull' );
my $update_at = index( $update, "sub restage_programs" );
ok( $update_at >= 0, 'the boot updater has a restage step for a version bump' );
like( $update, qr/restage_engines\.pl', '--if-stale'/, 'and runs the shared restager' );
my $updated_finish = index( $update, "&finish('updated'" );
my $restage_call   = index( $update, "&restage_programs();\n    &finish('updated'" );
ok( $restage_call >= 0 && $restage_call < $updated_finish,
	'after the pull and before it reports the update' );
like( $update, qr/unless \(&version_newer\(\$published, \$mine\)\) \{\s*&restage_programs\(\);/s,
	'and on a current tree too, so a failed or seeded build retries' );
like( $records, qr/&subs::restage_engines\(\$repo\);/, 'Update now restages after its own pull' );
like( $misc3, qr/&subs::restage_engines\(\$repo\);/, 'peer deploy restages before its restart' );
like( $run, qr/^sub restage_engines \{/m, 'the domain helper runs the restager' );
like( $loader, qr/ deps_pending_read restage_engines/,
	'and is in the domain loader' );

# --- functional fixture ------------------------------------------------------
sub write_file {
	my ( $path, $text ) = @_;
	open( my $fh, '>', $path ) or die "$path: $!";
	print $fh $text;
	close $fh;
}

sub fake_builder {
	my ( $dir, $name ) = @_;
	my $path = "$dir/scripts/build_$name.pl";
	open( my $fh, '>', $path ) or die "$path: $!";
	print $fh <<"SH";
#!$^X
use strict; use warnings;
open(my \$log, '>>', "$dir/calls.log") or die \$!;
print \$log "$name \@ARGV\\n";
close \$log;
if ((\$ENV{'FAIL_FOR'} // '') eq '$name') { print STDERR "boom-$name\\n"; exit 3; }
if ((\$ENV{'SLEEP_FOR'} // '') eq '$name') { sleep 30; }
if (-f "$dir/state-$name") { print "fresh: $dir/perl/$name\\n"; }
else { open(my \$s, '>', "$dir/state-$name") or die \$!; close \$s; print "built: $dir/perl/$name\\n"; }
exit 0;
SH
	close $fh;
	chmod( 0755, $path ) or die "chmod $path: $!";
}

sub fixture {
	my $dir = tempdir( CLEANUP => 1 );
	make_path( "$dir/scripts", "$dir/bin", "$dir/home", "$dir/engine", "$dir/perl/audio" );
	copy( $script, "$dir/scripts/restage_engines.pl" ) or die "copy: $!";
	write_file( "$dir/engine/Cargo.toml", "[workspace]\n" );
	for my $name (qw(engine video web jawnql jawn_utility grep)) {
		fake_builder( $dir, $name );
	}
	# A staged audio binary opens the audio gate; video, the hosts and the
	# cargo-only helpers stay unstaged and must not run.
	write_file( "$dir/perl/audio/jawn-audio", "#!/bin/sh\nexit 0\n" );
	chmod( 0755, "$dir/perl/audio/jawn-audio" ) or die $!;
	return $dir;
}

sub run_restage {
	my ( $dir, $args, %env ) = @_;
	my $pid = open( my $fh, '-|' );
	die "fork: $!" unless defined $pid;
	if ( !$pid ) {
		chdir $dir or exit 127;
		$ENV{'CARGO'} = '';
		$ENV{'PATH'}  = "$dir/bin";
		$ENV{'HOME'}  = "$dir/home";
		$ENV{$_} = $env{$_} for keys %env;
		open STDERR, '>&', \*STDOUT or exit 127;
		exec $^X, "$dir/scripts/restage_engines.pl", @{ $args || [] };
		exit 127;
	}
	local $/;
	my $text = <$fh>;
	close $fh;
	return ( $? >> 8, defined $text ? $text : '' );
}

sub calls {
	my ($dir) = @_;
	open( my $fh, '<', "$dir/calls.log" ) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub clear_calls { my ($dir) = @_; unlink "$dir/calls.log"; }

my $dir = fixture();

# 1. only the program this machine runs builds, and only once.
my ( $code, $out ) = run_restage( $dir, [] );
is( $code, 0, 'the first restage succeeds' ) or diag($out);
like( $out, qr/^built: /m, 'the changed audio engine builds' );
my $called = calls($dir);
like( $called, qr/^engine --if-stale$/m, 'the audio builder is asked with --if-stale' );
unlike( $called, qr/^video /m, 'an unstaged video engine is not built' );
unlike( $called, qr/^grep /m, 'and a cargo-only helper without cargo is not built' );
unlike( $called, qr/^web /m, 'nor the web hosts without a staged host' );

# 2. a second pass is a fresh no-op for the builder.
clear_calls($dir);
( $code, $out ) = run_restage( $dir, [] );
is( $code, 0, 'a second restage succeeds' ) or diag($out);
like( $out, qr/^fresh: /m, 'the builder reports fresh when its source did not move' );

# 3. staging a video binary lets the changed video engine build.
clear_calls($dir);
make_path("$dir/perl/video");
write_file( "$dir/perl/video/jawn-video", "#!/bin/sh\nexit 0\n" );
chmod( 0755, "$dir/perl/video/jawn-video" ) or die $!;
( $code, $out ) = run_restage( $dir, [] );
is( $code, 0, 'the restage with a staged video engine succeeds' ) or diag($out);
$called = calls($dir);
like( $called, qr/^video --if-stale$/m, 'the staged video engine builds' );
like( $out, qr/^built: .*perl\/video/m, 'and its built: line is printed' );

# 4. --only runs one program.
clear_calls($dir);
( $code, $out ) = run_restage( $dir, [ '--only', 'video engine' ] );
is( $code, 0, '--only succeeds' ) or diag($out);
$called = calls($dir);
like( $called, qr/^video --if-stale$/m, '--only runs the named program' );
unlike( $called, qr/^engine /m, 'and no other' );

# 5. --check lists without building.
clear_calls($dir);
( $code, $out ) = run_restage( $dir, ['--check'] );
is( $code, 0, '--check succeeds' ) or diag($out);
like( $out, qr/^would build: audio engine$/m, '--check names the program it would build' );
is( calls($dir), '', 'and runs no builder' );

# 6. an unknown --only is refused.
( $code, $out ) = run_restage( $dir, [ '--only', 'nope' ] );
is( $code, 2, 'an unknown --only exits 2' );

# 7. a failed build is reported and exits nonzero.
clear_calls($dir);
( $code, $out ) = run_restage( $dir, [ '--only', 'video engine' ], FAIL_FOR => 'video' );
isnt( $code, 0, 'a failed build exits nonzero' );
like( $out, qr/build failed: video engine \(exit 3\): .*boom-video/s, 'and names the program, exit and output tail' );

# 8. a wedged build is killed at the timeout and reported.
( $code, $out ) = run_restage( $dir, [ '--only', 'video engine' ],
	SLEEP_FOR => 'video', JAWNOS_RESTAGE_TIMEOUT => 1 );
isnt( $code, 0, 'a timed-out build exits nonzero' );
like( $out, qr/build failed: video engine \(timed out after 1s, killed\)/, 'and says it timed out' );

# 9. kernel and vpn: gated on cargo (or a staged artifact) and kernel/Cargo.toml.
{
	my $kdir = fixture();
	unlink "$kdir/engine/Cargo.toml";
	clear_calls($kdir);
	( $code, $out ) = run_restage( $kdir, [] );
	$called = calls($kdir);
	unlike( $called, qr/--kernel-vpn/m, 'no kernel workspace, so the kernel and vpn program is not run' );

	make_path("$kdir/kernel");
	write_file( "$kdir/kernel/Cargo.toml", "[workspace]\n" );
	clear_calls($kdir);
	( $code, $out ) = run_restage( $kdir, [] );
	$called = calls($kdir);
	unlike( $called, qr/--kernel-vpn/m, 'a kernel workspace without cargo or a staged artifact is not built' );

	write_file( "$kdir/bin/cargo", "#!/bin/sh\necho 'cargo 0.0.0'\n" );
	chmod( 0755, "$kdir/bin/cargo" ) or die $!;
	clear_calls($kdir);
	( $code, $out ) = run_restage( $kdir, [] );
	$called = calls($kdir);
	like( $called, qr/^engine --if-stale --kernel-vpn$/m, 'with cargo present the kernel and vpn program runs' );
	like( $out, qr/^built: /m, 'and its built: line is printed' );
	unlike( $called, qr/^engine --if-stale$/m, 'the audio gate stays closed without a staged audio binary' );
}

done_testing();
