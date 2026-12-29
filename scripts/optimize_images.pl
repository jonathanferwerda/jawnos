#!/usr/bin/perl
# optimize_images.pl - recompress PNGs in place with ImageMagick.
#
# The tree ships ~560 tracked PNGs under public/images and public/icons, and the
# radar tiles under public/radar are generated locally. Most were saved with a
# low zlib level, so a lossless recompress at level 9 normally shrinks them
# without changing a pixel, a filename or a reference. none of optipng, oxipng,
# pngquant or zopflipng is installed on the house box; ImageMagick is, and
# `+profile '!icc' -define png:compression-level=9` is its lossless recipe. ICC
# is kept by default: `-strip` removes it too, and a colour-managed icon could
# then render differently. --strip-all is the smaller, riskier choice.
#
#   perl scripts/optimize_images.pl
#       report only: what would improve, and by how much. No PNG is changed
#       (candidates are encoded to temp files and removed).
#   perl scripts/optimize_images.pl --write
#       replace each improved PNG. A candidate is written to a temp file in the
#       same directory and renamed over the original only when it begins with
#       the PNG magic bytes and is strictly smaller. The file mode is kept.
#   perl scripts/optimize_images.pl --write --report
#       one line per file, then the totals.
#   perl scripts/optimize_images.pl --write --lossy
#       also quantise to 256 colours. This is lossy and is never the default.
#   perl scripts/optimize_images.pl --write --strip-all
#       also drop the ICC profile. Smaller, but a colour-managed render may move;
#       the default keeps ICC and drops only the other metadata.
#   perl scripts/optimize_images.pl --write --webp
#       write a .webp beside each PNG (quality 82). The PNG is kept. Templates
#       and JS still reference the PNG, so nothing breaks, but nothing reads the
#       .webp until a caller is changed to prefer it.
#   perl scripts/optimize_images.pl --webp-cache ~/.president/asset_webp
#       write a lossless .webp into a cache directory, mirroring public/... .
#       The app serves it to a browser that accepts image/webp, so the reference
#       (the PNG) never changes and a lossless encode cannot move a pixel. A
#       fresh sidecar is skipped unless --force; --report shows the per-file win.
#   perl scripts/optimize_images.pl --webp-cache DIR --webp-cache-only
#       refresh only the mirror: no PNG is decoded or rewritten, so a pull hook
#       pays a stat per image instead of an ImageMagick run.
#
# Paths default to public/images public/icons public/radar. --paths may be
# repeated, or followed by several directories or PNG files. Only .png files
# are touched; symlinks are skipped. A machine without ImageMagick says so and
# exits 0, so a deploy host that lacks it does not fail a run.
#
# Exit status is 0 unless the setup itself is wrong (a bad option). A file that
# will not decode, or whose candidate is not a valid PNG, is a warning and the
# run continues with the next file.

use strict;
use warnings;

use FindBin;
use File::Find qw(find);
use File::Temp qw(tempfile);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use File::Spec;
use File::Slurp qw(read_file write_file);
use Digest::MD5 qw(md5_hex);
use Cwd qw(getcwd);
use Getopt::Long qw(GetOptions);
use POSIX qw(WNOHANG);
use Time::HiRes qw(sleep time);

my (@paths, $min_bytes, $timeout, $report, $quiet, $write, $lossy, $webp, $strip_all, $webp_cache, $webp_cache_only, $force, $root);
$min_bytes = 1024;
$timeout    = 60;
$root       = "$FindBin::Bin/..";
my $usage = "usage: perl scripts/optimize_images.pl [--paths DIR...] [--min-bytes N]\n"
	. "       [--report] [--quiet] [--write] [--lossy] [--webp] [--strip-all]\n"
	. "       [--webp-cache DIR] [--webp-cache-only] [--force] [--root DIR] [--timeout N]\n";
