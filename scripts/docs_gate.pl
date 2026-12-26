#!/usr/bin/perl

# docs_gate.pl - fail a change that touches a source path named by a doc without
# updating one of the docs that names it.
#
#   perl scripts/docs_gate.pl --range A..B [--rev REV] [--root DIR] [--allow FILE] [--json]
#   perl scripts/docs_gate.pl --staged [--root DIR] [--allow FILE] [--json]
#   perl scripts/docs_gate.pl --worktree [--root DIR] [--allow FILE] [--json]
#   perl scripts/docs_gate.pl PATH ... [--root DIR] [--allow FILE] [--json]
#
# This is the enforcement half of the update-docs workflow: docs_for_change.pl
# lists every doc a change might touch (broad on purpose, for reading); this gate
# judges a change set with tighter keys and requires a doc update.
#
# A changed non-doc path P is a violation when tracked docs name P by its full
# path, its distinctive two-segment suffix (or basename when only a few docs use
# it) or its CamelCase/underscore stem, and NONE of those docs changed in the same
# change set.  The escape is scripts/docs_gate_accepted.json: a JSON object
# mapping a changed path to a one-line reason why no doc update is needed there.
#
# --rev reads the document set from that git revision (`git show REV:path`), so
# an authority checking a pushed branch sees the branch's docs, not the primary
# checkout's.  Without --rev the working tree's tracked docs are read.
#
# Generated/attribution documents (docs/CHANGELOG.md, docs/coding_agent_protocols.md,
# docs/THIRD-PARTY.md, docs/licenses/, ATTRIBUTION.md/CREDITS.md and the agent
# index) are not owners and are skipped.
#
# Exit: 0 pass, 1 doc update(s) missing, 2 usage or configuration error.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my %opt = (
	root   => undef,
	range  => undef,
	rev    => undef,
	allow  => undef,
	staged => 0,
	worktree => 0,
	json   => 0,
	help   => 0,
);
GetOptions(
	'root=s'   => \$opt{'root'},
	'range=s'  => \$opt{'range'},
	'rev=s'    => \$opt{'rev'},
	'allow=s'  => \$opt{'allow'},
	'staged'   => \$opt{'staged'},
	'worktree' => \$opt{'worktree'},
	'json'     => \$opt{'json'},
	'help|h'   => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

my $root = defined $opt{'root'} ? abs_path($opt{'root'}) : abs_path("$FindBin::Bin/..");
die "docs_gate: --root directory does not exist\n"
	unless defined $root && length $root && -d $root;

my $mode = ($opt{'range'} ? 'range' : '') || ($opt{'staged'} ? 'staged' : '')
	|| ($opt{'worktree'} ? 'worktree' : '');
my @explicit = map { normalize_path($_) } @ARGV;
die "docs_gate: choose one of --range, --staged, --worktree or PATH args\n"
	if !length $mode && !@explicit;

my $allow_given = defined $opt{'allow'};
my $allow_file = $allow_given ? abs_path($opt{'allow'}) : "$root/scripts/docs_gate_accepted.json";
$allow_file = $opt{'allow'} unless defined $allow_file && length $allow_file;

# --- the accepted-reason allowlist -----------------------------------------
# With --rev, read the accepted map at that revision too (like the docs): the
# lander passes the authority's primary tree as --root and the branch tip as
# --rev, so a reason added on the branch comes from the revision, not the
# working tree. An explicit --allow still wins over both.
my (%accepted, @errors);
my $allow_rev = !$allow_given && defined $opt{'rev'} && length $opt{'rev'} ? $opt{'rev'} : undef;
my $allow_label = defined $allow_rev ? "$allow_rev:scripts/docs_gate_accepted.json"
	: (defined $allow_file && length $allow_file ? $allow_file : 'scripts/docs_gate_accepted.json');
my $allow_raw;
if (defined $allow_rev) {
	$allow_raw = git_show($allow_rev, 'scripts/docs_gate_accepted.json');
}
elsif (defined $allow_file && -f $allow_file) {
	open my $fh, '<', $allow_file or do {
		push @errors, "cannot read allowlist '$allow_file': $!";
	};
	if ($fh) {
		local $/;
		$allow_raw = <$fh>;
		close $fh;
	}
}
elsif ($allow_given) {
	push @errors, "allowlist '$allow_file' does not exist";
}
if (defined $allow_raw) {
	my $data = eval { JSON::PP::decode_json(defined $allow_raw ? $allow_raw : '') };
	if ($@ || ref $data ne 'HASH') {
		push @errors, "allowlist '$allow_label' is not a JSON object";
	}
	else {
		for my $path (sort keys %{$data}) {
			my $reason = $data->{$path};
			my $text = '';
			if (defined $reason && !ref $reason) {
				$text = "$reason";
				$text =~ s/^\s+|\s+$//g;
			}
			unless (length $text) {
				push @errors, "accepted entry '$path' has no reason";
				next;
			}
			$accepted{normalize_path($path)} = $text;
		}
	}
}

if (@errors) {
	finish_with_errors(\@errors);
}

# --- changed paths ----------------------------------------------------------
my $mode_label = length $mode ? $mode : 'paths';
my @changed = length $mode ? changed_paths($mode) : @explicit;
my %changed = map { $_ => 1 } @changed;

my %IGNORED_SOURCE = map { $_ => 1 } qw(
	VERSION
	docs/CHANGELOG.md
	qa/coding_night/agent-index.md
	docs/coding_agent_protocols.md
);
my %EXCLUDED_DOC = map { $_ => 1 } qw(
	docs/CHANGELOG.md
	docs/coding_agent_protocols.md
	docs/THIRD-PARTY.md
	qa/coding_night/agent-index.md
);

sub is_doc_path {
	my ($p) = @_;
	return 0 unless defined $p && length $p;
	return 0 if $EXCLUDED_DOC{$p} || $p =~ m{^docs/licenses/};
	return 0 if $p =~ m{/(?:ATTRIBUTION|CREDITS)\.md$};
	return 1 if $p =~ /\.md$/;
	return 0;
}

my %changed_docs = map { $_ => 1 } grep { is_doc_path($_) } @changed;
my @source_paths = sort grep { !is_doc_path($_) && !$IGNORED_SOURCE{$_} } @changed;

# --- the tracked docs -------------------------------------------------------
my @doc_paths = tracked_docs();
my %docs_text;
for my $doc (@doc_paths) {
	my $text = $opt{'rev'} ? git_show($opt{'rev'}, $doc) : slurp("$root/$doc");
	$docs_text{$doc} = $text if defined $text;
}

my %generic_basename = map { $_ => 1 } qw(
	README.md VERSION Makefile makefile main.c main.h main.cpp main.rs lib.rs mod.rs
	tests.py test.py __init__.py index.js index.html package.json package-lock.json
	Cargo.toml Cargo.lock build.gradle settings.gradle schema.sql go.mod go.sum
	docker-compose.yml .gitignore .editorconfig
);
my %docfreq;
my $docfreq_max = 3;

my (@violations, @accepted_hits);
for my $path (@source_paths) {
	my @keys = keys_for_path($path);
	my @named;
	for my $doc (sort keys %docs_text) {
		for my $key (@keys) {
			if (index($docs_text{$doc}, $key) >= 0) {
				push @named, $doc;
				last;
			}
		}
	}
	next unless @named;
	next if grep { $changed_docs{$_} } @named;
	if (exists $accepted{$path}) {
		push @accepted_hits, { path => $path, reason => $accepted{$path}, docs => \@named };
		next;
	}
	push @violations, { path => $path, docs => \@named };
}

my $report = {
	ok => @violations ? 0 : 1,
	mode => $mode_label,
	root => $root,
	rev => defined $opt{'rev'} ? $opt{'rev'} : undef,
	allow_file => $allow_label,
	changed_count => scalar @changed,
	source_paths => \@source_paths,
	docs_scanned => scalar @doc_paths,
	violations => \@violations,
	accepted => \@accepted_hits,
	errors => [],
};

if ($opt{'json'}) {
	print JSON::PP->new->canonical->encode($report), "\n";
	exit(@violations ? 1 : 0);
}

if (!@source_paths) {
	print "docs_gate: no changed source paths\n";
	exit 0;
}
if (!@violations) {
	print 'docs_gate: pass (' . scalar(@source_paths) . ' changed source path(s), '
		. scalar(@doc_paths) . " tracked doc(s)"
		. (@accepted_hits ? ', ' . scalar(@accepted_hits) . ' accepted' : '') . ")\n";
	exit 0;
}

print 'docs_gate: ' . scalar(@violations)
	. " changed path(s) need a doc update - no doc that names them changed in this change set:\n";
for my $v (@violations) {
	print "  $v->{'path'}\n";
	print '    named by: ' . join(', ', @{ $v->{'docs'} }) . "\n";
}
print "\n";
print "Update one of the named docs in the same change, or record a one-line reason\n";
print "in scripts/docs_gate_accepted.json (path -> reason):\n";
for my $v (@violations) {
	print '  "' . $v->{'path'} . '": "why no doc update is needed"' . "\n";
}
exit 1;

# --- helpers ----------------------------------------------------------------

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
docs_gate.pl - require a doc update with a change that touches a documented path

  perl scripts/docs_gate.pl --range A..B [--rev REV] [--root DIR] [--allow FILE] [--json]
  perl scripts/docs_gate.pl --staged [--root DIR] [--allow FILE] [--json]
  perl scripts/docs_gate.pl --worktree [--root DIR] [--allow FILE] [--json]
  perl scripts/docs_gate.pl PATH ... [--root DIR] [--allow FILE] [--json]

  --range A..B  changed paths from git diff A..B
  --staged      changed paths staged for commit
  --worktree    changed and untracked paths in the working tree
  --rev REV     read docs and the accepted map from git revision REV instead of the working tree
  --root DIR    the git checkout to judge (default: this checkout)
  --allow FILE  accepted reasons JSON (default: scripts/docs_gate_accepted.json; read at --rev when given)
  --json        machine-readable report

A changed non-doc path fails when tracked docs name it and none of those docs
changed in the same change set.  Escape with a one-line reason per changed path
in scripts/docs_gate_accepted.json: {"path": "why no doc update is needed"}.
USAGE
	exit $code;
}

