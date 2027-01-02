#!/usr/bin/perl

# Pick the tests that cover a change, so iteration does not pay for the whole
# suite. The pre-push hook still runs every test in parallel: this is a
# shortcut, and it fails safe - a changed path no test claims selects the full
# suite rather than nothing.
#
#   perl scripts/tests_for.pl                   working tree vs HEAD (and new files)
#   perl scripts/tests_for.pl --staged          what is staged
#   perl scripts/tests_for.pl --range A..B      a commit range
#   perl scripts/tests_for.pl --files a b       explicit paths
#   perl scripts/tests_for.pl --run             run the selection (parallel)
#   perl scripts/tests_for.pl --run --jobs 4    the run, with runner switches
#                                               (--jobs, --serial, --slots, --no-pool,
#                                                --nice, --quiet)
#   perl scripts/tests_for.pl --all             every test
#   perl scripts/tests_for.pl --list-for PATH   tests that claim PATH
#   perl scripts/tests_for.pl --check-dir-claims [--root DIR]
#                                               every directory a test scans is claimed
#   perl scripts/tests_for.pl --json            machine-readable
#   perl scripts/tests_for.pl --strict          exit 2 instead of running everything
#
# Each t/*.t declares its surface in a header, within the first 40 lines:
#
#   # tests-for: perl/subroutines.pl lib/JawnOS/Domain/*.pm
#   # covers:    name formatting and path safety
#
# A path is claimed when a `tests-for:` glob matches it, or when the test body
# spells the path out (a source-grep test usually does). Globs: `*` within one
# path segment, `**` across segments, `?` one character, a trailing `/` means
# everything under that directory.
#
# A test that scans a directory (`glob("$root/<dir>/*.pm")` or a File::Find
# walk of "$root/<dir>") claims that tree in its `tests-for:` header, so a new
# file in it runs the scan at landing: `<dir>/` (or an ancestor) for a
# recursive File::Find walk, and a matching glob like `<dir>/*.pm` for a glob
# scan. A scan that is genuinely not a claim (it reads a dir another test owns)
# carries `# dir-claim: ok <why>` on the scan line. `--check-dir-claims` reports
# every unclaimed scan and is run by t/99-untested.t.
#
# A markdown file still selects the header tests that pin its content, except
# tests whose header also claims an engine source or engine build script: a
# docs edit must not trigger an audio, video or web/UI cargo build.
#
# --gate is the landing coordinator's (and warden's) mode, for the working
# branch only. The promotion to main still runs the full suite, so the gate
# trades breadth for minutes: a registry/map file (Domain/Loader.pm, the
# Manager maps, the route rows, language/help registries) selects only its
# pin tests instead of the ~200 tests that list it as a dependency; a new
# file in a directory whose other files are claimed selects those claimants
# (sibling fallback, capped) instead of the full suite; whole-tree audit
# tests (the locator/test-map/agent-index audits) are deferred to promotion;
# and a path still unmapped selects the t/00-load pin rather than 1,200
# tests. Without --gate none of this applies and the fail-safe above stands.
#
# --run defaults to --gate (iterate mode, unless --no-gate or --strict): the
# local run an agent makes before enqueueing selects the same tier the
# landing gate will run, instead of the registry flood twice. Asking without
# --run (a listing, --json for a caller that passes its own mode) is
# unchanged.
#
# --release is the same narrowing for a gate that lands on main directly
# (agent_land.pl, land_promote.pl), where no later full gate exists: the
# deferred audits run, and nightly tests claimed by the change run. It
# implies --gate for registry/sibling/unmapped handling.
#
# A path no header claims is looked up again through scripts/agent_help.pl: the
# file is an app's page or script, and the tests that claim that app's other
# files are the ones to run. The full suite is still the answer when even that
# finds nothing - the fallback only narrows, it never guesses.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use FindBin ();
use Getopt::Long qw(GetOptions);
use IPC::Open3 ();
use Storable qw(nstore retrieve);
use Symbol ();
use Time::HiRes ();

my $root = abs_path("$FindBin::Bin/..");

my ($staged, $range, $all, $run, $json, $strict, $list_for, $files_flag, $nightly, $gate, $release, $no_gate);
my ($jobs, $serial, $slots, $no_pool, $nice, $quiet, $max_ratio);
my ($check_dir_claims, $opt_root);
GetOptions(
	'staged'     => \$staged,
	'range=s'    => \$range,
	'all'        => \$all,
	'run'        => \$run,
	'json'       => \$json,
	'strict'     => \$strict,
	'list-for=s' => \$list_for,
	'check-dir-claims' => \$check_dir_claims,
	'root=s'     => \$opt_root,
	'files'      => \$files_flag,
	'jobs=s'     => \$jobs,
	'serial'     => \$serial,
	'slots=s'    => \$slots,
	'no-pool'    => \$no_pool,
	'nice=s'     => \$nice,
	'quiet'      => \$quiet,
	'nightly'    => \$nightly,
	'gate'       => \$gate,
	'release'    => \$release,
	'no-gate'    => \$no_gate,
	'max-ratio=s' => \$max_ratio,
	'help|h'     => sub { usage(); exit 0 },
) or do { usage(); exit 2 };

if (defined $jobs && ($jobs !~ /^\d+$/ || $jobs < 1)) {
	die "tests_for: --jobs needs a positive number\n";
}
if (defined $slots && ($slots !~ /^\d+$/ || $slots < 1)) {
	die "tests_for: --slots needs a positive number\n";
}
if (defined $nice && ($nice !~ /^\d+$/ || $nice > 20)) {
	die "tests_for: --nice needs a number from 0 to 20\n";
}
if (defined $max_ratio && ($max_ratio !~ /^\d*\.?\d+$/ || $max_ratio < 0 || $max_ratio > 1)) {
	die "tests_for: --max-ratio needs a number from 0 to 1\n";
}

# Runner switches this picker forwards with --run. They are what make the
# selected tests share the box's slot pool and yield to the house, exactly as a
# direct scripts/run_tests.pl call does.
my @runner;
push @runner, '--jobs', $jobs if defined $jobs;
push @runner, '--serial' if $serial;
push @runner, '--slots', $slots if defined $slots;
push @runner, '--no-pool' if $no_pool;
push @runner, '--nice', $nice if defined $nice;
push @runner, '--quiet' if $quiet;
push @runner, '--nightly' if $nightly;

