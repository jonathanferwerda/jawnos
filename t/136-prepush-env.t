# tests-for: .githooks/pre-push scripts/perl_env.sh
# suite: exclusive
# covers:    the pre-push hook runs the guard through scripts/perl_env.sh - the
#            interpreter ./jawn's shebang names and the app's local::lib on
#            PERL5LIB - so a module the app can load is not reported missing;
#            it still blocks a syntax error or a genuinely absent module, and it
#            blocks loudly instead of passing when it cannot run perl at all.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Slurp qw(read_file);

# A laptop push was refused for 'Can't locate Text/Unidecode.pm' because the hook
# ran bare `perl` from PATH with the system @INC, while ./jawn seeds local::lib in
# its BEGIN block - so the same commit passed the restart guard. The hook now
# sources scripts/perl_env.sh, and these subtests run the real hook against a
# throwaway repo: a module that only local::lib supplies must be found, an
# existing PERL5LIB kept, broken code still blocked, and a machine with no perl
# blocked with a line that says so.

my $root = "$FindBin::Bin/..";
my $hook = "$root/.githooks/pre-push";
my $helper = "$root/scripts/perl_env.sh";
my $guard = "$root/scripts/verify_change.pl";

my $hook_text = read_file($hook);
my $helper_text = read_file($helper);

# --- the hook's shape ---------------------------------------------------------
like($hook_text, qr/^\.\s+\.\/scripts\/perl_env\.sh$/m,
	'the hook sources scripts/perl_env.sh');
my $source_at = index($hook_text, 'scripts/perl_env.sh');
my $guard_at = index($hook_text, 'scripts/verify_change.pl');
ok($source_at >= 0 && $guard_at > $source_at,
	'the helper is sourced before the guard is called');
# The hook carries its own seed ahead of the helper (the laptop's edit, restored
# after a hard reset dropped it), so a shell that never reaches the helper still
# gets local::lib; it fires only when PERL5LIB is absent, so it never fights a
# library the push already carries.
my $seed_at = index($hook_text, 'export PERL5LIB');
ok($seed_at >= 0 && $seed_at < $source_at,
	'the hook seeds local::lib itself before the helper is sourced');
like($hook_text, qr/^if \[ -z "\$\{PERL5LIB:-\}" \]/m,
	'and only when PERL5LIB is absent');
like($hook_text, qr/"\$PERL" scripts\/verify_change\.pl/,
	'the guard runs on the interpreter the helper chose');