sub finish_with_errors {
	my ($errs) = @_;
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({ ok => 0, errors => $errs }), "\n";
	}
	else {
		print STDERR "docs_gate: error: $_\n" for @$errs;
	}
	exit 2;
}

sub normalize_path {
	my ($path) = @_;
	return '' unless defined $path;
	$path =~ s/\\/\//g;
	$path =~ s/^\.\///;
	$path =~ s/^\.worktrees\/[^\/]+\///;
	return $path;
}

sub git {
	my @args = @_;
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	open(my $fh, '-|', 'git', '-C', $root, @args) or return (127, '');
	local $/;
	my $out = <$fh>;
	$out = '' unless defined $out;
	close $fh;
	return ($? >> 8, $out);
}

sub git_show {
	my ($rev, $path) = @_;
	my ($rc, $out) = git('show', "$rev:$path");
	return $rc == 0 ? $out : undef;
}

sub slurp {
	my ($file) = @_;
	open my $fh, '<', $file or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub changed_paths {
	my ($which) = @_;
	my ($rc, $out);
	if ($which eq 'range') {
		my $range = $opt{'range'};
		($rc, $out) = git('diff', '--name-only', '--no-renames', $range);
		die "docs_gate: git diff $range failed\n" if $rc != 0;
	}
	elsif ($which eq 'staged') {
		($rc, $out) = git('diff', '--cached', '--name-only', '--no-renames');
		die "docs_gate: git diff --cached failed\n" if $rc != 0;
	}
	elsif ($which eq 'worktree') {
		($rc, $out) = git('status', '--porcelain', '--untracked-files=all');
		die "docs_gate: git status failed\n" if $rc != 0;
		my @paths;
		for my $line (split /\n/, $out) {
			next unless length $line;
			my $path = substr($line, 3);
			$path = $1 if $path =~ /^.* -> (.+)$/;
			$path =~ s/^"(.*)"$/$1/;
			push @paths, normalize_path($path) if length $path;
		}
		return @paths;
	}
	my @paths;
	for my $line (split /\n/, $out) {
		my $path = normalize_path($line);
		push @paths, $path if length $path;
	}
	return @paths;
}

sub tracked_docs {
	if ($opt{'rev'}) {
		my ($rc, $out) = git('ls-tree', '-r', '--name-only', $opt{'rev'});
		die "docs_gate: cannot list docs at $opt{'rev'}\n" if $rc != 0;
		return sort grep { is_doc_path($_) } split /\n/, $out;
	}
	my ($rc, $out) = git('ls-files', '-z', '--', '*.md');
	die "docs_gate: git ls-files failed (is --root a git checkout?)\n" if $rc != 0;
	return sort grep { length && is_doc_path($_) } split /\0/, $out;
}

sub keys_for_path {
	my ($p) = @_;
	my @keys = ($p);
	my ($base) = $p =~ m{([^/]+)\z};
	if (defined $base && length $base) {
		my ($stem) = $base =~ m{^(.+)\.[^.]+\z};
		if (defined $stem && length($stem) >= 8 && $stem =~ /[A-Z_]/) {
			push @keys, $stem;
		}
		my @parts = split m{/}, $p;
		my $generic = $generic_basename{$base} ? 1 : 0;
		if (!$generic && @parts >= 2) {
			my $suffix = join '/', $parts[-2], $parts[-1];
			push @keys, $suffix if length($suffix) >= 6;
		}
		if (!$generic && length($base) >= 5) {
			$docfreq{$base} = doc_frequency($base) unless exists $docfreq{$base};
			push @keys, $base if $docfreq{$base} >= 1 && $docfreq{$base} <= $docfreq_max;
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @keys;
}

sub doc_frequency {
	my ($key) = @_;
	return 0 unless defined $key && length $key;
	# git grep counts tracked docs through C without loading the whole doc set;
	# fall back to the in-memory text when git cannot answer.
	if (@doc_paths) {
		my @cmd = ('git', '-C', $root, 'grep', '-l', '-F', '-e', $key);
		push @cmd, $opt{'rev'} if $opt{'rev'};
		push @cmd, '--', @doc_paths;
		if (open(my $fh, '-|', @cmd)) {
			my %doc = map { $_ => 1 } @doc_paths;
			my $n = 0;
			while (my $line = <$fh>) {
				chomp $line;
				$n++ if $doc{$line};
			}
			close $fh;
			my $st = $? >> 8;
			return $n if $st == 0 || $st == 1;
		}
	}
	my $n = 0;
	for my $text (values %docs_text) {
		$n++ if index($text, $key) >= 0;
	}
	return $n;
}
