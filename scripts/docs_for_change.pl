#!/usr/bin/perl
# List the docs that mention the changed paths (or their symbols), so an agent
# updates the document that owns the behaviour it changed.
#
#   perl scripts/docs_for_change.pl --staged
#   perl scripts/docs_for_change.pl engine/crates/jawn-ui/src/clock.rs
#   perl scripts/docs_for_change.pl --worktree
#   perl scripts/docs_for_change.pl --root /tmp/tree path/inside/it
#
# This is a discovery aid, not a gate: it matches literal paths, basenames and
# CamelCase/underscore symbol stems in docs/*.md, AGENTS.md and README.md. The
# enforcement gate is scripts/docs_gate.pl. A feature described by words rather
# than a path still needs the skill's word/symbol search.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Find ();
use FindBin ();

my $root = abs_path("$FindBin::Bin/..");
my $staged = 0;
my $worktree = 0;
my $help = 0;
my @paths;

for (my $i = 0; $i < @ARGV; $i++) {
	my $arg = $ARGV[$i];
	if ($arg eq '--staged') { $staged = 1; next; }
	if ($arg eq '--worktree') { $worktree = 1; next; }
	if ($arg eq '--root') {
		die "docs_for_change.pl: --root wants a directory\n" unless defined $ARGV[$i + 1];
		$root = abs_path($ARGV[++$i]);
		next;
	}
	if ($arg =~ /^--root=(.+)$/) { $root = abs_path($1); next; }
	if ($arg eq '--help' || $arg eq '-h') { $help = 1; next; }
	push @paths, $arg;
}

if ($help) {
	print <<'USAGE';
usage: perl scripts/docs_for_change.pl [--staged|--worktree] [--root DIR] [PATH ...]

  --staged     use git diff --cached --name-only
  --worktree   use git status --porcelain paths
  --root DIR   read docs from DIR (default: this checkout)
  PATH ...     one or more changed repository paths
USAGE
	exit 0;
}

if ($staged || $worktree) {
	my @cmd = $staged
		? ( 'git', '-C', $root, 'diff', '--cached', '--name-only' )
		: ( 'git', '-C', $root, 'status', '--porcelain' );
	open my $fh, '-|', @cmd or die "docs_for_change.pl: @cmd: $!\n";
	while (my $line = <$fh>) {
		chomp $line;
		if ($worktree) {
			$line =~ s/^.. //;
			$line =~ s/^.* -> //;
		}
		push @paths, $line if length $line;
	}
	close $fh;
}

@paths = grep { length } map { normalize_path($_) } @paths;
if (!@paths) {
	print "docs_for_change: no changed paths\n";
	exit 0;
}

my @docs;
for my $entry ( 'AGENTS.md', 'README.md' ) {
	my $file = "$root/$entry";
	push @docs, $file if -f $file;
}
my $docs_dir = "$root/docs";
if (-d $docs_dir) {
	File::Find::find( {
		no_chdir => 1,
		wanted => sub {
			push @docs, $File::Find::name if -f $_ && /\.md\z/;
		},
	}, $docs_dir );
}
@docs = sort @docs;

# Read each doc once; a wave with many changed paths used to reopen every doc
# once per path.
my @doc_data;
for my $doc (@docs) {
	my $rel = $doc;
	$rel =~ s/^\Q$root\E\/?//;
	open my $fh, '<', $doc or next;
	my @lines = <$fh>;
	close $fh;
	push @doc_data, [ $rel, \@lines ];
}

for my $path (@paths) {
	print "$path\n";
	my @keys = search_keys($path);
	my $found = 0;
	for my $d (@doc_data) {
		my ($rel, $lines) = @$d;
		my $line_no = 0;
		for my $line (@$lines) {
			$line_no++;
			my $matched = 0;
			for my $key (@keys) {
				if (index($line, $key) >= 0) {
					$matched = $key;
					last;
				}
			}
			next unless $matched;
			$line =~ s/\s+$//;
			$line = substr($line, 0, 180) if length($line) > 180;
			print "  $rel:$line_no  $line\n";
			$found++;
		}
	}
	print "  (no doc mentions this path - search the feature words too)\n" unless $found;
}

sub normalize_path {
	my ($path) = @_;
	$path =~ s/\\/\//g;
	$path =~ s/^\.\///;
	$path =~ s/^jawnos\///;
	$path =~ s/^\.worktrees\/[^\/]+\///;
	return $path;
}

sub search_keys {
	my ($path) = @_;
	my @keys = ( $path );
	my ($base) = $path =~ m{([^/]+)\z};
	if (defined $base && length($base) >= 4) {
		push @keys, $base;
		my ($stem) = $base =~ m{^(.+)\.[^.]+\z};
		if (defined $stem && length($stem) >= 8 && $stem =~ /[A-Z_]/) {
			push @keys, $stem;
		}
	}
	my @parts = split m{/}, $path;
	if (@parts >= 3) {
		my $dir = join '/', @parts[0 .. $#parts - 1];
		push @keys, "$dir/" if length($dir) >= 8;
	}
	my %seen;
	return grep { !$seen{$_}++ } @keys;
}
