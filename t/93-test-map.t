# tests-for: t/ scripts/tests_for.pl
# covers:    the test map - every test declares what it covers, and the mapper selects it

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);

# Each t/*.t opens with a header naming the source it pins:
#
#   # tests-for: perl/subroutines.pl lib/JawnOS/Domain/*.pm
#   # covers:    name formatting and path safety
#
# scripts/tests_for.pl maps a diff to those globs, and falls back to the full
# suite for a path no test claims. This file keeps the map honest: a test with
# no header, or a glob that matches nothing, is a failure here rather than a
# silent under-test at push time.

my $root = abs_path("$FindBin::Bin/..");

sub rel {
	my $path = shift;
	$path =~ s{^\Q$root\E/+}{};
	return $path;
}

sub header_globs {
	my $file = shift;
	open(my $fh, '<', $file) or return;
	my (@globs, $seen);
	my $n = 0;
	while (my $line = <$fh>) {
		last if ++$n > 40;
		next unless $line =~ /^#\s*tests-for:\s*(.*?)\s*$/;
		$seen = 1;
		push @globs, split ' ', $1;
	}
	close $fh;
	return $seen ? \@globs : undef;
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

sub run_tests_for {
	my @args = @_;
	open(my $fh, '-|', $^X, "$root/scripts/tests_for.pl", @args)
		or return ('', -1);
	local $/;
	my $out = <$fh>;
	close $fh;
	return (defined $out ? $out : '', $? >> 8);
}

my @tracked_tests = map { chomp; $_ } grep { /\S/ } `git -C $root ls-files t/*.t 2>/dev/null`;
my %tracked_test = map { $_ => 1 } @tracked_tests;
# a just-written file (scripts/tests_for.pl itself, early on) is not in the
# index yet, so the resolution check reads the working tree too
my @tracked = map { chomp; $_ } grep { /\S/ }
	`git -C $root ls-files --cached --others --exclude-standard 2>/dev/null`;
my %tracked = map { $_ => 1 } @tracked;

# --- every test declares its surface -----------------------------------------

my %declared;
my @tests = sort glob("$root/t/*.t");
for my $file (@tests) {
	my $test = rel($file);
	my $globs = header_globs($file);
	if (!$globs) {
		if ($tracked_test{$test}) {
			fail("$test has no `# tests-for:` header in its first 40 lines");
		}
		else {
			diag("$test is untracked and has no header yet; skipped until it is committed");
		}
		next;
	}
	ok(@$globs, "$test declares at least one glob");
	$declared{$test} = $globs;
}

# --- every glob names something real -----------------------------------------

subtest 'every glob resolves' => sub {
	plan skip_all => 'no git file list available' unless @tracked;
	# Resolve the 10k exact globs and the directory prefixes by hash; only the
	# few wildcard globs need to scan the file list. Walking every glob against
	# every tracked path made this audit quadratic as the tree grew.
	my (%exact_hit, %dir_count);
	for my $path (@tracked) {
		$exact_hit{$path} = 1;
		my @parts = split m{/}, $path;
		my $pre = '';
		for my $i (0 .. $#parts - 1) {
			$pre = $i ? "$pre/$parts[$i]" : $parts[$i];
			$dir_count{$pre}++;
		}
		$dir_count{$path} = ($dir_count{$path} || 0) + 1;
	}
	for my $test (sort keys %declared) {
		for my $glob (@{ $declared{$test} }) {
			my $g = $glob;
			$g =~ s{^\./}{};
			my $n;
			if ($g !~ /[?*]/) {
				if ($g =~ m{^(.*)/$}) { $n = $dir_count{$1} || 0 }
				else { $n = $exact_hit{$g} ? 1 : 0 }
			}
			else {
				my $re = glob_to_re($glob);
				$n = scalar grep { $_ =~ $re } @tracked;
			}
			ok($n, "$test: `$glob` matches $n tracked path(s)")
				or diag("$test: `$glob` matches nothing; fix the header");
		}
	}
};

# --- the mapper agrees -------------------------------------------------------

subtest 'the mapper selects the test that declares a path' => sub {
	my ($out, $rc) = run_tests_for('--list-for', 'lib/JawnOS/Domain/Format.pm');
	is($rc, 0, '--list-for exits 0 for a claimed path');
	like($out, qr{^t/01-names\.t\b}m, 'Format.pm selects t/01-names.t');

	($out, $rc) = run_tests_for('--list-for', 'perl/language.pl');
	is($rc, 0, '--list-for exits 0 for language.pl');
	like($out, qr{^t/10-language\.t\b}m, 'language.pl selects t/10-language.t');

	# built at runtime: a literal here would be found in this test's own body
	my $ghost = join('/', 'unmapped', 'ghost' . '.pm');
	($out, $rc) = run_tests_for('--list-for', $ghost);
	is($rc, 1, '--list-for exits 1 for an unclaimed path');
	is($out, '', 'and prints nothing');
};

subtest 'an unclaimed change fails safe' => sub {
	my $ghost = join('/', 'unmapped', 'ghost' . '.pm');
	my ($out, $rc) = run_tests_for('--files', $ghost, '--json');
	is($rc, 0, 'the default is to run, not to refuse');
	like($out, qr/"full":1/, 'the whole suite is selected');
	like($out, qr/"unmapped":\["$ghost"\]/, 'the unmapped path is named');
	like($out, qr/"ratio":1\.00/, 'the whole suite is ratio 1.00');
	like($out, qr/"effectively_full":1/, 'and is flagged effectively full');

	($out, $rc) = run_tests_for('--files', $ghost, '--strict');
	is($rc, 2, '--strict exits 2 instead of guessing');

	($out, $rc) = run_tests_for('--files', 't/10-language.t', '--json');
	like($out, qr/"t\/10-language\.t"/, "a changed test selects itself");
	like($out, qr/"tests":\["t\/10-language\.t"\]/, 'the run list names the test file, not a bare name');
	unlike($out, qr/"full":1/, 'and that is not the full suite');
	like($out, qr/"effectively_full":0/, 'nor is it effectively the full suite');
};

subtest 'a deleted test does not select itself' => sub {
	my $ghost = join('/', 't', 'a-test-that-is-gone' . '.t');
	my ($out, $rc) = run_tests_for('--files', $ghost, '--json');
	is($rc, 0, 'the mapper runs');
	like($out, qr/"changed":\["\Q$ghost\E"\]/, 'the deleted test is reported');
	unlike($out, qr/"tests":\[[^\]]*\Q$ghost\E/, 'but it is not in the run list');
	unlike($out, qr/"unmapped":\[[^\]]*\Q$ghost\E/,
		'and it does not force the full suite');
	like($out, qr/"full":0/, 'an empty selection, not the whole suite');
};

subtest 'every test is reachable' => sub {
	my ($out, $rc) = run_tests_for('--all', '--nightly', '--json');
	is($rc, 0, '--all runs');
	my @names = $out =~ /"(t\/[^"]+\.t)"/g;
	is(scalar(@names), scalar(keys %declared), '--all lists every test with a header');
	is_deeply([sort @names], [sort keys %declared], 'and they are the same set');
};