# The release tier narrows like the gate; only its deferrals differ (below).
$gate = 1 if $release;

# Iterating defaults to the gate tier: --run is the pre-commit/local check an
# agent runs minutes before the landing gate runs the same selection, so
# paying for the registry flood and the deferred audits locally only burns
# the shared box twice. --no-gate restores the full claiming selection;
# --strict refuses the default (it asked for the fail-safe, not a tier).
$gate = 1 if $run && !$strict && !$no_gate;
$gate = 0 if $no_gate;

# Leftover arguments are paths, so `tests_for.pl lib/Foo.pm` works.
my @given = @ARGV;

# --- what the tests claim ----------------------------------------------------

my $HEADER_LINES = 40;

my %globs;    # t/foo.t => [ 'lib/…', … ]
my %covers;   # t/foo.t => human phrase
my %nightly;  # t/foo.t => 1 when its header says `# suite: nightly`
my %glob_re;
my (%body_hits, %body_fallback);
my @test_files;

sub rel {
	my $path = shift;
	$path =~ s{^\Q$root\E/+}{};
	return $path;
}

sub read_headers {
	@test_files = sort glob("$root/t/*.t");
	for my $file (@test_files) {
		my $rel = rel($file);
		open(my $fh, '<', $file) or next;
		my $n = 0;
		while (my $line = <$fh>) {
			last if $n >= $HEADER_LINES;
			$n++;
			if ($line =~ /^#\s*tests-for:\s*(.*?)\s*$/) {
				push @{ $globs{$rel} }, split ' ', $1;
			}
			elsif ($line =~ /^#\s*covers:\s*(.*?)\s*$/) {
				$covers{$rel} = $1;
			}
			elsif ($line =~ /^#\s*suite:\s*nightly\b/) {
				$nightly{$rel} = 1;
			}
		}
		close $fh;
	}
}
# --- the header index cache -------------------------------------------------
# read_headers opens every t/*.t (about 1,300 files) and reads its first 40
# lines: the largest cost of a tests_for call (agent_write hints and the MCP
# tests tool run it often). The parsed headers are kept in a Storable cache
# under the git common dir, keyed by each test's stat signature (subsecond
# mtime, size, inode) and by a SHA-1 of this script's source, so a changed or
# new test file rebuilds it and any edit to this parser invalidates it. A tree
# without git (a fixture root) reads the headers as before.
my $HEADER_CACHE_VERSION_CACHE;
sub header_cache_version {
	return $HEADER_CACHE_VERSION_CACHE if defined $HEADER_CACHE_VERSION_CACHE;
	my $sha = eval {
		open(my $fh, '<', __FILE__) or die;
		binmode $fh;
		local $/;
		my $src = <$fh>;
		close $fh;
		sha1_hex(defined $src ? $src : '');
	};
	$HEADER_CACHE_VERSION_CACHE = defined $sha && length $sha ? $sha : 'v1';
	return $HEADER_CACHE_VERSION_CACHE;
}

# A cache file lives in a shared writable .git: accept only plain data after
# retrieve (hashes, arrays, scalars, JSON::PP booleans, depth-capped), so a
# tampered Storable file cannot revive objects or fire thaw hooks.
sub cache_plain_data {
	my ($v, $depth) = @_;
	$depth = 0 unless defined $depth;
	return 0 if $depth > 32;
	return 1 if !defined $v || !ref $v;
	my $r = ref $v;
	return 1 if $r eq 'JSON::PP::Boolean';
	return 0 unless $r eq 'HASH' || $r eq 'ARRAY';
	if ($r eq 'HASH') {
		for my $k (keys %$v) {
			return 0 if ref $k;
			return 0 unless cache_plain_data($v->{$k}, $depth + 1);
		}
		return 1;
	}
	for my $e (@$v) { return 0 unless cache_plain_data($e, $depth + 1); }
	return 1;
}

