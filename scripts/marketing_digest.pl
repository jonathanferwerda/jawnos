#!/usr/bin/perl
# Draft a week's public posts from docs/CHANGELOG.md.
#
# One generated markdown file with a ready-to-edit draft per channel:
# a jawnos.ca / dev.to blog post, a short Bluesky/Mastodon post, a
# supporter update (GitHub Sponsors / Patreon), YouTube title and Shorts
# ideas, and a Reddit/Hacker News angle. Nothing is posted by this
# script: the weekly GitHub Action (.github/workflows/marketing-digest.yml)
# opens a pull request carrying the draft, and merging it after a quick
# edit is the whole weekly marketing routine. Reddit and Hacker News
# drafts are marked human-only -- never autopost there. See
# docs/marketing.md for the playbook.
#
#   perl scripts/marketing_digest.pl [--days N] [--date YYYY-MM-DD]
#       [--changelog FILE] [--out FILE] [--sponsor-url URL] [--stdout] [--force]
#
# Defaults: the 7 days ending today (local date), docs/CHANGELOG.md,
# marketing/drafts/<date>.md under the repo root. A quiet week (no
# entries in the window) writes nothing and exits 0, so the Action
# opens no pull request. An existing --out file is refused without
# --force.

use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use POSIX qw(mktime);
use File::Basename qw(dirname);
use File::Path qw(make_path);

my $root = dirname(__FILE__) . '/..';
my %opt = (
	days        => 7,
	date        => today(),
	changelog   => "$root/docs/CHANGELOG.md",
	sponsor_url => 'https://github.com/sponsors/jonathanferwerda',
);
GetOptions(
	'days=i'        => \$opt{days},
	'date=s'        => \$opt{date},
	'changelog=s'   => \$opt{changelog},
	'out=s'         => \$opt{out},
	'sponsor-url=s' => \$opt{sponsor_url},
	'stdout'        => \$opt{stdout},
	'force'         => \$opt{force},
	'help|?'        => \$opt{help},
) or usage(1);
usage(0) if $opt{help};
die "--days must be positive\n" unless $opt{days} > 0;
die "--date must be YYYY-MM-DD\n" unless $opt{date} =~ /^\d{4}-\d{2}-\d{2}$/;

my $end   = epoch($opt{date});
my $start = $end - ($opt{days} - 1) * 86400;

my @entries = parse_changelog($opt{changelog}, $start, $end);
if (!@entries) {
	print STDERR "marketing_digest: no changelog entries "
		. local_date($start) . " .. $opt{date}; nothing to draft\n";
	exit 0;
}

my $draft = render(\@entries, \%opt);
if ($opt{stdout}) {
	print $draft;
	exit 0;
}

my $out = $opt{out} // "$root/marketing/drafts/$opt{date}.md";
if (-e $out && !$opt{force}) {
	die "$out already exists (use --force to overwrite)\n";
}
make_path(dirname($out));
open my $fh, '>', $out or die "cannot write $out: $!\n";
print {$fh} $draft;
close $fh or die "cannot close $out: $!\n";
print "marketing_digest: wrote $out (" . scalar(@entries) . " entries)\n";

# --- helpers ---------------------------------------------------------------

sub usage {
	my ($code) = @_;
	print <<"USAGE";
Usage: perl scripts/marketing_digest.pl [options]
  --days N          window ending at --date (default 7)
  --date YYYY-MM-DD window end (default today)
  --changelog FILE  (default docs/CHANGELOG.md)
  --out FILE        (default marketing/drafts/<date>.md)
  --sponsor-url URL (default GitHub Sponsors)
  --stdout          print instead of writing
  --force           overwrite an existing --out
USAGE
	exit $code;
}

sub today {
	my @t = localtime;
	return sprintf '%04d-%02d-%02d', $t[5] + 1900, $t[1] + 1, $t[2];
}

sub epoch {
	my ($date) = @_;
	my ($y, $m, $d) = $date =~ /^(\d{4})-(\d{2})-(\d{2})$/;
	my $e = mktime(12, 0, 0, $d, $m - 1, $y - 1900);
	die "invalid date $date\n" unless defined $e;
	return $e;
}

sub local_date {
	my ($e) = @_;
	my @t = localtime($e);
	return sprintf '%04d-%02d-%02d', $t[5] + 1900, $t[1] + 1, $t[2];
}

sub parse_changelog {
	my ($file, $start, $end) = @_;
	open my $fh, '<', $file or die "cannot read $file: $!\n";
	my (@entries, $day);
	while (my $line = <$fh>) {
		chomp $line;
		if ($line =~ /^## (\d{4}-\d{2}-\d{2})\s*$/) {
			$day = $1;
			next;
		}
		next unless defined $day && $line =~ /^-\s+(.*\S)\s*$/;
		my $e = epoch($day);
		next if $e < $start || $e > $end;
		push @entries, { day => $day, text => clean($1) };
	}
	close $fh;
	return @entries;
}

