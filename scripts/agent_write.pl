#!/usr/bin/perl

# Write or patch one file for an agent working in a worktree.
#
#   perl scripts/agent_write.pl PATH <<'EOF'           # whole file from stdin
#   ...content...
#   EOF
#   perl scripts/agent_write.pl --patch PATH <<'JSON'  # hunk edits from stdin
#   [{"old":"...","new":"..."}]                        # optional "all":true
#   JSON
#   perl scripts/agent_write.pl --batch <<'JSON'       # several files at once
#   [{"path":"...","content":"..."},{"path":"...","edits":[{"old":"...","new":"..."}]}]
#   JSON
#
# Zed's editor tools can answer "path not found" or "parent directory doesn't
# exist" for a file inside a gitignored .worktrees/<task> checkout. This script
# resolves the path the way agents name it (jawnos/.worktrees/<task>/..., an
# absolute path, or relative to the checkout it runs in), refuses a source write
# in the primary checkout, writes atomically, checks Perl/JSON syntax and rolls
# a broken write back, then prints the tests that observe the file, the help
# topic covering it, and path-specific follow-ups. --no-check skips the syntax
# check; --no-hints skips the post-write lookups; --test runs the scoped tests.

use strict;
use warnings;
use utf8;

# Patched file text, diffs and warnings are arbitrary text (em dashes, CJK,
# emoji). Give both output streams a UTF-8 layer so character strings are
# encoded on the way out instead of warning "Wide character in print". JSON
# printed to stdout uses the character encoder so it does not double-encode.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Cwd qw(abs_path getcwd);
use File::Basename qw(basename dirname);
use File::Path qw(make_path);
use Fcntl qw(:DEFAULT :flock);
use IPC::Open3 ();
use FindBin qw($Bin);
use Getopt::Long qw(GetOptions);
use IO::Select;
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempdir);
use Symbol qw(gensym);

{
	package AgentWritePrivacyOut;
	sub TIEHANDLE { my ($class, $bufref) = @_; return bless $bufref, $class; }
	sub PRINT {
		my $self = shift;
		$$self .= join('', map { defined $_ ? "$_" : '' } @_);
		return 1;
	}
	sub PRINTF {
		my ($self, $fmt, @args) = @_;
		$$self .= sprintf($fmt, @args);
		return 1;
	}
	sub WRITE {
		my ($self, $buf, $len, $off) = @_;
		$len = length($buf) unless defined $len;
		$off ||= 0;
		$$self .= substr($buf, $off, $len);
		return $len;
	}
	sub CLOSE { return 1; }
}

sub agent_write_privacy_filter {
	my ($text) = @_;
	return $text unless defined $text && length $text;
	my $mod = (defined $ENV{'JAWNOS_PRIVACY_MODULE'} && length $ENV{'JAWNOS_PRIVACY_MODULE'})
		? $ENV{'JAWNOS_PRIVACY_MODULE'} : "$Bin/../lib/JawnOS/Domain/PrivacyFilter.pm";
	unless (defined &subs::privacy_filter_apply) {
		return "[privacy filter unavailable: output withheld]\n" unless -f $mod;
		my $loaded = eval { no warnings; require $mod; 1 };
		$loaded or return "[privacy filter unavailable: output withheld]\n";
	}
	my $state = eval { subs::privacy_filter_index_state() };
	return "[privacy filter unavailable: output withheld]\n" unless ref $state eq 'HASH';
	my $out = eval { subs::privacy_filter_apply($state, $text) };
	return defined $out ? $out : "[privacy filter failed: output withheld]\n";
}

my ($AW_ORIG_OUT, $AW_ORIG_ERR, $AW_OUT_BUF, $AW_ERR_BUF) = (undef, undef, '', '');
if (open(my $aw_out, '>&', \*STDOUT)) {
	$AW_ORIG_OUT = $aw_out;
	tie(*STDOUT, 'AgentWritePrivacyOut', \$AW_OUT_BUF);
}
if (open(my $aw_err, '>&', \*STDERR)) {
	$AW_ORIG_ERR = $aw_err;
	tie(*STDERR, 'AgentWritePrivacyOut', \$AW_ERR_BUF);
}
END {
	my $flush = sub {
		my ($buf, $orig) = @_;
		return unless defined $orig;
		my $out = agent_write_privacy_filter($buf);
		print {$orig} $out if defined $out && length $out;
		close $orig;
	};
	$flush->($AW_OUT_BUF, $AW_ORIG_OUT);
	$flush->($AW_ERR_BUF, $AW_ORIG_ERR);
}

my ($patch, $batch, $diff_mode, $append, $lang, $dry_run, $no_check, $no_hints, $no_warn, $run_test, $json, $quiet, $help, $expect_sha256);
my (@j_files, @j_tests, @j_help, @j_hints, @j_warnings, @j_diff);
my %j_tests_seen;
my $HINT_TEST_CAP = 20;
my $j_test;
GetOptions(
	'patch'    => \$patch,
	'batch'    => \$batch,
	'diff'     => \$diff_mode,
	'append'   => \$append,
	'lang=s'   => \$lang,
	'dry-run'  => \$dry_run,
	'no-check' => \$no_check,
	'no-hints' => \$no_hints,
	'no-warn'  => \$no_warn,
	'expect-sha256=s' => \$expect_sha256,
	'test'     => \$run_test,
	'json'     => \$json,
	'quiet'    => \$quiet,
	'help|h'   => \$help,
) or usage(2);
usage(0) if $help;
fail('--patch and --batch are mutually exclusive') if $patch && $batch;
fail('--diff and --patch are mutually exclusive') if $diff_mode && $patch;
fail('--diff and --batch are mutually exclusive') if $diff_mode && $batch;
fail('--append and --patch are mutually exclusive') if $append && $patch;
fail('--append and --diff are mutually exclusive') if $append && $diff_mode;
fail('--append and --batch are mutually exclusive') if $append && $batch;
fail('--lang is for a single file; put lang on each batch entry') if defined $lang && $batch;
fail('--expect-sha256 is for a single file; use expect_sha256 in --batch') if defined $expect_sha256 && $batch;

my $arg;
if ($batch) {
	usage(2) if @ARGV;
}
else {
	$arg = shift @ARGV;
	usage(2) unless defined $arg && length $arg && !@ARGV;
}

sub usage {
	my ($code) = @_;
	print <<'TXT';
usage: perl scripts/agent_write.pl [--patch|--diff|--append] [--lang LANG] [--json] [--quiet] [--dry-run] [--no-check] [--no-hints] [--no-warn] [--test] [--expect-sha256 HEX] PATH
       perl scripts/agent_write.pl --batch [--json] [--quiet] [--dry-run] [--no-check] [--no-hints] [--no-warn] [--test]
  Reads the whole file from stdin, or with --patch a JSON list of {old,new}
  hunks, with --diff a unified diff for PATH, with --append appends stdin to
  the end of PATH, or with --batch a JSON array or {"files":[...]} of entries
  each with path plus content (whole file, or appended with "append":true) or
  edits/patches (JSON hunk list). Resolves PATH inside the repo or its
  worktrees, writes atomically, checks syntax, and prints hunks (for patches),
  tests/help/follow-up hints, and with --test the scoped test result. --patch,
  --diff, --append and --batch are mutually exclusive. --lang python|perl|sh|bash
  adds that language's shebang to a new or empty (or replaced) file and
  syntax-checks the result with python3 ast.parse, perl -c, sh -n or bash -n;
  --batch entries accept lang and append too. --dry-run validates and prints a
  bounded unified diff per changed file without writing, checking syntax or
  running tests. --no-warn skips the claim-board and trunk-delta warnings. --json prints one JSON object and no human lines (refusals
  become {"ok":false,"error":...} on stdout; a --test failure is ok:false with
  error "scoped tests failed"); --quiet drops hunks and tests/help/hint lines
  but keeps result and dry-run diff lines. --expect-sha256 HEX refuses a stale
  write unless the existing file's sha256 matches HEX (case-insensitive); a
  successful guarded write prints sha256: <new hex>. In --batch each entry
  accepts expect_sha256 with the same rule; duplicate target paths are refused.
TXT
	exit $code;
}

sub fail {
	my ($msg) = @_;
	if ($json) {
		print JSON::PP->new->canonical->encode({
			ok => JSON::PP::false,
			error => "$msg",
			files => \@j_files,
			tests => \@j_tests,
			help => \@j_help,
			hints => \@j_hints,
			warnings => \@j_warnings,
			test => $j_test,
			diff => (@j_diff ? join("\n", @j_diff) : undef),
		}), "\n";
		exit 1;
	}
	print STDERR "refused: $msg\n";
	exit 1;
}

# Run an argv list without a shell, merging stdout and stderr and bounding it.
sub run_capture {
	my ($timeout, @cmd) = @_;
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @cmd) };
	return ('', 127, 0) unless $pid;
	close $in;
	my $sel = IO::Select->new($out, $err);
	my $buf = '';
	my $deadline = $timeout ? time() + $timeout : 0;
	my $timed_out = 0;
	while ($sel->count) {
		my $wait = 1;
		if ($deadline) {
			my $left = $deadline - time();
			if ($left <= 0) { $timed_out = 1; last; }
			$wait = $left < 1 ? $left : 1;
		}
		for my $fh ($sel->can_read($wait)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			$buf .= $chunk if length($buf) < 2_000_000;
		}
	}
	if ($timed_out) {
		kill 'TERM', $pid;
		select(undef, undef, undef, 0.1);
		kill 'KILL', $pid;
	}
	waitpid($pid, 0);
	return ($buf, $? >> 8, $timed_out);
}

