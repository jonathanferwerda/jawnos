#!/usr/bin/perl
# Precompress the public CSS/JS and publish a content token for the web app.
#
# Run this after a pull so the first page load after an update does not pay the
# gzip cost and the browser can cache the assets under a token that changes only
# when the bytes do.
#
#   perl scripts/compress_assets.pl --if-stale
#   perl scripts/compress_assets.pl --report
#   perl scripts/compress_assets.pl --root /srv/jawnos --cache DIR --manifest FILE
#
# Contract:
#   Sources       public/css/**/*.css and public/js/**/*.js under --root,
#                 excluding *.gz. Files below --min-bytes get no sidecar but do
#                 take part in the content token (the token follows every byte
#                 the server could serve, not only the ones worth compressing).
#   Sidecar       <cache>/<public-relative path>.gz, so
#                 public/css/manager.css -> <cache>/css/manager.css.gz.
#   Manifest      one line, a 32-character lowercase hex MD5. It hashes, in
#                 sorted public-relative path order,
#                 "<public-relative>\0<file bytes>" for every source, then
#                 "perl/language.pl\0<its bytes>" last (a new language string
#                 changes the token).
#
# Modes:
#   (default)     compress every source and recompute the manifest.
#   --if-stale    compress a source only when its sidecar is missing or older
#                 than the source; recompute the manifest only when some source
#                 or perl/language.pl is newer than it. A no-op run stats only.
#   --force       rewrite every sidecar and the manifest regardless of mtime.
#
# --dry-run writes nothing (and never creates the cache directory). --report
# prints one line per source plus raw/gzip/saved totals; otherwise one summary
# line. --quiet suppresses successful output.
#
# Every write is a temp file in the destination directory followed by rename,
# so a reader never sees a half-written sidecar. Nothing is ever written under
# public/.

use strict;
use warnings;

use Digest::MD5 ();
use File::Basename qw(dirname);
use File::Find ();
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempfile);
use Getopt::Long qw(GetOptions);
use IO::Compress::Gzip qw($GzipError);

my %opt = (
	root         => '.',
	'if-stale'   => 0,
	force        => 0,
	'dry-run'    => 0,
	report       => 0,
	quiet        => 0,
	'min-bytes'  => 1024,
);

my $ok = GetOptions(
	'root=s'      => \$opt{root},
	'cache=s'     => \$opt{cache},
	'manifest=s'  => \$opt{manifest},
	'if-stale'    => \$opt{'if-stale'},
	'force'       => \$opt{force},
	'dry-run'     => \$opt{'dry-run'},
	'report'      => \$opt{report},
	'quiet'       => \$opt{quiet},
	'min-bytes=i' => \$opt{'min-bytes'},
	'help|h'      => sub { usage(); exit 0 },
);
unless ($ok) {
	usage('bad options');
	exit 1;
}

my $home = defined $ENV{HOME} ? $ENV{HOME} : '';
if (!defined $opt{cache} || !defined $opt{manifest}) {
	fail('HOME is not set; pass --cache and --manifest') unless length $home;
}
$opt{cache}    = File::Spec->catdir($home, '.president', 'asset_gz')        if !defined $opt{cache};
$opt{manifest} = File::Spec->catfile($home, '.president', 'asset_version')  if !defined $opt{manifest};

fail('--min-bytes must be zero or greater') if $opt{'min-bytes'} < 0;

ensure_dir($opt{cache}) unless $opt{'dry-run'};

my $root     = $opt{root};
my $public   = File::Spec->catdir($root, 'public');
my $language = File::Spec->catfile($root, 'perl', 'language.pl');

my @sources = collect_sources($public, $opt{quiet});

# The manifest follows mtime for --if-stale: reading every byte on a no-op run
# would defeat the purpose. A missing manifest, or a source newer than it, means
# recompute.
my $manifest_mtime = mtime_of($opt{manifest});
my $need_manifest;
if ($opt{force} || !defined $manifest_mtime) {
	$need_manifest = 1;
} elsif ($opt{'if-stale'}) {
	$need_manifest = 0;
	for my $source (@sources) {
		if ($source->{mtime} > $manifest_mtime) {
			$need_manifest = 1;
			last;
		}
	}
	if (!$need_manifest && -f $language) {
		my $language_mtime = mtime_of($language);
		$need_manifest = 1 if defined $language_mtime && $language_mtime > $manifest_mtime;
	}
} else {
	$need_manifest = 1;
}

