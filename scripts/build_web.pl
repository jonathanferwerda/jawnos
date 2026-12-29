#!/usr/bin/perl
# Build the JawnOS web/UI engine hosts and stage them as perl/web/jawn-web and
# perl/ui/jawn-ui-host; the JS console REPL is staged as
# perl/web/jawn-web-console and the wayland coordinator example as
# perl/ui/jawn-ui-coordinator.
#
# They are optional like the audio and video engines: a machine with no Rust
# toolchain simply has no host binary. The source is tracked; the staged
# binaries and Cargo's scratch dir are not.
#
#   perl scripts/build_web.pl              # build and stage both hosts
#   perl scripts/build_web.pl --check      # report whether they are staged
#   perl scripts/build_web.pl --if-stale   # build only when the crates moved
#   perl scripts/build_web.pl --debug      # build without --release
#
# --if-stale is what a pull and a supervisor start call: the staged binaries
# are build artifacts, and a tree that moved must not keep the previous host.
# It answers `fresh:` (exit 0) when both binaries are at least as new as every
# file that affects them (engine/Cargo.toml, Cargo.lock, crates/jawn-ui and
# crates/jawn-web).
#
# $ENV{CARGO} names the toolchain (default `cargo` on PATH), and
# $ENV{CARGO_TARGET_DIR} is honoured so a test can build into a scratch folder.
use strict;
use warnings;

use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempfile);
use Digest::SHA qw(sha256_hex);
use FindBin;

