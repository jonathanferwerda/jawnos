#!/usr/bin/perl
# Build scripts/jawnos_grep and stage it as perl/grep/jawnos-grep.
#
# The helper is optional, like perl/sco/sco_helper and the audio/video engines:
# a machine with no Rust toolchain still has jawnos_grep, it just uses the
# exact Perl scanner instead of the fast native prefilter. The source is
# tracked; the staged binary and Cargo's scratch dir are not.
#
#   perl scripts/build_grep.pl              # build and stage
#   perl scripts/build_grep.pl --check      # report whether it is staged
#   perl scripts/build_grep.pl --if-stale   # build only when the crate changed
#   perl scripts/build_grep.pl --debug      # build without --release
#   perl scripts/build_grep.pl --out PATH   # stage somewhere else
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
use FindBin;

my $root     = File::Spec->rel2abs("$FindBin::Bin/..");
my $manifest = "$root/scripts/jawnos_grep/Cargo.toml";
my $out      = "$root/perl/grep/jawnos-grep";
my $check    = grep { $_ eq '--check' } @ARGV;
my $if_stale = grep { $_ eq '--if-stale' } @ARGV;
my $debug    = grep { $_ eq '--debug' } @ARGV;

for ( my $i = 0; $i < @ARGV; $i++ ) {
	if ( $ARGV[$i] eq '--out' ) {
		die "--out wants a path, e.g. --out /tmp/jawnos-grep\n"
			unless defined $ARGV[ $i + 1 ];
		$out = $ARGV[ ++$i ];
	}
}

if ($check) {
	if ( -x $out ) {
		print "built: $out\n";
		exit 0;
	}
	print "missing: $out\n";
	exit 1;
}

# The newest file that can change the staged binary. A missing source tree is
# 0, which makes --if-stale build (and then fail honestly) rather than call a
# binary that has no source fresh.
sub newest_source_mtime {
	my $newest = 0;
	my @roots = grep { -e $_ }
		( "$root/scripts/jawnos_grep/Cargo.toml",
		  "$root/scripts/jawnos_grep/Cargo.lock",
		  "$root/scripts/jawnos_grep/src" );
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
	if ( -x $out ) {
		my $staged = ( stat($out) )[9] || 0;
		if ( !$source || $staged >= $source ) {
			print "fresh: $out\n";
			exit 0;
		}
	}
}

die "no $manifest\n" unless -e $manifest;

my $cargo = ( defined $ENV{'CARGO'} && length $ENV{'CARGO'} ) ? $ENV{'CARGO'} : 'cargo';

# A desktop launch never sources a shell, so ~/.cargo/bin is often not on PATH.
if ( $cargo eq 'cargo' ) {
	my $on_path = grep { -x File::Spec->catfile( $_, 'cargo' ) } File::Spec->path;
	my $local   = ( defined $ENV{'HOME'} && length $ENV{'HOME'} )
		? "$ENV{'HOME'}/.cargo/bin/cargo" : '';
	$cargo = $local if !$on_path && length $local && -x $local;
}

# Probe the toolchain before building: a machine without Rust is ordinary, and
# the caller falls back to exact Perl instead of showing a shell error.
my $banner = '';
{
	my $pid = open( my $probe, '-|', $cargo, '--version' );
	die "no cargo ($cargo): jawnos_grep falls back to the exact Perl scanner\n"
		unless $pid;
	$banner = <$probe> // '';
	close $probe;
	die "no cargo ($cargo): jawnos_grep falls back to the exact Perl scanner\n"
		unless $? == 0;
}
chomp $banner;
print "$banner\n";

my @cmd = ( $cargo, 'build', '--manifest-path', $manifest );
push @cmd, '--release' unless $debug;
print "+ @cmd\n";
die "cargo build failed\n" unless system(@cmd) == 0;

my $target_dir = ( defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'} )
	? $ENV{'CARGO_TARGET_DIR'}
	: File::Spec->catdir( $root, 'scripts', 'jawnos_grep', 'target' );
my $profile = $debug ? 'debug' : 'release';
my $binary  = File::Spec->catfile( $target_dir, $profile, 'jawnos-grep' );
die "cargo reported success but $binary is missing\n" unless -x $binary;

my $out_dir = dirname($out);
make_path($out_dir) unless -d $out_dir;

# A running helper may hold its old image, so stage into a temp file in the same
# directory and rename over the destination.
my ( $tmp_fh, $tmp ) = tempfile( 'jawnos-grep.XXXXXX', DIR => $out_dir, UNLINK => 0 );
close $tmp_fh;
if ( !copy( $binary, $tmp ) || !chmod( 0755, $tmp ) || !rename( $tmp, $out ) ) {
	my $err = $!;
	unlink $tmp if -e $tmp;
	die "cannot stage $out: $err\n";
}
print "built: $out\n";