my @plan;
my ($compressed, $raw_total, $gz_total) = (0, 0, 0);

for my $source (@sources) {
	my $sidecar = File::Spec->catfile($opt{cache}, split(m{/}, $source->{rel})) . '.gz';
	my $sidecar_mtime = mtime_of($sidecar);
	my $stale = $opt{force} || !defined $sidecar_mtime || $source->{mtime} > $sidecar_mtime;
	my $small = $source->{size} < $opt{'min-bytes'};
	my $write = !$small && ($opt{'if-stale'} ? $stale : 1);

	my $entry = {
		%$source,
		sidecar => $sidecar,
		stale   => $stale,
		small   => $small,
		write   => $write,
		gzbytes => undef,
	};
	push @plan, $entry;

	next unless $write;

	if ($opt{'dry-run'}) {
		$entry->{gzbytes} = gzip_bytes_in_memory($source->{path});
	} else {
		compress_file($source->{path}, $sidecar);
		$entry->{gzbytes} = -s $sidecar;
		$entry->{gzbytes} = 0 if !defined $entry->{gzbytes};
	}
	$compressed++;
	$raw_total += $source->{size};
	$gz_total  += $entry->{gzbytes};
}

my $manifest_action = 'unchanged';
if ($need_manifest) {
	my $hex = compute_manifest(\@sources, $language);
	if (!$opt{'dry-run'}) {
		write_manifest($opt{manifest}, $hex);
	}
	$manifest_action = ($opt{'dry-run'} ? 'would update ' : 'updated ') . $hex;
}

if ($opt{report}) {
	for my $entry (@plan) {
		if ($entry->{small}) {
			printf "skip   %s  %d bytes (under %d)\n",
				$entry->{rel}, $entry->{size}, $opt{'min-bytes'};
			next;
		}
		if (!$entry->{write}) {
			my $existing = -s $entry->{sidecar};
			$existing = 0 if !defined $existing;
			printf "fresh  %s  %d -> %d bytes\n", $entry->{rel}, $entry->{size}, $existing;
			next;
		}
		printf "%s %s  %d -> %d bytes\n",
			($opt{'dry-run'} ? 'would ' : 'gzip  '),
			$entry->{rel}, $entry->{size}, $entry->{gzbytes};
	}
	my $saved = $raw_total - $gz_total;
	$saved = 0 if $saved < 0;
	printf "total  %d file(s), %d -> %d bytes (saved %d)\n",
		$compressed, $raw_total, $gz_total, $saved;
}

if (!$opt{quiet}) {
	my $verb = $opt{'dry-run'} ? 'would compress' : 'compressed';
	if ($compressed) {
		my $saved = $raw_total - $gz_total;
		$saved = 0 if $saved < 0;
		printf "%s: %s %d asset(s), %d -> %d bytes (saved %d); manifest %s\n",
			$0, $verb, $compressed, $raw_total, $gz_total, $saved, $manifest_action;
	} else {
		printf "%s: nothing to compress; manifest %s\n", $0, $manifest_action;
	}
}

exit 0;

# ---------------------------------------------------------------- subroutines

sub usage {
	my $error = shift;
	my $stream = defined $error ? \*STDERR : \*STDOUT;
	print {$stream} "$0: $error\n" if defined $error;
	print {$stream} "usage: $0 [--root DIR] [--cache DIR] [--manifest FILE]\n"
		. "          [--if-stale | --force] [--dry-run] [--report] [--quiet]\n"
		. "          [--min-bytes N]\n";
}

sub fail {
	print STDERR "$0: @_\n";
	exit 1;
}

sub mtime_of {
	my $file = shift;
	my @stat = stat $file;
	return @stat ? $stat[9] : undef;
}

sub ensure_dir {
	my $dir = shift;
	return if -d $dir;
	eval { make_path($dir) };
	my $error = $@;
	if ($error) {
		chomp $error;
		fail("cannot create $dir: $error");
	}
	fail("cannot create $dir") unless -d $dir;
}

