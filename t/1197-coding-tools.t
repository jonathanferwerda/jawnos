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
my %want = map { $_ => 1 } qw(grep git tests_for test locate help semantic read);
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
	like($none, qr/^\(no matches\)/, 'an empty search answers (no matches)');
	my $name_miss = act({ action => 'grep', pattern => 'zzzMissingName', fixed => 1 });
	like($name_miss, qr/ask locate zzzMissingName/, 'a missed name points at locate');
	my $phrase_miss = act({ action => 'grep', pattern => 'a phrase no file has', fixed => 1 });
	like($phrase_miss, qr/ask semantic/, 'a missed phrase points at semantic');

	like(act({ action => 'grep', pattern => 'x', path => '../etc' }), qr/^refused:/,
		'grep refuses an escaping path');
	like(act({ action => 'grep', pattern => 'x', glob => '*.pm;id' }), qr/^refused:/,
		'grep refuses a glob with a metacharacter');
};

# --- names, the bounce and the batch rules -----------------------------------
# The probes grepped 25-33 identifier-shaped names per run while locate ran
# 0-1 times: a name is a declaration, and where.pl answers it in one step. The
# bounce is per name now, and a batch that greps a name is refused unless the
# same batch locates it first.
subtest 'a name is bounced to locate, a literal is not' => sub {
	is(&subs::coding_name_pattern('thejawnCompanionAreas'), 'thejawnCompanionAreas',
		'a CamelCase name is a name');
	is(&subs::coding_name_pattern('pin_first'), 'pin_first', 'a snake_case name is a name');
	is(&subs::coding_name_pattern('pin'), '', 'one lowercase word is not a name');
	is(&subs::coding_name_pattern('number 1 position'), '', 'a phrase is not a name');
	is(&subs::coding_name_pattern('stored.manual'), '', 'a property path is not a bare name');

	my %state;
	my %located;
	my $bounce = &subs::coding_locate_bounce(
		{ action => 'grep', pattern => 'thejawnCompanionPinFirst' }, \%state, \%located);
	like($bounce, qr/"thejawnCompanionPinFirst" is a name/, 'a name grep bounces to locate');
	like($bounce, qr/\{"action":"locate","name":"thejawnCompanionPinFirst","body":true\}/,
		'and names the exact locate action');
	is(&subs::coding_locate_bounce(
		{ action => 'grep', pattern => 'thejawnCompanionPinFirst' }, \%state, \%located), '',
		'the resend executes (the model may still want a literal)');
	$located{'thejawnCompanionPinFirst'} = 1;
	is(&subs::coding_locate_bounce(
		{ action => 'grep', pattern => 'thejawnCompanionPinFirst' }, {}, \%located), '',
		'after locate the same name greps freely');
	is(&subs::coding_locate_bounce(
		{ action => 'grep', pattern => 'number 1 position' }, { seen => 1 }, {}), '',
		'a phrase is not bounced as a name once the first-grep bounce is used');
	is(&subs::coding_locate_bounce(
		{ action => 'grep', pattern => 'thejawnCompanionPinFirst' }, {}, {}, 'off'), '',
		'with the shell (access off) a name grep is not bounced');
};

subtest 'a batch cannot grep a name or mix semantic with grep' => sub {
	my ($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'grep', pattern => 'coding_read_range' } ] }, 0, {});
	ok(!defined $list && $err =~ /greps the name coding_read_range/, 'a name grep is refused');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'locate', name => 'coding_read_range' },
			{ action => 'grep', pattern => 'coding_read_range' } ] }, 0, {});
	ok($list && !$err, 'locate then grep in one batch is allowed');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'semantic', query => 'the pin menu' },
			{ action => 'grep', pattern => 'pin' } ] }, 0, {});
	ok(!defined $list && $err =~ /semantic and grep together/,
		'semantic and grep cannot share a batch');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'grep', pattern => 'number 1 position' } ] }, 0, {});
	ok($list && !$err, 'a phrase grep still batches');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'grep', pattern => 'coding_read_range' } ] }, 0, {}, 'off');
	ok($list && !$err, 'with the shell (access off) a name grep batches freely');
};

