#!/usr/bin/perl

# Give another folder the Coding agent's harness.
#
#   perl scripts/project_harness.pl --init DIR [--label L] [--base-ref R]
#                                   [--no-index] [--force]
#
# Copies this tree's scripts/where.pl (the name locator),
# scripts/code_index.pl (the semantic index) and the privacy filter module into
# DIR/scripts/ and DIR/lib/JawnOS/Domain/, writes a short
# AGENTS.md there when the folder has none, and builds DIR's first semantic
# index (run/code_index.db under DIR) unless --no-index is given. Existing
# files are kept unless --force: a project's own where.pl and AGENTS.md are
# never silently replaced. The agent side (project registry, worktree base
# ref, plain instruction pack) is subs::coding_project_* in Coding.pm; this
# script is the folder side of the same handshake.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Basename qw(basename dirname);
use File::Copy qw(copy);
use File::Path qw(make_path);
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $root = abs_path("$FindBin::Bin/..");
my ($init, $label, $base_ref, $no_index, $force);
GetOptions(
	'init=s'     => \$init,
	'label=s'    => \$label,
	'base-ref=s' => \$base_ref,
	'no-index'   => \$no_index,
	'force'      => \$force,
) or exit 2;

if (!defined $init || !length $init) {
	print "usage: $0 --init DIR [--label L] [--base-ref R] [--no-index] [--force]\n";
	exit 2;
}

my $target = abs_path($init);
if (!defined $target || !-d $target) {
	print STDERR "project_harness: $init is not a folder that exists\n";
	exit 2;
}
if ($target eq $root) {
	print "project_harness: $target is this tree already; nothing to install\n";
	exit 0;
}

$label = basename($target) unless defined $label && length $label;
$base_ref = 'HEAD' unless defined $base_ref && $base_ref =~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/;

my $scripts = "$target/scripts";
make_path($scripts);
die "project_harness: cannot create $scripts\n" unless -d $scripts;

foreach my $name (qw(where.pl code_index.pl)) {
	my $from = "$root/scripts/$name";
	my $to = "$scripts/$name";
	die "project_harness: $from is missing (run this from the JawnOS tree)\n" unless -f $from;
	if (-e $to && !$force) {
		print "kept    $to\n";
		next;
	}
	my $existed = -e $to ? 1 : 0;
	copy($from, $to) or die "project_harness: cannot copy $name into $scripts: $!\n";
	chmod 0755, $to;
	print ($existed ? "updated $to\n" : "copied  $to\n");
}

# The locator and index apply the privacy filter; a foreign project has no
# JawnOS lib tree, so carry the one module they load.
{
	my $from = "$root/lib/JawnOS/Domain/PrivacyFilter.pm";
	my $to = "$target/lib/JawnOS/Domain/PrivacyFilter.pm";
	if (-f $from) {
		make_path("$target/lib/JawnOS/Domain");
		if (!-e $to || $force) {
			copy($from, $to) or die "project_harness: cannot copy PrivacyFilter.pm: $!\n";
			print "copied  $to\n";
		}
		else {
			print "kept    $to\n";
		}
	}
}

my $detected_test_command;
{
	my ($make_test, $make_check);
	foreach my $makefile (qw(Makefile makefile GNUmakefile)) {
		my $path = "$target/$makefile";
		next unless -f $path;
		open my $mf, '<', $path or next;
		while (my $line = <$mf>) {
			$make_test = 1 if $line =~ /^test\s*:/;
			$make_check = 1 if $line =~ /^check\s*:/;
		}
		close $mf;
	}
	if ($make_test) {
		$detected_test_command = 'make test';
	}
	elsif ($make_check) {
		$detected_test_command = 'make check';
	}
	if (!defined $detected_test_command && -f "$target/package.json") {
		if (open my $pf, '<', "$target/package.json") {
			local $/;
			my $raw = <$pf>;
			close $pf;
			if (defined $raw && length $raw) {
				my $decoded = eval { JSON::PP->new->decode($raw) };
				if (!$@ && ref $decoded eq 'HASH' && ref $decoded->{'scripts'} eq 'HASH') {
					my $script = $decoded->{'scripts'}->{'test'};
					if (defined $script && length $script && $script !~ /no test specified/) {
						$detected_test_command = 'npm test';
					}
				}
			}
		}
	}
	if (!defined $detected_test_command && (grep { -f "$target/$_" } qw(pyproject.toml pytest.ini setup.cfg tox.ini))) {
		$detected_test_command = 'pytest';
	}
	if (!defined $detected_test_command && -f "$target/Cargo.toml") {
		$detected_test_command = 'cargo test';
	}
}
if (defined $detected_test_command) {
	print "test command detected: $detected_test_command (register it in the project form)\n";
}

my $agents = "$target/AGENTS.md";
if (-e $agents && !$force) {
	print "kept    $agents\n";
}
else {
	open my $fh, '>:encoding(UTF-8)', $agents or die "project_harness: cannot write $agents: $!\n";
	print $fh "# AGENTS.md — $label\n\n";
	print $fh "Worked on by the JawnOS Coding agent as a plain project (registered in\n";
	print $fh "the IDE with + Project on the files side, base ref `$base_ref`).\n\n";
	print $fh "- Every change happens in a worktree: `git worktree add .worktrees/<task> -b agent/<task> $base_ref` from this folder. Never write in the primary checkout.\n";
	print $fh "- Look a name up before searching: `perl scripts/where.pl <name>` prints file:line. If the jawnos_write MCP tools are available, prefer `jawnos_where` and `jawnos_semantic`; they run these same scripts. Grep only for literals and comments.\n";
	print $fh "- Meaning search: `perl scripts/code_index.pl --query \"<words>\"` (its index lives at run/code_index.db here).\n";
	print $fh "- When an agent runs these scripts through a plain shell, set `JAWNOS_AGENT=<agent-name>` (or use the MCP tools) so the lookup ledger records agent rather than human.\n";
	if (defined $detected_test_command) {
		print $fh "- Before a commit, run `$detected_test_command` and fix what it names. Finish with a commit on the branch; there is no JawnOS landing queue here.\n";
	}
	else {
		print $fh "- Before a commit, run this project's own tests. Finish with a commit on the branch; there is no JawnOS landing queue here.\n";
	}
	close $fh;
	print "wrote   $agents\n";
}

if ($no_index) {
	print "index   skipped (--no-index)\n";
}
else {
	print "index   building for $target ...\n";
	my $rc = system($^X, "$scripts/code_index.pl", '--build', '--repo', $target);
	if ($rc != 0) {
		print STDERR "project_harness: the first index build did not finish (the embedding service may be down); "
			. "re-run perl scripts/code_index.pl --build --repo $target when it is back\n";
	}
	else {
		print "index   ready at $target/run/code_index.db\n";
	}
}

print "project_harness: $label at $target is set up (base ref $base_ref)\n";
exit 0;
