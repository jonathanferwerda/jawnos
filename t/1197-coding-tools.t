# tests-for: lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/help.pl docs/AGENTS-agents.md t/1197-coding-tools.t
# covers:    the Coding agent's read-only investigation tools: grep, read-only
#           git history, tests_for, the scoped test runner, locate and help.
#           Each is path-scoped, list-form (no shell), capped, and refuses an
#           escaping path or a write subcommand.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json);
use Test::More;

my $root = "$FindBin::Bin/..";

require JawnOS::Domain::Coding;
require JawnOS::Domain::Misc;
require "$root/perl/gb/03_engines_and_tools.pl";
require "$root/lib/JawnOS/Manager/Part29.pm";

# The Manager wrappers are normally installed by Manager.pm; this suite loads the
# part on its own, so stand them in. Each block locals coding_repo to the repo it
# is exercising.
{
	no warnings 'redefine';
	*Manager::coding_path = sub { &subs::coding_path(@_) };
}

sub act { return Manager::coding_execute(undef, $_[0], {}) }

sub which {
	my ($name) = @_;
	return '' unless defined $name && length $name;
	for my $dir ( split /:/, ($ENV{'PATH'} // '') ) {
		next unless length $dir;
		my $cand = "$dir/$name";
		return $cand if -f $cand && -x $cand;
	}
	return '';
}

my $have_git = length which('git') ? 1 : 0;

sub must_run {
	system(@_) == 0 or die "command failed: @_\n";
}

# --- the tool list -----------------------------------------------------------
my %want = map { $_ => 1 } qw(grep git tests_for test locate help semantic);
my %seen;
for my $t ( @gb::coding_tools ) {
	next unless $want{ $t->{'name'} };
	$seen{ $t->{'name'} } = 1;
	ok(defined $t->{'desc'} && length $t->{'desc'}, "$t->{name} has a desc");
	my $example = eval { decode_json($t->{'example'}) };
	ok(ref $example eq 'HASH' && ($example->{'action'} // '') eq $t->{'name'},
		"$t->{name} has a valid JSON example for its own action");
}
is_deeply([sort keys %seen], [sort keys %want],
	'every new tool has a row in @gb::coding_tools');

# --- grep --------------------------------------------------------------------
subtest 'grep searches the repo without a shell' => sub {
	plan skip_all => 'neither rg nor grep is installed' unless which('rg') || which('grep');

	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");
	write_file("$repo/lib/Thing.pm", "package Thing;\n# needle_literal_XYZ here\n1;\n");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $got = act({ action => 'grep', pattern => 'needle_literal_XYZ',
		path => 'lib', glob => '*.pm', fixed => 1 });
	like($got, qr/Thing\.pm:\d+:.*needle_literal_XYZ/,
		'a literal match is found under the repo root');
	unlike($got, qr/^refused:/, 'and the search is not refused');

	my $none = act({ action => 'grep', pattern => 'zzz_not_here_zzz', fixed => 1 });
	is($none, '(no matches)', 'an empty search answers (no matches)');

	like(act({ action => 'grep', pattern => 'x', path => '../etc' }), qr/^refused:/,
		'grep refuses an escaping path');
	like(act({ action => 'grep', pattern => 'x', glob => '*.pm;id' }), qr/^refused:/,
		'grep refuses a glob with a metacharacter');
};

# --- git history -------------------------------------------------------------
subtest 'git history is read-only and refusal is closed' => sub {
	plan skip_all => 'git is not installed' unless $have_git;

	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");
	write_file("$repo/lib/Thing.pm", "package Thing;\n# first\n1;\n");
	must_run('git', '-C', $repo, 'init', '-q');
	must_run('git', '-C', $repo, 'add', '-A');
	must_run('git', '-C', $repo,
		'-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
		'commit', '-q', '-m', 'first');
	write_file("$repo/lib/Thing.pm", "package Thing;\n# second change\n1;\n");
	must_run('git', '-C', $repo, 'add', '-A');
	must_run('git', '-C', $repo,
		'-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
		'commit', '-q', '-m', 'second');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $log = act({ action => 'git', sub => 'log', lines => 10 });
	like($log, qr/[0-9a-f]{7,} .*second/, 'git log names the recent commit');

	my $diff = act({ action => 'git', sub => 'diff', ref => 'HEAD', path => 'lib/Thing.pm' });
	unlike($diff, qr/^refused:/, 'a read-only diff with a path is allowed');

	like(act({ action => 'git', sub => 'commit' }), qr/^refused:/,
		'a write subcommand is refused');
	like(act({ action => 'git', sub => 'push' }), qr/^refused:/,
		'push is refused');
	like(act({ action => 'git', sub => 'log', ref => 'HEAD;id' }), qr/^refused:/,
		'a ref with a metacharacter is refused');
	like(act({ action => 'git', sub => 'diff', ref => '--output=/tmp/x' }), qr/^refused:/,
		'a ref that looks like a git option is refused');
	like(act({ action => 'git', sub => 'diff', path => '../etc' }), qr/^refused:/,
		'an escaping path is refused');
};

# --- tests_for ---------------------------------------------------------------
subtest 'tests_for answers which tests observe a path' => sub {
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };

	my $got = act({ action => 'tests_for', paths => ['lib/JawnOS/Manager/Part29.pm'] });
	like($got, qr/t\/[^\s]+\.t|no test needs to run/i,
		'tests_for names a test or says none needs to run');
	like(act({ action => 'tests_for' }), qr/^refused:/,
		'tests_for needs paths');
	like(act({ action => 'tests_for', paths => ['../etc'] }), qr/^refused:/,
		'tests_for refuses an escaping path');
};

# --- test --------------------------------------------------------------------
subtest 'test runs files under t/ through the scoped runner' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts", "$repo/t", "$repo/lib");
	write_file("$repo/t/stub.t", "use Test::More; ok(1, 'stub'); done_testing;\n");
	write_file("$repo/lib/Thing.pm", "package Thing;\n1;\n");
	write_file("$repo/scripts/run_tests.pl",
		'print "STUB RUN: ", join(" ", @ARGV), "\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $got = act({ action => 'test', files => ['t/stub.t'] });
	like($got, qr/STUB RUN:.*--jobs 2.*t\/stub\.t/s,
		'test calls run_tests.pl with --jobs 2 and the file');
	like(act({ action => 'test', files => ['lib/Thing.pm'] }), qr/^refused:/,
		'test refuses a file outside t/');
	like(act({ action => 'test', files => ['t/nope.t'] }), qr/^no such test file/,
		'test refuses a missing file');
	like(act({ action => 'test', files => ['../t/x.t'] }), qr/^refused:/,
		'test refuses an escaping path');
};

# --- locate and help ---------------------------------------------------------
subtest 'locate and help call the repo scripts' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/where.pl",
		'print "LOCATE: ", join(" ", @ARGV), "\n";');
	write_file("$repo/scripts/agent_help.pl",
		'print "HELP: ", join(" ", @ARGV), "\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	like(act({ action => 'locate', name => 'coding_execute', body => 1 }),
		qr/LOCATE: coding_execute --body/, 'locate passes --body when asked');
	like(act({ action => 'locate', name => 'a;b' }), qr/^refused:/,
		'locate refuses a name with a metacharacter');
	like(act({ action => 'locate', name => '--outline' }), qr/^refused:/,
		'locate refuses a name that looks like a switch');
	like(act({ action => 'help', app => 'coding' }), qr/HELP: coding/,
		'help asks for an app');
	like(act({ action => 'help', app => 'Coding' }), qr/^refused:/,
		'help refuses a non-app name');
};

