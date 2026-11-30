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
use Getopt::Long qw(GetOptions);
use POSIX qw(WNOHANG);
use Time::HiRes qw(sleep time);

# Default paths are repository-relative, so run where the other scripts run.
chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!\n";

my (@paths, $min_bytes, $timeout, $report, $quiet, $write, $lossy, $webp, $strip_all);
$min_bytes = 1024;
$timeout    = 60;
my $usage = "usage: perl scripts/optimize_images.pl [--paths DIR...] [--min-bytes N]\n"
	. "       [--report] [--quiet] [--write] [--lossy] [--webp] [--strip-all] [--timeout N]\n";
my $ok = GetOptions(
	'paths=s@'   => \@paths,
	'min-bytes=i' => \$min_bytes,
	'report'     => \$report,
	'quiet'      => \$quiet,
	'write'      => \$write,
	'lossy'      => \$lossy,
	'webp'       => \$webp,
	'strip-all'  => \$strip_all,
	'timeout=i'  => \$timeout,
	'help|h'     => sub { print $usage; exit 0 },
);
die $usage unless $ok;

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

# Collect PNGs first, sorted and de-duplicated, so a repeated path cannot make
# a file be counted (or compressed) twice.
my (@files, %seen);
for my $path (@paths) {
	unless (-e $path) {
		warn "skip $path: not found\n";
		next;
	}
	if (!-d $path) {
		push @files, $path if -f $path && $path =~ /\.png\z/i && !-l $path;
		next;
	}
	find({
		no_chdir => 1,
		wanted => sub {
			my $name = $File::Find::name;
			return unless -f $name && $name =~ /\.png\z/i;
			return if -l $name;    # replacing a symlink would replace the link itself
			push @files, $name;
		},
	}, $path);
}
@files = sort grep { !$seen{$_}++ } @files;

print STDERR "optimize_images: no .png files under @paths\n" unless @files || $quiet;

my ($considered, $improved, $failed) = (0, 0, 0);
my ($raw_bytes, $new_bytes) = (0, 0);
my ($webp_made, $webp_bytes) = (0, 0);

# The encoded-side flags are fixed here so every file gets the identical recipe.
# ICC is preserved unless --strip-all was asked for; the rest of the metadata is
# dropped either way.
my @meta_flags = $strip_all ? ('-strip') : ('+profile', '!icc');
my @png_flags = (@meta_flags, '-define', 'png:compression-level=9');
push @png_flags, ('-colors', '256') if $lossy;

for my $file (@files) {
	my $size = -s $file;
	next unless defined $size && $size >= $min_bytes;
	$considered++;
	$raw_bytes += $size;

	my $candidate = encode($file, '.png', @png_flags);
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

	# WebP is additive: the PNG stays and keeps its references. Encoding it
	# from the (possibly just rewritten) PNG means the report shows what the
	# .webp would add on top of the lossless pass.
	if ($webp) {
		my $w = encode($file, '.webp', @meta_flags, '-quality', '82');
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
}

unless ($quiet) {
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
	printf "failed: %d\n", $failed if $failed;
	if (!$write) { print "report only; pass --write to replace the files\n" }
	elsif ($lossy) { print "lossy pass complete; the affected pixels were quantised to 256 colours\n" }
	elsif ($webp) { print "the PNGs are still what the templates reference; the .webp files are unused for now\n" }
}

# Encode IN to a temp file in IN's own directory, so the install rename stays on
# one filesystem and is atomic. The temp is removed on every path, including a
# warning; UNLINK covers an abnormal exit while it still exists.
sub encode {
	my ($file, $suffix, @flags) = @_;
	my ($dir) = $file =~ m{^(.*)/[^/]+$};
	$dir = '.' unless defined $dir && length $dir;
	my ($fh, $tmp) = eval {
		tempfile('.optimize-images-XXXXXX', DIR => $dir, SUFFIX => $suffix, UNLINK => 1);
	};
	unless ($fh && $tmp) {
		return { error => 'cannot create a temp file: ' . ($@ || $!) };
	}
	close $fh;
	my ($ok, $why) = run_cmd($timeout, $tool, $file, @flags, $tmp);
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