subtest 'a claimed app file is matched directly' => sub {
	# The Store app's cart script is claimed by t/75 since the cart handlers
	# landed. The agent_help fallback still exists for a future unclaimed app
	# file, but this tree has none, so the direct claim is the honest case: the
	# mapper must not guess and must not run the whole suite.
	#
	# The paths are built, not written: a literal in this body would claim them
	# for this test (that is the mention tier), and the case would vanish.
	my $cart   = join('/', 'public', 'js', 'store', 'cart' . '.js');
	my $vendor = join('/', 'public', 'js', 'jquery-ui' . '.js');

	my ($out, $rc) = run_tests_for('--files', $cart, '--json');
	is($rc, 0, 'the mapper runs');
	like($out, qr/"tests":\[[^\]]*"t\/75-store-register\.t"/,
		'the file runs the test that claims it');
	like($out, qr/"derived":\[\]/, 'and the app fallback is not needed');
	unlike($out, qr/"full":1/, 'the whole suite is not selected');

	# A vendored library script is a classified asset class (@NOT_TESTED_LATE):
	# the mapper neither guesses an owner nor runs the whole suite for it.
	my ($vendor_out, $vrc) = run_tests_for('--files', $vendor, '--json');
	is($vrc, 0, 'a vendor script still runs');
	unlike($vendor_out, qr/"full":1/, 'and does not run the full suite');
	like($vendor_out, qr/"unmapped":\[\]/,
		'because the asset class owns it, not an app');
	like($vendor_out, qr/"tests":\[\]/, 'and no test is selected for it');
};