# --- semantic ranks the code index -------------------------------------------
subtest 'semantic ranks the code index' => sub {
	local *subs::code_index_enabled = sub { 1 };
	local *subs::code_index_query = sub {
		my ($q, $o) = @_;
		return { ok => 1, model => 'granite-embedding:278m',
			matches => [ { id => 'lib/JawnOS/Domain/Coding.pm#coding_run_enqueue',
				path => 'lib/JawnOS/Domain/Coding.pm', start => 382, end => 421,
				kind => 'sub', name => 'coding_run_enqueue', score => 0.912 } ] };
	};
	my $got = act({ action => 'semantic', query => 'where a run is queued' });
	like($got, qr/granite/, 'the answer names the model');
	like($got, qr/lib\/JawnOS\/Domain\/Coding\.pm:382-421/, 'and returns the hunk it matched');
	like($got, qr/coding_run_enqueue/, 'with the symbol name');
	like(act({ action => 'semantic' }), qr/^refused:/, 'semantic needs a query');
	local *subs::code_index_query = sub { return { ok => 0, error => 'the code index is not built' } };
	like(act({ action => 'semantic', query => 'x' }), qr/unavailable/, 'a missing index is a plain answer');
	local *subs::code_index_enabled = sub { 0 };
	like(act({ action => 'semantic', query => 'x' }), qr/not enabled/, 'the tool is refused when it is off');
};

# --- the prompt names the definition of done --------------------------------
# The finish - tests, the help topic, jawncode, the roadmap - used to arrive in
# a second run; the prompt now states it so one task completes it on its own.
my $prompt = read_file("$root/perl/help.pl");
like($prompt, qr/Definition of done/, 'the prompt names the definition of done');
like($prompt, qr/help topic in the same/, 'a UI change updates its help topic');
like($prompt, qr/roadmap, audit, handoff or design doc/, 'a roadmap or doc stays current');
like($prompt, qr/app_actions\.jawncode or perl\/gb\/guide_tools\.jawncode/,
	'a Guide capability edits jawncode');
like($prompt, qr/tests_for on the changed paths/, 'the scoped tests run before the commit');
like($prompt, qr/my first move is semantic, not grep/, 'the prompt says when to use semantic');
like($prompt, qr/finish by landing/i, 'the prompt lands unless told otherwise');

done_testing();