# --- the outline -------------------------------------------------------------
subtest 'read outline maps a file in one step' => sub {
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };
	my $out = act({ action => 'read', path => 'lib/JawnOS/Domain/Coding.pm', outline => 1 });
	like($out, qr/declarations in lib\/JawnOS\/Domain\/Coding\.pm/, 'the outline names the file');
	like($out, qr/^\d+\tsub coding_read_range$/m, 'and lists a declaration with its line');
	like(act({ action => 'read', path => 'no/such/file.pm', outline => 1 }), qr/^refused:/,
		'an outline outside the repo is refused');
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
	like(act({ action => 'help', schema => 1 }), qr/HELP: --schema$/,
		'help schema true lists every table');
	like(act({ action => 'help', schema => 'appointments' }),
		qr/HELP: --schema=appointments$/, 'help schema names one table');
	like(act({ action => 'help', schema => 'bad name' }), qr/^refused:/,
		'help schema refuses a bad table name');
	like(act({ action => 'help', app => 'budget', routes => 1 }),
		qr/HELP: --routes budget$/, 'help routes asks for the full route rows');
	like(act({ action => 'help', list => 1 }), qr/HELP: --list$/,
		'help list names every app and topic');
	like(act({ action => 'help', index => 1 }), qr/HELP: --index$/,
		'help index prints the repository map');
};