sub run_in {
	my ($cwd, $timeout, @cmd) = @_;
	my $old = getcwd();
	my $ok = (!defined $cwd || !length $cwd) ? 1 : chdir($cwd);
	my @r = $ok ? run_capture($timeout, @cmd) : ('', 1, 0);
	chdir($old) if defined $old && length $old;
	return @r;
}

sub git_top {
	my ($dir) = @_;
	return '' unless defined $dir && length $dir && -d $dir;
	my ($out, $code) = run_in(undef, 5, 'git', '-C', $dir, 'rev-parse', '--show-toplevel');
	return '' unless $code == 0;
	$out =~ s/^\s+|\s+$//g;
	return '' unless length $out;
	my $real = abs_path($out);
	return defined $real && length $real ? $real : $out;
}

my $script_root = abs_path("$Bin/..") // "$Bin/..";
my $primary = git_top($script_root) || $script_root;
my $git_common = '';
{
	my ($common) = run_in(undef, 5, 'git', '-C', $primary, 'rev-parse', '--git-common-dir');
	$common = '' unless defined $common;
	$common =~ s/^\s+|\s+$//g;
	if (length $common) {
		$common = "$primary/$common" unless $common =~ m{^/};
		my $dir = abs_path(dirname($common));
		$primary = $dir if defined $dir && length $dir;
		$git_common = abs_path($common) // $common;
	}
}
$git_common = abs_path("$primary/.git") // "$primary/.git" unless length $git_common;
my $primary_real = abs_path($primary) // $primary;

