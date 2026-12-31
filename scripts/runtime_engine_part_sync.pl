#!/usr/bin/perl
# Install the published Android engine runtime part into this device's prefix.
#
# The phone cannot compile Rust: its Android engines (libjawn_audio.so,
# libjawn_ui.so) are built by the builder box - scripts/mobile_build.pl runs
# scripts/runtime_engine_part.pl and publishes the `engine` part in jawnrt.json
# whenever engine inputs change - and the Android app installs that part at
# process start (JawnRuntime.syncParts). This script lets the tree itself do
# the same after a pull/restart (scripts/restage_engines.pl runs it), so a
# phone picks up a new rust engine without waiting for an app restart.
#
#   perl scripts/runtime_engine_part_sync.pl --if-stale   # install when newer
#   perl scripts/runtime_engine_part_sync.pl --check      # report only
#
# Prints `fresh: <lib>` when the installed part matches the published pin,
# `built: <lib>` when it just installed it, and `skip: ...` (exit 0) on a
# machine that is not an Android runtime device. $ENV{JAWNOS_ANDROID_PREFIX}
# overrides the prefix (otherwise $ENV{PREFIX} or $ENV{HOME}/../usr);
# $ENV{JAWNOS_JAWNRT_MANIFEST} and $ENV{JAWNOS_JAWNRT_BASE} override the
# manifest and download base (a path or URL), so tests can point at fixtures.
use strict;
use warnings;

# Manifest and marker values decoded from JSON are character strings: decode
# the manifest bytes as UTF-8 and give the outputs a UTF-8 layer so they encode
# on the way out instead of warning "Wide character in print".
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Digest::SHA qw(sha256_hex);
use File::Basename qw(dirname);
use File::Copy ();
use File::Path ();
use File::Spec;
use File::Temp qw(tempdir);
use IO::Uncompress::Unzip qw($UnzipError);
use JSON::PP ();

my $check = grep { $_ eq '--check' } @ARGV;

my $BASE_URL = 'https://github.com/jonathanferwerda/jawnos/releases/download/releases/';
my $manifest_src = $ENV{'JAWNOS_JAWNRT_MANIFEST'} // ( $BASE_URL . 'jawnrt.json' );
my $download_base = $ENV{'JAWNOS_JAWNRT_BASE'} // $BASE_URL;

# --- the Android runtime prefix ---------------------------------------------
sub find_prefix {
	for my $candidate ( $ENV{'JAWNOS_ANDROID_PREFIX'}, $ENV{'PREFIX'} ) {
		next unless defined $candidate && length $candidate;
		return File::Spec->rel2abs($candidate) if -f "$candidate/.jawnrt-version";
	}
	if ( defined $ENV{'HOME'} && length $ENV{'HOME'} ) {
		my $candidate = "$ENV{'HOME'}/../usr";
		return File::Spec->rel2abs($candidate) if -f "$candidate/.jawnrt-version";
	}
	return undef;
}

my $prefix = find_prefix();
unless ( defined $prefix ) {
	print "skip: not an Android runtime prefix\n";
	exit 0;
}

sub abi_name {
	my $machine = `uname -m 2>/dev/null` // '';
	chomp $machine;
	return 'aarch64' if $machine =~ /^(?:aarch64|arm64)$/;
	return 'x86_64'  if $machine =~ /^(?:x86_64|amd64)$/;
	return $machine;
}
my $abi = ( defined $ENV{'JAWNOS_ANDROID_ABI'} && length $ENV{'JAWNOS_ANDROID_ABI'} )
	? $ENV{'JAWNOS_ANDROID_ABI'} : abi_name();