# --- semantic ranks the code index and bundles the best match ---------------
# The ranked list is only the start: the first match now carries its code, the
# tests that observe it and a help lead, so a plain-words first move does not
# need a follow-up read, tests_for and locate.
subtest 'semantic ranks the code index and bundles context' => sub {
	# Load the module before stubbing it: the semantic verb resolves
	# code_index_path_for_repo first, and that load would redefine the stubs.
	&subs::preload('code_index_path_for_repo');
	local *subs::code_index_enabled = sub { 1 };

	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib/JawnOS/Domain", "$repo/scripts");
	# A source file whose match at lines 382-421 holds a marker, so the best
	# match's code is distinct from the one-line rank and proves the bundle read
	# the file. Filler above places the sub where the stub match points.
	my $source = join('', map { "# filler $_\n" } 1 .. 381)
		. "sub coding_run_enqueue {\n\treturn 'QUEUED_CODE_MARKER';\n}\n"
		. join('', map { "# tail $_\n" } 1 .. 60);
	write_file("$repo/lib/JawnOS/Domain/Coding.pm", $source);
	# tests_for names six distinct t paths; the bundle keeps the first five.
	write_file("$repo/scripts/tests_for.pl",
		'print "changed: 1\n  lib/JawnOS/Domain/Coding.pm '
		. 't/901-obs.t t/902-obs.t t/903-obs.t t/904-obs.t t/905-obs.t t/906-obs.t\n";');
	# where.pl prints a plain line then the help-topic line; the bundle takes the
	# first line that names a help topic.
	write_file("$repo/scripts/where.pl",
		'print "lib/JawnOS/Domain/Coding.pm\t(no help topic names this file)\n";'
		. 'print "help::coding\tperl/help/topics_coding.pl:5\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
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
	like($got, qr/best match \(lib\/JawnOS\/Domain\/Coding\.pm\):/, 'the best match names the file');
	like($got, qr/QUEUED_CODE_MARKER/, 'the best match carries its code');
	like($got, qr/tests that observe it:.*t\/901-obs\.t/s, 'the tests that observe it are listed');
	like($got, qr/t\/905-obs\.t/, 'up to five of them');
	unlike($got, qr/t\/906-obs\.t/, 'and no more than five');
	like($got, qr/help lead: help::coding/, 'the help lead names the topic');

	like(act({ action => 'semantic' }), qr/^refused:/, 'semantic needs a query');
	local *subs::code_index_query = sub { return { ok => 0, error => 'the code index is not built' } };
	like(act({ action => 'semantic', query => 'x' }), qr/unavailable/, 'a missing index is a plain answer');
	local *subs::code_index_enabled = sub { 0 };
	like(act({ action => 'semantic', query => 'x' }), qr/not enabled/, 'the tool is refused when it is off');
};

# --- read by symbol ------------------------------------------------------------
subtest 'read by symbol returns exactly that sub, live' => sub {
	require JawnOS::Domain::CodeIndex;
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $thing = join("\n",
		'package Thing;',
		'sub first_sub {',
		q{	return 'first-marker';},
		'}',
		'sub target_sub {',
		q{	return 'target-marker';},
		'}',
		'sub third_sub {',
		q{	return 'third-marker';},
		'}',
		'1;',
		'');
	write_file("$repo/lib/Thing.pm", $thing);

	my $hit = act({ action => 'read', path => 'lib/Thing.pm', symbol => 'target_sub' });
	like($hit, qr/^lib\/Thing\.pm:5-7 sub target_sub$/m, 'path+symbol names the live range');
	like($hit, qr/target-marker/, 'and returns that sub only');
	unlike($hit, qr/first-marker|third-marker/, 'without its neighbours');

	my $range = act({ action => 'read', path => 'lib/Thing.pm', offset => 2, limit => 2 });
	like($range, qr/first_sub/, 'offset reads are unchanged');

	like(act({ action => 'read', path => 'lib/Thing.pm', symbol => 'nosuch' }),
		qr/no symbol nosuch in lib\/Thing\.pm.*first_sub/s,
		'an unknown symbol names the file symbols instead of guessing');

	write_file("$repo/lib/Dup.pm", "package Dup;\nsub dup {\n\treturn 1;\n}\nsub dup {\n\treturn 2;\n}\n1;\n");
	like(act({ action => 'read', path => 'lib/Dup.pm', symbol => 'dup' }),
		qr/more than one dup in lib\/Dup\.pm/,
		'a duplicated name in one file is listed, not read');

	like(act({ action => 'read', path => '../outside.pm', symbol => 'target_sub' }),
		qr/^refused:/, 'an escaping path is still refused with a symbol');
	like(act({ action => 'read', path => 'lib/Thing.pm', symbol => '../x' }),
		qr/^refused:/, 'a symbol that is not a name is refused');

	# Symbol-only: the index proposes, the live file decides. A stale range
	# (start 1) still returns the live lines.
	{
		local *subs::code_index_get_by_name = sub {
			return { ok => 1, matches => [
				{ id => 'lib/Thing.pm#target_sub', path => 'lib/Thing.pm', name => 'target_sub',
				  kind => 'sub', start => 1, end => 1 },
			] };
		};
		my $only = act({ action => 'read', symbol => 'target_sub' });
		like($only, qr/^lib\/Thing\.pm:5-7 sub target_sub$/m,
			'a stale indexed range is re-validated against the live file');
	}

	write_file("$repo/lib/Other.pm", "package Other;\nsub shared {\n\treturn 'other-shared';\n}\n1;\n");
	write_file("$repo/lib/Thing2.pm", "package Thing2;\nsub shared {\n\treturn 'thing-shared';\n}\n1;\n");
	{
		local *subs::code_index_get_by_name = sub {
			return { ok => 1, matches => [
				{ id => 'lib/Other.pm#shared', path => 'lib/Other.pm', name => 'shared',
				  kind => 'sub', start => 2, end => 4 },
				{ id => 'lib/Thing2.pm#shared', path => 'lib/Thing2.pm', name => 'shared',
				  kind => 'sub', start => 2, end => 4 },
			] };
		};
		my $both = act({ action => 'read', symbol => 'shared' });
		like($both, qr/defined in 2 places/, 'an ambiguous name lists its live places');
		unlike($both, qr/other-shared|thing-shared/, 'and reads none of them');
	}

	{
		local *subs::code_index_get_by_name = sub {
			return { ok => 0, error => 'the code index is not built' };
		};
		like(act({ action => 'read', symbol => 'target_sub' }),
			qr/no indexed definition of target_sub.*use locate/s,
			'a missing index is a plain answer, not a death');
	}

	# A symbol longer than the 200-line read cap says so instead of truncating silently.
	my $big = "package Big;\nsub big_sub {\n" . ("	# filler\n" x 210) . "	return 'end-marker';\n}\n1;\n";
	write_file("$repo/lib/Big.pm", $big);
	my $big_hit = act({ action => 'read', path => 'lib/Big.pm', symbol => 'big_sub' });
	like($big_hit, qr/showing first 200 of \d+ lines/, 'a long symbol names the truncation');
	unlike($big_hit, qr/end-marker/, 'and does not claim the lines it did not return');
};

# --- absolute paths inside the repo resolve through the tools ---------------
subtest 'absolute paths inside the repo resolve through the tools' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");
	write_file("$repo/lib/Thing.pm", "package Thing;\nour \$v = 1;\n1;\n");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local *subs::coding_verify_text = sub { '' };

	my $read = act({ action => 'read', path => "$repo/lib/Thing.pm" });
	like($read, qr/our \$v = 1;/, 'read accepts an absolute path inside the repo');
	my $patched = act({ action => 'patch', path => "$repo/lib/Thing.pm",
		old => 'our $v = 1;', new => 'our $v = 2;' });
	like($patched, qr/^patched /, 'patch accepts an absolute path inside the repo');
	like(read_file("$repo/lib/Thing.pm"), qr/our \$v = 2;/, 'and writes the repo file');
	like(act({ action => 'read', path => '/etc/passwd' }), qr/^refused:/,
		'a path outside the repo is still refused');
};