like($hook_text, qr/"\$PERL" scripts\/help_audit\.pl/, 'so does the help audit');
like($hook_text, qr/"\$PERL" scripts\/run_tests\.pl/, 'and the test suite');
unlike($hook_text, qr/^[^#\n]*[^"\w]perl scripts\/verify_change\.pl/m,
	'no call to the guard falls back to PATH perl');
like($hook_text, qr/PERL_ENV_OK/, 'the hook checks whether the helper could run');
like($hook_text, qr/^unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR$/m,
	'the suite runs with the hook git environment cleared');
like($hook_text, qr/perl_env\.sh is missing/, 'and blocks loudly when the helper is missing');
like($hook_text, qr/blocking \(not passing\)/, 'a guard it cannot run blocks the push');

# --- the helper's shape -------------------------------------------------------
like($helper_text, qr/perl5\/lib\/perl5/, 'the helper seeds the app local::lib tree');
like($helper_text, qr/\*-linux-\*/, 'including the arch subdirs');
like($helper_text, qr/\[0-9\]\*\.\[0-9\]\*/, 'including the version subdirs');
like($helper_text, qr/export PERL5LIB/, 'and exports PERL5LIB for every child perl');
like($helper_text, qr/sed -n '1s\/\^#!/, 'the helper reads ./jawn for the app\'s interpreter');
like($helper_text, qr/PERL_ENV_OK/, 'it reports whether an interpreter was found');

for my $file ($hook, $helper) {
	my $text = read_file($file);
	unlike($text, qr/\[\[[[:space:]]/, "$file stays POSIX sh (no [[ ]] test)");
	unlike($text, qr/\bfunction\s+\w+\s*\(\)/, "$file stays POSIX sh (no bash function)");
	unlike($text, qr/^\s*local\s+\w+=/m, "$file stays POSIX sh (no local)");
	my $out = `sh -n "$file" 2>&1`;
	is($? >> 8, 0, "$file parses under sh") or diag($out);
}

# --- run the real hook --------------------------------------------------------
sub sq { my $s = shift; $s =~ s/'/'\\''/g; return "'$s'" }

sub git {
	my ($repo, @cmd) = @_;
	my $out = `cd @{[ &sq($repo) ]} && @cmd 2>&1`;
	die "git @cmd: $out" if $? != 0;
	return $out;
}

sub write_text {
	my ($path, $text) = @_;
	make_path(dirname($path));
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $text;
	close $fh;
}

# A module only local::lib (or PERL5LIB) supplies, so a pass proves the hook put
# it on @INC instead of finding it on the system.
sub install_module {
	my ($dir, $module) = @_;
	my $package = $module =~ s{/}{::}gr;
	&write_text("$dir/$module.pm", "package $package;\n1;\n");
}

# Run the hook as git would: a base commit, a tip that changes probe.pl, and the
# pre-push line on stdin. HOME is a fixture, so the real local::lib is never seen.
sub run_hook {
	my (%opt) = @_;
	my $repo = tempdir(CLEANUP => 1);
	make_path("$repo/scripts", "$repo/.githooks");
	copy($guard, "$repo/scripts/verify_change.pl") or die "copy: $!";
	copy($hook, "$repo/.githooks/pre-push") or die "copy: $!";
	copy($helper, "$repo/scripts/perl_env.sh") or die "copy: $!" unless $opt{no_helper};

	# A tree the hook will actually run the suite in: the suite block is skipped
	# when t/ is absent, so the skip flag can only be tested with one present.
	if ($opt{suite}) {
		make_path("$repo/t");
		&write_text("$repo/t/probe.t", "1;\n");
		&write_text("$repo/scripts/run_tests.pl", "print \"SUITE-RAN\\n\"; exit 1;\n");
	}

	&git($repo, 'git init -q');
	&git($repo, 'git config user.email test@example.invalid');
	&git($repo, 'git config user.name Test');
	&git($repo, 'git config commit.gpgsign false');

	&write_text("$repo/probe.pl", "1;\n");
	&git($repo, 'git add -A');
	&git($repo, 'git commit -qm base');
	my $base = &git($repo, 'git rev-parse HEAD');
	$base =~ s/\s+$//;

	&write_text("$repo/probe.pl", $opt{probe} . "\n");
	&git($repo, 'git add -A');
	&git($repo, 'git commit -qm tip');
	my $tip = &git($repo, 'git rev-parse HEAD');
	$tip =~ s/\s+$//;

	# A PATH with no perl at all (the hook still needs git to find the top level).
	my $path = $opt{no_perl} ? do {
		my $bin = tempdir(CLEANUP => 1);
		&write_text("$bin/git", "#!/bin/sh\npwd\n");
		chmod 0755, "$bin/git" or die "chmod: $!";
		$bin;
	} : undef;

	my @env = ("HOME=" . &sq($opt{home}));
	push @env, defined $opt{perl5lib} ? "PERL5LIB=" . &sq($opt{perl5lib}) : 'env -u PERL5LIB';
	push @env, 'PATH=' . &sq($path) if defined $path;
	push @env, 'JAWNOS_SUITE_ALREADY_RUN=1' if $opt{already_run};
	# A push to main is refused without the marker the tool that owns the move
	# sets; these cases are about the rest of the hook, so name the promoter.
	push @env, 'JAWNOS_LAND_PROMOTE=1' unless $opt{no_main_marker};
	push @env, 'JAWNOS_OWNER_HAND_LAND=1' if $opt{owner_marker};

	my $ref = $opt{remote_ref} // 'refs/heads/main';
	my $line = qq{"$ref $tip $ref $base"};
	my $out = `cd @{[ &sq($repo) ]} && printf '%s\\n' $line | @env /bin/sh .githooks/pre-push origin https://example.invalid/repo.git 2>&1`;
	return ($? >> 8, $out);
}

# 1. no PERL5LIB: the hook seeds local::lib, version subdir included
my $home = tempdir(CLEANUP => 1);
&install_module("$home/perl5/lib/perl5/5.99.0", 'JawnProbe/Locallib');
my ($code, $out) = &run_hook(
	home => $home,
	probe => "use JawnProbe::Locallib;\n1;\n",
);
is($code, 0, 'a module in local::lib is found when PERL5LIB is absent') or diag($out);

# 2. a supplied PERL5LIB is kept
my $lib = tempdir(CLEANUP => 1);
&install_module($lib, 'JawnProbe/Locallib');
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	perl5lib => $lib,
	probe => "use JawnProbe::Locallib;\n1;\n",
);
is($code, 0, 'a supplied PERL5LIB is still used') or diag($out);

# 3. local::lib leads a supplied PERL5LIB, as it does in ./jawn's BEGIN block
($code, $out) = &run_hook(
	home => $home,
	perl5lib => tempdir(CLEANUP => 1),
	probe => "use JawnProbe::Locallib;\n1;\n",
);
is($code, 0, 'local::lib is prepended to an existing PERL5LIB, not dropped') or diag($out);

# 4. a genuine syntax error is still the block it always was
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "use strict;\nthis is not perl(;\n1;\n",
);
isnt($code, 0, 'a syntax error still blocks the push');
like($out, qr/syntax error/i, 'and the failure says syntax');

# 5. a module the machine does not have still blocks
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "use JawnProbe::Absent;\n1;\n",
);
isnt($code, 0, 'a genuinely missing module still blocks the push');
like($out, qr/JawnProbe/, 'and the report names it');