subtest 'the picker reports how broad a selection is' => sub {
	my ($out, $rc) = run_tests_for('--files', 't/10-language.t', '--json');
	is($rc, 0, 'the picker exits cleanly');
	like($out, qr/"ratio":\d+\.\d+/, 'every JSON line carries a ratio');
	like($out, qr/"effectively_full":0/, 'a narrow selection is not effectively full');

	my ($capped, $crc) = run_tests_for('--files', 't/10-language.t', '--max-ratio', '0', '--json');
	is($crc, 0, '--max-ratio runs');
	like($capped, qr/"full":1/, 'a selection over the cap runs the full suite');
	like($capped, qr/"ratio":1\.00/, 'and the ratio reports the whole suite');
	like($capped, qr/"effectively_full":1/, 'which is flagged effectively full');
};

subtest 'the picker forwards runner switches' => sub {
	my ($out, $rc) = run_tests_for('--files', 't/10-language.t',
		'--jobs', '2', '--slots', '3', '--nice', '4', '--no-pool', '--quiet');
	is($rc, 0, 'the picker exits cleanly');
	like($out, qr/--jobs 2/, '--jobs is forwarded');
	like($out, qr/--slots 3/, '--slots is forwarded');
	like($out, qr/--nice 4/, '--nice is forwarded');
	like($out, qr/--no-pool/, '--no-pool is forwarded');
	like($out, qr/--quiet/, '--quiet is forwarded');
	like($out, qr/t\/10-language\.t/, 'and the selected test rides with them');
};

subtest 'the picker runs the selection through the pooled runner' => sub {
	my ($out, $rc) = run_tests_for('--files', 't/10-language.t',
		'--run', '--jobs', '1', '--nice', '0');
	is($rc, 0, 'the selected test passes through --run');
	like($out, qr/Result: PASS/, 'and the runner reports the pass');
};

subtest 'a bulk change set keeps body claims' => sub {
	my $cart = join('/', 'public', 'js', 'store', 'cart' . '.js');
	my @paths = ($cart, 'scripts/where.pl', 'lib/JawnOS/Domain/Format.pm');
	my %seen = map { $_ => 1 } @paths;
	for my $path (@tracked) {
		last if @paths >= 32;
		next if $seen{$path}++ || $path =~ m{^t/};
		push @paths, $path;
	}
	my ($out, $rc) = run_tests_for('--files', @paths, '--json');
	is($rc, 0, 'the bulk picker runs');
	like($out, qr/"tests":\[[^\]]*"t\/75-store-register\.t"/,
		'and still selects the test that claims the file');
	unlike($out, qr/"full":1/, 'without forcing the full suite');
};