# --- a write or patch that fails its checks is rolled back -------------------
# The A/B run left a damaged file behind because the verifier only named the
# breakage. A failed check now restores the previous content (or removes a file
# that was not there) and says so, so a broken tree never survives the write.
subtest 'a write or patch that fails its checks is rolled back' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	# A verifier failure on a patch restores the file it was told to change.
	my $original = "package Thing;\nour \$v = 1;\n1;\n";
	write_file("$repo/lib/Thing.pm", $original);
	local *subs::coding_verify_text = sub { 'BROKEN_VERIFY' };
	my $bad = act({ action => 'patch', path => 'lib/Thing.pm',
		old => 'our $v = 1;', new => 'our $v = 2;' });
	like($bad, qr/^refused:.*restored/,
		'a patch that fails the verifier is refused and restored');
	is(read_file("$repo/lib/Thing.pm"), $original,
		'and the file bytes are unchanged');

	# The same patch with a passing verifier stays (and compiles).
	local *subs::coding_verify_text = sub { '' };
	my $ok = act({ action => 'patch', path => 'lib/Thing.pm',
		old => 'our $v = 1;', new => 'our $v = 2;' });
	like($ok, qr/^patched /, 'a patch that passes is applied');
	like($ok, qr/our \$v = 2;/, 'and the patch answer shows the changed line as it stands');
	like(read_file("$repo/lib/Thing.pm"), qr/our \$v = 2;/,
		'and the change is on disk');

	# A Perl file that does not compile is removed when it did not exist before.
	my $wbad = act({ action => 'write', path => 'lib/Broken.pm',
		content => "package Broken;\nsub {\n" });
	like($wbad, qr/^refused: writing lib\/Broken\.pm breaks it:.*removed/,
		'a Perl file that does not compile is refused and removed');
	ok(!-f "$repo/lib/Broken.pm", 'and it is gone from the tree');

	# Writing over a file with a compile error restores its previous content.
	write_file("$repo/lib/Good.pm", "package Good;\n1;\n");
	my $wrestore = act({ action => 'write', path => 'lib/Good.pm',
		content => "package Good;\nsub {\n" });
	like($wrestore, qr/^refused: writing lib\/Good\.pm breaks it:.*restored/,
		'overwriting with a broken file is refused and restored');
	is(read_file("$repo/lib/Good.pm"), "package Good;\n1;\n",
		'and the previous content is back');
};