sub clean {
	my ($text) = @_;
	$text =~ s/^v[\d.]+\s+-\s+//;    # drop the version prefix
	$text =~ s/\s+/ /g;
	return $text;
}

sub area_of {
	my ($text) = @_;
	return $1 if $text =~ /^([^:]{2,40}):\s/;
	return 'General';
}

sub grouped {
	my ($entries) = @_;
	my (%by_area, @order);
	for my $e (@$entries) {
		my $area = area_of($e->{text});
		push @order, $area unless exists $by_area{$area};
		push @{ $by_area{$area} }, $e;
	}
	return ({ %by_area }, \@order);
}

sub sponsor_line {
	my ($opt) = @_;
	return "JawnOS is free and BSD-licensed; sponsorship pays its running "
		. "costs directly: $opt->{sponsor_url}";
}

sub short_post {
	my ($entries, $opt) = @_;
	my (undef, $order) = grouped($entries);
	my @areas = @$order;
	my $post  = "This week in JawnOS: " . scalar(@$entries) . " changes, led by "
		. join(', ', @areas[0 .. ($#areas < 2 ? $#areas : 2)]) . ".";
	$post .= "\n\n" . sponsor_line($opt);
	$post .= "\n\nScreenshots and builds: https://jawnos.ca";
	# hard cap: the shortest target (Bluesky) allows 300 graphemes
	if (length($post) > 300) {
		$post = substr($post, 0, 297) . '...';
		$post =~ s/\s*\S*\.\.\.$/.../;    # do not saw a word in half if avoidable
	}
	return $post;
}

sub render {
	my ($entries, $opt) = @_;
	my ($by_area, $order) = grouped($entries);
	my @areas = @$order;
	my $n       = scalar @$entries;
	my $cta     = sponsor_line($opt);
	my $top     = $entries->[0]{text};
	my $longest = $entries->[0];
	for my $e (@$entries) { $longest = $e if length($e->{text}) > length($longest->{text}); }

	my $out = '';
	$out .= "<!-- GENERATED by scripts/marketing_digest.pl for the week ending "
		. "$opt->{date}. Edit freely, then post by hand (or schedule) per "
		. "docs/marketing.md. Reddit/Hacker News sections are human-only: tailor and post yourself, never autopost. -->\n\n";
	$out .= "# This week in JawnOS ($n changes)\n\n";
	$out .= "## Blog draft (jawnos.ca / dev.to)\n\n";
	$out .= "Title idea: I built a personal OS — this week's changes in JawnOS\n\n";
	$out .= "JawnOS is a personal, self-hosted operating environment: one Perl "
		. "codebase behind the desktop app, the server and the Android build, "
		. "with your own SQLite database on every machine. "
		. "This week: $n changes landed. Highlights first, then the full list.\n\n";
	for my $a (@areas) {
		$out .= "### $a\n\n";
		for my $e (@{ $by_area->{$a} }) {
			$out .= "- " . $e->{text} . "\n";
		}
		$out .= "\n";
	}
	$out .= "$cta. Every commit is recorded in docs/CHANGELOG.md.\n\n";

	$out .= "## Short post (Bluesky / Mastodon)\n\n";
	$out .= short_post($entries, $opt) . "\n\n";

	$out .= "## Supporter update (GitHub Sponsors / Patreon)\n\n";
	$out .= "This week in JawnOS: $n changes. Top of the pile: $top\n\n";
	for my $a (@areas[0 .. ($#areas < 4 ? $#areas : 4)]) {
		$out .= "- **$a:** " . $by_area->{$a}[0]{text} . "\n";
	}
	$out .= "\n$cta Thank you — the code stays free for everyone.\n\n";

	$out .= "## YouTube\n\n";
	$out .= "Title ideas:\n\n";
	$out .= "- This week in JawnOS: " . area_of($top) . "\n";
	$out .= "- $longest->{text}\n\n";
	$out .= "Shorts clip candidate (longest/specific change): $longest->{text}\n\n";
	$out .= "Use docs/marketing/youtube-description-template.md for the "
		. "description; sponsor link goes in the first line.\n\n";

	$out .= "## Human-only: Reddit / Hacker News\n\n";
	$out .= "<!-- Tailor by hand. Reddit: post from a residential/mobile "
		. "connection, not a datacenter/VPN IP (that is the usual cause of "
		. "the red server-error bar), disclose you are the author, one "
		. "community at a time. -->\n\n";
	$out .= "Angle: $top\n\n";
	$out .= "Suggested communities: r/selfhosted, r/homelab, r/opensource "
		. "(stagger days apart); Show HN on a weekday morning with the demo "
		. "video linked. $cta\n";
	return $out;
}

1;