sub git_common_dir_for_root {
	my ($r) = @_;
	my $dot = "$r/.git";
	return $dot if -d $dot;
	return '' unless -f $dot;
	open(my $fh, '<', $dot) or return '';
	my $line = <$fh>;
	close $fh;
	my ($gd) = ($line // '') =~ /^gitdir:\s*(.+?)\s*$/;
	return '' unless defined $gd && length $gd;
	$gd = "$r/$gd" unless $gd =~ m{^/};
	if ($gd =~ s{/worktrees/[^/]+$}{}) { return -d $gd ? $gd : ''; }
	return -d $gd ? $gd : '';
}

sub header_cache_path {
	my $common = git_common_dir_for_root($root);
	return '' unless length $common;
	return "$common/jawnos-cache/tests-for-" . sha1_hex($root) . '.sto';
}

sub load_header_cache {
	my ($sigs, $names) = @_;
	my $path = header_cache_path();
	return 0 unless length $path && -f $path;
	my $data = eval { retrieve($path) };
	return 0 unless ref $data eq 'HASH'
		&& ($data->{'version'} // '') eq header_cache_version()
		&& ($data->{'root'} // '') eq $root
		&& ref $data->{'sigs'} eq 'HASH'
		&& ref $data->{'rows'} eq 'ARRAY'
		&& cache_plain_data($data);
	my @have = sort keys %{ $data->{'sigs'} };
	return 0 unless @have == @$names;
	for my $name (@$names) {
		my $s = $data->{'sigs'}{$name};
		return 0 unless defined $s && $s eq ($sigs->{$name} // '');
	}
	for my $row (@{ $data->{'rows'} }) {
		next unless ref $row eq 'ARRAY' && defined $row->[0] && length "$row->[0]";
		my $gstr = defined $row->[1] ? "$row->[1]" : '';
		$globs{ $row->[0] } = [ split ' ', $gstr ] if length $gstr;
		$covers{ $row->[0] } = "$row->[2]" if defined $row->[2] && length "$row->[2]";
		$nightly{ $row->[0] } = 1 if $row->[3];
	}
	@test_files = map { "$root/$_" } @$names;
	return 1;
}

sub save_header_cache {
	my ($sigs) = @_;
	my $path = header_cache_path();
	return unless length $path;
	my ($cdir) = $path =~ m{^(.*)/[^/]+$};
	make_path($cdir) unless -d $cdir;
	return unless -d $cdir;
	my %keys = map { $_ => 1 } (keys %globs, keys %covers, keys %nightly);
	my @rows = map {
		[ $_, join(' ', @{ $globs{$_} || [] }), ($covers{$_} // ''), ($nightly{$_} ? 1 : 0) ]
	} sort keys %keys;
	my $tmp = "$path.$$.tmp";
	if (eval { nstore({ version => header_cache_version(), root => $root, sigs => $sigs,
		rows => \@rows }, $tmp); 1 }) {
		rename($tmp, $path) or unlink $tmp;
	}
	else {
		unlink $tmp;
	}
	return;
}

if (defined $opt_root && length $opt_root) {
	die "tests_for: --root is only for --check-dir-claims\n" unless $check_dir_claims;
	$root = abs_path($opt_root);
	die "tests_for: --root directory does not exist\n" unless defined $root && length $root && -d $root;
}
{
	my @files = sort glob("$root/t/*.t");
	my @names = map { rel($_) } @files;
	my %sigs;
	for my $file (@files) {
		my @st = Time::HiRes::stat($file);
		next unless @st;
		$sigs{ rel($file) } = sprintf('%.6f:%d:%d', $st[9], $st[7], $st[1]);
	}
	unless (load_header_cache(\%sigs, \@names)) {
		read_headers();
		save_header_cache(\%sigs) if keys %sigs;
	}
}

if ($check_dir_claims) {
	my @off = dir_claim_offenders($root, \%globs);
	if ($json) {
		my @rows;
		for my $o (@off) {
			my %esc = map { $_ => do { my $v = $o->{$_}; $v =~ s/(["\\])/\\$1/g; $v } }
				qw(test kind dir pattern claim);
			push @rows, sprintf('{"test":"%s","line":%d,"kind":"%s","dir":"%s","pattern":"%s","claim":"%s"}',
				$esc{'test'}, $o->{'line'}, $esc{'kind'}, $esc{'dir'}, $esc{'pattern'}, $esc{'claim'});
		}
		print '{"ok":', (@off ? 'false' : 'true'), ',"offenders":[', join(',', @rows), "]}\n";
	}
	elsif (!@off) {
		print "dir_claims: every scanned directory is claimed by its test's tests-for header\n";
	}
	else {
		print 'dir_claims: ' . scalar(@off) . " unclaimed directory scan(s):\n";
		for my $o (@off) {
			print "  $o->{'test'}:$o->{'line'}  $o->{'kind'} $o->{'dir'}",
				(length($o->{'pattern'}) ? "/$o->{'pattern'}" : ''), "\n";
			print "    add `$o->{'dir'}/` to its tests-for header (or `# dir-claim: ok <why>` on the scan line)\n";
		}
	}
	exit(@off ? 1 : 0);
}

sub glob_to_re {
	my $glob = shift;
	$glob =~ s{^\./}{};
	my $prefix = $glob =~ s{/$}{} ? 1 : 0;
	my $re = quotemeta $glob;
	$re =~ s/\\\*\\\*/.*/g;
	$re =~ s/\\\*/[^\/]*/g;
	$re =~ s/\\\?/[^\/]/g;
	$re .= '(?:/.*)?' if $prefix;
	return qr/^$re$/;
}

# Reverse the header globs once: the common exact file path and directory
# prefix are hash lookups, and only the few wildcard globs run a regex. A
# whole-tree audit used to test every changed path against every test header.
my %header_index_ready;
my (%exact_tests, %dir_tests, @wild_globs);
sub header_index {
	return if $header_index_ready{1}++;
	for my $test (sort keys %globs) {
		for my $glob (@{ $globs{$test} }) {
			my $g = $glob;
			$g =~ s{^\./}{};
			if ($g !~ /[?*]/) {
				if ($g =~ m{^(.*)/$}) {
					push @{ $dir_tests{$1} }, $test;
				}
				else {
					push @{ $exact_tests{$g} }, $test;
				}
				next;
			}
			push @wild_globs, [ $glob_re{$glob} ||= glob_to_re($glob), $test ];
		}
	}
	return;
}

sub header_hits_for {
	my ($path) = @_;
	header_index();
	my %hit;
	for my $t ( @{ $exact_tests{$path} || [] } ) { $hit{$t} = 1 }
	my $p = $path;
	while (length $p) {
		for my $t ( @{ $dir_tests{$p} || [] } ) { $hit{$t} = 1 }
		last unless $p =~ s{/[^/]+$}{};
	}
	for my $w (@wild_globs) {
		$hit{$w->[1]} = 1 if $path =~ $w->[0];
	}
	return [ sort keys %hit ];
}

# The claims that name the file itself: an exact path or a wildcard glob. The
# directory prefix walk in header_hits_for is left out on purpose. A test that
# claims a directory scans it; that is not a claim on every file a directory
# holds, and for an @NOT_TESTED_LATE asset it must not be read as one (a
# vendored script under public/js/ otherwise selected every test that scans
# public/js/ - t/93 'a claimed app file is matched directly').
sub header_direct_hits_for {
	my ($path) = @_;
	header_index();
	my %hit;
	for my $t ( @{ $exact_tests{$path} || [] } ) { $hit{$t} = 1 }
	for my $w (@wild_globs) {
		$hit{$w->[1]} = 1 if $path =~ $w->[0];
	}
	return [ sort keys %hit ];
}

# Tests that mention a path in their body (not their header). One git grep per
# path is cheap and exact; a large change set scans the test bodies once instead
# of reading every body for every changed path. A repo without git falls back
# to reading the bodies for the paths it is asked about.
sub _body_word_ere {
	my ($path) = @_;
	return '(^|[^A-Za-z0-9_./-])' . quotemeta($path) . '([^A-Za-z0-9_./-]|$)';
}

sub _git_grep_body_tests {
	my ($path) = @_;
	return undef unless defined $path && length $path && $path !~ /[\x00-\x1f]/;
	my @match = $path =~ m{/}
		? ('-F', '-e', $path)
		: ('-E', '-e', _body_word_ere($path));
	my ($in, $out);
	my $err = Symbol::gensym();
	my $pid = eval {
		IPC::Open3::open3($in, $out, $err,
			'git', '-C', $root, 'grep', '--untracked', '--exclude-standard',
			'-l', '-z', @match, '--', ':(glob)t/*.t')
	};
	return undef unless $pid;
	close $in;
	local $/;
	my $raw = <$out> // '';
	my $e   = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $st = $? >> 8;
	return undef unless $st == 0 || $st == 1;
	my @files = grep { length } split /\0/, $raw;
	return [ grep { m{^t/[^/]+\.t$} } sort @files ];
}

sub _load_bodies {
	return if %body_fallback;
	for my $file (@test_files) {
		open(my $fh, '<', $file) or next;
		my $rel = rel($file);
		$body_fallback{$rel} = do { local $/; <$fh> } // '';
		close $fh;
	}
	return;
}

sub _index_body_tests {
	my ($path) = @_;
	_load_bodies();
	my @out;
	# A top-level name without a '/' (the launcher script, a root file) is a
	# word: a plain substring match found "jawn" inside "jawnos" and selected
	# almost every test for a launcher change (job 492). Require a non-word
	# character on each side of it; a path with a '/' keeps the exact substring.
	my $word = $path =~ m{/} ? undef : qr{(?<![A-Za-z0-9_./-])\Q$path\E(?![A-Za-z0-9_./-])};
	for my $test (sort keys %body_fallback) {
		if (defined $word) {
			push @out, $test if $body_fallback{$test} =~ $word;
		}
		else {
			push @out, $test if index($body_fallback{$test}, $path) >= 0;
		}
	}
	return \@out;
}

sub body_hits_for {
	my ($path) = @_;
	return [] unless defined $path && length $path;
	return $body_hits{$path} if exists $body_hits{$path};
	my $hits = _git_grep_body_tests($path);
	$hits = _index_body_tests($path) unless defined $hits;
	$body_hits{$path} = $hits;
	return $hits;
}

# When many paths change (an audit passing every tracked file), scan the test
# bodies once and match path-safe runs from path-segment boundaries. Paths with
# whitespace or other non-path characters, or no '/', are tested with index().
sub prime_body_hits {
	my ($paths) = @_;
	my %want = map { $_ => 1 } grep { defined && length && !exists $body_hits{$_} } @$paths;
	for my $p (keys %want) {
		$want{"lib/$1"} = 1 if $p =~ m{^t/lib/([^/]+\.js)$};
	}
	return unless keys %want;
	if (keys(%want) <= 24) {
		body_hits_for($_) for sort keys %want;
		return;
	}
	my (@lens, %lens, @fallback);
	for my $p (keys %want) {
		if (length($p) >= 4 && $p =~ m{\A[A-Za-z0-9_.+/-]+\z} && index($p, '/') >= 0) {
			$lens{ length $p } = 1;
		}
		else {
			push @fallback, $p;
		}
	}
	@lens = sort { $b <=> $a } keys %lens;
	my $fallback_re;
	if (@fallback) {
		my $alt = join('|', map { quotemeta } sort { length($b) <=> length($a) || $a cmp $b } @fallback);
		# Whole word only: a no-slash name like the launcher is a prefix of the
		# project name too (see _index_body_tests).
		$fallback_re = qr/(?<![A-Za-z0-9_])((?:$alt))(?![A-Za-z0-9_])/;
	}
	my $want_n = scalar keys %want;
	my %hits;
	for my $file (@test_files) {
		open(my $fh, '<', $file) or next;
		my $text = do { local $/; <$fh> } // '';
		close $fh;
		my $rel = rel($file);
		my %got;
		if ($fallback_re) {
			while ($text =~ /$fallback_re/g) { $got{$1} = 1 }
		}
		my $got_n = scalar keys %got;
		while ($text =~ m{([A-Za-z0-9_.+/-]{4,})}g) {
			my $run = $1;
			next if index($run, '/') < 0;
			my $rlen = length $run;
			my @starts = (0);
			my $pos = 0;
			while (($pos = index($run, '/', $pos)) >= 0) {
				my $s = $pos + 1;
				push @starts, $s if $s + 4 <= $rlen;
				$pos++;
			}
			for my $s (@starts) {
				my $avail = $rlen - $s;
				for my $L (@lens) {
					next if $L > $avail;
					my $cand = substr($run, $s, $L);
					next unless $want{$cand};
					next if $got{$cand};
					$got{$cand} = 1;
					$got_n++;
				}
			}
			last if $got_n >= $want_n;
		}
		for my $p (keys %got) {
			$hits{$p}{$rel} = 1;
		}
	}
	for my $p (keys %want) {
		$body_hits{$p} = [ sort keys %{ $hits{$p} || {} } ];
	}
	return;
}

# Tests that claim a single repo-relative path, best match first.
sub tests_for_path {
	my $path = shift;
	my %hit = map { $_ => 1 } @{ header_hits_for($path) };
	for my $test ( @{ body_hits_for($path) } ) { $hit{$test} = 1 }
	if ($path =~ m{^t/lib/([^/]+\.js)$}) {
		for my $test ( @{ body_hits_for("lib/$1") } ) { $hit{$test} = 1 }
	}
	return sort keys %hit;
}

# --- the landing gate (--gate) ----------------------------------------------
# Registry/map files are listed as a dependency by every test that preloads
# the layer (189 tests name Domain/Loader.pm alone), so a one-line map change
# used to select hundreds of feature tests. In gate mode they select their
# pin tests - the tests written to check the map itself - plus whatever the
# wave's other files claim. The full feature sweep still runs at promotion.
my %REGISTRY_PINS = (
	'lib/JawnOS/Domain/Loader.pm'        => [qw(t/91-domain-loader-qa.t t/00-load.t)],
	'lib/JawnOS/Manager/Index.pm'        => [qw(t/54-manager-split.t t/00-load.t)],
	'lib/JawnOS/Manager/Declarations.pm' => [qw(t/54-manager-split.t t/00-load.t)],
	'perl/language.pl'                   => [qw(t/10-language.t)],
	'perl/help.pl'                       => [qw(t/11-help.t)],
	# Preload/fan-out files, like Loader.pm: tests require them, but a change
	# there is covered by the pin tests that check the tools/agent layer.
	'perl/gb/03_engines_and_tools.pl'    => [qw(t/628-jawncode-golden.t t/631-jawncode-registry-flip.t t/639-jawncode-guide-tools-flip.t t/1259-jawncode-coding-tools-flip.t t/1197-coding-tools.t t/663-search-media-filters.t t/00-load.t)],
	'lib/JawnOS/Manager/Part29.pm'       => [qw(t/1197-coding-tools.t t/1363-coding-access.t t/54-manager-split.t t/00-load.t)],
);

sub registry_pins {
	my $path = shift;
	return $REGISTRY_PINS{$path} if exists $REGISTRY_PINS{$path};
	if ($path eq 'lib/JawnOS/Routes.pm' || index($path, 'lib/JawnOS/Routes/') == 0) {
		return [qw(t/58-route-contract.t t/00-load.t)];
	}
	return [qw(t/11-help.t)] if index($path, 'perl/help/topics_') == 0;
	return undef;
}

# Whole-tree audits: valuable, slow (tens of seconds each under load), and
# blind to which file changed. The gate defers them to the promotion's full
# suite; a change to the audit test itself still runs it here.
sub gate_deferred {
	my $test = shift;
	return 1 if $test =~ m{^t/96-where};
	return 1 if grep { $test eq $_ }
		qw(t/93-test-map.t t/97-agent-help.t t/98-help-audit.t t/99-untested.t t/107-where-audit.t);
	return 0;
}

my @tracked_files;
sub tracked_files {
	return @tracked_files if @tracked_files;
	@tracked_files = git_lines('ls-files', '--cached', '--others', '--exclude-standard');
	return @tracked_files;
}

# Header-claims only (the body-mention tier is what made registries explode,
# and a sibling's own body mention of the new file would be circular anyway).
sub header_tests_for_path {
	my $path = shift;
	return @{ header_hits_for($path) };
}

# A test that claims an engine source or an engine build script runs cargo
# (audio, video or the web/UI hosts); a markdown claim must not drag that build
# into a prose edit. The engine source path itself still selects the test.
my @ENGINE_BUILD_SCRIPTS = qw(
	scripts/build_engine.pl
	scripts/build_video.pl
	scripts/build_web.pl
);
my %engine_build_test;
sub test_builds_engine {
	my ($test) = @_;
	return $engine_build_test{$test} if exists $engine_build_test{$test};
	my $builds = 0;
	for my $glob ( @{ $globs{$test} || [] } ) {
		my $g = $glob;
		$g =~ s{^\./}{};
		if ( $g eq 'engine' || $g =~ m{^engine/} ) { $builds = 1; last }
		for my $script (@ENGINE_BUILD_SCRIPTS) {
			if ( $g !~ /[?*]/ ? $g eq $script : $script =~ glob_to_re($g) ) {
				$builds = 1;
				last;
			}
		}
		last if $builds;
	}
	return $engine_build_test{$test} = $builds;
}

# A new split file (jt/jt_15_*.ino) is claimed by nobody yet, and used to
# force the full suite. Its directory-mates are claimed by the firmware
# tests; selecting those is the honest scope. Capped, and only for a small
# directory: in a directory with hundreds of files the union is the suite.
sub sibling_tests {
	my $path = shift;
	return () unless $path =~ m{^(.*)/[^/]+$};
	my $dir = $1;
	my @siblings = grep {
		$_ ne $path && $_ =~ m{^(.*)/[^/]+$} && $1 eq $dir
	} tracked_files();
	return () if @siblings > 80;
	my %seen;
	my @hit;
	for my $sib (@siblings) {
		for my $t (header_tests_for_path($sib)) {
			push @hit, $t unless $seen{$t}++;
		}
	}
	return () if @hit > 40;
	return @hit;
}

# --- the change --------------------------------------------------------------

sub git_lines {
	my @cmd = @_;
	open(my $fh, '-|', 'git', '-C', $root, @cmd) or return ();
	my @out = map { chomp; $_ } grep { /\S/ } <$fh>;
	close $fh;
	return @out;
}

my @changed;
if ($list_for) {
	my @hit = tests_for_path(rel($list_for));
	if ($json) {
		print "{\"path\":\"$list_for\",\"tests\":[" .
			join(',', map { qq{"$_"} } @hit) . "]}\n";
	}
	else {
		printf "%-32s %s\n", $_, ($covers{$_} || '') for @hit;
	}
	exit(@hit ? 0 : 1);
}
elsif (@given) {
	@changed = map { rel($_) } @given;
}
elsif ($range) {
	@changed = git_lines('diff', '--name-only', '--no-renames', $range);
}
elsif ($staged) {
	@changed = git_lines('diff', '--name-only', '--cached', '--no-renames');
}
elsif (!$all) {
	@changed = (
		git_lines('diff', '--name-only', '--no-renames', 'HEAD'),
		git_lines('ls-files', '--others', '--exclude-standard'),
	);
}

my %seen;
@changed = grep { length && !$seen{$_}++ } @changed;
if (@changed > 24) {
	my @prime = @changed;
	for my $p (@changed) {
		push @prime, "lib/$1" if $p =~ m{^t/lib/([^/]+\.js)$};
	}
	prime_body_hits(\@prime);
}

my @every = sort keys %globs;

# --- map the change ----------------------------------------------------------

# A shared Perl harness module under t/lib/*.pm is in every test's process; no
# header can scope it. That is true of the shared harness (591 tests `use
# JawnOSTest` and 434 use RepoSource, none of them naming the path, so no header
# or body tier can enumerate their users) - those stay full-suite.
# Any other t/lib file is a standalone fixture: a JS fixture one test loads by
# header claim or by the "$FindBin::Bin/lib/<name>.js" idiom, a standalone .pl
# helper one test runs by path (t/lib/share_crypto_wrap.pl, t/2383) - so those
# scope like any other claimed file. Unclaimed, they still fail safe below
# (full suite, or the gate's t/00-load.t pin in --gate mode).
sub forces_full_suite {
	my $path = shift;
	return 1 if $path =~ m{^t/lib/} && $path =~ /\.pm$/;
	return 0;
}

# --- the derived tier --------------------------------------------------------
# A `tests-for:` header is the first word on what a test covers, and the map
# drifts. Most of the drift is not a surprise, though: a template or a script
# belongs to an app, and that app's other files are already claimed. agent_help
# derives the app relation from the tree (the same brief an agent reads), so a
# change to an app's page runs the app's tests rather than the whole suite.
#
# Only the *file list* comes from agent_help: the matching stays here, in
# tests_for_path, so the repository has one glob rule. An unclaimed file that
# belongs to no app still runs the full suite - the fail-safe is untouched.
my $agent_help_loaded;

sub derived_tests {
	my $path = shift;
	unless (defined $agent_help_loaded) {
		$agent_help_loaded = eval { require "$root/scripts/agent_help.pl"; 1 } ? 1 : 0;
	}
	return () unless $agent_help_loaded;

	my @tests;
	for my $app (agent_help::app_for_path($path)) {
		my $entry = agent_help::resolve_name($app) or next;
		push @tests, tests_for_path($_) for agent_help::sources($entry);
	}
	my %seen;
	return grep { !$seen{$_}++ } @tests;
}

# Nothing a test can observe. Kept short and explicit so a new directory is
# unmapped (and therefore safe) rather than silently ignored.
my @NOT_TESTED = (
	qr{^docs/},
	qr{^\.shots/},
	qr{^releases/},
	qr{^server/},
	qr{\.md$},
	qr{^LICENSE$},
	qr{(?:^|/)\.gitignore$},
	qr{^\.gitattributes$},
	qr{^config\.json$},
	# Repo chrome no tree test observes (t/99 mirrors this classification).
	qr{^\.github/},
	qr{^\.zed/},
	qr{^Makefile\.PL$},
	qr{^training/},
);

# Static or generated assets and harness/data trees a Perl test does not
# observe file by file (t/99 mirrors this classification). These are checked
# AFTER the claim lookup below (@NOT_TESTED_LATE), unlike the list above:
# some files inside these trees ARE claimed (the studio pedal art, the boot
# logo), and a claim must keep selecting its test. An unclaimed file in one
# of these trees is ignored instead of forcing the full suite.
my @NOT_TESTED_LATE = (
	qr{^public/cursors/sets/},
	qr{^public/js/(?:jquery-ui|jquery\.ui\.touch-punch|moment|numeral)},
	# Vendored face-reader library and its small nets; see docs/THIRD-PARTY.md.
	qr{^public/js/vendor/},
	qr{^public/images/(?:cards|characters|decipherable|make believe|rooms|studio|jbuttons|jonathans|palette|marker|icons)/},
	qr{^public/css/images/},
	qr{^public/icons/(?:lymeboard|original|pos)/},
	qr{^public/icons/src/[^/]+\.(?:svg|png)$},
	qr{^public/icons/[^/]+\.(?:png|svg|jpg|ico)$},
	qr{^public/sounds/},
	# QA harnesses run by the qa profiles, not by this suite.
	qr{^qa/(?:android|qemu|refund)/},
	qr{^qa/coding_night/agent_stub\.pl$},
	# Firmware generated data and vendored blobs: font/model headers, LVGL
	# fonts and configs, board JSON, partition tables, licences, dev tools.
	# The sketches that include them are claimed by the firmware tests.
	qr{^(?:jt|jw)/(?:data|boards|fonts|patches|tools)/},
	qr{^(?:jt|jw)/[^/]*(?:LICENSE|NOTICE|OFL-|Apache-)[^/]*$},
	qr{^(?:jt|jw)/[^/]*model[^/]*\.h$},
	qr{^jt/(?:Final_Frontier|Latin_Hiragana|NotoSansBold|Unicode_Test)[^/]*\.h$},
	qr{^(?:jt|jw)/lv_conf\.h$},
	qr{^(?:jt|jw|jh|jp/[^/]+)/partitions\.csv$},
);

sub not_tested {
	my $path = shift;
	# The lander bumps VERSION itself at the tip; a branch's own VERSION hunk
	# claims nothing (dozens of tests merely mention the file).
	return 1 if $gate && $path =~ m{(?:^|/)VERSION$};
	for my $re (@NOT_TESTED) {
		return 1 if $path =~ $re;
	}
	return 0;
}

sub not_tested_late {
	my $path = shift;
	for my $re (@NOT_TESTED_LATE) {
		return 1 if $path =~ $re;
	}
	return 0;
}

my (%selected, %path_tests, %path_app, %path_sibling, @unmapped, @gate_unmapped, @ignored);
for my $path (@changed) {
	if ($path =~ m{^t/([^/]+)\.t$}) {
		# A deleted test cannot run. It selects nothing, and it does not force
		# the full suite either: a source left uncovered by its removal is
		# caught by t/99 (an untested file fails the push).
		if (!-e "$root/$path") {
			$path_tests{$path} = '(deleted)';
			next;
		}
		# a test's own edit selects that test
		$selected{"t/$1.t"} = 1;
		$path_tests{$path} = [ "t/$1.t" ];
		next;
	}
	if (forces_full_suite($path)) {
		push @unmapped, $path;
		$path_tests{$path} = 'unmapped';
		next;
	}
	if (not_tested($path)) {
		# A doc/markdown file is ignored by default, but a test whose
		# `tests-for:` header names it pins its content (AGENTS.md, the baked
		# protocols). Honor that explicit header claim; the body-mention tier
		# stays off so a stray filename in prose cannot widen a docs change.
		# A test that builds an engine is skipped: docs must not rebuild one.
		my @claimed = ($path =~ /\.md$/) ? header_tests_for_path($path) : ();
		@claimed = grep { !test_builds_engine($_) } @claimed if @claimed;
		if (@claimed) {
			$selected{$_} = 1 for @claimed;
			$path_tests{$path} = \@claimed;
			next;
		}
		push @ignored, $path;
		$path_tests{$path} = '(not tested)';
		next;
	}
	# Gate mode: a registry/map file selects its pins, not its dependents.
	# When no pin exists in this tree (a fixture repo), fall through to the
	# normal claiming below, which keeps the old fail-safe there.
	if ($gate && (my $pins = registry_pins($path))) {
		my @hit = grep { -e "$root/$_" } @$pins;
		if (@hit) {
			$selected{$_} = 1 for @hit;
			$path_tests{$path} = \@hit;
			next;
		}
	}
	my @hit = tests_for_path($path);
	if (not_tested_late($path) && @hit) {
		# An asset-class file (@NOT_TESTED_LATE) is claimed only by a test that
		# names it (an exact path, a wildcard glob or a body mention that could
		# observe it). A directory claim over the tree it lives in - public/js/,
		# public/js/manager/ - is not a claim on the file: keeping those selected
		# every test that scans the folder for a vendored library script
		# (public/js/jquery-ui.js), which is what t/93 pins.
		my %direct = map { $_ => 1 }
			( @{ header_direct_hits_for($path) }, @{ body_hits_for($path) } );
		@hit = grep { $direct{$_} } @hit;
	}
	if (!@hit && not_tested_late($path)) {
		# Unclaimed asset/data file (see @NOT_TESTED_LATE): a claim above
		# would have selected its test; without one, nothing observes it.
		push @ignored, $path;
		$path_tests{$path} = '(not tested)';
		next;
	}
	unless (@hit) {
		@hit = derived_tests($path);
		$path_app{$path} = join(', ', agent_help::app_for_path($path)) if @hit;
	}
	unless (@hit) {
		@hit = sibling_tests($path) if $gate;
		$path_sibling{$path} = 1 if @hit;
	}
	if (@hit) {
		$selected{$_} = 1 for @hit;
		$path_tests{$path} = \@hit;
	}
	elsif ($gate && -e "$root/t/00-load.t") {
		# Still unmapped: the gate runs the smoke pin and leaves the path
		# named for the wave event; promotion's full suite is the backstop.
		push @gate_unmapped, $path;
		$selected{'t/00-load.t'} = 1;
		$path_tests{$path} = 'gate-unmapped (t/00-load.t)';
	}
	else {
		push @unmapped, $path;
		$path_tests{$path} = 'unmapped';
	}
}

my @tests = $all ? @every : sort keys %selected;
my $full  = $all ? 1 : (@unmapped ? 1 : 0);
@tests = @every if $full;

# The working gate is the non-nightly suite. A change that touches a
# `# suite: nightly` file must not pull it into that gate; the nightly and
# promotion runs pass --nightly, where cargo and the hardware are present.
if (!$nightly && !$release) {
	@tests = grep { !$nightly{$_} } @tests;
}

# Gate mode defers the whole-tree audits to promotion (see gate_deferred),
# unless the wave itself edited that audit test.
my @deferred;
if ($gate && !$all && !$release) {
	my %changed_test;
	for my $c (@changed) {
		$changed_test{"t/$1.t"} = 1 if $c =~ m{^t/([^/]+)\.t$};
	}
	@deferred = grep { gate_deferred($_) && !$changed_test{$_} } @tests;
	if (@deferred) {
		my %drop = map { $_ => 1 } @deferred;
		@tests = grep { !$drop{$_} } @tests;
	}
}

# How broad is this "scoped" run, really? A hot path (loader, routes) can select
# most of the suite, and the caller should know before it pays for it. The ratio
# is only reported; --max-ratio is the one switch that lets it change the run.
my $every_count = scalar @every;
my $ratio_sel   = $every_count ? scalar(@tests) / $every_count : 0;
if (defined $max_ratio && $ratio_sel > $max_ratio) {
	$full      = 1;
	@tests     = @every;
	$ratio_sel = $every_count ? scalar(@tests) / $every_count : 0;
}
my $ratio            = sprintf('%.2f', $ratio_sel);
my $effectively_full = $ratio_sel > 0.5 ? 1 : 0;

# --- say it ------------------------------------------------------------------

my $command = join(' ', $^X, 'scripts/run_tests.pl', @runner, @tests);

	if ($json) {
		my $q = sub { join(',', map { qq{"$_"} } @_) };
		print '{"changed":[' . $q->(@changed) . '],"tests":[' . $q->(@tests) . '],'
			. '"unmapped":[' . $q->(@unmapped, @gate_unmapped) . '],'
			. '"gate":' . ($gate ? 1 : 0) . ','
			. '"release":' . ($release ? 1 : 0) . ','
			. '"deferred":[' . $q->(@deferred) . '],'
			. '"sibling":[' . $q->(sort keys %path_sibling) . '],'
			. '"derived":[' . $q->(sort keys %path_app) . '],'
			. '"full":' . ($full ? 1 : 0) . ','
			. '"ratio":' . $ratio . ','
			. '"effectively_full":' . $effectively_full . "}\n";
		# Machine-readable means one line and done: never fall through into
		# executing the selection (--run) after the JSON, which would corrupt
		# the caller's parse. A caller that wants the run asks without --json.
		exit(($strict && @unmapped) ? 2 : 0);
	}
else {
	if ($strict && @unmapped) {
		print "strict: refusing to guess\n";
		exit 2;
	}
	if (@changed) {
		print "changed: ", scalar(@changed), "\n";
		for my $path (@changed) {
			my $hit = $path_tests{$path};
			printf "  %-44s %s%s\n", $path,
				(ref $hit ? join(' ', @$hit) : (defined $hit ? $hit : '')),
				($path_app{$path} ? " (derived from app $path_app{$path})" : '');
		}
	}
	if (@unmapped) {
		print "UNMAPPED: $_ (no test declares it)\n" for @unmapped;
		print "running the full suite; add a `tests-for:` line to the test that covers it\n"
			unless $strict;
	}
	if (@gate_unmapped) {
		print "GATE-UNMAPPED: $_ (no test declares it; t/00-load.t pin only, promotion runs the full suite)\n"
			for @gate_unmapped;
	}
	if (@deferred) {
		print "DEFERRED to promotion: $_\n" for @deferred;
	}
	my @engine_changed = grep { m{^engine/} } @changed;
	if (@engine_changed) {
		print "engine: ", scalar(@engine_changed), " path(s) under engine/ - cargo tests are not Perl tests;\n"
			. "        select them with: perl scripts/engine_tests.pl --staged --run\n";
	}
	if (!@tests) {
		print "no test needs to run for this change\n";
		exit 0;
	}
	printf "selected %d of %d tests\n", scalar(@tests), scalar(@every);
	if (@tests <= 8) {
		printf "  %-34s %s\n", $_, ($covers{$_} || '') for @tests;
	}
	print "run: $command\n";
}

if ($run) {
	exec($^X, "$root/scripts/run_tests.pl", @runner, @tests)
		or die "tests_for: cannot run run_tests.pl: $!\n";
}
exit 0;

sub dir_claim_offenders {
	my ($root, $headers) = @_;
	my @off;
	for my $file (sort glob("$root/t/*.t")) {
		(my $rel = $file) =~ s{^\Q$root\E/+}{};
		open(my $fh, '<', $file) or next;
		my @lines = <$fh>;
		close $fh;
		my $skip_to = -1;
		for my $i (0 .. $#lines) {
			next if $i <= $skip_to;
			my $line = $lines[$i];
			my $ln = $i + 1;
			next if $line =~ /^\s*#/;
			next if $line =~ /#\s*dir-claim:\s*ok\b/i;
			# File::Find walk: find its literal "$root/<dir>" targets (the call can span lines)
			if ($line !~ /->\s*find\s*\(/ && $line =~ /(?:\bFile::Find::)?\bfind\s*\(\s*(?:sub\b|\{|$)/) {
				my $last = $i + 60 > $#lines ? $#lines : $i + 60;
				my $targets = 0;
				for my $j ($i .. $last) {
					last if $j > $i && $lines[$j] =~ /^\s*sub\s/;
					my $l = $lines[$j];
					next if $l =~ /(?:read_file|file_text|open\s*\(|abs_path)/;
					my @t;
					if ($l =~ /catdir\(\s*\$root\b([^)]*)\)/) {
						my @parts = $1 =~ /['"]([^'"]+)['"]/g;
						push @t, join('/', @parts) if @parts;
					}
					else {
						while ($l =~ /["']\$root(?:\/([^"']*))?["']\s*(?=[,)\s]|$)/g) { push @t, $1 // ''; }
						while ($l =~ /(?<![\\"'}\w])\$root\b\s*(?=[,)]|$)/g) { push @t, ''; }
					}
					for my $dir (@t) {
						(my $d = $dir) =~ s{/+$}{};
						next if $d =~ /[\$*?\[]/;
						$targets++;
						push @off, dir_claim_row($rel, $headers, $ln, 'find', $d, '')
							unless dir_scan_covered($headers->{$rel} || [], 'find', $d, '');
					}
					if ($targets && $l =~ /\)\s*;/) { $skip_to = $j; last; }
				}
				next;
			}
			while ($line =~ m{glob\(\s*["']\$root/([^"']+)["']}g) {
				my $pat = $1;
				next if $pat =~ /\$/;
				my ($dir, $rest) = split_scan_pattern($pat);
				next unless defined $dir && length $dir && defined $rest && $rest =~ /[*?\[]/;
				push @off, dir_claim_row($rel, $headers, $ln, 'glob', $dir, $rest)
					unless dir_scan_covered($headers->{$rel} || [], 'glob', $dir, $rest);
			}
		}
	}
	return @off;
}

sub dir_claim_row {
	my ($rel, $headers, $ln, $kind, $dir, $pat) = @_;
	return {
		test => $rel, line => $ln, kind => $kind, dir => $dir, pattern => $pat,
		claim => join(' ', @{ $headers->{$rel} || [] }),
	};
}

# Split "<dir>/<pattern>" at the first segment carrying a glob character.
sub split_scan_pattern {
	my ($pat) = @_;
	my @parts = split m{/}, $pat, -1;
	my @dir;
	while (@parts && $parts[0] !~ /[*?\[]/) { push @dir, shift @parts; }
	return (undef, undef) unless @dir && @parts;
	return (join('/', @dir), join('/', @parts));
}

sub dir_scan_covered {
	my ($headers, $kind, $dir, $pat) = @_;
	return 0 if $kind eq 'find' && !length $dir;  # whole-tree scan needs an inline escape
	for my $g (@$headers) {
		(my $gg = $g) =~ s{^\./}{};
		if ($gg =~ m{/$}) {
			(my $base = $gg) =~ s{/$}{};
			return 1 if $dir eq $base || index($dir, "$base/") == 0;
			next;
		}
		if ($kind eq 'find') {
			# A recursive walk needs a directory claim, except a literal file target.
			return 1 if $dir =~ /\.[A-Za-z0-9]+$/ && $dir =~ glob_to_re($gg);
			next;
		}
		my $sample;
		if ($pat =~ m{/$}) {
			$sample = "$dir/x/";
		}
		else {
			(my $name = $pat) =~ s/[*?]/x/g;
			$sample = "$dir/$name";
		}
		return 1 if $sample =~ glob_to_re($gg);
	}
	return 0;
}

sub usage {
	print <<'USAGE';
Usage: perl scripts/tests_for.pl [options] [path...]

  --staged         map what is staged (default: working tree vs HEAD)
  --range A..B     map a commit range
  --files a b      map explicit paths
  --all            every test (no mapping)
  --run            run the selection with scripts/run_tests.pl
  --jobs N         run N test files at once (forwarded with --run)
  --serial         run one file at a time (forwarded with --run)
  --slots N        the shared test pool's capacity (forwarded with --run)
  --no-pool        run without the shared pool (forwarded with --run)
  --nice N         lower test children's priority by N (default 10)
  --quiet          only print the runner's failures (forwarded with --run)
  --nightly        include `# suite: nightly` tests (the working gate excludes them)
  --list-for PATH  print the tests that claim PATH
  --check-dir-claims  report every directory scan a test makes without
                   claiming that directory in its tests-for header (exit 1 on
                   an unclaimed scan; `# dir-claim: ok <why>` exempts a line)
  --root DIR       with --check-dir-claims, check another checkout
  --json           one machine-readable line (also ratio, effectively_full)
  --max-ratio F    if the selection exceeds F (0..1) of every test, run them all;
                   default 1.0 is off
  --strict         exit 2 rather than falling back to the full suite
  --gate           the working landing gate: registry files select their pin
                   tests, a new file selects its directory siblings' claimants
                   (capped), whole-tree audits are deferred to promotion, and
                   an unmapped path selects t/00-load.t instead of everything
  --release        like --gate, but for a gate landing on main directly: the
                   audits run and nightly tests claimed by the change run
  --no-gate        with --run, restore the full claiming selection instead
                   of the gate tier --run defaults to (--strict does too)

A path is claimed by a `# tests-for:` glob in a test's first 40 lines, or by
the test spelling the path out. A path neither names is looked up through
scripts/agent_help.pl (the app it belongs to, then that app's tests). Anything
still unclaimed runs the full suite. `# suite: nightly` tests are left out
unless --nightly is given: the working landing gate is non-nightly, and the
nightly/promotion run passes the flag. A markdown file still selects the
tests whose `tests-for:` header names it, except tests that also claim an
engine source or build script: docs never trigger an engine cargo rebuild.
USAGE
}