my $ok = GetOptions(
	'paths=s@'   => \@paths,
	'min-bytes=i' => \$min_bytes,
	'report'     => \$report,
	'quiet'      => \$quiet,
	'write'      => \$write,
	'lossy'      => \$lossy,
	'webp'       => \$webp,
	'strip-all'  => \$strip_all,
	'webp-cache=s' => \$webp_cache,
	'webp-cache-only' => \$webp_cache_only,
	'force'      => \$force,
	'root=s'     => \$root,
	'timeout=i'  => \$timeout,
	'help|h'     => sub { print $usage; exit 0 },
);
die $usage unless $ok;
die "--webp-cache-only needs --webp-cache DIR\n"
	if $webp_cache_only && !(defined $webp_cache && length $webp_cache);

# Default paths are repository-relative, so run where the other scripts run.
$root = File::Spec->rel2abs($root);
chdir $root or die "cannot find the jawnos root ($root): $!\n";
$root = getcwd();
$webp_cache = File::Spec->rel2abs($webp_cache) if defined $webp_cache && length $webp_cache;

# `--paths a b` leaves b in @ARGV after Getopt::Long has taken a; a repeated
# --paths arrives in @paths. Accept both spellings, then fall back to defaults.
push @paths, @ARGV;
@paths = qw(public/images public/icons public/radar) unless @paths;
$min_bytes = 0 if $min_bytes < 0;
$timeout   = 0 if $timeout < 0;    # 0 means no per-file timeout

warn "warning: --lossy quantises to 256 colours; pixels will change\n" if $lossy;
warn "warning: --webp (quality 82) is lossy; the PNG itself is kept\n" if $webp;
warn "warning: --strip-all removes the ICC profile; a colour-managed render may move\n" if $strip_all;

# Find ImageMagick without a shell. `magick` is ImageMagick 7; a 6 install only
# has `convert`, and takes the same IN ... OUT arguments.
sub which {
	my ($name) = @_;
	return (-x $name ? $name : undef) if $name =~ m{/};
	for my $dir (split /:/, $ENV{'PATH'} || '') {
		next unless length $dir;
		my $path = "$dir/$name";
		return $path if -f $path && -x _;
	}
	return undef;
}

my $tool = which('magick') || which('convert');
unless ($tool) {
	print "optimize_images: no ImageMagick (magick or convert) on PATH; nothing to do\n";
	exit 0;
}

# ImageMagick's internal SVG renderer ignores clip-path (and mask), so a clipped
# plate rasterizes with opaque corners. Prefer an external SVG rasterizer that
# honours clipping when one is installed: rasterize to a PNG and let ImageMagick
# encode the WebP from that. Fall back to ImageMagick when neither is present.
my $rsvg_tool = which('rsvg-convert');
my $gdk_tool  = which('gdk-pixbuf-thumbnailer');
my $svg_raster_tool = $rsvg_tool ? 'rsvg-convert'
	: $gdk_tool ? 'gdk-pixbuf-thumbnailer'
	: 'imagemagick';

# Collect PNGs and the icon-set SVGs first, sorted and de-duplicated, so a
# repeated path cannot make a file be counted (or compressed) twice. The SVGs
# only feed the WebP cache: they are never rewritten as PNGs.
my (@files, %seen);
for my $path (@paths) {
	unless (-e $path) {
		warn "skip $path: not found\n";
		next;
	}
	if (!-d $path) {
		push @files, $path if -f $path && $path =~ /\.(?:png|svg)\z/i && !-l $path;
		next;
	}
	find({
		no_chdir => 1,
		wanted => sub {
			my $name = $File::Find::name;
			return unless -f $name && $name =~ /\.(?:png|svg)\z/i;
			return if -l $name;    # replacing a symlink would replace the link itself
			push @files, $name;
		},
	}, $path);
}
@files = sort grep { !$seen{$_}++ } @files;

print STDERR "optimize_images: no .png or .svg files under @paths\n" unless @files || $quiet;

my ($considered, $improved, $failed) = (0, 0, 0);
my ($raw_bytes, $new_bytes) = (0, 0);
my ($webp_made, $webp_bytes) = (0, 0);
my ($webp_cache_made, $webp_cache_bytes, $webp_cache_kept) = (0, 0, 0);