# --- small fetch/copy helpers ------------------------------------------------
sub read_source {
	my ($src) = @_;
	$src = $manifest_src unless defined $src;
	return undef unless defined $src && length $src;
	if ( $src =~ m{^https?://}i ) {
		my $tmp = tempdir( CLEANUP => 1 ) . '/fetch';
		return undef if system( 'curl', '-fsSL', '--connect-timeout', '8', '--max-time', '40',
			'-o', $tmp, $src ) != 0;
		open( my $fh, '<', $tmp ) or return undef;
		local $/;
		my $text = <$fh>;
		close $fh;
		return $text;
	}
	open( my $fh, '<', $src ) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

sub fetch_file {
	my ( $src, $dest ) = @_;
	if ( $src =~ m{^https?://}i ) {
		return system( 'curl', '-fsSL', '--connect-timeout', '8', '--max-time', '300',
			'-o', $dest, $src ) == 0 ? 1 : 0;
	}
	return File::Copy::copy( $src, $dest ) ? 1 : 0;
}

# Read the installed part's marker (version=/sha256=/path= lines).
sub read_marker {
	my ($path) = @_;
	my %m = ( path => [] );
	open( my $fh, '<', $path ) or return undef;
	while ( my $line = <$fh> ) {
		chomp $line;
		if ( $line =~ /^([a-z0-9_]+)=(.*)$/ ) {
			my ( $k, $v ) = ( $1, $2 );
			if ( $k eq 'path' ) { push @{ $m{'path'} }, $v }
			else { $m{$k} = $v }
		}
	}
	close $fh;
	return \%m;
}

# Unpack one part archive into the prefix (entries are prefix-relative, e.g.
# lib/libjawn_audio.so). Regular files only: a part carries libraries, and the
# Java installer unpacks it the same way.
sub unpack_part {
	my ( $zip_path, $dest ) = @_;
	my $zip = IO::Uncompress::Unzip->new($zip_path)
		or return ( 0, "cannot open archive: $UnzipError" );
	my $status;
	for ( $status = 1; $status > 0; $status = $zip->nextStream() ) {
		my $name = $zip->getHeaderInfo()->{'Name'} // '';
		next unless length $name;
		$name =~ s{^\./}{};
		next if $name =~ m{/$};
		return ( 0, "unsafe archive path: $name" )
			if $name =~ m{(?:^|/)\.\.(?:/|$)} || $name =~ m{^/};
		my $out = File::Spec->catfile( $dest, $name );
		my $parent = dirname($out);
		File::Path::make_path($parent) unless -d $parent;
		write_entry( $zip, $out );
	}
	$zip->close();
	return ( 1, '' );
}

sub write_entry {
	my ( $zip, $out ) = @_;
	my $tmp = "$out.part-tmp.$$";
	open( my $fh, '>', $tmp ) or die "cannot write $tmp: $!\n";
	binmode $fh;
	my ( $buf, $n );
	while ( ( $n = $zip->read($buf) ) > 0 ) { print $fh $buf }
	close $fh or die "cannot close $tmp: $!\n";
	chmod( 0755, $tmp );
	rename( $tmp, $out ) or do { unlink $tmp; die "cannot replace $out: $!\n" };
}

# --- main --------------------------------------------------------------------
my $text = read_source($manifest_src);
unless ( defined $text && length $text ) {
	print "skip: cannot read the runtime manifest ($manifest_src)\n";
	exit 0;
}
my $manifest = eval { JSON::PP->new->utf8->decode($text) };
unless ( ref $manifest eq 'HASH' && ref $manifest->{'parts'} eq 'HASH' ) {
	print "skip: the runtime manifest has no parts\n";
	exit 0;
}
my $pin = $manifest->{'parts'}{$abi}{'engine'};
unless ( ref $pin eq 'HASH' && $pin->{'file'} && $pin->{'sha256'} ) {
	print "skip: the runtime manifest pins no $abi engine part\n";
	exit 0;
}

my $want_sha     = $pin->{'sha256'};
my $want_version = $pin->{'version'} // '';
my $marker_path  = File::Spec->catfile( $prefix, '.jawnrt-part-engine' );
my $marker       = read_marker($marker_path);
my $have_sha     = $marker ? ( $marker->{'sha256'} // '' ) : '';
my $have_version = $marker ? ( $marker->{'version'} // '' ) : '';

my $first = 'lib/libjawn_audio.so';
if ( ref $pin->{'provides'} eq 'ARRAY' && @{ $pin->{'provides'} } ) {
	$first = $pin->{'provides'}->[0];
	$first =~ s{^usr/}{};
}
my $lib = File::Spec->catfile( $prefix, $first );

if ( lc($have_sha) eq lc($want_sha)
	&& ( !length $want_version || $have_version eq $want_version ) ) {
	print "fresh: $lib\n";
	exit 0;
}

if ($check) {
	print "stale: engine part $want_version (installed " . ( $have_version || 'none' ) . ")\n";
	exit 0;
}

my $work = tempdir( CLEANUP => 1 );
my $file = $pin->{'file'};
my $src = ( $download_base =~ m{^https?://}i )
	? ( $download_base . $file )
	: File::Spec->catfile( $download_base, $file );
my $zip_path = "$work/$file";
unless ( fetch_file( $src, $zip_path ) ) {
	print "build failed: cannot download engine part $file\n";
	exit 1;
}
if ( $pin->{'size'} && ( -s $zip_path || 0 ) != $pin->{'size'} ) {
	print "build failed: engine part $file has size " . ( -s $zip_path || 0 )
		. " (want $pin->{'size'})\n";
	exit 1;
}
my $got_sha = do {
	open( my $fh, '<:raw', $zip_path ) or die "$zip_path: $!\n";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	sha256_hex($bytes);
};
if ( lc($got_sha) ne lc($want_sha) ) {
	print "build failed: engine part $file failed its sha256 (want $want_sha, got $got_sha)\n";
	exit 1;
}

my ( $ok, $err ) = unpack_part( $zip_path, $prefix );
unless ($ok) {
	print "build failed: engine part $file: $err\n";
	exit 1;
}

# Remove the paths the old part owned that the new one no longer lists; a
# provides entry is relative to the runtimes files dir (prefix is files/usr).
my $files_dir = dirname($prefix);
my %keep = map { my $p = $_; $p =~ s{^usr/}{}; $p } @{ $pin->{'provides'}// [] };
if ($marker) {
	for my $old ( @{ $marker->{'path'} } ) {
		my $rel = $old;
		$rel =~ s{^usr/}{};
		next if $keep{$rel};
		my $path = File::Spec->catfile( $files_dir, $old );
		unlink $path if -f $path || -l $path;
	}
}

my $tmp_marker = "$marker_path.tmp.$$";
open( my $mf, '>', $tmp_marker ) or die "$tmp_marker: $!\n";
print {$mf} "version=$want_version\nsha256=$want_sha\n";
print {$mf} "path=$_\n" for @{ $pin->{'provides'} // [] };
close $mf or die "$tmp_marker: $!\n";
rename( $tmp_marker, $marker_path )
	or do { unlink $tmp_marker; die "cannot replace $marker_path: $!\n" };

print "built: $lib\n";
exit 0;
