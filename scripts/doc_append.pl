#!/usr/bin/perl
# doc_append.pl - append a line or block to one section of a markdown doc.
#
# Docs-only slices in one file tend to append at EOF, so two agents' landings
# collide on the same last lines. Appending inside a named section keeps each
# slice's edit in its own hunk (git merges disjoint hunks), and the append is
# idempotent: the same text twice is a no-op. A missing section is created at
# the end of the file.
#
#   perl scripts/doc_append.pl docs/rust-utility-controller.md \
#        --section "Slice 5 - bridge" --text "- the bridge emits status lines"
#   perl scripts/doc_append.pl docs/note.md --section Notes --text-file block.md --json
#
# Exit: 0 added or already present - 1 file error - 2 usage.

use strict;
use warnings;
use utf8;

use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt = (section => undef, text => undef, 'text-file' => undef, level => 2, json => 0, help => 0);
GetOptions(
	'section=s'   => \$opt{section},
	'text=s'      => \$opt{text},
	'text-file=s' => \$opt{'text-file'},
	'level=i'     => \$opt{level},
	'json'        => \$opt{json},
	'help|h'      => \$opt{help},
) or print_usage(2);

sub print_usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/doc_append.pl <doc.md> --section \"Heading\" --text \"line\" [--text-file F] [--level N] [--json]\n";
	exit $code;
}

sub fail {
	my ($code, $msg) = @_;
	print STDERR "doc_append: $msg\n";
	exit $code;
}

sub heading_level {
	my ($line) = @_;
	return 0 unless defined $line;
	return length($1) if $line =~ /^(#{1,6})\s+\S/;
	return 0;
}

sub emit {
	my ($out, $text) = @_;
	if ($opt{json}) {
		print JSON::PP->new->canonical->encode($out), "\n";
	}
	else {
		print "$text\n";
	}
}

print_usage(0) if $opt{help};
my $doc = @ARGV ? $ARGV[0] : '';
print_usage(2) unless defined $doc && length $doc;
my $section = defined $opt{section} ? "$opt{section}" : '';
$section =~ s/^\s+|\s+$//g;
$section =~ s/^#+\s*//;
$section =~ s/\s+#+\s*$//;
$section =~ s/\s+$//;
print_usage(2) unless length $section;

my $text = defined $opt{text} ? "$opt{text}" : '';
if (defined $opt{'text-file'} && length $opt{'text-file'}) {
	open(my $tf, '<:encoding(UTF-8)', $opt{'text-file'})
		or fail(1, "cannot read $opt{'text-file'}: $!");
	local $/;
	my $b = <$tf>;
	close $tf;
	$text .= defined $b ? $b : '';
}
$text =~ s/\r\n?/\n/g;
$text =~ s/^\s+|\s+$//g;
print_usage(2) unless length $text;

open(my $fh, '<:encoding(UTF-8)', $doc) or fail(1, "cannot read $doc: $!");
local $/;
my $content = <$fh>;
close $fh;
$content = '' unless defined $content;
$content =~ s/\r\n?/\n/g;
my $body = $content;
$body =~ s/\n\z//;
my @lines = $body eq '' ? () : split /\n/, $body, -1;
my @add = split /\n/, $text, -1;
pop @add while @add && $add[-1] =~ /^\s*$/;

my %seen;
for my $line (@lines) {
	my $t = $line;
	$t =~ s/^\s+|\s+$//g;
	$seen{$t} = 1 if length $t;
}
my @probe = grep { /\S/ } map { my $t = $_; $t =~ s/^\s+|\s+$//g; $t } @add;
if (@probe && !grep { !$seen{$_} } @probe) {
	emit({ ok => JSON::PP::true, path => $doc, section => $section, changed => 0, lines_added => 0 },
		"doc_append: already present in $doc section \"$section\"");
	exit 0;
}

my ($hidx, $hlevel);
for my $i (0 .. $#lines) {
	my $lv = heading_level($lines[$i]);
	next unless $lv;
	my $rest = $lines[$i];
	$rest =~ s/^#+\s*//;
	$rest =~ s/\s+#+\s*$//;
	$rest =~ s/\s+$//;
	if (lc($rest) eq lc($section)) {
		$hidx = $i;
		$hlevel = $lv;
		last;
	}
}

if (defined $hidx) {
	my $end = scalar @lines;
	for my $j ($hidx + 1 .. $#lines) {
		my $lv = heading_level($lines[$j]);
		if ($lv && $lv <= $hlevel) { $end = $j; last; }
	}
	while ($end > $hidx + 1 && $lines[$end - 1] =~ /^\s*$/) {
		splice(@lines, $end - 1, 1);
		$end--;
	}
	if ($end < scalar @lines) {
		splice(@lines, $end, 0, '', @add, '');
	}
	else {
		splice(@lines, $end, 0, '', @add);
	}
}
else {
	pop @lines while @lines && $lines[-1] =~ /^\s*$/;
	push @lines, '' if @lines;
	my $lv = int($opt{level} // 2);
	$lv = 2 if $lv < 1 || $lv > 6;
	push @lines, ('#' x $lv) . " $section", '', @add;
}

my $out = join("\n", @lines) . "\n";
my $dir = dirname($doc);
my ($tfh, $tmp) = tempfile('.doc_append_XXXXXX', DIR => $dir, UNLINK => 0);
fail(1, "cannot create a temp file in $dir: $!") unless $tfh && $tmp;
binmode($tfh, ':encoding(UTF-8)');
print $tfh $out or fail(1, "cannot write $tmp: $!");
close $tfh or fail(1, "cannot close $tmp: $!");
my @st = stat($doc);
chmod($st[2] & 07777, $tmp) if @st && defined $st[2];
rename($tmp, $doc) or do { unlink $tmp; fail(1, "cannot replace $doc: $!"); };

emit({ ok => JSON::PP::true, path => $doc, section => $section, changed => 1,
	lines_added => scalar @add, created_section => (defined $hidx ? JSON::PP::false : JSON::PP::true) },
	"doc_append: added " . scalar(@add) . " line(s) to $doc section \"$section\""
		. (defined $hidx ? '' : ' (new section)'));
exit 0;