# The encoded-side flags are fixed here so every file gets the identical recipe.
# ICC is preserved unless --strip-all was asked for; the rest of the metadata is
# dropped either way.
my @meta_flags = $strip_all ? ('-strip') : ('+profile', '!icc');
my @png_flags = (@meta_flags, '-define', 'png:compression-level=9');
push @png_flags, ('-colors', '256') if $lossy;

for my $file (@files) {
	my ($size, $mtime) = (stat $file)[7, 9];
	next unless defined $size && $size >= $min_bytes;
	my $is_svg = $file =~ /\.svg\z/i;

	# --webp-cache-only refreshes the mirror and skips the PNG pass entirely:
	# a pull hook must not decode 4,000 images to learn that none moved. An SVG
	# only feeds the cache below; the PNG pass and the .webp sidecar would
	# replace or sit beside a vector source they must never rewrite.
	if (!$webp_cache_only && !$is_svg) {
		$considered++;
		$raw_bytes += $size;

		my $candidate = encode($file, '.png', undef, [], @png_flags);
		if ($candidate->{'error'}) {
			warn "skip $file: $candidate->{'error'}\n";
			$failed++;
			$new_bytes += $size;
			next;
		}
		my $candidate_size = $candidate->{'size'};
		my $valid = png_magic($candidate->{'path'});
		my $better = $valid && $candidate_size < $size;

		if ($better) {
			if ($write) {
				if (install($candidate->{'path'}, $file, $file)) {
					$improved++;
					$new_bytes += $candidate_size;
				} else {
					$failed++;
					$new_bytes += $size;
				}
			} else {
				$improved++;
				$new_bytes += $candidate_size;
				unlink $candidate->{'path'};
			}
		} else {
			$new_bytes += $size;
			unlink $candidate->{'path'};
			unless ($valid) {
				warn "skip $file: candidate is not a PNG\n";
				$failed++;
			}
		}

		if ($report && !$quiet) {
			if ($better) {
				printf "%s\t%d -> %d\t%d saved\t%.1f%%\n",
					$file, $size, $candidate_size, $size - $candidate_size,
					$size ? 100 * ($size - $candidate_size) / $size : 0;
			} elsif ($valid) {
				printf "%s\t%d\tunchanged\n", $file, $size;
			}
		}
	}

	# WebP is additive: the PNG stays and keeps its references. Encoding it
	# from the (possibly just rewritten) PNG means the report shows what the
	# .webp would add on top of the lossless pass. An SVG has no beside-the-source
	# .webp: its raster belongs only in the content-negotiation cache below.
	if ($webp && !$is_svg) {
		my $w = encode($file, '.webp', undef, [], @meta_flags, '-quality', '82');
		if ($w->{'error'}) {
			warn "webp skip $file: $w->{'error'}\n";
		} elsif (!webp_magic($w->{'path'})) {
			warn "webp skip $file: encoder produced no WebP\n";
			unlink $w->{'path'};
		} else {
			(my $target = $file) =~ s/\.png\z/.webp/i;
			my $wsize = $w->{'size'};
			if ($wsize < -s $file) {
				if ($write) {
					if (install($w->{'path'}, $target, $file)) {
						$webp_made++;
						$webp_bytes += $wsize;
					}
				} else {
					$webp_made++;
					$webp_bytes += $wsize;
					unlink $w->{'path'};
				}
				printf "webp %s\t%d -> %d\n", $target, -s $file, $wsize
					if $report && !$quiet;
			} else {
				unlink $w->{'path'};
			}
		}
	}

	# The content-negotiation cache: a lossless WebP the app serves when a
	# browser sends Accept: image/webp. The reference (the .png or the SVG)
	# never changes and a lossless encode cannot move a pixel; a PNG candidate
	# that would grow is dropped. An SVG is different: its 1 KB source is tiny
	# and the raster is what the renderer needs, so the WebP is written even when
	# it is larger than the vector. This is a cache, not an inventory edit, so
	# naming --webp-cache writes it; --write still governs the PNG replacement.
	if (defined $webp_cache && length $webp_cache) {
		my $rel = File::Spec->abs2rel(File::Spec->rel2abs($file), $root);
		my $target = "$webp_cache/$rel.webp";
		my $sig = "$target.sig";
		# A checkout moves mtimes but not bytes. The fingerprint is the source's
		# content, so a pull that touched no art keeps every sidecar; on a keep
		# the sidecar's clock is moved with the source, because the runtime's
		# only guard is an mtime comparison.
		my ($current_mtime) = (stat $file)[9];
		$mtime = $current_mtime if defined $current_mtime;
		my $fingerprint = source_fingerprint($file);
		my $stored = -s $sig ? (eval { read_file($sig) } // '') : '';
		$stored =~ s/\s+\z// if defined $stored;
		my ($target_size, $target_mtime) = (-f $target) ? (stat $target)[7, 9] : ();
		if (!$force && $target_size && length $fingerprint
			&& defined $stored && $stored eq $fingerprint) {
			if (defined $mtime && (!defined $target_mtime || $target_mtime < $mtime)) {
				utime($mtime, $mtime, $target);
			}
			$webp_cache_kept++;
		}
		else {
			my $temp_dir = dirname($target);
			make_path(dirname($target));
			my @cache_flags = ('-define', 'webp:lossless=true');
			# An icon-set SVG is rendered at its display/2x size; the 512-square
			# intrinsic is four times more pixels than the desk ever draws. A clipped
			# SVG needs a clipPath-aware rasterizer (ImageMagick's internal renderer
			# ignores clip-path and leaves the plate corners opaque); with no such
			# tool, fall back to ImageMagick with -background none before the input
			# so the plate's rounded corners stay transparent.
			my $raster_png = $is_svg ? rasterize_svg($file, 128, $temp_dir) : undef;
			push @cache_flags, ('-resize', '128x128') if $is_svg && !defined $raster_png;
			my @cache_pre = (!$is_svg || defined $raster_png) ? () : ('-background', 'none');
			my $w = encode(defined $raster_png ? $raster_png : $file, '.webp',
				$temp_dir, \@cache_pre, @cache_flags);
			unlink $raster_png if defined $raster_png;
			if ($w->{'error'}) {
				warn "webp-cache skip $file: $w->{'error'}\n";
			}
			elsif (!webp_magic($w->{'path'})) {
				warn "webp-cache skip $file: encoder produced no WebP\n";
				unlink $w->{'path'};
			}
			elsif (!$is_svg && $w->{'size'} >= $size) {
				unlink $w->{'path'};
				# The candidate would grow, and any old sidecar is for older bytes:
				# drop both so the runtime falls back to the PNG.
				unlink $target;
				unlink $sig;
				$webp_cache_kept++;
			}
			else {
				my $wsize = $w->{'size'};
				if (install($w->{'path'}, $target, $file)) {
					eval { write_file($sig, $fingerprint . "\n") };
					$webp_cache_made++;
					$webp_cache_bytes += $wsize;
				}
				printf "webp-cache %s\t%d -> %d\n", $target, $size, $wsize
					if $report && !$quiet;
			}
		}
	}
}

unless ($quiet) {
	if (!$webp_cache_only) {
		my $saved = $raw_bytes - $new_bytes;
		printf "files considered: %d\n", $considered;
		printf "files improved: %d%s\n", $improved, $write ? '' : ' (would be)';
		printf "raw bytes: %d\n", $raw_bytes;
		printf "new bytes: %d\n", $new_bytes;
		printf "bytes saved: %d\n", $saved;
		printf "percent: %.2f%%\n", $raw_bytes ? 100 * $saved / $raw_bytes : 0;
		if ($webp) {
			printf "webp files: %d%s, %d bytes\n", $webp_made, $write ? '' : ' (would be)', $webp_bytes;
		}
	}
	if (defined $webp_cache && length $webp_cache) {
		printf "webp cache: %d, %d bytes", $webp_cache_made, $webp_cache_bytes;
		printf ", %d kept", $webp_cache_kept if $webp_cache_kept;
		print "\n";
	}
	printf "failed: %d\n", $failed if $failed;
	if (!$webp_cache_only) {
		if (!$write) { print "report only; pass --write to replace the files\n" }
		elsif ($lossy) { print "lossy pass complete; the affected pixels were quantised to 256 colours\n" }
		elsif ($webp) { print "the PNGs are still what the templates reference; the .webp files are unused for now\n" }
	}
}

# Encode IN to a temp file in IN's own directory, so the install rename stays on
# one filesystem and is atomic. The temp is removed on every path, including a
# warning; UNLINK covers an abnormal exit while it still exists.
sub encode {
	my ($file, $suffix, $temp_dir, $pre, @flags) = @_;
	$pre = [] unless ref $pre eq 'ARRAY';
	my ($dir) = $file =~ m{^(.*)/[^/]+$};
	$dir = '.' unless defined $dir && length $dir;
	$dir = $temp_dir if defined $temp_dir && length $temp_dir;
	my ($fh, $tmp) = eval {
		tempfile('.optimize-images-XXXXXX', DIR => $dir, SUFFIX => $suffix, UNLINK => 1);
	};
	unless ($fh && $tmp) {
		return { error => 'cannot create a temp file: ' . ($@ || $!) };
	}
	close $fh;
	my ($ok, $why) = run_cmd($timeout, $tool, @{$pre}, $file, @flags, $tmp);
	unless ($ok) {
		unlink $tmp;
		return { error => "ImageMagick failed ($why)" };
	}
	my $size = -s $tmp;
	unless (defined $size && $size > 0) {
		unlink $tmp;
		return { error => 'ImageMagick wrote an empty file' };
	}
	return { path => $tmp, size => $size };
}

# Run a list command with a bounded wall clock. A decompression bomb must not
# hang the whole inventory. No shell is involved, so a filename cannot be
# interpreted as syntax.
sub run_cmd {
	my ($limit, @cmd) = @_;
	my $pid = fork();
	return (0, 'fork failed: ' . $!) unless defined $pid;
	if (!$pid) {
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		exec { $cmd[0] } @cmd or POSIX::_exit(127);
	}

	my $started = time;
	my $status;
	my $timed_out = 0;
	while (1) {
		my $got = waitpid($pid, WNOHANG);
		if ($got == $pid) { $status = $?; last }
		if ($got == -1)   { $status = 0;  last }
		if ($limit > 0 && time - $started > $limit) {
			$timed_out = 1;
			kill 'TERM', $pid;
			my $waited = 0;
			while ($waited < 2) {
				sleep 0.1;
				$waited += 0.1;
				my $again = waitpid($pid, WNOHANG);
				if ($again == $pid) { $status = $?; last }
				if ($again == -1)   { $status = 0;  last }
			}
			unless (defined $status) {
				kill 'KILL', $pid;
				waitpid($pid, 0);
				$status = $?;
			}
			last;
		}
		sleep 0.02;
	}
	return (0, "${limit}s timeout") if $timed_out;
	return (1, '') if $status == 0;
	return (0, 'exit ' . ($status >> 8));
}

# Only the eight-byte signature is checked here, as the recipe promises. The
# candidate is strictly smaller than the original before it is installed.
sub png_magic {
	my ($path) = @_;
	open(my $fh, '<', $path) or return 0;
	binmode $fh;
	my $buf = '';
	my $got = read($fh, $buf, 8);
	close $fh;
	return defined $got && $got == 8 && $buf eq "\x89PNG\r\n\x1a\n" ? 1 : 0;
}

sub webp_magic {
	my ($path) = @_;
	open(my $fh, '<', $path) or return 0;
	binmode $fh;
	my $buf = '';
	my $got = read($fh, $buf, 12);
	close $fh;
	return defined $got && $got == 12
		&& substr($buf, 0, 4) eq 'RIFF'
		&& substr($buf, 8, 4) eq 'WEBP' ? 1 : 0;
}

# The cache's freshness key. A checkout rewrites mtimes, so an mtime compare
# re-encodes art whose bytes did not move; a content digest is a read, not an
# ImageMagick run. An unreadable source returns '' and forces a re-encode.
sub source_fingerprint {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return '' unless defined $bytes;
	my $fingerprint = length($bytes) . ':' . md5_hex($bytes);
	# The SVG raster recipe is part of the freshness key: a recipe change (such
	# as fixing the transparent background) must retire sidecars built by the
	# old one even though the vector's bytes did not move.
	if ($path =~ /\.svg\z/i) {
		# An SVG that clips needs a clipPath-aware rasterizer; name the tool in the
		# key so installing one later retires sidecars the ImageMagick fallback
		# built, while SVGs without clipping keep the old marker and stay cached.
		my $clips = $bytes =~ /clip-path/ ? 1 : 0;
		if ($clips && $svg_raster_tool ne 'imagemagick') {
			$fingerprint .= ':svg-raster-2-' . $svg_raster_tool;
		} else {
			$fingerprint .= ':svg-raster-1';
		}
	}
	return $fingerprint;
}

# Rasterize an SVG to a PNG for the WebP cache with a clipPath-aware tool, or
# return undef so the caller falls back to the ImageMagick encode.
sub rasterize_svg {
	my ($file, $size, $temp_dir) = @_;
	return undef if $svg_raster_tool eq 'imagemagick';
	my ($fh, $tmp) = eval {
		tempfile('.optimize-images-svg-XXXXXX', DIR => $temp_dir, SUFFIX => '.png', UNLINK => 1);
	};
	return undef unless $fh && $tmp;
	close $fh;
	my ($ok, $why);
	if ($svg_raster_tool eq 'rsvg-convert') {
		my ($w, $h) = svg_target_dims($file, $size);
		($ok, $why) = run_cmd($timeout, $rsvg_tool, '-w', $w, '-h', $h, '-o', $tmp, $file);
	} else {
		($ok, $why) = run_cmd($timeout, $gdk_tool, '-s', $size, $file, $tmp);
	}
	unless ($ok && -s $tmp && png_magic($tmp)) {
		unlink $tmp;
		return undef;
	}
	return $tmp;
}

# The SVG's own aspect ratio fit inside a $size-square box, for rsvg-convert's
# -w/-h. Falls back to a square when the root has no usable dimensions.
sub svg_target_dims {
	my ($file, $size) = @_;
	open(my $fh, '<:raw', $file) or return ($size, $size);
	my $head = '';
	read($fh, $head, 4096);
	close $fh;
	my ($aw, $ah);
	if ($head =~ /<svg\b[^>]*\bwidth=["']([\d.]+)(?:px)?["'][^>]*\bheight=["']([\d.]+)(?:px)?["']/i) {
		($aw, $ah) = ($1, $2);
	} elsif ($head =~ /<svg\b[^>]*\bviewBox=["']\s*[-\d.]+\s+[-\d.]+\s+([\d.]+)\s+([\d.]+)/i) {
		($aw, $ah) = ($1, $2);
	}
	return ($size, $size) unless $aw && $ah && $aw > 0 && $ah > 0;
	my $scale = $size / ($aw > $ah ? $aw : $ah);
	my $w = int($aw * $scale + 0.5) || 1;
	my $h = int($ah * $scale + 0.5) || 1;
	return ($w, $h);
}

# Move the candidate into place, keeping the mode of the file it replaces (for
# a .webp, the PNG beside it). rename is atomic on one filesystem; a failure
# leaves the original untouched.
sub install {
	my ($tmp, $dest, $mode_from) = @_;
	my @st = stat($mode_from);
	chmod($st[2] & 07777, $tmp) if @st;
	chown($st[4], $st[5], $tmp) if @st && $> == 0;
	unless (rename($tmp, $dest)) {
		warn "cannot replace $dest: $!\n";
		unlink $tmp;
		return 0;
	}
	return 1;
}
