#!/usr/bin/perl
# Restage the per-machine build artifacts whose source a pull moved.
#
# One program list and one set of gates for every way a device takes an
# update: the Manager's git watcher (lib/JawnOS/Domain/Git.pm), the boot
# self-update (scripts/jawnos_update.pl) and the Dev panel's Update now and
# peer deploy. Each program keeps its own modular builder and decides for
# itself with --if-stale, so an unchanged program costs a file walk rather
# than a compile, and a machine only builds what it runs. An engine is a
# staged artifact, so a pull that changes engine/ (or kernel/ for the J
# kernel image and VPN engine crates) must never restart onto the previous
# binary.
#
#   perl scripts/restage_engines.pl              # restage whatever moved
#   perl scripts/restage_engines.pl --if-stale   # same (the builders' own mode)
#   perl scripts/restage_engines.pl --check      # list what would run
#   perl scripts/restage_engines.pl --only LABEL # one program (e.g. 'audio engine')
#
# Prints the builder's own `built:`/`fresh:` line for each program that ran and
# a `build failed: ...` line for any failure, then exits nonzero when a build
# failed. $ENV{JAWNOS_RESTAGE_TIMEOUT} bounds one build (default 1800s; a
# slow ARM board's release build of an engine takes longer than the old
# 900s): a wedged cargo must not hold a pull or the boot forever.
use strict;
use warnings;

use File::Spec;
use POSIX ();
use FindBin;

my $root = File::Spec->rel2abs("$FindBin::Bin/..");
chdir $root or die "restage_engines.pl: cannot chdir $root: $!\n";

my $only;
my $check = 0;
for ( my $i = 0; $i < @ARGV; $i++ ) {
	if ( $ARGV[$i] eq '--only' ) {
		$only = $ARGV[ $i + 1 ];
		$i++;
	}
	elsif ( $ARGV[$i] eq '--check' ) { $check = 1 }
	elsif ( $ARGV[$i] eq '--if-stale' ) { 1 }
	elsif ( $ARGV[$i] =~ /^--timeout=(\d+)$/ ) { $ENV{'JAWNOS_RESTAGE_TIMEOUT'} = $1 }
	else {
		print STDERR "usage: $0 [--if-stale] [--check] [--only LABEL]\n";
		exit 2;
	}
}

my $timeout = ( defined $ENV{'JAWNOS_RESTAGE_TIMEOUT'} && $ENV{'JAWNOS_RESTAGE_TIMEOUT'} =~ /\A[1-9][0-9]*\z/ )
	? $ENV{'JAWNOS_RESTAGE_TIMEOUT'} : 1800;
my $home = ( defined $ENV{'HOME'} && length $ENV{'HOME'} ) ? $ENV{'HOME'} : '';