# 6. the suite blocks a push that has not already run it
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	suite => 1,
);
isnt($code, 0, 'a failing suite blocks a hand push');
like($out, qr/SUITE-RAN/, 'and the suite really ran');
like($out, qr/the regression suite failed/, 'and the refusal names it');

# 7. the lander's flag skips that one run and nothing else: the push is not
#    bypassed, it just does not pay for the suite twice.
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	suite => 1,
	already_run => 1,
);
is($code, 0, "the lander's flag lets the push through") or diag($out);
like($out, qr/not running it twice/, 'and says why');
unlike($out, qr/SUITE-RAN/, 'without running the suite again');

# 6. no perl: say so and block, never pass quietly
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	no_perl => 1,
	probe => "1;\n",
);
isnt($code, 0, 'a push on a machine with no perl is blocked');
like($out, qr/no perl interpreter found/, 'the line names the missing interpreter');
like($out, qr/blocking \(not passing\)/, 'and says it is a block, not a pass');

# 7. no helper: likewise loud
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	no_helper => 1,
	probe => "1;\n",
);
isnt($code, 0, 'a push without scripts/perl_env.sh is blocked');
like($out, qr/perl_env\.sh is missing/, 'the line names the missing helper');

# 8. main moves only through the promoter, or the owner's hand-land
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	no_main_marker => 1,
);
isnt($code, 0, 'a push to main without the promoter or owner marker is refused');
like($out, qr/stable branch/, 'the refusal names the stable branch');
like($out, qr/Queue to working/, 'and sends the work to working');
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	no_main_marker => 1,
	owner_marker => 1,
);
is($code, 0, "the owner's hand-land marker lets main move") or diag($out);

# testing is the release candidate the chain promotes from, so it is
# promoter-owned too: a hand commit there breaks main<-testing<-working.
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	no_main_marker => 1,
	remote_ref => 'refs/heads/testing',
);
isnt($code, 0, 'a push to testing without the promoter marker is refused');
like($out, qr/release candidate/, 'the refusal names the candidate');
like($out, qr/Queue to working/, 'and sends the work to working');
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	remote_ref => 'refs/heads/testing',
);
is($code, 0, 'the promoter marker lets testing move') or diag($out);

# 9. a branch push is untouched by the main rule
($code, $out) = &run_hook(
	home => tempdir(CLEANUP => 1),
	probe => "1;\n",
	no_main_marker => 1,
	remote_ref => 'refs/heads/agent/one',
);
is($code, 0, 'an agent branch push needs no marker') or diag($out);

done_testing();