# --- a multi-hunk patch applies together or not at all -------------------------
subtest 'a multi-hunk patch applies together, shows its hunks and lists tests' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");
	make_path("$repo/scripts");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local *subs::coding_verify_text = sub { '' };

	# A stand-in tests_for, so the patch answer can name the observing tests.
	write_file("$repo/scripts/tests_for.pl", "print \"t/999-thing.t\\n\";\n");

	my $original = "package Thing;\nour \$v = 1;\nour \$w = 1;\n1;\n";
	write_file("$repo/lib/Thing.pm", $original);

	my $multi = act({ action => 'patch', path => 'lib/Thing.pm', patches => [
		{ old => 'our $v = 1;', new => 'our $v = 2;' },
		{ old => 'our $w = 1;', new => 'our $w = 2;' },
	] });
	like($multi, qr/^patched /, 'a multi-hunk patch that passes is applied');
	like($multi, qr/our \$w = 2;/, 'and its answer shows the second hunk as it stands');
	like($multi, qr/tests that observe lib\/Thing\.pm: t\/999-thing\.t/,
		'and its answer names the tests that observe the file');
	is(read_file("$repo/lib/Thing.pm"),
		"package Thing;\nour \$v = 2;\nour \$w = 2;\n1;\n",
		'and both hunks are on disk');

	# One hunk that does not match refuses the whole patch.
	my $before = read_file("$repo/lib/Thing.pm");
	my $bad = act({ action => 'patch', path => 'lib/Thing.pm', patches => [
		{ old => 'our $v = 2;', new => 'our $v = 3;' },
		{ old => 'no such text here', new => 'x' },
	] });
	like($bad, qr/^refused:.*nothing was written/, 'a hunk with no match refuses the patch whole');
	is(read_file("$repo/lib/Thing.pm"), $before, 'and the file is unchanged');

	# A patch with no path anywhere names what is missing (probe-edit-1: a
	# 9-hunk patch with no path at all answered "no such file" and the run
	# gave up hunting for a checkout problem instead of adding the path).
	my $nopath = act({ action => 'patch', patches => [ { old => 'our $v = 2;', new => 'our $v = 9;' } ] });
	like($nopath, qr/^refused:.*needs a "path"/, 'a patch with no path anywhere names the missing path');
	is(read_file("$repo/lib/Thing.pm"), $before, 'and the file is unchanged');

	# A verifier failure after the write restores every file.
	{
		local *subs::coding_verify_text = sub { 'BROKEN_VERIFY' };
		my $vbad = act({ action => 'patch', path => 'lib/Thing.pm', patches => [
			{ old => 'our $v = 2;', new => 'our $v = 3;' },
			{ old => 'our $w = 2;', new => 'our $w = 3;' },
		] });
		like($vbad, qr/^refused:.*every file was restored/, 'a failed check restores a multi-hunk patch whole');
		is(read_file("$repo/lib/Thing.pm"), $before, 'and both hunks are put back');
	}

	# A path on each hunk applies across files in one patch.
	write_file("$repo/lib/Other.pm", "package Other;\nour \$x = 1;\n1;\n");
	my $perhunk = act({ action => 'patch', patches => [
		{ path => 'lib/Thing.pm', old => 'our $v = 2;', new => 'our $v = 5;' },
		{ path => 'lib/Other.pm', old => 'our $x = 1;', new => 'our $x = 5;' },
	] });
	like($perhunk, qr/^patched /, 'a patch with a path on each hunk applies across files');
	is(read_file("$repo/lib/Thing.pm"), "package Thing;\nour \$v = 5;\nour \$w = 2;\n1;\n",
		'and the first file changed');
	is(read_file("$repo/lib/Other.pm"), "package Other;\nour \$x = 5;\n1;\n",
		'and the second file changed');

	# An identical hunk among real ones is skipped by name, not fatal
	# (probe-edit-3/6: one no-op hunk refused a whole multi-hunk patch).
	my $mixed = act({ action => 'patch', path => 'lib/Thing.pm', patches => [
		{ old => 'our $v = 5;', new => 'our $v = 5;' },
		{ old => 'our $w = 2;', new => 'our $w = 7;' },
	] });
	like($mixed, qr/^skipped lib\/Thing\.pm/m, 'an identical hunk in a multi-hunk patch is skipped by name');
	like($mixed, qr/our \$w = 7;/, 'and the real hunk still lands');
	is(read_file("$repo/lib/Thing.pm"), "package Thing;\nour \$v = 5;\nour \$w = 7;\n1;\n",
		'and only the real hunk changed');

	# A patch of only identical hunks is still refused whole.
	my $allskip = act({ action => 'patch', path => 'lib/Thing.pm', patches => [
		{ old => 'our $v = 5;', new => 'our $v = 5;' },
		{ old => 'our $w = 7;', new => 'our $w = 7;' },
	] });
	like($allskip, qr/^refused: every hunk/, 'a patch of only identical hunks is refused whole');
	is(read_file("$repo/lib/Thing.pm"), "package Thing;\nour \$v = 5;\nour \$w = 7;\n1;\n",
		'and the file is unchanged');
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
like($prompt, qr/coding_rebase\.pl/, 'the prompt names the sanctioned rebase');
like($prompt, qr/Never run `git rebase`/, 'and says the raw rebase is refused');
like($prompt, qr/Batch by default/, 'the prompt teaches the read-only batch');
like($prompt, qr/"patches":\[\{"old":"\.\.\.","new":"\.\.\."\}\]/, 'the prompt teaches the multi-hunk patch');
like($prompt, qr/read with "symbol"/, 'the prompt teaches read-by-symbol');
like($prompt, qr/up to 6 independent read-only actions in ONE reply/, 'the tool list itself shows the batch shape');
like($prompt, qr/delegate the reading/, 'the prompt tells the agent to delegate wide investigations');

done_testing();