# A Rust toolchain on this machine: $CARGO names it, else cargo on PATH, else
# the person's own ~/.cargo/bin (a desktop launch never sources a shell).
my $rust_cargo = 0;
if ( defined $ENV{'CARGO'} && length $ENV{'CARGO'} && -f $ENV{'CARGO'} && -x $ENV{'CARGO'} ) {
	$rust_cargo = 1;
}
else {
	for my $dir ( split /:/, ( $ENV{'PATH'} // '' ) ) {
		next unless length $dir;
		if ( -f "$dir/cargo" && -x "$dir/cargo" ) { $rust_cargo = 1; last }
	}
	if ( !$rust_cargo && length $home ) {
		my $cargo = "$home/.cargo/bin/cargo";
		$rust_cargo = 1 if -f $cargo && -x $cargo;
	}
}

# whisper.cpp's Vulkan build lives outside the tree but is still a per-machine
# artifact: a machine that has built one restages it when the checkout or the
# build script moved.
my $whisper_src = $ENV{'JAWNOS_WHISPER_SRC'};
$whisper_src = "$home/whisper.cpp" unless defined $whisper_src && length $whisper_src;
my $whisper_marker = "$home/.local/share/jawnos/whisper/whisper-vulkan.json";

# The programs, in the order the git watcher has always restaged them. `gate`
# is the same rule that kept a machine from paying for a program it does not
# run: the engines and C helpers build only where a binary is already staged
# (or, for audio, where there is a sound card), and the cargo-only helpers
# build wherever cargo is present.
my @programs = (
	{
		label => 'audio engine',
		cmd   => [ $^X, './scripts/build_engine.pl', '--if-stale' ],
		gate  => sub {
			( -x './perl/audio/jawn-audio' || -e '/proc/asound/cards' )
				&& -f './scripts/build_engine.pl' && -f './engine/Cargo.toml'
		},
	},
	# The J kernel image and the VPN engine crates (docs/j-kernel.md,
	# docs/home-vpn-engine.md): built and staged per machine beside the audio
	# engine, but with their own gate so a machine with cargo and the kernel
	# workspace restages them after a pull even without a sound card or a
	# staged audio binary. Each VPN crate builds only once it has landed in
	# kernel/crates.
	{
		label => 'kernel and vpn',
		cmd   => [ $^X, './scripts/build_engine.pl', '--if-stale', '--kernel-vpn' ],
		gate  => sub {
			( $rust_cargo || -f './perl/kernel/jawn-kernel.efi' || -d './perl/vpn' )
				&& -f './scripts/build_engine.pl' && -f './kernel/Cargo.toml'
		},
	},
	{
		label => 'video engine',
		cmd   => [ $^X, './scripts/build_video.pl', '--if-stale' ],
		gate  => sub {
			-x './perl/video/jawn-video'
				&& -f './scripts/build_video.pl' && -f './engine/Cargo.toml'
		},
	},
	{
		label => 'grep helper',
		cmd   => [ $^X, './scripts/build_grep.pl', '--if-stale' ],
		gate  => sub {
			( $rust_cargo || -x './perl/grep/jawnos-grep' )
				&& -f './scripts/build_grep.pl' && -f './scripts/jawnos_grep/Cargo.toml'
		},
	},
	{
		label => 'web/UI engine hosts',
		cmd   => [ $^X, './scripts/build_web.pl', '--if-stale' ],
		gate  => sub {
			( -x './perl/web/jawn-web' || -x './perl/ui/jawn-ui-host' )
				&& -f './scripts/build_web.pl' && -f './engine/Cargo.toml'
		},
	},
	{
		label => 'jawnql engine',
		cmd   => [ $^X, './scripts/build_jawnql.pl', '--if-stale' ],
		gate  => sub {
			( $rust_cargo || -x './perl/jawnql/jawnql' )
				&& -f './scripts/build_jawnql.pl' && -f './engine/Cargo.toml'
		},
	},
	{
		label => 'jawn-utility',
		cmd   => [ $^X, './scripts/build_jawn_utility.pl', '--if-stale' ],
		gate  => sub {
			( $rust_cargo || -x './perl/jawn-utility/jawn-utility' )
				&& -f './scripts/build_jawn_utility.pl' && -f './engine/Cargo.toml'
		},
	},
	{
		label => 'whisper vulkan',
		cmd   => [ $^X, './scripts/whisper_build.pl', '--if-stale' ],
		gate  => sub {
			-f $whisper_marker && -d $whisper_src
				&& -f "$whisper_src/CMakeLists.txt"
				&& -f './scripts/whisper_build.pl'
		},
	},
	{
		label => 'sco helper',
		cmd   => [ $^X, './scripts/build_sco.pl', '--if-stale' ],
		gate  => sub {
			-x './perl/sco/sco_helper'
				&& -f './scripts/build_sco.pl' && -f './perl/sco/sco_helper.c'
		},
	},
	{
		label => 'compositor',
		cmd   => [ 'sh', './desktop/compositor/build.sh', '--if-stale' ],
		gate  => sub {
			-x './desktop/compositor/build/jawnos-compositor'
				&& -f './desktop/compositor/build.sh'
		},
	},
	{
		label => 'lock UI',
		cmd   => [ 'sh', './desktop/compositor/build-lock.sh', '--if-stale' ],
		gate  => sub {
			-x './desktop/compositor/build/jawnos-lock-ui'
				&& -f './desktop/compositor/build-lock.sh'
		},
	},
	# The phone's rust engines are the Android runtime part (libjawn_audio.so,
	# libjawn_ui.so), built on the builder box and published in jawnrt.json; the
	# phone cannot compile them, so its "build" is installing the published part
	# into its runtime prefix (the script itself skips on a non-Android host).
	{
		label => 'android engine part',
		cmd   => [ $^X, './scripts/runtime_engine_part_sync.pl', '--if-stale' ],
		gate  => sub { -f './scripts/runtime_engine_part_sync.pl' },
	},
);

if ( defined $only && !grep { $_->{'label'} eq $only } @programs ) {
	print STDERR "restage_engines.pl: no program named '$only'\n";
	exit 2;
}

# Run one builder in its own session with stdout and stderr merged into a pipe,
# drained until EOF or the deadline; a wedged cargo is killed with its whole
# process group so it cannot freeze a pull nor orphan onto the pipe. Returns
# (exit code or 124 for a timeout, captured output).
sub run_bounded {
	my ( $limit, @cmd ) = @_;
	pipe( my $out_r, my $out_w ) or return ( 127, '' );
	my $pid = fork();
	return ( 127, '' ) unless defined $pid;
	if ( !$pid ) {
		close $out_r;
		eval { POSIX::setsid() };
		open( STDOUT, '>&', $out_w ) or POSIX::_exit(127);
		open( STDERR, '>&', $out_w ) or POSIX::_exit(127);
		close $out_w;
		exec @cmd or POSIX::_exit(127);
	}
	close $out_w;
	require IO::Select;
	my $select   = IO::Select->new($out_r);
	my $output   = '';
	my $timed_out = 0;
	my $deadline = time + $limit;
	while (1) {
		my $remaining = $deadline - time;
		if ( $remaining <= 0 ) { $timed_out = 1; last }
		next unless $select->can_read( $remaining < 1 ? $remaining : 1 );
		my $chunk = '';
		my $read  = sysread( $out_r, $chunk, 8192 );
		last if !defined $read || $read == 0;
		$output .= $chunk;
	}
	close $out_r;
	if ($timed_out) {
		kill 'TERM', -$pid, $pid;
		my $grace  = time + 5;
		my $reaped = 0;
		while ( time < $grace ) {
			my $got = waitpid( $pid, POSIX::WNOHANG() );
			if ( $got == $pid ) { $reaped = 1; last }
			select undef, undef, undef, 0.05;
		}
		unless ($reaped) {
			kill 'KILL', -$pid, $pid;
			waitpid( $pid, 0 );
		}
		return ( 124, $output );
	}
	waitpid( $pid, 0 );
	my $status = $?;
	my $code = $status == 0 ? 0
		: ( POSIX::WIFEXITED($status) ? POSIX::WEXITSTATUS($status) : 255 );
	return ( $code, $output );
}

sub tail_of {
	my ($text) = @_;
	my @lines = grep { /\S/ } split /\n/, ( defined $text ? $text : '' );
	return '(no output)' unless @lines;
	my @last = @lines > 3 ? @lines[-3 .. -1] : @lines;
	my $tail = join(' ', map { my $l = $_; $l =~ s/^\s+|\s+$//g; $l } @last);
	return substr( $tail, 0, 400 );
}

my @failed;
for my $prog (@programs) {
	next if defined $only && $prog->{'label'} ne $only;
	next unless $prog->{'gate'}->();
	if ($check) {
		print "would build: $prog->{'label'}\n";
		next;
	}
	my ( $code, $out ) = run_bounded( $timeout, @{ $prog->{'cmd'} } );
	my @lines = grep { /\S/ } split /\n/, ( defined $out ? $out : '' );
	if ( $code == 124 ) {
		print "build failed: $prog->{'label'} (timed out after ${timeout}s, killed): "
			. tail_of($out) . "\n";
		push @failed, $prog->{'label'};
	}
	elsif ( $code != 0 ) {
		print "build failed: $prog->{'label'} (exit $code): " . tail_of($out) . "\n";
		push @failed, $prog->{'label'};
	}
	else {
		my ($line) = reverse grep { /^(?:built|fresh):/ } @lines;
		print "$line\n" if defined $line;
	}
}

if (@failed) {
	print 'build failed: ' . scalar(@failed) . ' program(s): ' . join(', ', @failed) . "\n";
	exit 1;
}
exit 0;