my @wt_roots;
my @primary_reals = ($primary_real);
{
	my ($out) = run_in(undef, 5, 'git', '-C', $primary, 'worktree', 'list', '--porcelain');
	for my $line (split /\n/, ($out // '')) {
		next unless $line =~ /^worktree\s+(.+)$/;
		my $p = $1;
		my $real = abs_path($p);
		push @wt_roots, (defined $real && length $real ? $real : $p);
	}
}
@wt_roots = grep { length } @wt_roots;
push @wt_roots, $primary_real unless grep { $_ eq $primary_real } @wt_roots;

# --- extra sibling checkouts (jawnos-website) + their worktrees ---
# JAWNOS_EXTRA_ROOTS is a colon-separated list of additional repo primaries;
# the known house siblings below are added when present.
{
    my $house = dirname($primary_real);
    my @extra = split /:/, ($ENV{JAWNOS_EXTRA_ROOTS} // '');
    push @extra, "$house/jawnos-website"
        if defined $house && length $house;
    my %seen_repo;
    for my $repo (@extra) {
        my $r = abs_path($repo);
        next unless defined $r && length $r && -d $r && !$seen_repo{$r}++;
        push @wt_roots, $r;
        my ($out, $code) = run_in(undef, 8, 'git', '-C', $r, 'worktree', 'list', '--porcelain');
        next unless defined $code && $code == 0 && defined $out;
        my $first = 1;
        for my $line (split /\n/, $out) {
            next unless $line =~ /^worktree\s+(.+)$/;
            my $real = abs_path($1);
            my $p = (defined $real && length $real ? $real : $1);
            push @primary_reals, $p if $first;
            $first = 0;
            push @wt_roots, $p;
        }
    }
    my %seen_root;
    @wt_roots = grep { length && !$seen_root{$_}++ } @wt_roots;
    my %seen_primary;
    @primary_reals = grep { length && !$seen_primary{$_}++ } @primary_reals;
}


sub real_path {
	my ($abs) = @_;
	$abs = defined $_[0] ? "$_[0]" : '';
	return '' unless length $abs;
	my @rest;
	my $p = $abs;
	$p =~ s{/+$}{} unless $p eq '/';
	while (1) {
		my $real = abs_path($p);
		if (defined $real && length $real) {
			return @rest ? "$real/" . join('/', @rest) : $real;
		}
		last if $p eq '/' || $p eq '.';
		my ($base) = $p =~ m{([^/]+)$};
		last unless defined $base && length $base;
		unshift @rest, $base;
		$p =~ s{/[^/]+$}{};
		$p = '/' unless length $p;
	}
	return '';
}

sub clean_rel {
	my ($p) = @_;
	return undef unless defined $p;
	return undef if $p =~ /[\x00-\x1f]/;
	$p =~ s{^\./+}{};
	$p =~ s{^/+}{};
	$p =~ s{/+$}{};
	my @parts = grep { length && $_ ne '.' } split m{/+}, $p;
	return undef if grep { $_ eq '..' } @parts;
	return join('/', @parts);
}

sub git_ignored {
	my ($dir, $rel) = @_;
	my ($out, $code) = run_in(undef, 5, 'git', '-C', $dir, 'check-ignore', '-q', '--', $rel);
	return $code == 0 ? 1 : 0;
}

my @FORBIDDEN = (
	qr{^(?:\.git|\.secrets|\.president|releases|voices)(?:/|$)},
	qr{(?:^|/)\.env(?:$|\.)},
	qr{(?:^|/)(?:jawnos\.db(?:-wal|-shm)?|initial\.enc)$},
	qr{^config\.json$},
	qr{^\.shots/ticket\.txt$},
);

sub resolve_target {
	my ($given) = @_;
	my $p = defined $given ? "$given" : '';
	$p =~ s{^\./+}{};
	my $abs;
	if ($p =~ m{^/}) {
		my $norm = clean_rel($p);
		return (undef, 'path may not contain .. or control characters') unless defined $norm && length $norm;
		$abs = '/' . $norm;
	}
	else {
		my $base = $primary;
		my $cwd_top = git_top(getcwd()) || '';
		$base = $cwd_top if length $cwd_top && $cwd_top ne $primary;
		my $q = $p;
		my $pname = basename($primary);
		if (length $pname && $q =~ s{^\Q$pname\E/+}{}) {
			$base = $primary;
		}
		elsif ($q =~ m{^\.worktrees/}) {
			$base = $primary;
		}
		my $norm = clean_rel($q);
		return (undef, 'path may not contain .. or control characters') unless defined $norm && length $norm;
		$abs = "$base/$norm";
	}
	my @parts = grep { length && $_ ne '.' } split m{/+}, $abs;
	$abs = '/' . join('/', @parts);
	my $real = real_path($abs);
	return (undef, 'could not resolve that path') unless length $real;
	my ($root) = sort { length($b) <=> length($a) } grep {
		$real eq $_ || index($real, "$_/") == 0
	} @wt_roots;
	return (undef, 'that path is outside the repo and its worktrees') unless defined $root;
	my $rel = substr($real, length($root));
	$rel =~ s{^/+}{};
	return (undef, 'that path is the repo root') unless length $rel;
	return (undef, 'that path is a folder') if -d $real;
	if ($rel =~ m{^perl/gb/(?:app_actions|guide_tools|coding_tools|capability_policy)_generated\.pl$}) {
		return (undef, "generated jawncode registry: edit the .jawncode source and run perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json --module-out --tools-module-out --coding-module-out --policy-out --policy-module-out and --guard ($rel)");
	}
	if ($rel eq 'VERSION') {
		return (undef, "VERSION is bumped by scripts/version_bump.pl (or the lander), not edited by hand");
	}
	if ($rel eq 'docs/CHANGELOG.md') {
		return (undef, "the lander writes docs/CHANGELOG.md");
	}
	if ($rel =~ m{^(?:\.pio|build)/}) {
		return (undef, "generated build directory: do not write generated build output ($rel)");
	}
	for my $re (@FORBIDDEN) {
		return (undef, "that path is not allowed ($rel)") if $rel =~ $re;
	}
	if (grep { $_ eq $root } @primary_reals) {
		my $base_ref = 'origin/working';
		my $wt_hint = '.worktrees/<task>';
		if ($root ne $primary_real) {
			my $pname = basename($root);
			$base_ref = 'HEAD';
			if ($pname eq 'jawnos-website') { $base_ref = 'main'; }
		}
		return (undef, "$rel is in the primary checkout, which is read-only for agents at every access level - writes belong in a worktree. Make one from the repo root (git worktree add $wt_hint -b agent/<task> $base_ref), run the thread there, and write there instead. (.shots/ and gitignored files are exempt.)")
			unless git_ignored($root, $rel);
	}
	return (undef, 'that path is a symlink, which the agent may not write through') if -l $abs;
	return ({ abs => $real, root => $root, rel => $rel }, '');
}

sub display_of {
	my ($abs) = @_;
	my $parent = dirname($primary_real);
	if (length $parent && index($abs, "$primary_real/") == 0) {
		return substr($abs, length($parent) + 1);
	}
	return $abs;
}

sub read_raw {
	my ($abs) = @_;
	open(my $fh, '<:raw', $abs) or return '';
	local $/;
	my $buf = <$fh>;
	close $fh;
	return defined $buf ? $buf : '';
}

sub lock_paths {
	my (@paths) = @_;
	my %seen;
	my @sorted = sort grep { defined && length && !$seen{$_}++ } @paths;
	return [] unless @sorted;
	my $dir = "$git_common/jawnos-agent-write-locks";
	eval { make_path($dir) } unless -d $dir;
	fail("cannot create the edit lock folder: $dir") unless -d $dir;
	my @handles;
	for my $path (@sorted) {
		my $lock = "$dir/" . sha256_hex($path) . '.lock';
		my $fh;
		unless (sysopen($fh, $lock, O_RDWR() | O_CREAT(), 0666)) {
			my $why = $!;
			close $_ for @handles;
			fail("cannot open the edit lock for $path: $why");
		}
		unless (flock($fh, LOCK_EX)) {
			my $why = $!;
			close $fh;
			close $_ for @handles;
			fail("cannot lock $path for editing: $why");
		}
		push @handles, $fh;
	}
	return \@handles;
}

sub unlock_paths {
	my ($handles) = @_;
	return unless ref $handles eq 'ARRAY';
	for my $fh (reverse @$handles) {
		eval { flock($fh, LOCK_UN); close $fh; };
	}
	@$handles = ();
	return;
}

sub write_atomic {
	my ($abs, $content, $mode) = @_;
	$content = '' unless defined $content;
	my $dir = dirname($abs);
	unless (-d $dir) {
		eval { make_path($dir) };
		return 'could not make that folder' unless -d $dir;
	}
	my $bytes = $content;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	my $tmp = $abs . '.jawn-tmp-' . $$;
	my $flags = O_WRONLY() | O_CREAT() | O_EXCL();
	$flags |= Fcntl::O_NOFOLLOW() if defined &Fcntl::O_NOFOLLOW;
	my $fh;
	unless (sysopen($fh, $tmp, $flags, 0666)) { return 'could not write that file'; }
	binmode($fh);
	chmod($mode & 07777, $tmp) if defined $mode;
	my $ok = print $fh $bytes;
	$ok = 0 unless close($fh);
	unless ($ok) { unlink $tmp; return 'could not write that file'; }
	unless (rename($tmp, $abs)) { unlink $tmp; return 'could not write that file'; }
	return '';
}

# Apply hunk edits, also returning the changed spans as [start,end) offsets in
# the resulting text so a patch can print its hunks with context.
sub apply_edits {
	my ($text, $edits) = @_;
	my @hunks;
	for my $n (0 .. $#$edits) {
		my $e = $edits->[$n];
		return (undef, "edit " . ($n + 1) . ' must be an object with old and new', []) unless ref $e eq 'HASH';
		return (undef, "edit " . ($n + 1) . ' needs a non-empty old string', [])
			unless defined $e->{'old'} && length "$e->{'old'}";
		return (undef, "edit " . ($n + 1) . ' needs a new string', []) unless defined $e->{'new'};
		my $old = "$e->{'old'}";
		my $new = "$e->{'new'}";
		utf8::encode($old) if utf8::is_utf8($old);
		utf8::encode($new) if utf8::is_utf8($new);
		my @pos;
		my $pos = 0;
		while (($pos = index($text, $old, $pos)) >= 0) {
			push @pos, $pos;
			$pos += length $old;
		}
		return (undef, "edit " . ($n + 1) . ' old text was not found', []) unless @pos;
		if (@pos > 1 && !$e->{'all'}) {
			return (undef, "edit " . ($n + 1) . " matched " . scalar(@pos) . " times; include more context or set \"all\": true", []);
		}
		my $oldlen = length $old;
		my $newlen = length $new;
		my $delta = $newlen - $oldlen;
		my @targets = $e->{'all'} ? reverse @pos : ($pos[0]);
		for my $at (@targets) {
			for my $h (@hunks) {
				next if $h->[1] <= $at;
				if ($h->[0] >= $at + $oldlen) {
					$h->[0] += $delta;
					$h->[1] += $delta;
				}
				else {
					$h->[0] += $delta if $h->[0] > $at;
					$h->[1] += $delta if $h->[1] > $at + $oldlen;
				}
			}
			$text = substr($text, 0, $at) . $new . substr($text, $at + $oldlen);
			push @hunks, [$at, $at + $newlen];
		}
	}
	return ($text, '', \@hunks);
}

# Parse a unified diff into {old,new} edits, one per hunk. Accepts git-style
# headers, plain diff -u, and "\ No newline at end of file" markers.
sub parse_unified_diff {
	my ($diff) = @_;
	$diff = '' unless defined $diff;
	my @raw = $diff =~ /([^\n]*\n|[^\n]+)/g;
	my @edits;
	my $cur;
	my ($old_n, $new_n) = (0, 0);
	my $last;
	for my $raw (@raw) {
		my $line = $raw;
		my $has_nl = $line =~ s/\n\z// ? 1 : 0;
		if ($cur) {
			if ($line =~ /^\\ No newline at end of file/) {
				return (undef, 'malformed diff: stray "No newline" marker') unless $last;
				chop($cur->{'old'}) if $last ne '+' && length($cur->{'old'}) && substr($cur->{'old'}, -1) eq "\n";
				chop($cur->{'new'}) if $last ne '-' && length($cur->{'new'}) && substr($cur->{'new'}, -1) eq "\n";
				next;
			}
			my $tag = substr($line, 0, 1);
			if ($tag eq ' ' && $old_n > 0 && $new_n > 0) {
				my $body = substr($line, 1) . ($has_nl ? "\n" : '');
				$cur->{'old'} .= $body;
				$cur->{'new'} .= $body;
				$old_n--; $new_n--; $last = ' ';
			}
			elsif ($tag eq '-' && $old_n > 0) {
				$cur->{'old'} .= substr($line, 1) . ($has_nl ? "\n" : '');
				$old_n--; $last = '-';
			}
			elsif ($tag eq '+' && $new_n > 0) {
				$cur->{'new'} .= substr($line, 1) . ($has_nl ? "\n" : '');
				$new_n--; $last = '+';
			}
			else {
				return (undef, "malformed diff: unexpected hunk line: $line");
			}
			if ($old_n == 0 && $new_n == 0) {
				return (undef, 'malformed diff: hunk has no old text') unless length $cur->{'old'};
				push @edits, $cur;
				$cur = undef;
				$last = undef;
			}
			next;
		}
		next if $line eq '';
		if ($line =~ /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/) {
			$old_n = defined $2 ? $2 : 1;
			$new_n = defined $4 ? $4 : 1;
			$cur = { old => '', new => '' };
			$last = undef;
			next;
		}
		next if $line =~ /^(?:diff --git |index |--- |\+\+\+ |new file mode |deleted file mode |old mode |new mode |similarity index |dissimilarity index |rename from |rename to )/;
		return (undef, "malformed diff: unexpected line: $line");
	}
	return (undef, 'malformed diff: unterminated hunk') if $cur;
	return (undef, 'diff contains no hunks') unless @edits;
	return (\@edits, '');
}

sub new_file_diff {
	my ($rel, $content) = @_;
	$content = '' unless defined $content;
	my @lines = split /\n/, $content, -1;
	my $no_eol = 0;
	if (@lines && $lines[-1] eq '') { pop @lines; }
	elsif (@lines) { $no_eol = 1; }
	my $out = "--- /dev/null\n+++ b/$rel\n";
	my $n = scalar @lines;
	if (!$n) {
		return $out . "@@ -0,0 +0,0 @@\n";
	}
	$out .= "@@ -0,0 +1,$n @@\n";
	for my $line (@lines) {
		$out .= '+' . $line . "\n";
	}
	$out .= "\\ No newline at end of file\n" if $no_eol;
	return $out;
}

sub fallback_existing_diff {
	my ($rel, $old, $new) = @_;
	$old = '' unless defined $old;
	$new = '' unless defined $new;
	my @o = split /\n/, $old, -1;
	my @n = split /\n/, $new, -1;
	my ($o_eol, $n_eol) = (1, 1);
	if (@o && $o[-1] eq '') { pop @o; } else { $o_eol = 0; }
	if (@n && $n[-1] eq '') { pop @n; } else { $n_eol = 0; }
	my $on = scalar @o;
	my $nn = scalar @n;
	my $out = "--- a/$rel\n+++ b/$rel\n";
	if ($on) {
		$out .= "@@ -1,$on +" . ($nn ? "1,$nn" : '0,0') . " @@\n";
	}
	else {
		$out .= "@@ -0,0 +" . ($nn ? "1,$nn" : '0,0') . " @@\n";
	}
	for my $i (0 .. $#o) {
		$out .= '-' . $o[$i] . "\n";
		$out .= "\\ No newline at end of file\n" if $i == $#o && !$o_eol;
	}
	for my $i (0 .. $#n) {
		$out .= '+' . $n[$i] . "\n";
		$out .= "\\ No newline at end of file\n" if $i == $#n && !$n_eol;
	}
	return $out;
}

sub unified_diff_for {
	my ($rel, $previous, $new_text, $existed) = @_;
	return new_file_diff($rel, $new_text) unless $existed;
	my $old = defined $previous ? $previous : '';
	my $new = defined $new_text ? $new_text : '';
	my $dir = eval { tempdir(CLEANUP => 1) };
	return fallback_existing_diff($rel, $old, $new) unless $dir && -d $dir;
	my $oldf = "$dir/old";
	my $newf = "$dir/new";
	open(my $ofh, '>:raw', $oldf) or return fallback_existing_diff($rel, $old, $new);
	print $ofh $old;
	close $ofh;
	open(my $nfh, '>:raw', $newf) or return fallback_existing_diff($rel, $old, $new);
	print $nfh $new;
	close $nfh;
	my ($out, $code, $timed_out) = run_capture(30, 'diff', '-u',
		'--label', "a/$rel", '--label', "b/$rel", $oldf, $newf);
	return fallback_existing_diff($rel, $old, $new) if $timed_out || $code > 1;
	return $out;
}

sub print_dry_run_diff {
	my ($rel, $previous, $new_text, $existed) = @_;
	my $text = unified_diff_for($rel, $previous, $new_text, $existed);
	my @lines = split /\n/, $text, -1;
	pop @lines while @lines && $lines[-1] eq '';
	my $max_lines = 300;
	my $max_bytes = 12000;
	my ($used, $printed) = (0, 0);
	my $total = scalar @lines;
	my $out = '';
	for my $line (@lines) {
		last if $printed >= $max_lines;
		my $chunk = $line . "\n";
		if ($used + length($chunk) > $max_bytes) {
			my $room = $max_bytes - $used;
			if ($printed == 0 && $room > 0) {
				$chunk = substr($chunk, 0, $room);
				$chunk .= "\n" unless $chunk =~ /\n\z/;
				$out .= $chunk;
				$used += length $chunk;
				$printed++;
			}
			last;
		}
		$out .= $chunk;
		$used += length $chunk;
		$printed++;
	}
	if ($printed < $total) {
		$out .= '... (diff truncated: ' . ($total - $printed) . " more line(s))\n";
	}
	print $out unless $json;
	return $out;
}

my %LANG_SHEBANG = (
	python => '#!/usr/bin/env python3',
	perl   => '#!/usr/bin/perl',
	sh     => '#!/bin/sh',
	bash   => '#!/usr/bin/env bash',
);
my %LANG_ALIAS = ( py => 'python', python3 => 'python', pl => 'perl', shell => 'sh' );

sub normalize_lang {
	my ($raw) = @_;
	my $l = defined $raw ? lc "$raw" : '';
	$l =~ s/^\s+|\s+$//g;
	$l = $LANG_ALIAS{$l} if exists $LANG_ALIAS{$l};
	return exists $LANG_SHEBANG{$l} ? $l : '';
}

# Add the language's shebang when the result is a new script (write replaces the
# body; append onto an existing non-empty file leaves its first line alone).
sub apply_lang_shebang {
	my ($text, $lang, $existing_body) = @_;
	return $text unless defined $lang && length $lang;
	return $text unless defined $text && length $text;
	return $text if $text =~ /\A#!/;
	return $text if defined $existing_body && length $existing_body;
	return $LANG_SHEBANG{$lang} . "\n" . $text;
}

sub syntax_problem {
	my ($abs, $content, $root, $lang) = @_;
	$lang = '' unless defined $lang;
	my $lang_check = sub {
		my ($out, $code, $timed_out) = @_;
		return '' if $code == 0 && !$timed_out;
		return "$lang check timed out" if $timed_out;
		my ($line) = grep { /\S/ } split /\n/, ($out // '');
		$line = "$lang syntax check failed" unless defined $line;
		$line =~ s/^\s+|\s+$//g;
		return substr($line, 0, 300);
	};
	if ($lang eq 'python') {
		my $prog = 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), filename=sys.argv[1])';
		my ($out, $code, $timed_out) = run_in($root, 30, 'python3', '-c', $prog, $abs);
		if (!$timed_out && $code == 127) {
			($out, $code, $timed_out) = run_in($root, 30, 'python', '-c', $prog, $abs);
		}
		return '' if !$timed_out && $code == 127;
		return $lang_check->($out, $code, $timed_out);
	}
	if ($lang eq 'perl') {
		return $lang_check->(run_in($root, 30, $^X, '-Ilib', '-c', $abs));
	}
	if ($lang eq 'sh' || $lang eq 'bash') {
		return $lang_check->(run_in($root, 30, $lang, '-n', $abs));
	}
	return '' if $lang;
	return '' if $abs =~ /\.(?:md|txt|ep|js|mjs|cjs|css|html|svg|png|jpg|webp|sh|py|jawncode)$/;
	if ($abs =~ /\.(?:pm|pl|t)$/) {
		my ($out, $code, $timed_out) = run_in($root, 30, $^X, '-Ilib', '-c', $abs);
		return '' if $code == 0 && !$timed_out;
		return 'compile timed out' if $timed_out;
		my ($line) = grep { /\S/ } split /\n/, ($out // '');
		$line = 'perl -c failed' unless defined $line;
		$line =~ s/^\s+|\s+$//g;
		return substr($line, 0, 300);
	}
	if ($abs =~ /\.json$/) {
		my $ok = eval { JSON::PP->new->utf8->decode($content); 1 };
		return '' if $ok;
		my $why = $@ || 'invalid JSON';
		$why =~ s/\s+/ /g;
		return substr($why, 0, 200);
	}
	return '';
}

sub sub_names {
	my ($text) = @_;
	my @names;
	while ($text =~ /^\s*sub\s+([A-Za-z_][A-Za-z0-9_]*)/mg) {
		push @names, $1 unless $1 eq '__ANON__';
	}
	return @names;
}

my @SECRET_PATTERNS = (
	[qr/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/, 'private key header'],
	[qr/(?<![A-Z0-9])AKIA[0-9A-Z]{16}(?![A-Z0-9])/, 'AWS access key'],
	[qr/(?<![A-Za-z0-9])LTAI[0-9A-Za-z]{12,}/, 'Alibaba access key'],
	[qr/(?<![A-Za-z0-9_])ghp_[A-Za-z0-9]{36}(?![A-Za-z0-9])/, 'GitHub token'],
	[qr/(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}/, 'GitHub fine-grained token'],
	[qr/(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}/, 'OpenAI-style API key'],
);

# Lines of new_text that were added relative to old_text (all lines of a new
# file; otherwise a line multiset subtraction). Returns [line_number, text].
sub added_lines {
	my ($old_text, $new_text, $is_new) = @_;
	my $nt = defined $new_text ? $new_text : '';
	my @new = split /\n/, $nt, -1;
	my @added;
	if ($is_new || !defined $old_text) {
		for my $i (0 .. $#new) {
			push @added, [ $i + 1, $new[$i] ];
		}
		return @added;
	}
	my %old_count;
	$old_count{$_}++ for split /\n/, $old_text, -1;
	for my $i (0 .. $#new) {
		my $line = $new[$i];
		if ($old_count{$line}) {
			$old_count{$line}--;
		}
		else {
			push @added, [ $i + 1, $line ];
		}
	}
	return @added;
}

sub secret_problem {
	my ($old_text, $new_text, $is_new) = @_;
	for my $al (added_lines($old_text, $new_text, $is_new)) {
		my ($no, $text) = @$al;
		for my $pat (@SECRET_PATTERNS) {
			return ($pat->[1], $no) if $text =~ $pat->[0];
		}
	}
	return ();
}

sub path_hints {
	my ($rel, $is_new, $old_text, $new_text, $root) = @_;
	my @hints;
	my %seen;
	my $add = sub {
		my ($h) = @_;
		push @hints, $h unless $seen{$h}++;
	};
	my @added = added_lines($old_text, $new_text, $is_new);
	{
		my $extract_keys = sub {
			my ($t) = @_;
			my %k;
			while (($t // '') =~ /subs::lang\(\s*(['"])([A-Za-z0-9_.-]+)\1\s*\)/g) {
				$k{$2} = 1;
			}
			return %k;
		};
		my %old_keys = $extract_keys->($old_text);
		my %new_keys = $extract_keys->($new_text);
		my @added_keys = sort grep { !$old_keys{$_} } keys %new_keys;
		if (@added_keys && defined $root && length $root && -d "$root/perl/language") {
			my @catalogs = sort glob("$root/perl/language/*.pl");
			if (@catalogs) {
				my %cat_text;
				for my $cat (@catalogs) {
					(my $code = basename($cat)) =~ s/\.pl$//;
					$cat_text{$code} = read_raw($cat);
				}
				for my $key (@added_keys) {
					my $q = quotemeta($key);
					my @missing = sort grep {
						$cat_text{$_} !~ /(?:'$q'|"$q")\s*=>/
					} keys %cat_text;
					next unless @missing;
					my @shown = splice(@missing, 0, 8);
					my $more = @missing ? ', ...' : '';
					$add->("new core label '$key' missing from language catalogs: " . join(', ', @shown) . "$more (add the key in all sixteen, docs/AGENTS-translation.md)");
				}
			}
		}
	}
	{
		my (@email_lines, @phone_lines);
		my (%seen_email, %seen_phone);
		for my $al (@added) {
			my ($no, $line) = @$al;
			while ($line =~ /([A-Za-z0-9._%+-]+)@([A-Za-z0-9.-]+\.[A-Za-z]{2,})/g) {
				my ($local, $domain) = (lc $1, lc $2);
				my $ok = 0;
				$ok = 1 if "$local\@$domain" eq 'jonathan.ferwerda@outlook.com';
				$ok = 1 if $local =~ /email_test|email_tester|testing|testings|testingser/;
				$ok = 1 if $domain =~ /\A(?:example\.com|example\.test|example\.invalid|example\.org|example\.net|jawnos\.local)\z/
					|| $domain =~ /\Ajawnos\./;
				push @email_lines, $no unless $ok || $seen_email{$no}++;
			}
			while ($line =~ /\b(?:\+?1[-.\s]?)?(?:\(\d{3}\)|\d{3})[-.\s]\d{3}[-.\s]\d{4}\b/g) {
				my $digits = $&;
				$digits =~ s/\D//g;
				$digits =~ s/^1(?=\d{10}\z)//;
				my $ok = $digits eq '5199188319' || $digits =~ /\A555/
					|| $digits eq '2505001000' || $digits eq '1114433128';
				push @phone_lines, $no unless $ok || $seen_phone{$no}++;
			}
		}
		my $line_label = sub {
			my @n = sort { $a <=> $b } @_;
			return @n == 1 ? "line $n[0]" : 'lines ' . join(', ', @n);
		};
		$add->('non-fixture email address added at ' . $line_label->(@email_lines) . ' (AGENTS.md fixtures rule)') if @email_lines;
		$add->('non-fixture phone number added at ' . $line_label->(@phone_lines) . ' (AGENTS.md fixtures rule)') if @phone_lines;
	}
	my %old_sub = map { $_ => 1 } sub_names($old_text // '');
	my @new_subs = grep { !$old_sub{$_} } sub_names($new_text // '');
	if (@new_subs && $rel =~ m{^lib/JawnOS/Manager/Part\d+\.pm$}) {
		$add->('new Manager helper: add it to lib/JawnOS/Manager/Index.pm (%SUB) and lib/JawnOS/Manager/Declarations.pm (t/54)');
	}
	if (@new_subs && $rel =~ m{^lib/JawnOS/Domain/[^/]+\.pm$}) {
		$add->('new domain sub: add it to lib/JawnOS/Domain/Loader.pm qw(...) (t/91)');
	}
	if (@new_subs && $rel =~ m{^lib/JawnOS/Controller/[^/]+\.pm$}) {
		$add->('new route action: add its row in lib/JawnOS/Routes/ (t/58)');
	}
	if ($is_new && $rel =~ m{^templates/apps/[^/]+\.html\.ep$}) {
		$add->('new app page: add a help topic with app => <name> (t/11)');
	}
	if ($rel =~ m{^templates/} || $rel =~ m{^public/js/manager/}) {
		$add->("UI change: update the app's help topic in the on-screen words (t/11, docs/AGENTS-web.md)");
	}
	if ($rel =~ m{^perl/help/topics_[^/]+\.pl$}) {
		$add->('help topic change: run perl scripts/help_audit.pl and t/11-help.t');
	}
	if ($rel =~ m{^perl/gb/(?:app_actions|guide_tools|coding_tools|capability_policy)(?:_generated)?\.(?:jawncode|pl)$}) {
		$add->('capability change: run perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json --module-out --tools-module-out --coding-module-out --policy-out --policy-module-out and --guard; update t/628, t/631, t/639 (docs/jawncode.md)');
	}
	if ($rel =~ m{^perl/language\.pl$}) {
		$add->('core label change: add the key in all sixteen languages (docs/AGENTS-translation.md)');
	}
	if ($rel =~ m{^public/icons/}) {
		$add->('icon change: run perl scripts/optimize_images.pl --paths public/icons public/images --webp-cache ~/.president/asset_webp --webp-cache-only --min-bytes 0');
	}
	if ($rel =~ m{^(?:jp|jt|jw)/}) {
		$add->('firmware change: build, bump and stage before commit (skill firmware-ota, docs/AGENTS-firmware.md)');
	}
	if ($is_new && $rel =~ m{^scripts/tools/}) {
		$add->('new script in scripts/tools: add its row to scripts/tools/README.md');
	}
	if ($is_new && $rel =~ m{^t/[\w./-]+\.t$}) {
		$add->("new test: add a '# tests-for:' header naming the source file");
	}
	elsif ($is_new && $rel =~ m{^(?:lib|perl|templates|public|scripts|desktop|engine|firmware|installer|qa|remote)/}) {
		$add->("new file: claim it in a test with '# tests-for: $rel' (t/99-untested.t)");
	}
	return @hints;
}

# The gate-tier picker (scripts/tests_for.pl --json --gate --files), the same
# selection tests_for.pl --run and the MCP jawnos_tests use. Cached per root
# and path list so hints and --test share one lookup.
my %tests_for_cache;
sub tests_for_selection {
	my ($records) = @_;
	my (@tests, @unmapped, @deferred);
	my (%seen_t, %seen_u, %seen_d, %roots, @order);
	for my $rec (@$records) {
		my $root = $rec->{'root'};
		next unless defined $root && length $root;
		push @order, $root unless $roots{$root}++;
	}
	for my $root (@order) {
		my (@rels, %seen_r);
		for my $rec (@$records) {
			next unless defined $rec->{'root'} && $rec->{'root'} eq $root;
			my $rel = $rec->{'rel'};
			next unless defined $rel && length $rel;
			push @rels, $rel unless $seen_r{$rel}++;
		}
		next unless @rels;
		my $key = $root . "\0" . join("\0", @rels);
		my $res = $tests_for_cache{$key};
		unless ($res) {
			$res = { tests => [], unmapped => [], deferred => [] };
			if (-f "$root/scripts/tests_for.pl") {
				my ($tout) = run_in($root, 30,
					$^X, "$root/scripts/tests_for.pl", '--json', '--gate', '--files', @rels);
				my $decoded;
				for my $line (reverse split /\n/, ($tout // '')) {
					next unless $line =~ /^\s*\{/;
					$decoded = eval { JSON::PP->new->utf8->decode($line) };
					last if ref $decoded eq 'HASH';
				}
				if (ref $decoded eq 'HASH' && ref $decoded->{'tests'} eq 'ARRAY') {
					for my $k (qw(tests unmapped deferred)) {
						next unless ref $decoded->{$k} eq 'ARRAY';
						$res->{$k} = [ grep { defined $_ && !ref $_ } @{ $decoded->{$k} } ];
					}
				}
			}
			$tests_for_cache{$key} = $res;
		}
		for my $t (@{ $res->{'tests'} }) {
			push @tests, $t unless $seen_t{$t}++;
		}
		for my $u (@{ $res->{'unmapped'} }) {
			push @unmapped, $u unless $seen_u{$u}++;
		}
		for my $d (@{ $res->{'deferred'} }) {
			push @deferred, $d unless $seen_d{$d}++;
		}
	}
	return { tests => \@tests, unmapped => \@unmapped, deferred => \@deferred };
}

sub prose_rel {
	my ($rel) = @_;
	return $rel =~ m{^(?:docs/|.*\.md$|LICENSE$|\.agents/|\.shots/)};
}

sub delta_script_for {
	my ($root) = @_;
	for my $p (
		(defined $primary_real && length $primary_real ? "$primary_real/scripts/worktree_delta.pl" : ()),
		(defined $root && length $root ? "$root/scripts/worktree_delta.pl" : ()),
		"$Bin/worktree_delta.pl",
	) {
		return $p if defined $p && length $p && -f $p;
	}
	return '';
}

sub worktree_warnings {
	my ($root, $rel_or_rels) = @_;
	my @rels = ref $rel_or_rels eq 'ARRAY' ? @$rel_or_rels : ($rel_or_rels);
	@rels = grep { defined && length } @rels;
	return () unless defined $root && length $root && @rels;
	my $script = delta_script_for($root);
	return () unless length $script;
	my @args = ($script, '--json', '--worktree', $root);
	push @args, '--file', $_ for @rels;
	my ($raw, $code) = run_in($root, 15, $^X, @args);
	return () if $code != 0 || !defined $raw || !length $raw;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	return () unless ref $data eq 'HASH' && ref $data->{'warnings'} eq 'ARRAY';
	return grep { defined $_ && length $_ } @{ $data->{'warnings'} };
}

sub claim_script_for {
	my ($root) = @_;
	for my $p (
		(defined $primary_real && length $primary_real ? "$primary_real/scripts/agent_claim.pl" : ()),
		(defined $root && length $root ? "$root/scripts/agent_claim.pl" : ()),
		"$Bin/agent_claim.pl",
	) {
		return $p if defined $p && length $p && -f $p;
	}
	return '';
}

sub claim_warnings {
	my ($root, $rel_or_rels) = @_;
	my @rels = ref $rel_or_rels eq 'ARRAY' ? @$rel_or_rels : ($rel_or_rels);
	@rels = grep { defined && length } @rels;
	return () unless defined $root && length $root && @rels;
	my $claims_dir = defined $git_common && length $git_common ? "$git_common/agent-claims" : '';
	return () unless length $claims_dir && -d $claims_dir;
	my $script = claim_script_for($root);
	return () unless length $script;
	my ($raw, $code) = run_in($root, 15, $^X, $script, 'warn', '--paths', join(',', @rels), '--worktree', $root, '--json');
	return () if $code != 0 || !defined $raw || !length $raw;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	return () unless ref $data eq 'HASH' && ref $data->{'warnings'} eq 'ARRAY';
	my @msgs;
	for my $w (@{ $data->{'warnings'} }) {
		next unless ref $w eq 'HASH';
		my $id = defined $w->{'id'} && length $w->{'id'} ? $w->{'id'} : '?';
		my $who = defined $w->{'agent'} && length $w->{'agent'} ? $w->{'agent'} : '?';
		my $task = defined $w->{'task'} ? $w->{'task'} : '';
		my $goal = defined $w->{'goal'} ? $w->{'goal'} : '';
		$goal =~ s/\s+/ /g;
		$goal = substr($goal, 0, 120) . '...' if length $goal > 123;
		my @hit = (ref $w->{'paths'} eq 'ARRAY' && @{ $w->{'paths'} })
			? @{ $w->{'paths'} } : @rels;
		my %seen_rel;
		for my $rel (@hit) {
			next if !defined $rel || !length $rel || $seen_rel{$rel}++;
			my $msg = "claim board: $rel is being worked on by $who in claim $id";
			$msg .= " [task $task]" if length $task;
			$msg .= " - goal: \"$goal\"" if length $goal;
			$msg .= ' (shared co-edit opt-in)' if $w->{'shared'};
			$msg .= "; coordinate: jawnos_claim message --to $id --text \"...\" (or perl scripts/agent_claim.pl message --to $id --text \"...\")";
			push @msgs, $msg;
		}
	}
	return @msgs;
}

# write-guard verifies the worktree's claim and its linked job slice, not the
# individual file (its --paths goes unused), so a batch write to several files
# in one worktree needs one guard call, not one per file. The result is kept
# for the rest of this process.
my %claim_guard_cache;
sub claim_guard_problem {
	my ($root, $rel) = @_;
	return '' unless defined $root && length $root && defined $rel && length $rel;
	return '' if $rel =~ m{^\.shots/};
	return '' if git_ignored($root, $rel);
	my $script = claim_script_for($root);
	return '' unless length $script;
	return $claim_guard_cache{$root} if exists $claim_guard_cache{$root};
	my ($raw, $code) = run_in($root, 15, $^X, $script, 'write-guard', '--worktree', $root, '--paths', $rel, '--json');
	return $claim_guard_cache{$root} = '' if $code == 0;
	my $data = eval { JSON::PP->new->utf8->decode($raw // '') };
	if (ref $data eq 'HASH' && defined $data->{'error'} && length $data->{'error'}) {
		return $claim_guard_cache{$root} = "claim guard: $data->{'error'}";
	}
	my $text = defined $raw && $raw =~ /\S/ ? $raw : 'claim guard failed';
	return $claim_guard_cache{$root} = "claim guard: $text";
}

sub emit_warnings {
	my ($records) = @_;
	return if $no_warn;
	my (%seen, @warnings);
	my %by_root;
	for my $rec (@$records) {
		my $root = $rec->{'root'};
		my $rel = $rec->{'rel'};
		next unless defined $root && length $root && defined $rel && length $rel;
		push @{ $by_root{$root} }, $rel unless grep { $_ eq $rel } @{ $by_root{$root} || [] };
	}
	for my $root (sort keys %by_root) {
		my @rels = @{ $by_root{$root} };
		for my $w (claim_warnings($root, \@rels), worktree_warnings($root, \@rels)) {
			next unless defined $w && length $w;
			push @warnings, $w unless $seen{$w}++;
		}
	}
	push @j_warnings, @warnings;
	return if $json;
	for my $w (@warnings) {
		print "warning: $w\n";
	}
	return;
}

sub note_test {
	my ($t) = @_;
	push @j_tests, $t unless $j_tests_seen{$t}++;
}

sub json_hunks {
	my ($text, $hunks) = @_;
	return [] unless $hunks && @$hunks;
	my @lines = split /\n/, ($text // ''), -1;
	pop @lines if @lines && $lines[-1] eq '';
	my $n = scalar @lines;
	my @out;
	for my $h (@$hunks) {
		my ($s, $e) = @$h;
		my $sl = line_of_offset($text // '', $s);
		my $el = $e > $s ? line_of_offset($text // '', $e - 1) : $sl;
		$sl = 1 if $sl < 1;
		$el = $sl if $el < $sl;
		if ($n) {
			$sl = $n if $sl > $n;
			$el = $n if $el > $n;
		}
		push @out, { start => $sl, end => $el };
	}
	return \@out;
}

sub json_file_entry {
	my ($rec) = @_;
	my $text = defined $rec->{'new_text'} ? $rec->{'new_text'} : '';
	return {
		path => $rec->{'path_given'},
		display => $rec->{'display'},
		rel => $rec->{'rel'},
		new => $rec->{'existed'} ? JSON::PP::false : JSON::PP::true,
		changed => $rec->{'changed'} ? JSON::PP::true : JSON::PP::false,
		ignored => $rec->{'ignored'} ? JSON::PP::true : JSON::PP::false,
		bytes => length $text,
		sha256 => sha256_hex($text),
		hunks => json_hunks($text, $rec->{'hunks'}),
	};
}

sub emit_json_success {
	print JSON::PP->new->canonical->encode({
		ok => JSON::PP::true,
		dry_run => $dry_run ? JSON::PP::true : JSON::PP::false,
		files => \@j_files,
		tests => \@j_tests,
		help => \@j_help,
		hints => \@j_hints,
		warnings => \@j_warnings,
		test => $j_test,
		diff => (@j_diff ? join("\n", @j_diff) : undef),
	}), "\n";
	return;
}

sub emit_hints {
	my ($records) = @_;
	my $all_scratch = @$records ? !grep { ($_->{'rel'} // '') !~ m{^\.shots/} } @$records : 0;
	my $all_prose = @$records ? !grep { !prose_rel($_->{'rel'} // '') } @$records : 0;
	# A scratch write has no test mapping or help topic, and a prose write (docs,
	# a markdown note, a skill file) is never a help topic's template: skip the
	# subprocesses that can only answer "none" for those records. A doc write
	# still asks tests_for.pl, because tests do claim docs.
	my $selection = $all_scratch ? { tests => [], unmapped => [], deferred => [] } : tests_for_selection($records);
	my @tests = @{ $selection->{'tests'} };
	my @shown = @tests > $HINT_TEST_CAP ? @tests[0 .. $HINT_TEST_CAP - 1] : @tests;
	note_test($_) for @shown;
	my @help_lines;
	my %seen_help;
	my %roots_seen;
	for my $rec (($all_prose || $all_scratch) ? () : @$records) {
		my $root = $rec->{'root'};
		next unless defined $root && length $root && !$roots_seen{$root}++;
		next unless -f "$root/scripts/where.pl";
		my @rels = grep { defined && length } map { $_->{'root'} eq $root ? $_->{'rel'} : () } @$records;
		next unless @rels;
		my ($wout) = run_in($root, 20, $^X, "$root/scripts/where.pl", @rels);
		for my $line (split /\n/, ($wout // '')) {
			next unless $line =~ /help::/;
			$line =~ s/^\s+|\s+$//g;
			next if $seen_help{$line}++;
			push @help_lines, $line;
		}
	}
	push @j_help, @help_lines;
	my @hints;
	my %seen_h;
	if (@tests > @shown) {
		my $extra = scalar(@tests) - scalar(@shown);
		my $h = "test selection has $extra more test(s); run scripts/tests_for.pl --json --gate --files ... for the full list";
		$seen_h{$h}++;
		push @hints, $h;
	}
	for my $u (@{ $selection->{'unmapped'} }) {
		my $h = "no test claims $u; the gate runs its t/00-load.t pin (promotion runs the full suite)";
		next if $seen_h{$h}++;
		push @hints, $h;
	}
	for my $d (@{ $selection->{'deferred'} }) {
		my $h = "deferred to promotion: $d";
		next if $seen_h{$h}++;
		push @hints, $h;
	}
	for my $rec (@$records) {
		for my $hint (path_hints($rec->{'rel'}, $rec->{'is_new'}, $rec->{'previous'}, $rec->{'new_text'}, $rec->{'root'})) {
			next if $seen_h{$hint}++;
			push @hints, $hint;
		}
	}
	push @j_hints, @hints;
	return if $json || $quiet;
	if (@shown) {
		print 'tests: ' . join(', ', @shown)
			. (@tests > @shown ? ' (+' . (scalar(@tests) - scalar(@shown)) . ' more)' : '') . "\n";
	}
	else {
		my @prose = grep { prose_rel($_->{'rel'}) } @$records;
		if (@prose == @$records) {
			print "tests: none (prose, skill or scratch)\n";
		}
		elsif (grep { -f "$_->{'root'}/scripts/tests_for.pl" } @$records) {
			my ($non) = grep { !prose_rel($_->{'rel'}) } @$records;
			my $rel = $non ? $non->{'rel'} : $records->[0]{'rel'};
			print "tests: none claimed yet - add or update a t/ test with '# tests-for: $rel'\n";
		}
	}
	for my $line (@help_lines) {
		print "help: $line\n";
	}
	for my $hint (@hints) {
		print "hint: $hint\n";
	}
	return;
}

sub line_of_offset {
	my ($text, $off) = @_;
	$off = 0 if !defined $off || $off < 0;
	my $prefix = substr($text, 0, $off);
	return 1 + ($prefix =~ tr/\n//);
}

sub print_hunks {
	my ($display, $text, $hunks, $budget) = @_;
	return unless $hunks && @$hunks;
	return if $budget->{'lines'} <= 0 || $budget->{'bytes'} <= 0;
	my @lines = split /\n/, $text, -1;
	pop @lines if @lines && $lines[-1] eq '';
	my $n = scalar @lines;
	return unless $n;
	my %changed;
	my @wins;
	for my $h (@$hunks) {
		my ($s, $e) = @$h;
		my $sl = line_of_offset($text, $s);
		my $el = $e > $s ? line_of_offset($text, $e - 1) : $sl;
		$sl = 1 if $sl < 1;
		$sl = $n if $sl > $n;
		$el = 1 if $el < 1;
		$el = $n if $el > $n;
		$el = $sl if $el < $sl;
		$changed{$_} = 1 for $sl .. $el;
		my $a = $sl - 3;
		$a = 1 if $a < 1;
		my $b = $el + 3;
		$b = $n if $b > $n;
		push @wins, [$a, $b];
	}
	@wins = sort { $a->[0] <=> $b->[0] } @wins;
	my @merged;
	for my $w (@wins) {
		if (@merged && $w->[0] <= $merged[-1][1] + 1) {
			$merged[-1][1] = $w->[1] if $w->[1] > $merged[-1][1];
		}
		else {
			push @merged, [@$w];
		}
	}
	my $header = "hunk $display:\n";
	if ($budget->{'lines'} <= 0 || $budget->{'bytes'} < length $header) {
		$budget->{'lines'} = 0;
		$budget->{'bytes'} = 0;
		return;
	}
	print $header;
	$budget->{'lines'}--;
	$budget->{'bytes'} -= length $header;
	my $stopped = 0;
	for my $w (@merged) {
		for my $ln ($w->[0] .. $w->[1]) {
			my $mark = $changed{$ln} ? '>' : ' ';
			my $line = sprintf('%s%4d: %s', $mark, $ln, $lines[$ln - 1]);
			my $len = length($line) + 1;
			if ($budget->{'lines'} <= 1 || $budget->{'bytes'} < $len) {
				$stopped = 1;
				last;
			}
			print "$line\n";
			$budget->{'lines'}--;
			$budget->{'bytes'} -= $len;
		}
		last if $stopped;
	}
	if ($stopped) {
		my $tl = "  ... (hunk output truncated)\n";
		if ($budget->{'lines'} > 0 && $budget->{'bytes'} >= length $tl) {
			print $tl;
			$budget->{'lines'}--;
			$budget->{'bytes'} -= length $tl;
		}
	}
	$budget->{'lines'} = 0 if $budget->{'lines'} < 0;
	$budget->{'bytes'} = 0 if $budget->{'bytes'} < 0;
	return;
}

sub run_scoped_tests {
	my ($records) = @_;
	my $root = $records->[0]{'root'};
	my $selection = tests_for_selection($records);
	my @tests = @{ $selection->{'tests'} };
	for my $i (0 .. $#tests) {
		last if $i >= $HINT_TEST_CAP;
		note_test($tests[$i]);
	}
	unless (-f "$root/scripts/tests_for.pl") {
		$j_test = { status => 'skipped', files => [], exit => 0, lines => [] };
		print "test: skipped (tests_for.pl not present)\n" unless $json;
		return 0;
	}
	unless (-f "$root/scripts/run_tests.pl") {
		$j_test = { status => 'skipped', files => [@tests], exit => 0, lines => [] };
		print "test: skipped (run_tests.pl not present)\n" unless $json;
		return 0;
	}
	unless (@tests) {
		$j_test = { status => 'none', files => [], exit => 0, lines => [] };
		print "test: none claimed (skipped)\n" unless $json;
		return 0;
	}
	my ($out, $code, $timed_out) = run_in($root, 300, $^X, "$root/scripts/run_tests.pl", '--jobs', '2', @tests);
	if ($timed_out) {
		$j_test = { status => 'fail', files => [@tests], exit => 1, lines => ['timeout'] };
		print "test: FAIL (timeout)\n" unless $json;
		return 1;
	}
	if ($code == 0) {
		$j_test = { status => 'pass', files => [@tests], exit => 0, lines => [] };
		print 'test: PASS (' . scalar(@tests) . " file(s))\n" unless $json;
		return 0;
	}
	my @lines = split /\n/, ($out // '');
	my @fail = grep { /not ok|FAIL|Failed test|Result:\s*FAIL|Dubious|Looks like/i } @lines;
	@fail = @lines unless @fail;
	my @kept;
	my $bytes = 0;
	my $n = 0;
	for my $l (@fail) {
		last if $n >= 40;
		$l = substr($l, 0, 500);
		my $len = length($l) + 1;
		last if $bytes + $len > 2000 && $n > 0;
		push @kept, $l;
		$bytes += $len;
		$n++;
	}
	$j_test = { status => 'fail', files => [@tests], exit => $code, lines => \@kept };
	unless ($json) {
		print "test: FAIL (exit $code)\n";
		for my $l (@kept) {
			print "  $l\n";
		}
	}
	return 1;
}

my $stdin = do {
	binmode(STDIN);
	local $/;
	my $d = <STDIN>;
	defined $d ? $d : '';
};

if ($batch) {
	my $data = eval { JSON::PP->new->utf8->decode($stdin) };
	fail('--batch expects JSON on stdin (an array or {"files":[...]})') if $@ || !defined $data;
	my $entries;
	if (ref $data eq 'ARRAY') { $entries = $data; }
	elsif (ref $data eq 'HASH' && ref $data->{'files'} eq 'ARRAY') { $entries = $data->{'files'}; }
	fail('--batch expects a JSON array or {"files":[...]}') unless defined $entries;
	fail('--batch needs a non-empty list of files') unless @$entries;

	my @prepared;
	my %seen_path;
	for my $i (0 .. $#$entries) {
		my $e = $entries->[$i];
		fail("batch entry $i must be an object with path and content or edits") unless ref $e eq 'HASH';
		my $p = $e->{'path'};
		fail("batch entry $i needs a path") unless defined $p && !ref $p && length "$p";
		utf8::encode($p) if utf8::is_utf8($p);
		my $label = "batch entry $i ($p)";
		my ($target, $why) = resolve_target($p);
		fail("$label: $why") unless $target;
		my $abs = $target->{'abs'};
		if (exists $seen_path{$abs}) {
			fail("$label: duplicate path already named by entry $seen_path{$abs}");
		}
		$seen_path{$abs} = $i;
		push @prepared, {
			index => $i,
			entry => $e,
			path_given => "$p",
			label => $label,
			abs => $abs,
			root => $target->{'root'},
			rel => $target->{'rel'},
		};
	}
	my $batch_locks = $dry_run ? [] : lock_paths(map { $_->{'abs'} } @prepared);
	my @plans;
	for my $item (@prepared) {
		my $e = $item->{'entry'};
		my $i = $item->{'index'};
		my $p = $item->{'path_given'};
		my $label = $item->{'label'};
		my $abs = $item->{'abs'};
		my $root = $item->{'root'};
		my $rel = $item->{'rel'};
		my $existed = -f $abs ? 1 : 0;
		my $previous = $existed ? read_raw($abs) : undef;
		my $mode = $existed ? ((stat($abs))[2] & 07777) : undef;
		if (exists $e->{'expect_sha256'}) {
			my $want = $e->{'expect_sha256'};
			fail("$label: expect_sha256 must be a string") if !defined $want || ref $want;
			fail("$label: expect-sha256 needs an existing file: $rel") unless $existed;
			my $cur = lc sha256_hex($previous // '');
			fail("$label: stale write: $rel current sha256 $cur != expected " . lc $want)
				if $cur ne lc $want;
		}
		my $has_content = exists $e->{'content'};
		my $edits = exists $e->{'edits'} ? $e->{'edits'} : $e->{'patches'};
		my $has_edits = defined $edits;
		fail("$label has both content and edits") if $has_content && $has_edits;
		fail("$label needs content or edits") unless $has_content || $has_edits;

		my $elang = '';
		if (exists $e->{'lang'} && defined $e->{'lang'}) {
			$elang = normalize_lang($e->{'lang'});
			fail("$label: unknown lang '$e->{'lang'}' (use python, perl, sh or bash)") unless length $elang;
		}
		my $eappend = $e->{'append'} ? 1 : 0;
		my $new_text;
		my @hunks;
		my $verb;
		if ($has_content) {
			fail("$label: content must be a string") if ref $e->{'content'};
			$new_text = defined $e->{'content'} ? "$e->{'content'}" : '';
			utf8::encode($new_text) if utf8::is_utf8($new_text);
			if ($eappend) {
				$new_text = (defined $previous ? $previous : '') . $new_text;
				$verb = 'appended';
			}
			else {
				$verb = 'wrote';
			}
			$new_text = apply_lang_shebang($new_text, $elang, $eappend ? ($previous // '') : '');
		}
		else {
			fail("$label: append needs content") if $eappend;
			fail("$label: edits need an existing file: $rel (use content to create one)") unless $existed;
			fail("$label: edits must be a non-empty list of {old,new} hunks")
				unless ref $edits eq 'ARRAY' && @$edits;
			my ($nt, $err, $hs) = apply_edits($previous // '', $edits);
			fail("$label: $err") if length $err;
			$new_text = $nt;
			@hunks = @$hs;
			$verb = 'patched';
		}
		my $changed = (!defined $previous || $new_text ne $previous) ? 1 : 0;
		if ($changed) {
			my ($skind, $sline) = secret_problem($previous, $new_text, !$existed);
			fail("$label: content looks like a secret literal ($skind) at line $sline; not written") if defined $skind;
		}
		push @plans, {
			index => $i,
			path_given => "$p",
			abs => $abs,
			root => $root,
			rel => $rel,
			display => display_of($abs),
			existed => $existed,
			previous => $previous,
			mode => $mode,
			new_text => $new_text,
			hunks => \@hunks,
			verb => $verb,
			lang => $elang,
			changed => $changed,
			ignored => $changed ? git_ignored($root, $rel) : 0,
		};
	}

	my %guard_checked;
	for my $plan (@plans) {
		next unless $plan->{'changed'};
		my $key = $plan->{'root'} . "\0" . $plan->{'rel'};
		next if $guard_checked{$key}++;
		my $why = claim_guard_problem($plan->{'root'}, $plan->{'rel'});
		fail("$plan->{'rel'}: $why") if length $why;
	}

	if ($dry_run) {
		for my $plan (@plans) {
			if (!$plan->{'changed'}) {
				print "no change to $plan->{'display'}\n" unless $json;
				next;
			}
			my $dt = print_dry_run_diff($plan->{'rel'}, $plan->{'previous'}, $plan->{'new_text'}, $plan->{'existed'});
			push @j_diff, $dt if $json;
		}
		my @wrecs = map { { root => $_->{'root'}, rel => $_->{'rel'} } }
			grep { $_->{'changed'} } @plans;
		emit_warnings(\@wrecs) if @wrecs;
		if ($json) {
			@j_files = map { json_file_entry($_) } @plans;
			emit_json_success();
		}
		exit 0;
	}

	my @written;
	my $rollback = sub {
		for my $plan (reverse @written) {
			if ($plan->{'existed'}) {
				write_atomic($plan->{'abs'}, $plan->{'previous'}, $plan->{'mode'});
			}
			else {
				unlink $plan->{'abs'};
			}
		}
	};

	for my $plan (@plans) {
		next unless $plan->{'changed'};
		my $werr = write_atomic($plan->{'abs'}, $plan->{'new_text'}, $plan->{'mode'});
		if (length $werr) {
			$rollback->();
			fail("batch entry $plan->{'index'} ($plan->{'path_given'}): $werr");
		}
		push @written, $plan;
	}

	unless ($no_check) {
		for my $plan (@plans) {
			next unless $plan->{'changed'};
			my $problem = syntax_problem($plan->{'abs'}, $plan->{'new_text'}, $plan->{'root'}, $plan->{'lang'});
			if (length $problem) {
				$rollback->();
				fail("batch entry $plan->{'index'} ($plan->{'path_given'}): writing $plan->{'rel'} breaks it: $problem; all files were restored");
			}
		}
	}
	unlock_paths($batch_locks);

	if ($json) {
		@j_files = map { json_file_entry($_) } @plans;
	}
	my $budget = { 'lines' => 60, 'bytes' => 4000 };
	for my $plan (@plans) {
		if (!$plan->{'changed'}) {
			print "no change to $plan->{'display'}\n" unless $json;
			next;
		}
		my $bytes = length $plan->{'new_text'};
		print "$plan->{'verb'} $bytes byte" . ($bytes == 1 ? '' : 's')
			. " to $plan->{'display'} (" . ($plan->{'existed'} ? 'updated' : 'new') . ")\n"
			unless $json;
	}
	unless ($json || $quiet) {
		for my $plan (@plans) {
			next unless $plan->{'changed'};
			print_hunks($plan->{'display'}, $plan->{'new_text'}, $plan->{'hunks'}, $budget)
				if $plan->{'hunks'} && @{ $plan->{'hunks'} };
		}
	}
	my @records = map {
		{
			display => $_->{'display'},
			rel => $_->{'rel'},
			root => $_->{'root'},
			existed => $_->{'existed'},
			is_new => !$_->{'existed'},
			previous => $_->{'previous'},
			new_text => $_->{'new_text'},
		}
	} grep { $_->{'changed'} } @plans;
	emit_warnings(\@records) if @records;
	if (@records) {
		emit_hints(\@records) unless $no_hints;
		if ($run_test) {
			my $failed = run_scoped_tests(\@records);
			if ($failed) {
				fail('scoped tests failed') if $json;
				exit 1;
			}
		}
	}
	emit_json_success() if $json;
	exit 0;
}

my ($target, $why) = resolve_target($arg);
fail($why) unless $target;
my $abs = $target->{'abs'};
my $root = $target->{'root'};
my $rel = $target->{'rel'};
my $locks = $dry_run ? [] : lock_paths($abs);
my $existed = -f $abs ? 1 : 0;
my $previous = $existed ? read_raw($abs) : undef;
my $mode = $existed ? ((stat($abs))[2] & 07777) : undef;

if (defined $expect_sha256) {
	fail("--expect-sha256 needs an existing file: $rel") unless $existed;
	my $cur = lc sha256_hex($previous // '');
	my $want = lc $expect_sha256;
	fail("stale write: $rel current sha256 $cur != expected $want") if $cur ne $want;
}

my $lang_norm = '';
if (defined $lang && length $lang) {
	$lang_norm = normalize_lang($lang);
	fail("unknown --lang '$lang' (use python, perl, sh or bash)") unless length $lang_norm;
}

my $new_text;
my $hunks = [];
if ($patch) {
	fail("--patch needs an existing file: $rel (write the whole file from stdin to create one)") unless $existed;
	my $edits = eval { JSON::PP->new->utf8->decode($stdin) };
	fail('--patch expects JSON on stdin (a list of {old,new,all?} hunks)') if $@ || !defined $edits;
	$edits = $edits->{'edits'} if ref $edits eq 'HASH' && ref $edits->{'edits'} eq 'ARRAY';
	fail('--patch expects a non-empty list of {old,new} hunks') unless ref $edits eq 'ARRAY' && @$edits;
	my ($new_text_p, $edit_error, $hs) = apply_edits($previous // '', $edits);
	fail($edit_error) if length $edit_error;
	$new_text = $new_text_p;
	$hunks = $hs;
}
elsif ($diff_mode) {
	fail("--diff needs an existing file: $rel (write the whole file from stdin to create one)") unless $existed;
	my ($edits, $parse_error) = parse_unified_diff($stdin);
	fail($parse_error) if length $parse_error;
	my ($new_text_p, $edit_error, $hs) = apply_edits($previous // '', $edits);
	fail($edit_error) if length $edit_error;
	$new_text = $new_text_p;
	$hunks = $hs;
}
elsif ($append) {
	$new_text = (defined $previous ? $previous : '') . $stdin;
}
else {
	$new_text = $stdin;
}
$new_text = apply_lang_shebang($new_text, $lang_norm, $append ? ($previous // '') : '');

my $display = display_of($abs);
my $path_given = $arg;
my $changed = (defined $previous && $new_text eq $previous) ? 0 : 1;
my $ignored = $changed ? git_ignored($root, $rel) : 0;
if ($changed) {
	my ($skind, $sline) = secret_problem($previous, $new_text, !$existed);
	fail("content looks like a secret literal ($skind) at line $sline; not written") if defined $skind;
}
if (!$changed) {
	print "no change to $display\n" unless $json;
	if ($json) {
		push @j_files, json_file_entry({
			path_given => $path_given, display => $display, rel => $rel,
			existed => $existed, changed => 0, ignored => $ignored, new_text => $new_text, hunks => $hunks,
		});
		emit_json_success();
	}
	exit 0;
}
my $guard_why = claim_guard_problem($root, $rel);
fail($guard_why) if length $guard_why;
if ($dry_run) {
	my $dt = print_dry_run_diff($rel, $previous, $new_text, $existed);
	push @j_diff, $dt if $json;
	emit_warnings([{ root => $root, rel => $rel }]);
	if ($json) {
		push @j_files, json_file_entry({
			path_given => $path_given, display => $display, rel => $rel,
			existed => $existed, changed => 1, ignored => $ignored, new_text => $new_text, hunks => $hunks,
		});
		emit_json_success();
	}
	exit 0;
}

my $write_error = write_atomic($abs, $new_text, $mode);
fail($write_error) if length $write_error;

unless ($no_check) {
	my $problem = syntax_problem($abs, $new_text, $root, $lang_norm);
	if (length $problem) {
		if ($existed) {
			write_atomic($abs, $previous, $mode);
			fail("writing $rel breaks it: $problem; the file was restored to its previous content");
		}
		unlink $abs;
		fail("writing $rel breaks it: $problem; the file was removed");
	}
}
unlock_paths($locks);

my $verb = $append ? 'appended' : (($patch || $diff_mode) ? 'patched' : 'wrote');
my $bytes = $append ? length $stdin : length $new_text;
print "$verb $bytes byte" . ($bytes == 1 ? '' : 's') . " to $display (" . ($existed ? 'updated' : 'new') . ")\n"
	unless $json;
if (defined $expect_sha256) {
	print 'sha256: ', sha256_hex($new_text), "\n" unless $json;
}

if ($json) {
	push @j_files, json_file_entry({
		path_given => $path_given, display => $display, rel => $rel,
		existed => $existed, changed => 1, ignored => $ignored, new_text => $new_text, hunks => $hunks,
	});
}
else {
	my $budget = { 'lines' => 60, 'bytes' => 4000 };
	print_hunks($display, $new_text, $hunks, $budget)
		if !$quiet && $hunks && @$hunks;
}

my $record = {
	display => $display,
	rel => $rel,
	root => $root,
	existed => $existed,
	is_new => !$existed,
	previous => $previous,
	new_text => $new_text,
};
emit_warnings([$record]);
emit_hints([$record]) unless $no_hints;
if ($run_test) {
	my $failed = run_scoped_tests([$record]);
	if ($failed) {
		fail('scoped tests failed') if $json;
		exit 1;
	}
}
emit_json_success() if $json;
exit 0;