subtest 'a top-level name matches as a word, not inside a longer name' => sub {
	# The launcher's file name is a prefix of the project name, and every test
	# that spells the project contained it: a plain substring match selected
	# 951 tests (effectively the full suite) for a launcher change, which could
	# not fit the landing suite cap (job 492). Build the name at runtime so
	# this body does not itself claim it.
	my $name = join('', 'ja', 'wn');
	my ($out, $rc) = run_tests_for('--files', $name, '--json');
	is($rc, 0, 'the picker runs for the name');
	like($out, qr/"tests":\[[^\]]*"t\/54-jawn-launcher\.t"/, 'the launcher test is selected');
	unlike($out, qr/"effectively_full":1/, 'and the selection is not effectively the full suite');
	unlike($out, qr/"t\/02-formatters\.t"/, 'a test that only spells the project name is not selected');
	my ($list) = $out =~ /"tests":\[([^\]]*)/;
	my $count = () = ($list // '') =~ /"t\//g;
	cmp_ok($count, '<', 200, "the selection stays narrow ($count test(s))");
};

subtest 'nightly tests are left to the nightly gate' => sub {
	my ($out, $rc) = run_tests_for('--files', 't/332-engine-build-real-crate.t', '--json');
	is($rc, 0, 'the picker exits cleanly');
	my ($selected) = $out =~ /"tests":\[(.*?)\]/;
	unlike($selected // '', qr/t\/332-engine-build-real-crate\.t/,
		'the working selection leaves a nightly test out');
	like($out, qr/"tests":\[\]/, 'and the selection is empty for a nightly-only change');

	my ($nightly, $nrc) = run_tests_for('--files', 't/332-engine-build-real-crate.t',
		'--nightly', '--json');
	is($nrc, 0, '--nightly runs');
	like($nightly, qr/t\/332-engine-build-real-crate\.t/,
		'and opts the nightly test back in');
};

subtest 'gate mode narrows a registry file to its pins' => sub {
	# 189 tests list Domain/Loader.pm as a dependency (they preload through
	# it), so the default picker selects 200+ tests for a one-line map
	# change. The gate runs the map's own pins; the nightly full suite runs the rest.
	my ($out, $rc) = run_tests_for('--files', 'lib/JawnOS/Domain/Loader.pm', '--json');
	is($rc, 0, 'the picker runs');
	my ($default) = $out =~ /"tests":\[(.*?)\]/;
	my $default_n = scalar(() = ($default // '') =~ /t\/[^"]+\.t/g);
	cmp_ok($default_n, '>', 100, 'the default selection is the dependent flood');

	($out, $rc) = run_tests_for('--files', 'lib/JawnOS/Domain/Loader.pm', '--gate', '--json');
	is($rc, 0, 'the gate runs');
	like($out, qr/"gate":1/, 'and says so');
	like($out, qr/"tests":\["t\/00-load\.t","t\/91-domain-loader-qa\.t"\]/,
		'the gate selects only the loader pins');
	unlike($out, qr/"full":1/, 'and not the full suite');
};

subtest 'gate mode pins the tool definitions and the Manager coding part' => sub {
	# perl/gb/03_engines_and_tools.pl defines the search engines and the
	# Guide/app/coding tool fallbacks, and the lazy Manager part holds the
	# coding/Guide helpers; ~130-150 tests preload each one, so a change there
	# used to select the whole dependent flood. The gate runs the tests
	# written for them; the nightly full suite still runs the rest.
	my $tools = join('/', 'perl', 'gb', '03_engines_and_tools.pl');
	my $part  = join('/', 'lib', 'JawnOS', 'Manager', 'Part29.pm');

	my ($out, $rc) = run_tests_for('--files', $tools, '--json');
	is($rc, 0, 'the picker runs for the tool definitions');
	my ($default) = $out =~ /"tests":\[(.*?)\]/;
	my $default_n = scalar(() = ($default // '') =~ /t\/[^"]+\.t/g);
	cmp_ok($default_n, '>', 100, 'the default selection is the dependent flood');

	($out, $rc) = run_tests_for('--files', $tools, '--gate', '--json');
	is($rc, 0, 'the gate runs for the tool definitions');
	like($out, qr/"gate":1/, 'and says so');
	like($out, qr/"tests":\["t\/00-load\.t","t\/1197-coding-tools\.t","t\/1259-jawncode-coding-tools-flip\.t","t\/628-jawncode-golden\.t","t\/631-jawncode-registry-flip\.t","t\/639-jawncode-guide-tools-flip\.t","t\/663-search-media-filters\.t"\]/,
		'the gate selects only the tool-definition pins');
	unlike($out, qr/"full":1/, 'and not the full suite');

	($out, $rc) = run_tests_for('--files', $part, '--gate', '--json');
	is($rc, 0, 'the gate runs for the Manager part');
	like($out, qr/"gate":1/, 'and says so');
	like($out, qr/"tests":\["t\/00-load\.t","t\/1197-coding-tools\.t","t\/1363-coding-access\.t","t\/54-manager-split\.t"\]/,
		'the gate selects only the Manager-part pins');
	unlike($out, qr/"full":1/, 'and not the full suite');
};

subtest 'gate mode selects siblings for a new split file' => sub {
	# Built, not written (see the cart case above): a literal path in this
	# body would claim the file for this test and hide the fallback. The
	# path is synthetic: jt_15/jt_16 were claimed directly once deck-stream
	# landed, so a not-yet-existing split file is the honest case now.
	my $new = join('/', 'jt', 'jt_99_new' . '_split.ino');
	my ($out, $rc) = run_tests_for('--files', $new, '--gate', '--json');
	is($rc, 0, 'the picker runs');
	unlike($out, qr/"full":1/, 'a new firmware split file is not the full suite');
	like($out, qr/"sibling":\["\Q$new\E"\]/, 'and the sibling fallback is named');
	like($out, qr/t\/545-deck-watch-parity\.t/,
		'and the claimants of its directory-mates are selected');
};

subtest 'gate mode defers whole-tree audits to promotion' => sub {
	my ($out, $rc) = run_tests_for('--files', 'scripts/agent_help.pl', '--gate', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"deferred":\[[^\]]*"t\/97-agent-help\.t"/,
		'the agent-index audit is deferred, by name');
	unlike($out, qr/"tests":\[[^\]]*"t\/97-agent-help\.t"/,
		'and is not in the gate run list');
	like($out, qr/"tests":\[[^\]]*"t\/171-agent-land\.t"/,
		'while the feature tests for the file still run');

	# Editing the audit itself runs it: deferral is not a way to skip
	# the test that is actually changing.
	($out, $rc) = run_tests_for('--files', 't/97-agent-help.t', '--gate', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"tests":\["t\/97-agent-help\.t"\]/,
		'a changed audit test selects itself');
};

subtest 'gate mode pins an unmapped path instead of running everything' => sub {
	my $ghost = join('/', 'unmapped', 'gate' . '_ghost.pm');
	my ($out, $rc) = run_tests_for('--files', $ghost, '--gate', '--json');
	is($rc, 0, 'the picker runs');
	unlike($out, qr/"full":1/, 'not the full suite');
	like($out, qr/"tests":\["t\/00-load\.t"\]/, 'the smoke pin only');
	like($out, qr/"unmapped":\["\Q$ghost\E"\]/, 'and the path is still named');
};

subtest 'a t/lib JS fixture scopes to its test, the shared Perl harness does not' => sub {
	# Built at runtime: a literal here would be found in this test's own body
	# and claim itself for the wrong reason.
	my $mail_ws = join('/', 't', 'lib', 'mail_ws' . '_backoff.js');
	my ($out, $rc) = run_tests_for('--files', $mail_ws, '--json');
	is($rc, 0, 'the picker runs');
	unlike($out, qr/"full":1/, 'a JS fixture does not force the full suite');
	like($out, qr/"t\/50-mail-ws-backoff\.t"/,
		'it selects the one test that loads it (by its $FindBin::Bin/lib idiom)');

	my $console = join('/', 't', 'lib', 'console_router' . '_matrix.js');
	($out, $rc) = run_tests_for('--files', $console, '--json');
	is($rc, 0, 'the picker runs');
	unlike($out, qr/"full":1/, 'a header-claimed JS fixture does not force the full suite');
	like($out, qr/"t\/185-console-router\.t"/, 'and selects the test that declares it');

	($out, $rc) = run_tests_for('--files', 't/lib/JawnOSTest.pm', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"full":1/,
		'the shared Perl harness still forces the full suite (591 tests use it unnamed)');

	# A standalone .pl helper under t/lib is not the shared harness: one test
	# runs it by path (t/lib/share_crypto_wrap.pl, t/2383). It must not force
	# the whole suite the way the shared .pm harness does.
	my $standalone = join('/', 't', 'lib', 'ghost-helper' . '.pl');
	($out, $rc) = run_tests_for('--files', $standalone, '--gate', '--json');
	is($rc, 0, 'the picker runs for a standalone .pl helper');
	unlike($out, qr/"full":1/,
		'a standalone t/lib .pl helper does not force the full suite');

	my $ghost = join('/', 't', 'lib', 'ghost-fixture' . '.js');
	($out, $rc) = run_tests_for('--files', $ghost, '--gate', '--json');
	is($rc, 0, 'the picker runs');
	unlike($out, qr/"full":1/,
		'an unclaimed JS fixture is a gate pin, not the full suite');
};

subtest 'release mode narrows like the gate but keeps audits and nightly' => sub {
	my ($out, $rc) = run_tests_for('--files', 'lib/JawnOS/Domain/Loader.pm', '--release', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"release":1/, 'and says so');
	like($out, qr/"tests":\["t\/00-load\.t","t\/91-domain-loader-qa\.t"\]/,
		'the loader still selects only its pins, not its dependents');

	($out, $rc) = run_tests_for('--files', 'scripts/agent_help.pl', '--release', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"deferred":\[\]/, 'no audit is deferred in release mode');
	like($out, qr/"tests":\[[^\]]*"t\/97-agent-help\.t"/,
		'and the agent-index audit runs');

	# Built, not written, for the same mention-tier reason as the cart case.
	my $engine = join('/', 'engine', 'crates', 'jawn-drums', 'src', 'lib' . '.rs');
	($out, $rc) = run_tests_for('--files', $engine, '--release', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"t\/332-engine-build-real-crate\.t"/,
		'a nightly test claimed by the change runs in release mode');

	($out, $rc) = run_tests_for('--files', $engine, '--gate', '--json');
	is($rc, 0, 'the picker runs');
	unlike($out, qr/"tests":\[[^\]]*"t\/332-engine-build-real-crate\.t"/,
		'but the working gate still leaves it out');
};

subtest 'a run defaults to the gate tier, and --no-gate restores claiming' => sub {
	# --json exits before executing the run, so these assertions read the
	# selection a --run would execute without paying for it: the default
	# iterate run is gate-scoped, the opt-out is the full claiming flood,
	# and a plain listing (no --run) is unchanged.
	my ($out, $rc) = run_tests_for('--files', 'lib/JawnOS/Domain/Loader.pm', '--run', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"gate":1/, 'a --run defaults to the gate tier');
	like($out, qr/"tests":\["t\/00-load\.t","t\/91-domain-loader-qa\.t"\]/,
		'and selects only the loader pins to execute');

	($out, $rc) = run_tests_for('--files', 'lib/JawnOS/Domain/Loader.pm',
		'--run', '--no-gate', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"gate":0/, '--no-gate restores the claiming selection');
	my ($flood) = $out =~ /"tests":\[(.*?)\]/;
	cmp_ok(scalar(() = ($flood // '') =~ /t\/[^"]+\.t/g), '>', 100,
		'and the flood is back (the opt-out is real)');

	($out, $rc) = run_tests_for('--files', 'lib/JawnOS/Domain/Loader.pm', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"gate":0/, 'a plain listing does not default to the gate');
};

subtest 'a claimed markdown file keeps its test; an unclaimed one is ignored' => sub {
	my ($out, $rc) = run_tests_for('--files', 'AGENTS.md', '--json');
	is($rc, 0, 'the picker runs');
	like($out, qr/"tests":\[[^\]]*"t\/123-agents-map\.t"/,
		'AGENTS.md selects the map test that names it');
	like($out, qr/"tests":\[[^\]]*"t\/94-agent-context\.t"/,
		'and the coding-context test');
	unlike($out, qr/"full":1/, 'without forcing the full suite');
	like($out, qr/"unmapped":\[\]/, 'and is not reported unmapped');

	my $ghost = join('', 'unclaimed-map-note', '.md');
	($out, $rc) = run_tests_for('--files', $ghost, '--json');
	is($rc, 0, 'an unclaimed markdown file still runs');
	like($out, qr/"tests":\[\]/, 'and selects no test');
	unlike($out, qr/"full":1/, 'nor the full suite');
};

subtest 'a markdown claim skips tests that build an engine' => sub {
	# A doc edit pins prose; it must not pay for a cargo rebuild of the
	# audio, video or web/UI engines. Tests whose header also claims an
	# engine source or an engine build script are left out of a .md claim;
	# the engine source path itself still selects them.
	my $doc = join('/', 'docs', 'compositor-backed' . '-engine.md');
	my ($out, $rc) = run_tests_for('--files', $doc, '--gate', '--json');
	is($rc, 0, 'the picker runs for the web engine doc');
	unlike($out, qr/"full":1/, 'not the full suite');
	like($out, qr/"tests":\[[^\]]*"t\/123-agents-map\.t"/,
		'a light doc claimant still runs');
	unlike($out, qr/"tests":\[[^\]]*"t\/2132-jawn-web-a4-five-slices\.t"/,
		'the jawn-web cargo test is left out');
	unlike($out, qr/"tests":\[[^\]]*"t\/2105-jawn-web-engine\.t"/,
		'and the jawn-web engine test');
	unlike($out, qr/"tests":\[[^\]]*"t\/2101-jawn-ui-engine\.t"/,
		'and the jawn-ui engine test');

	my $video = join('/', 'docs', 'video' . '-engine.md');
	($out, $rc) = run_tests_for('--files', $video, '--gate', '--json');
	is($rc, 0, 'the picker runs for the video engine doc');
	unlike($out, qr/"tests":\[[^\]]*"t\/510-video-engine-build\.t"/,
		'the video engine build script test is left out');
	like($out, qr/"tests":\[[^\]]*"t\/530-video-remote-broadcast\.t"/,
		'a light video doc claimant still runs');

	# The engine source itself still selects its cargo test.
	my $src = join('/', 'engine', 'crates', 'jawn-web-host', 'src', 'dynamic' . '_assets.rs');
	($out, $rc) = run_tests_for('--files', $src, '--gate', '--json');
	is($rc, 0, 'the picker runs for the engine source');
	like($out, qr/"tests":\[[^\]]*"t\/2146-jawn-web-a48-jquery\.t"/,
		'and the jawn-web test still runs for it');
};

done_testing();