sub collect_sources {
	my ($public, $quiet) = @_;
	my @found;

	for my $sub (qw(css js)) {
		my $dir = File::Spec->catdir($public, $sub);
		my $suffix = $sub eq 'css' ? qr/\.css$/i : qr/\.js$/i;
		unless (-d $dir) {
			print STDERR "$0: note: source dir $dir is missing\n" unless $quiet;
			next;
		}
		File::Find::find({
			no_chdir => 1,
			wanted => sub {
				my $name = $File::Find::name;
				return unless -f $name;
				return if $name =~ /\.gz$/i;
				return unless $name =~ $suffix;
				my $rel = File::Spec->abs2rel($name, $public);
				$rel =~ tr{\\}{/};
				my @stat = stat $name;
				return unless @stat;
				push @found, {
					rel   => $rel,
					path  => $name,
					size  => $stat[7],
					mtime => $stat[9],
				};
			},
		}, $dir);
	}

	return sort { $a->{rel} cmp $b->{rel} } @found;
}

# Stream the source through gzip into a same-directory temp file, then rename.
# The temp file never becomes the visible sidecar; the rename is atomic.
sub compress_file {
	my ($source, $sidecar) = @_;
	my $dir = dirname($sidecar);
	ensure_dir($dir);

	my ($tmp_fh, $tmp);
	eval { ($tmp_fh, $tmp) = tempfile('.asset-XXXXXX', DIR => $dir, UNLINK => 0) };
	my $error = $@;
	if ($error) {
		chomp $error;
		fail("cannot create a temp file in $dir: $error");
	}
	close $tmp_fh;

	my $gz = IO::Compress::Gzip->new($tmp, -Level => 9)
		or do { unlink $tmp; fail("cannot gzip $source: $GzipError") };

	open(my $in, '<:raw', $source)
		or do { unlink $tmp; fail("cannot read $source: $!") };
	while (1) {
		my $read = read($in, my $buffer, 65536);
		if (!defined $read) {
			close $in;
			unlink $tmp;
			fail("cannot read $source: $!");
		}
		last unless $read;
		if (!$gz->write($buffer)) {
			close $in;
			unlink $tmp;
			fail("cannot write $tmp: $GzipError");
		}
	}
	close $in;
	if (!$gz->close) {
		unlink $tmp;
		fail("cannot finish $tmp: $GzipError");
	}

	chmod 0644, $tmp;
	if (!rename($tmp, $sidecar)) {
		my $error = $!;
		unlink $tmp;
		fail("cannot rename $tmp to $sidecar: $error");
	}
}

# Dry-run needs a size without writing anywhere.
sub gzip_bytes_in_memory {
	my $source = shift;
	my $out = '';
	my $gz = IO::Compress::Gzip->new(\$out, -Level => 9)
		or fail("cannot gzip $source: $GzipError");
	open(my $in, '<:raw', $source) or fail("cannot read $source: $!");
	while (1) {
		my $read = read($in, my $buffer, 65536);
		fail("cannot read $source: $!") unless defined $read;
		last unless $read;
		$gz->write($buffer) or fail("cannot gzip $source: $GzipError");
	}
	close $in;
	$gz->close or fail("cannot finish gzip for $source: $GzipError");
	return length $out;
}

sub compute_manifest {
	my ($sources, $language) = @_;
	my $md5 = Digest::MD5->new;
	for my $source (@$sources) {
		$md5->add($source->{rel});
		$md5->add("\0");
		open(my $in, '<:raw', $source->{path})
			or fail("cannot read $source->{path}: $!");
		my $bytes = $md5->addfile($in);
		fail("cannot read $source->{path}: $!") unless defined $bytes;
		close $in;
	}
	if (-f $language) {
		$md5->add('perl/language.pl');
		$md5->add("\0");
		open(my $in, '<:raw', $language)
			or fail("cannot read $language: $!");
		my $bytes = $md5->addfile($in);
		fail("cannot read $language: $!") unless defined $bytes;
		close $in;
	}
	return $md5->hexdigest;
}

sub write_manifest {
	my ($manifest, $hex) = @_;
	my $dir = dirname($manifest);
	ensure_dir($dir);

	my ($tmp_fh, $tmp);
	eval { ($tmp_fh, $tmp) = tempfile('.assetver-XXXXXX', DIR => $dir, UNLINK => 0) };
	my $error = $@;
	if ($error) {
		chomp $error;
		fail("cannot create a temp file in $dir: $error");
	}
	binmode $tmp_fh;
	print {$tmp_fh} "$hex\n"
		or do { close $tmp_fh; unlink $tmp; fail("cannot write $tmp: $!") };
	close $tmp_fh
		or do { unlink $tmp; fail("cannot close $tmp: $!") };

	chmod 0644, $tmp;
	if (!rename($tmp, $manifest)) {
		my $error = $!;
		unlink $tmp;
		fail("cannot rename $tmp to $manifest: $error");
	}
}