my $root     = File::Spec->rel2abs("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $web_out  = "$root/perl/web/jawn-web";
my $console_out = "$root/perl/web/jawn-web-console";
my $ui_out   = "$root/perl/ui/jawn-ui-host";
my $coord_out = "$root/perl/ui/jawn-ui-coordinator";
my $check    = grep { $_ eq '--check' } @ARGV;
my $if_stale = grep { $_ eq '--if-stale' } @ARGV;
my $debug    = grep { $_ eq '--debug' } @ARGV;
# The jawn-web host opens a Wayland toplevel by default and an X11 window on an
# X11 session when libX11 is available; keep the X11 feature optional so a
# machine with Wayland-only headers still builds the host.
my $web_features = 'wayland,jawnjs';
if ( $^O ne 'MSWin32' ) {
	my $x11_ok = system('pkg-config --exists x11 2>/dev/null') == 0;
	if ( !$x11_ok ) {
		for my $lib ( '/usr/lib/libX11.so', '/usr/lib/x86_64-linux-gnu/libX11.so' ) {
			if ( !$x11_ok && ( -e $lib || -e "$lib.6" ) ) { $x11_ok = 1 }
		}
	}
	$web_features .= ',x11' if $x11_ok;
}

if ($check) {
	my $missing = 0;
	for my $out ( $ui_out, $web_out, $console_out, $coord_out ) {
		if ( -x $out ) {
			print "built: $out\n";
		}
		else {
			print "missing: $out\n";
			$missing = 1;
		}
	}
	exit( $missing ? 1 : 0 );
}

# The newest file that can change either staged binary. A missing source tree
# is 0, which makes --if-stale build (and then fail honestly) rather than call
# a binary that has no source fresh.
sub newest_source_mtime {
	my $newest = 0;
	my @roots = grep { -e $_ }
		( "$root/engine/Cargo.toml", "$root/engine/Cargo.lock",
		  "$root/engine/crates/jawn-ui", "$root/engine/crates/jawn-web",
		  "$root/engine/crates/jawn-web-core", "$root/engine/crates/jawn-web-text",
		  "$root/engine/crates/jawn-web-net", "$root/engine/crates/jawn-web-leaf",
		  "$root/engine/crates/jawn-web-dom", "$root/engine/crates/jawn-web-a11y", "$root/engine/crates/jawn-web-shims", "$root/engine/crates/jawn-web-host",
		  "$root/engine/crates/jawnjs" );
	foreach my $path (@roots) {
		if ( -d $path ) {
			File::Find::find(
				{
					no_chdir => 1,
					wanted   => sub {
						return unless -f $_;
						return if $File::Find::name =~ m{/target/};
						my $mtime = ( stat($_) )[9];
						$newest = $mtime if defined $mtime && $mtime > $newest;
					},
				},
				$path
			);
		}
		else {
			my $mtime = ( stat($path) )[9];
			$newest = $mtime if defined $mtime && $mtime > $newest;
		}
	}
	return $newest;
}

if ($if_stale) {
	my $source = newest_source_mtime();
	if ( -x $web_out && -x $ui_out && -x $console_out && -x $coord_out ) {
		my $web_mtime = ( stat($web_out) )[9] || 0;
		my $ui_mtime  = ( stat($ui_out) )[9]  || 0;
		my $console_mtime = ( stat($console_out) )[9] || 0;
		if ( !$source || ( $web_mtime >= $source && $ui_mtime >= $source && $console_mtime >= $source && ( ( stat($coord_out) )[9] || 0 ) >= $source ) ) {
			print "fresh: $web_out\n";
			print "fresh: $ui_out\n";
			print "fresh: $console_out\n";
			exit 0;
		}
	}
}

die "no $manifest\n" unless -e $manifest;

my $cargo = ( defined $ENV{'CARGO'} && length $ENV{'CARGO'} ) ? $ENV{'CARGO'} : 'cargo';

# A desktop launch never sources a shell, so ~/.cargo/bin is often not on PATH.
# The same tree that finds the source should find the toolchain installed for it.
if ( $cargo eq 'cargo' ) {
	my $on_path = grep { -x File::Spec->catfile( $_, 'cargo' ) } File::Spec->path;
	my $local   = ( defined $ENV{'HOME'} && length $ENV{'HOME'} )
		? "$ENV{'HOME'}/.cargo/bin/cargo" : '';
	$cargo = $local if !$on_path && length $local && -x $local;
}

# Probe the toolchain before building. A machine without Rust is the ordinary
# case: the hosts are optional and a missing toolchain is a sentence, not a
# shell error in the middle of a pull.
my $banner = '';
{
	my $pid = open( my $probe, '-|', $cargo, '--version' );
	if ( !$pid ) {
		print "skip: no Rust toolchain ($cargo); the web/UI engine hosts are optional\n";
		exit 0;
	}
	$banner = <$probe> // '';
	close $probe;
	if ( $? != 0 ) {
		print "skip: no Rust toolchain ($cargo); the web/UI engine hosts are optional\n";
		exit 0;
	}
}
chomp $banner;
print "$banner\n";

my $target_dir = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
	? $ENV{'CARGO_TARGET_DIR'}
	: File::Spec->catdir( $root, 'engine', 'target' );
my $profile = $debug ? 'debug' : 'release';
my $suffix  = ( $^O eq 'MSWin32' ) ? '.exe' : '';

my @builds = (
	{
		package => 'jawn-ui',
		bin     => 'jawn-ui-host',
		out     => $ui_out,
		label   => 'UI host',
		features => 'wayland',
	},
	{
		package => 'jawn-web',
		bin     => 'jawn-web',
		out     => $web_out,
		label   => 'web engine host',
		# jawnjs is the own dependency-free JS runtime the Manager page runs on;
		# without a backend the host reports `none` and the shell will not open.
		features => $web_features,
	},
	{
		package => 'jawn-web',
		bin     => 'jawn-web-console',
		out     => $console_out,
		label   => 'JS console host',
		# The Terminal runs this REPL in a pty session; it needs only the own
		# jawnjs runtime, not the Wayland adapter.
		features => 'jawnjs',
	},
);

for my $build (@builds) {
	my @cmd = (
		$cargo, 'build',
		'--manifest-path', $manifest,
		'-p', $build->{package},
		'--bin', $build->{bin},
		'--features', $build->{features},
		'-j', '4',
	);
	push @cmd, '--release' unless $debug;
	print "build: @cmd\n";
	system(@cmd) == 0
		or die "cargo build failed (exit " . ( $? >> 8 ) . ") for $build->{bin}\n";

	my $built = File::Spec->catfile( $target_dir, $profile, "$build->{bin}$suffix" );
	die "the build finished but there is no binary at $built\n" unless -f $built;

	my $parent = dirname( $build->{out} );
	make_path($parent) unless -d $parent;
	my ( $tmp_fh, $tmp ) = tempfile( "$build->{bin}.XXXXXX", DIR => $parent, UNLINK => 0 );
	close $tmp_fh;
	if ( !copy( $built, $tmp ) || !chmod( 0755, $tmp ) || !rename( $tmp, $build->{out} ) ) {
		my $err = $!;
		unlink $tmp if -e $tmp;
		die "could not stage $built at $build->{out}: $err\n";
	}
	print "built: $build->{out}\n";

	# A6.4 update cadence: the staged web host gets a manifest sidecar
	# (version, channel, sha256 and size of the staged binary) that the
	# host's update path (update.rs check_staged_host/apply_staged_host_update)
	# verifies before replacing perl/web/jawn-web.
	if ( $build->{bin} eq 'jawn-web' ) {
		my $version = '';
		if ( open my $vfh, '<', "$root/VERSION" ) {
			local $/;
			$version = <$vfh> // '';
			close $vfh;
		}
		$version =~ s/^\s+|\s+$//g;
		my $channel = ( defined $ENV{'JAWN_WEB_CHANNEL'} && length $ENV{'JAWN_WEB_CHANNEL'} )
			? $ENV{'JAWN_WEB_CHANNEL'} : 'working';
		if ( $version =~ /^\d+\.\d+\.\d+$/ && $channel =~ /^(stable|working)$/ ) {
			open my $bfh, '<:raw', $build->{out}
				or die "cannot read $build->{out}: $!\n";
			local $/;
			my $bytes = <$bfh>;
			close $bfh;
			my $digest = sha256_hex($bytes);
			my $size   = length($bytes);
			my $sidecar = "$build->{out}.update";
			my ( $sfh, $tmpm ) = tempfile(
				'jawn-web.update.XXXXXX',
				DIR => dirname($sidecar), UNLINK => 0,
			);
			print $sfh "version=$version channel=$channel sha256=$digest artifact=$build->{bin} size=$size\n";
			close $sfh;
			if ( !rename( $tmpm, $sidecar ) ) {
				my $err = $!;
				unlink $tmpm if -e $tmpm;
				die "could not stage $sidecar: $err\n";
			}
			print "update-manifest: $sidecar (version=$version channel=$channel sha256=",
				substr( $digest, 0, 12 ), " size=$size)\n";
		}
	}
}

# The native coordinator bar is the wayland-gated `coordinator` example, not a
# bin; cargo puts example artifacts under target/<profile>/examples/. It is
# optional like the two hosts above: a machine without Rust already skipped the
# whole build, and a session without the staged file simply does not launch the
# bar (desktop/wayland/jawnos-compositor-session-services).
{
    my @examples = (
        { package => 'jawn-ui', example => 'coordinator', out => $coord_out, label => 'native coordinator host' },
    );
    for my $ex (@examples) {
        my @cmd = (
            $cargo, 'build',
            '--manifest-path', $manifest,
            '-p', $ex->{package},
            '--example', $ex->{example},
            '--features', 'wayland',
            '-j', '4',
        );
        push @cmd, '--release' unless $debug;
        print "build: @cmd\n";
        system(@cmd) == 0
            or die "cargo build failed (exit " . ( $? >> 8 ) . ") for example $ex->{example}\n";

        my $built = File::Spec->catfile( $target_dir, $profile, 'examples', "$ex->{example}$suffix" );
        die "the build finished but there is no example binary at $built\n" unless -f $built;

        my $parent = dirname( $ex->{out} );
        make_path($parent) unless -d $parent;
        my ( $tmp_fh, $tmp ) = tempfile( "$ex->{example}.XXXXXX", DIR => $parent, UNLINK => 0 );
        close $tmp_fh;
        if ( !copy( $built, $tmp ) || !chmod( 0755, $tmp ) || !rename( $tmp, $ex->{out} ) ) {
            my $err = $!;
            unlink $tmp if -e $tmp;
            die "could not stage $built at $ex->{out}: $err\n";
        }
        print "built: $ex->{out}\n";
    }
}
