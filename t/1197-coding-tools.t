#!/usr/bin/perl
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
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(decode_json);
use Test::More;

my $root = "$FindBin::Bin/..";

# An agent shell exports JAWNOS_AGENT; the Coding tools tag their own child
# scripts, so a test run inside an agent must not inherit the outer label.
delete $ENV{'JAWNOS_AGENT'};

require JawnOS::Domain::Loader;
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
my %want = map { $_ => 1 } qw(cat grep git tests_for test locate help semantic read);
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
	like(&subs::coding_locate_bounce(
		{ action => 'grep', pattern => 'thejawnCompanionPinFirst' }, {}, {}, 'off'),
		qr/"thejawnCompanionPinFirst" is a name/,
		'with the shell (access off) a name grep still bounces once');
	like(&subs::coding_locate_bounce({ action => 'grep', pattern => 'x' }, {}, {}, 'guard'),
		qr/before grepping for where something lives/,
		'a first grep in Guard still bounces to locate/semantic');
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
	ok(!defined $list && $err =~ /greps the name coding_read_range/,
		'with the shell (access off) a name grep is still refused');
};

# --- the outline -------------------------------------------------------------
subtest 'read outline maps a file in one step' => sub {
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };
	my $out = act({ action => 'read', path => 'lib/JawnOS/Domain/Coding2.pm', outline => 1 });
	like($out, qr/declarations in lib\/JawnOS\/Domain\/Coding2\.pm/, 'the outline names the file');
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

# --- land --------------------------------------------------------------------
subtest 'land commits and queues the branch on working, rebasing when needed' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/land_enqueue.pl", <<'LAND');
use strict;
use warnings;
my $count = $ENV{LAND_COUNT} // '';
my $n = 0;
if (length $count && open(my $fh, '<', $count)) { local $/; my $v = <$fh> // ''; $v =~ s/\s+//g; $n = $v + 0; close $fh; }
if (length $count) { open(my $w, '>', $count) or die $!; print $w $n + 1; close $w; }
print "LAND: ", join(' ', @ARGV), "\n";
if ($ENV{LAND_REFUSE} && $n == 0) {
	print STDERR "land_enqueue: refused: the branch conflicts with the train (lib/Thing.txt); rebase it onto the new trunk and enqueue again (perl scripts/coding_rebase.pl fetches and rebases the worktree; resolve its named files, then run it with --continue)\n";
	exit 1;
}
print "land_enqueue: landed at v1.2.3\n";
exit 0;
LAND
	write_file("$repo/scripts/coding_rebase.pl", <<'REBASE');
use strict;
use warnings;
if (my $mark = $ENV{LAND_REBASE_MARK}) { open(my $fh, '>', $mark) or die $!; print $fh "ran\n"; close $fh; }
print qq({"message":"rebased onto origin/working","ok":1}\n);
exit 0;
REBASE

	ok((grep { ($_->{name} // '') eq 'land' } @gb::coding_tools),
		'land has a row in @gb::coding_tools');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local $ENV{LAND_COUNT} = "$tmp/land.count";
	local $ENV{LAND_REBASE_MARK} = "$tmp/rebase.mark";
	local $ENV{LAND_REFUSE};

	my $got = act({ action => 'land', message => 'fix the thing' });
	like($got, qr/LAND: --trunk working --wait --timeout \d+/, 'land queues the branch on working with --wait');
	like($got, qr/land_enqueue: landed at v1\.2\.3/, 'and returns the landing verdict');
	ok(!-e "$tmp/rebase.mark", 'no rebase runs when the branch lands cleanly');

	unlink "$tmp/land.count", "$tmp/rebase.mark";
	$ENV{LAND_REFUSE} = 1;
	my $reb = act({ action => 'land', message => 'needs rebase' });
	like($reb, qr/rebased onto origin\/working/, 'land rebases when the preflight says the branch needs it');
	like($reb, qr/land_enqueue: landed at v1\.2\.3/, 'and enqueues again after the rebase');
	ok(-e "$tmp/rebase.mark", 'coding_rebase.pl ran');

	unlink "$tmp/land.count", "$tmp/rebase.mark";
	my $noreb = act({ action => 'land', message => 'no rebase', rebase => 0 });
	like($noreb, qr/needs a rebase onto origin\/working/, 'rebase false reports the needed rebase');
	ok(!-e "$tmp/rebase.mark", 'and does not run coding_rebase.pl');
};

# --- job ---------------------------------------------------------------------
subtest 'job records and tracks work on the shared board' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/agent_jobs.pl",
		'print "JOB: ", join(" ", @ARGV), " agent=", ($ENV{JAWNOS_AGENT} // q{}), "\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $post = act({ action => 'job', do => 'post', title => 'fix the camera timeout',
		body => 'preview stays open', labels => [ 'bug', 'critical' ], paths => [ 'public/js/manager/camera.js' ] });
	like($post, qr/JOB: post --json --agent \S+ --title fix the camera timeout/s, 'post passes the title');
	like($post, qr/--body preview stays open/, 'post passes the body');
	like($post, qr/--label bug,critical/, 'post passes the labels');
	like($post, qr/--paths public\/js\/manager\/camera\.js/, 'post passes the paths');
	like($post, qr/agent=coding-agent/, 'the child carries the Coding agent id');

	like(act({ action => 'job', do => 'take', id => '00000002', status => 'planning' }),
		qr/JOB: take --json --agent \S+ --id 00000002 --status planning/, 'take passes the phase');
	like(act({ action => 'job', do => 'status', id => '2', status => 'building' }),
		qr/JOB: status --json --agent \S+ --id 2 --status building/, 'status passes the phase');
	like(act({ action => 'job', do => 'complete', id => '2' }),
		qr/JOB: complete --json --agent \S+ --id 2/, 'complete passes the id');
	like(act({ action => 'job', do => 'list' }),
		qr/JOB: list --json --agent \S+/, 'list defaults to the JSON job list');
	like(act({ action => 'job', do => 'similar', title => 'camera timeout', paths => [ 'public/js/manager/camera.js' ] }),
		qr/JOB: similar --json --agent \S+ --title camera timeout/,
		'similar passes the probe title');
	like(act({ action => 'job', do => 'similar', title => 'camera timeout', paths => [ 'public/js/manager/camera.js' ] }),
		qr/--paths public\/js\/manager\/camera\.js/, 'similar passes the probe paths');
	like(act({ action => 'job', do => 'similar' }), qr/^refused: job similar wants/,
		'similar without a probe is refused');
	like(act({ action => 'job', do => 'overlaps', file => 'lib/A.pm', all => 1 }),
		qr/JOB: overlaps --json --agent \S+ --all --file lib\/A\.pm/,
		'overlaps passes the file and the all flag');
	like(act({ action => 'job', do => 'overlaps' }),
		qr/JOB: overlaps --json --agent \S+/, 'overlaps with no flags runs the active report');

	like(act({ action => 'job', do => 'list', parent => '3', roots => 1 }),
		qr/JOB: list --json --agent \S+ --parent 3 --roots/, 'list passes parent and roots filters');
	like(act({ action => 'job', do => 'tree', id => '3', depth => 2 }),
		qr/JOB: tree --json --agent \S+ --id 3 --depth 2/, 'tree passes the id and depth');
	like(act({ action => 'job', do => 'children', id => '3' }),
		qr/JOB: children --json --agent \S+ --id 3/, 'children passes the id');
	like(act({ action => 'job', do => 'gate', id => '3' }),
		qr/JOB: gate --json --agent \S+ --id 3/, 'gate passes the id');
	like(act({ action => 'job', do => 'ready', parent => '3' }),
		qr/JOB: ready --json --agent \S+ --parent 3/, 'ready passes the parent');
	like(act({ action => 'job', do => 'tree', id => '3', depth => 'deep' }),
		qr/^refused: job tree depth/, 'tree refuses a non-numeric depth');
	like(act({ action => 'job', do => 'tree' }), qr/^refused: job tree wants an id/,
		'tree without an id is refused');
	like(act({ action => 'job', do => 'ready' }), qr/^refused: job ready wants a parent job id/,
		'ready without a parent is refused');

	like(act({ action => 'job', do => 'post' }), qr/^refused: job post wants a title/,
		'post without a title is refused');
	like(act({ action => 'job', do => 'take' }), qr/^refused: job take wants an id/,
		'take without an id is refused');
	like(act({ action => 'job', do => 'status', id => '2' }), qr/^refused: job status wants status/,
		'status without a phase is refused');
	like(act({ action => 'job', do => 'fly' }), qr/^refused: job do must be/,
		'an unknown job action is refused');
};

# --- claim -------------------------------------------------------------------
subtest 'claim works the shared claim board via agent_claim.pl' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/agent_claim.pl",
		'print "CLAIM: ", join(" ", @ARGV), " agent=", ($ENV{JAWNOS_AGENT} // q{}), "\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $claim = act({ action => 'claim', do => 'claim', goal => 'fix the camera timeout',
		paths => [ 'public/js/manager/camera.js' ], task => 'camera-timeout', next => 'wire the route',
		note => 'stay out of my way', shared => 1, force => 1 });
	like($claim, qr/CLAIM: claim --json .*--goal fix the camera timeout/s, 'claim passes the goal');
	like($claim, qr/--paths public\/js\/manager\/camera\.js/, 'claim passes the paths');
	like($claim, qr/--task camera-timeout/, 'claim passes the task');
	like($claim, qr/--next wire the route/, 'claim passes the next step');
	like($claim, qr/--note stay out of my way/, 'claim passes the note');
	like($claim, qr/--shared/, 'claim passes the shared opt-in');
	like($claim, qr/--force/, 'claim passes force');
	like($claim, qr/--agent coding-agent\b/, 'claim runs as the Coding agent');
	like($claim, qr/agent=coding-agent\b/, 'the child carries the Coding agent id');

	like(act({ action => 'claim', do => 'list' }), qr/CLAIM: list --json agent=/, 'list reads the board');
	like(act({ action => 'claim' }), qr/CLAIM: list --json/, 'list is the default');
	like(act({ action => 'claim', do => 'list', topic => 'jawn-web', within => '12h',
		paths => ['lib/A.pm'], task => 't', limit => 5 }),
		qr/CLAIM: list --json --paths lib\/A\.pm --task t --topic jawn-web --within 12h --limit 5/,
		'list passes topic, paths, task, within and limit');
	like(act({ action => 'claim', do => 'list', within => 'soon' }), qr/^refused: claim list within must be a duration/,
		'a bad within duration is refused');
	like(act({ action => 'claim', do => 'check', paths => ['lib/A.pm'] }),
		qr/CLAIM: check --json --paths lib\/A\.pm/, 'check passes the paths');
	like(act({ action => 'claim', do => 'check', task => 'camera-timeout', shared => 1 }),
		qr/CLAIM: check --json --task camera-timeout --shared/, 'check passes the task and shared');
	like(act({ action => 'claim', do => 'check' }), qr/^refused: claim check wants paths or a task/,
		'check without paths or task is refused');
	like(act({ action => 'claim', do => 'release', id => '00000007' }),
		qr/CLAIM: release --json --id 00000007 --agent \S+/, 'release passes the claim id and agent');
	like(act({ action => 'claim', do => 'message', to => '00000007', text => 'changing camera.js', priority => 'high' }),
		qr/CLAIM: message --json --to 00000007 --text changing camera\.js --priority high --agent \S+/,
		'message passes the recipient, text and priority');
	like(act({ action => 'claim', do => 'message', text => 'everyone stop' }), qr/^refused: claim message wants to/,
		'message without to is refused');
	like(act({ action => 'claim', do => 'message', to => 'all', priority => 'emergency', text => 'stop' }),
		qr/CLAIM: message --json --to all --text stop --priority emergency --agent \S+/,
		'an emergency message may broadcast to all');
	like(act({ action => 'claim', do => 'message', to => 'agent-b', text => 'ok', priority => 'normal',
		reply_to => '00000009', reply_all => 1, status => 'affirm' }),
		qr/CLAIM: message --json --to agent-b --text ok --priority normal --agent \S+ --reply-to 00000009 --reply-all --status affirm/,
		'message passes reply_to, reply_all and status');
	like(act({ action => 'claim', do => 'reply', reply_to => '00000009', text => 'on it', status => 'ack' }),
		qr/CLAIM: reply --json --id 00000009 --text on it --priority normal --agent \S+ --status ack/,
		'reply answers a message by id with a status');
	like(act({ action => 'claim', do => 'reply', id => '00000009', text => 'same here', reply_all => 1 }),
		qr/CLAIM: reply --json --id 00000009 --text same here --priority normal --agent \S+ --all/,
		'reply-all passes --all and falls back to the message id');
	like(act({ action => 'claim', do => 'reply', text => 'no id' }), qr/^refused: claim reply wants reply_to/,
		'reply without an id is refused');
	like(act({ action => 'claim', do => 'inbox' }), qr/CLAIM: inbox --json --agent \S+/, 'inbox reads this agent mail');
	like(act({ action => 'claim', do => 'inbox', all => 1 }), qr/CLAIM: inbox --json --agent \S+ --all/, 'inbox all passes --all');
	like(act({ action => 'claim', do => 'inbox', limit => 5 }), qr/CLAIM: inbox --json --agent \S+ --limit 5/,
		'inbox passes limit');
	like(act({ action => 'claim', do => 'prune', ttl => 60 }), qr/CLAIM: prune --json --ttl 60/, 'prune passes the ttl');
	like(act({ action => 'claim', do => 'prune', ttl => 'soon' }), qr/^refused: claim ttl must be/, 'a non-numeric ttl is refused');
	like(act({ action => 'claim', do => 'fly' }), qr/^refused: claim do must be/, 'an unknown claim action is refused');
};

# --- team --------------------------------------------------------------------
subtest 'team coordinates leader/worker boards via agent_teams.pl' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/agent_teams.pl",
		'print "TEAM: ", join(" ", @ARGV), " agent=", ($ENV{JAWNOS_AGENT} // q{}), "\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	my $create = act({ action => 'team', do => 'create', root_job => '00000031' });
	like($create, qr/TEAM: create --json --agent \S+/, 'create passes the acting agent');
	like($create, qr/--root-job 00000031/, 'create passes the root job');
	like($create, qr/agent=coding-agent/, 'the child carries the Coding agent id');

	my $add = act({ action => 'team', do => 'add', id => '00000007', member => 'worker-1',
		leader => 'lead-1', notify => 1, role => 'worker' });
	like($add, qr/TEAM: add --json/, 'add runs the add subcommand');
	like($add, qr/--from coding-agent/, 'add attributes the acting leader via --from');
	like($add, qr/--agent worker-1/, 'add passes the new member as --agent');
	like($add, qr/--id 00000007/, 'add passes the team id');
	like($add, qr/--leader lead-1/, 'add passes the leader to promote');
	like($add, qr/--notify/, 'add passes --notify for the dynamic-join note');

	my $send = act({ action => 'team', do => 'send', id => '00000007',
		to => 'team:00000007/worker-1', text => 'do the roster slice',
		type => 'assign', correlation_id => 'c-1001' });
	like($send, qr/TEAM: send --json --from coding-agent/, 'send runs as the Coding agent');
	like($send, qr/--id 00000007/, 'send passes the team id');
	like($send, qr{--to team:00000007/worker-1}, 'send passes the team address');
	like($send, qr/--text do the roster slice/, 'send passes the text');
	like($send, qr/--type assign/, 'send passes the type');
	like($send, qr/--correlation-id c-1001/, 'send passes the correlation id');
	my $send_all = act({ action => 'team', do => 'send', id => '00000007',
		to => 'team:00000007', text => 'heads up', reply_all => 1, status => 'dismiss' });
	like($send_all, qr/--reply-all/, 'send passes reply_all');
	like($send_all, qr/--status dismiss/, 'send passes status');
	my $reply = act({ action => 'team', do => 'reply', id => '00000007', reply_to => '00000009',
		text => 'done', reply_all => 1, status => 'affirm' });
	like($reply, qr/TEAM: reply --json --from coding-agent/, 'reply runs as the Coding agent');
	like($reply, qr/--id 00000007/, 'reply passes the team id');
	like($reply, qr/--reply-to 00000009/, 'reply passes the parent message id');
	like($reply, qr/--status affirm/, 'reply passes its status');
	like($reply, qr/--reply-all/, 'reply passes reply-all');
	my $reply_id = act({ action => 'team', do => 'reply', id => '00000009', text => 'by id' });
	like($reply_id, qr/--reply-to 00000009/, 'reply falls back to id for reply-to');

	my $wait = act({ action => 'team', do => 'wait', id => '00000007' });
	like($wait, qr/TEAM: wait --json --agent coding-agent/, 'wait reads the mailbox as the Coding agent');
	like($wait, qr/--wait 25/, 'wait defaults to the short 25 s long-poll');
	my $wait_long = act({ action => 'team', do => 'wait', id => '00000007', wait => 900 });
	like($wait_long, qr/--wait 600/, 'an explicit wait is bounded to the 600 s team wait cap');

	my $ack = act({ action => 'team', do => 'ack', id => '00000007', correlation_id => 'c-1001' });
	like($ack, qr/TEAM: ack --json --from coding-agent/, 'ack runs as the Coding agent');
	like($ack, qr/--correlation-id c-1001/, 'ack passes the correlation id');

	my @starts;
	{
		no warnings 'redefine';
		local *subs::intelligence_claim_thread_start = sub {
			my ($job, %o) = @_;
			push @starts, [ $job, \%o ];
			return { ok => 1, id => $job, conversation => "slice-$job",
				host => 'local', run => 404, queued => 1,
				team => { ok => 1, agent => 'coding-agent/slice-scope', added => 1 } };
		};
		my $start = act({ action => 'team', do => 'start', id => '00000007', job => '00000035' });
		my $start_ans = eval { decode_json($start) };
		is(ref $start_ans, 'HASH', 'start returns the thread answer');
		is($start_ans->{ok}, 1, 'start answers ok');
		is($start_ans->{conversation}, 'slice-00000035', 'start names the slice thread');
		is($start_ans->{team}{agent}, 'coding-agent/slice-scope', 'start reports the team worker');
		is($starts[0][0], '00000035', 'start passes the slice job');
		is($starts[0][1]{team}, '00000007', 'start passes the team id');
		is($starts[0][1]{actor}, 'coding-agent', 'start acts as the Coding agent');
		like(act({ action => 'team', do => 'start', id => '00000007' }),
			qr/^refused: team start wants a slice job id/, 'start without a job is refused');
		like(act({ action => 'team', do => 'start', job => '00000035' }),
			qr/^refused: team start wants the team id in id/, 'start without a team id is refused');
	}

	my $leader_self = act({ action => 'team', do => 'leader', id => 'web' });
	like($leader_self, qr/TEAM: leader --json --agent coding-agent/, 'leader without member runs as the Coding agent');
	like($leader_self, qr/--id web/, 'leader passes the team id');
	my $leader_member = act({ action => 'team', do => 'leader', id => 'web', member => 'lead-9' });
	like($leader_member, qr/--agent lead-9/, 'leader with a member targets that member');

	my $create_named = act({ action => 'team', do => 'create', id => 'web', if_missing => 1, leader => 'lead-web' });
	like($create_named, qr/TEAM: create --json --agent \S+/, 'named create runs as the Coding agent');
	like($create_named, qr/--id web/, 'create passes the explicit team id');
	like($create_named, qr/--if-missing/, 'create passes --if-missing');
	like($create_named, qr/--leader lead-web/, 'create passes the leader');

	my $name_set = act({ action => 'team', do => 'name', name => 'Ada' });
	like($name_set, qr/TEAM: name --json --agent coding-agent/, 'name runs as the Coding agent');
	like($name_set, qr/--name Ada/, 'name passes the requested name');
	my $name_list = act({ action => 'team', do => 'name' });
	like($name_list, qr/TEAM: name --json --agent coding-agent/, 'name without a name lists active names');
	unlike($name_list, qr/--name/, 'listing names sends no --name flag');

	my $join = act({ action => 'team', do => 'join', id => 'web' });
	like($join, qr/TEAM: join --json --agent coding-agent/, 'join adds the Coding agent itself');
	like($join, qr/--id web/, 'join passes the team id');
	like(act({ action => 'team', do => 'join', id => 'web', notify => 0 }),
		qr/--no-notify/, 'join can suppress the leader note');

	my $wait_joins = act({ action => 'team', do => 'wait', id => 'web', joins => 3 });
	like($wait_joins, qr/--joins 3/, 'wait passes the wanted join count');
	like($wait_joins, qr/--wait 25/, 'wait --joins defaults to the short 25 s long-poll');

	my $fb_add = act({ action => 'team', do => 'feedback', id => 'web',
		text => 'leases should be longer', kind => 'bug' });
	like($fb_add, qr/TEAM: feedback add --json --from coding-agent/,
		'feedback add runs as the Coding agent');
	like($fb_add, qr/--id web/, 'feedback add passes the team id');
	like($fb_add, qr/--text leases should be longer/, 'feedback add passes the text');
	like($fb_add, qr/--kind bug/, 'feedback add passes the kind');
	my $fb_list = act({ action => 'team', do => 'feedback', op => 'list', id => 'web',
		kind => 'suggestion', limit => 5 });
	like($fb_list, qr/TEAM: feedback list --json/, 'feedback list runs the list op');
	like($fb_list, qr/--kind suggestion/, 'feedback list filters by kind');
	like($fb_list, qr/--limit 5/, 'feedback list passes the limit');
	like(act({ action => 'team', do => 'feedback' }), qr/TEAM: feedback list --json/,
		'feedback defaults to list without text');
	like(act({ action => 'team', do => 'feedback', op => 'fly' }), qr/^refused: feedback op must be/,
		'an unknown feedback op is refused');
	my $fb_status = act({ action => 'team', do => 'feedback', op => 'status',
		feedback_id => '00000001', status => 'addressed', job => '00000042' });
	like($fb_status, qr/TEAM: feedback status --json --from coding-agent/,
		'feedback status runs as the Coding agent');
	like($fb_status, qr/--feedback 00000001/, 'feedback status passes the feedback id');
	like($fb_status, qr/--status addressed/, 'feedback status passes the status');
	like($fb_status, qr/--job 00000042/, 'feedback status passes the job link');
	my $fb_promote = act({ action => 'team', do => 'feedback', op => 'promote',
		feedback_id => '00000002' });
	like($fb_promote, qr/TEAM: feedback promote --json --from coding-agent/,
		'feedback promote runs as the Coding agent');
	like($fb_promote, qr/--feedback 00000002/, 'feedback promote passes the feedback id');
	unlike($fb_promote, qr/--queue/, 'feedback promote omits --queue by default');
	my $fb_promote_q = act({ action => 'team', do => 'feedback', op => 'promote',
		feedback_id => '00000002', queue => 1 });
	like($fb_promote_q, qr/--queue/, 'feedback promote passes --queue when asked');
	like(act({ action => 'team', do => 'feedback', op => 'promote', id => '00000003' }),
		qr/--feedback 00000003/, 'feedback promote falls back to id for feedback_id');
	like(act({ action => 'team', do => 'feedback', op => 'status', id => '00000003', status => 'open' }),
		qr/TEAM: feedback status --json --from coding-agent --feedback 00000003 --status open/,
		'feedback status falls back to id and passes only the status');

	my $cycle = act({ action => 'team', do => 'cycle', id => 'web' });
	like($cycle, qr/TEAM: lead-cycle --json --id web/, 'cycle maps to lead-cycle with the team id');
	unlike($cycle, qr/--from/, 'cycle leaves the leader as the roster leader');
	my $cycle_lim = act({ action => 'team', do => 'cycle', id => 'web', limit => 2 });
	like($cycle_lim, qr/--limit 2/, 'cycle passes the limit');
	my $ploit = act({ action => 'team', do => 'peasant', op => 'loiter' });
	like($ploit, qr/TEAM: peasant loiter --json --agent \S+/, 'peasant loiter runs as the Coding agent');
	my $pconf = act({ action => 'team', do => 'peasant', op => 'context', context => 75, limit => 50 });
	like($pconf, qr/TEAM: peasant context --json --agent \S+/, 'peasant context runs against the agent');
	like($pconf, qr/--context 75/, 'peasant context passes the context percentage');
	like($pconf, qr/--limit 50/, 'peasant context passes the limit');
	my $pawait = act({ action => 'team', do => 'peasant', op => 'await', context => 30 });
	like($pawait, qr/--context 30/, 'peasant await passes the context percentage');
	like(act({ action => 'team', do => 'fly' }), qr/^refused: team do must be/,
		'an unknown team action is refused');
	like(act({ action => 'team', do => 'add', id => '00000007' }), qr/^refused: team add wants a member/,
		'add without a member is refused');
};

# --- locate and help ---------------------------------------------------------
subtest 'locate and help call the repo scripts' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/where.pl",
		'print "LOCATE: ", join(" ", @ARGV), " agent=", ($ENV{JAWNOS_AGENT} // q{}), "\n";');
	write_file("$repo/scripts/agent_help.pl",
		'print "HELP: ", join(" ", @ARGV), "\n";');

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };

	like(act({ action => 'locate', name => 'coding_execute', body => 1 }),
		qr/LOCATE: coding_execute --body/, 'locate passes --body when asked');
	like(act({ action => 'locate', name => 'coding_execute' }),
		qr/agent=coding-agent/, 'locate tags its where.pl child as the Coding agent');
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
	my $semantic_opts;
	local *subs::code_index_query = sub {
		my ($q, $o) = @_;
		$semantic_opts = $o;
		return { ok => 1, model => 'granite-embedding:278m',
			matches => [ { id => 'lib/JawnOS/Domain/Coding.pm#coding_run_enqueue',
				path => 'lib/JawnOS/Domain/Coding.pm', start => 382, end => 421,
				kind => 'sub', name => 'coding_run_enqueue', score => 0.912 } ] };
	};
	my $got = act({ action => 'semantic', query => 'where a run is queued' });
	is($semantic_opts->{'origin'}, 'agent', 'semantic tags the query as the Coding agent');
	is($semantic_opts->{'agent'}, 'coding-agent', 'and names the harness in the ledger');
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
	my $noop = act({ action => 'write', path => 'lib/Good.pm',
		content => "package Good;\n1;\n" });
	like($noop, qr/^no change to lib\/Good\.pm/, 'a write of identical content reports no change');
	is(read_file("$repo/lib/Good.pm"), "package Good;\n1;\n", 'and leaves the file as it was');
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

# --- write and patch preflight checks ----------------------------------------
subtest 'write and patch preflight checks' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib", "$repo/perl/language", "$repo/perl/gb", "$repo/docs");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local *subs::coding_verify_text = sub { '' };

	write_file("$repo/perl/language/en.pl", "\$catalog{'en'} = { 'new_label' => 'New' };\n");
	write_file("$repo/perl/language/fr.pl", "\$catalog{'fr'} = { 'existing' => 'Existant' };\n");

	for my $rel ('perl/gb/app_actions_generated.pl', 'VERSION', 'docs/CHANGELOG.md', '.pio/x') {
		my $got = act({ action => 'write', path => $rel, content => "x\n" });
		like($got, qr/^refused:/, "write refuses $rel");
		ok(!-e "$repo/$rel", "$rel was not created");
	}

	my $secret = act({ action => 'write', path => 'lib/Secret.pm',
		content => "package Secret;\nmy \$k = '" . 'AKIA' . 'ABCDEFGHIJKLMNOP' . "';\n1;\n" });
	like($secret, qr/^refused: content looks like a secret literal \(AWS access key\) at line 2/s,
		'a secret literal write is refused with its line');
	unlike($secret, qr/AKIA/, 'the secret value is not echoed');
	ok(!-e "$repo/lib/Secret.pm", 'the secret file was not written');

	my $lab = act({ action => 'write', path => 'lib/Lab.pm',
		content => "package Lab;\nmy \$x = subs::lang('new_label');\n1;\n" });
	like($lab, qr/^wrote /, 'a file with a new label is written');
	like($lab, qr/^hint: new core label 'new_label' missing from language catalogs: fr/m,
		'the missing label names the short catalog');

	write_file("$repo/perl/language/fr.pl", "\$catalog{'fr'} = { 'new_label' => 'Nouveau' };\n");
	my $lab2 = act({ action => 'write', path => 'lib/Lab2.pm',
		content => "package Lab2;\nmy \$x = subs::lang('new_label');\n1;\n" });
	unlike($lab2, qr/new core label/, 'no label hint when every catalog has the key');

	my $good = act({ action => 'write', path => 'lib/Contact.txt',
		content => "testing\@example.com 5199188319\n" });
	unlike($good, qr/non-fixture/, 'fixture contacts add no hint');
	my $bad = act({ action => 'write', path => 'lib/Contact2.txt',
		content => "person\@realcompany.com 250-555-1212\n" });
	like($bad, qr/hint: non-fixture email address added at line 1/, 'a non-fixture email is hinted');
	like($bad, qr/hint: non-fixture phone number added at line 1/, 'a non-fixture phone is hinted');

	my $jc = act({ action => 'write', path => 'perl/gb/app_actions.jawncode', content => "; test\n" });
	like($jc, qr/^hint: capability change:.*jawncode_emit_registry\.pl/m, 'jawncode hint names the emit command');

	write_file("$repo/lib/Patch.pm", "package Patch;\n1;\n");
	my $psec = act({ action => 'patch', path => 'lib/Patch.pm', old => '1;',
		new => '1; # ' . 'AKIA' . 'ABCDEFGHIJKLMNOP' });
	like($psec, qr/^refused: content looks like a secret literal/s, 'patch refuses a secret literal');
	is(read_file("$repo/lib/Patch.pm"), "package Patch;\n1;\n", 'the patch secret leaves the file unchanged');
};

# --- write and patch scoped --test behavior ----------------------------------
subtest 'write and patch run scoped tests with test:true' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib", "$repo/scripts");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local *subs::coding_verify_text = sub { '' };

	write_file("$repo/scripts/tests_for.pl", "print \"t/fake-write.t\\n\";\n");
	write_file("$repo/scripts/run_tests.pl", <<'PL');
#!/usr/bin/perl
if ($ENV{FAKE_RT_LOG}) {
	open(my $fh, '>>', $ENV{FAKE_RT_LOG}) or die $!;
	print $fh join(' ', @ARGV), "\n";
	close $fh;
}
if (($ENV{FAKE_RT_MODE} // 'pass') eq 'fail') {
	print "1..1\nnot ok 1 - fake failure\n";
	exit 1;
}
print "1..1\nok 1 - fake pass\n";
exit 0;
PL
	my $log = "$tmp/rt.log";
	local $ENV{FAKE_RT_LOG} = $log;
	local $ENV{FAKE_RT_MODE} = 'pass';

	my $w = act({ action => 'write', path => 'lib/Tested.pm',
		content => "package Tested;\n1;\n", test => 1 });
	like($w, qr/^wrote /, 'write with test succeeds');
	like($w, qr/^tests that observe lib\/Tested\.pm: t\/fake-write\.t/m, 'write names the observing tests');
	like($w, qr/^test: PASS \(1 file\(s\)\)/m, 'write reports the scoped test pass');
	like(read_file($log), qr/--jobs 2 t\/fake-write\.t/, 'run_tests got --jobs 2 and the test');

	write_file("$repo/lib/Tested2.pm", "package Tested2;\n1;\n");
	local $ENV{FAKE_RT_MODE} = 'fail';
	my $p = act({ action => 'patch', path => 'lib/Tested2.pm', old => '1;', new => '1; # x', test => 1 });
	like($p, qr/^patched /, 'patch with test succeeds');
	like($p, qr/^test: FAIL/m, 'patch reports the scoped test failure');
	like($p, qr/not ok 1 - fake failure/, 'patch includes the failing line');
	is(read_file("$repo/lib/Tested2.pm"), "package Tested2;\n1; # x\n",
		'a test failure does not roll back the patch');

	write_file("$repo/scripts/tests_for.pl", "exit 0;\n");
	my $none = act({ action => 'write', path => 'lib/NoTest.pm',
		content => "package NoTest;\n1;\n", test => 1 });
	like($none, qr/^test: none claimed \(skipped\)/m, 'no claimed tests are skipped');
};

# --- cat: read mode is a look, write/append with language checks ------------
subtest 'cat reads, writes and appends with language checks' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local *subs::coding_verify_text = sub { '' };

	write_file("$repo/lib/ReadMe.txt", "one\ntwo\nthree\n");
	my $r = act({ action => 'cat', path => 'lib/ReadMe.txt' });
	is($r, "one\ntwo\nthree\n", 'cat default mode reads the whole file');
	my $r2 = act({ action => 'cat', path => 'lib/ReadMe.txt', mode => 'read', offset => 2, limit => 1 });
	like($r2, qr/two/, 'cat read mode honours offset and limit');
	like(act({ action => 'cat', path => '../escape.txt', mode => 'read' }), qr/^refused:/,
		'cat read mode refuses an escaping path');

	my $w = act({ action => 'cat', path => 'lib/Script.py', mode => 'write',
		content => "print('one')\n", lang => 'python' });
	like($w, qr/^wrote /, 'cat mode write writes the file') or diag($w);
	is(read_file("$repo/lib/Script.py"), "#!/usr/bin/env python3\nprint('one')\n",
		'cat lang python adds the shebang to a new file');
	my $a = act({ action => 'cat', path => 'lib/Script.py', mode => 'append',
		content => "print('two')\n" });
	like($a, qr/^appended /, 'cat mode append appends the content') or diag($a);
	is(read_file("$repo/lib/Script.py"),
		"#!/usr/bin/env python3\nprint('one')\nprint('two')\n",
		'append keeps the shebang and infers python from the .py path');
	my $bad = act({ action => 'cat', path => 'lib/Script.py', mode => 'append',
		content => "def broken(:\n", lang => 'python' });
	like($bad, qr/^refused:.*breaks it/s, 'a broken python append is refused');
	is(read_file("$repo/lib/Script.py"),
		"#!/usr/bin/env python3\nprint('one')\nprint('two')\n",
		'the refused append restores the file');
	my $badmode = act({ action => 'cat', path => 'lib/ReadMe.txt', mode => 'replace', content => 'x' });
	like($badmode, qr/^refused: cat mode/, 'an unknown cat mode is refused');
	my $nocontent = act({ action => 'cat', path => 'lib/ReadMe.txt', mode => 'append' });
	like($nocontent, qr/^refused: cat mode append needs "content"/, 'cat append without content is refused');
	my $bash = act({ action => 'cat', path => 'lib/Thing.bash', mode => 'write',
		content => "echo hi\n", lang => 'bash' });
	like($bash, qr/^wrote /, 'cat mode write with lang bash works') or diag($bash);
	is(read_file("$repo/lib/Thing.bash"), "#!/usr/bin/env bash\necho hi\n",
		'cat lang bash adds the bash shebang');
	my $shbad = act({ action => 'cat', path => 'lib/Broken.sh', mode => 'write',
		content => "if then\n", lang => 'sh' });
	like($shbad, qr/^refused:.*breaks it/s, 'a broken sh script is refused');
	ok(!-e "$repo/lib/Broken.sh", 'the new broken shell script is removed');
	my $perlbad = act({ action => 'cat', path => 'lib/BrokenPl.pl', mode => 'write',
		content => "sub {\n", lang => 'perl' });
	like($perlbad, qr/^refused:.*breaks it/s, 'a broken perl script is refused');
	my $badlang = act({ action => 'cat', path => 'lib/X.txt', mode => 'write', content => 'x', lang => 'ruby' });
	like($badlang, qr/^refused: cat lang must be /, 'an unknown cat lang is refused');
	my $primary = act({ action => 'cat', path => '../x.txt', mode => 'write', content => 'x' });
	like($primary, qr/^refused:/, 'cat write mode refuses an escaping path');
};

# --- write and patch stale-hash guard ----------------------------------------
subtest 'write and patch honour expect_sha256' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/lib");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local *subs::coding_verify_text = sub { '' };

	my $original = "package Hash;\n1;\n";
	write_file("$repo/lib/Hash.pm", $original);
	my $before = sha256_hex($original);

	my $stale = act({ action => 'write', path => 'lib/Hash.pm',
		content => "package Hash;\n2;\n", expect_sha256 => ('0' x 64) });
	like($stale, qr/^refused: stale write: lib\/Hash\.pm current sha256 [0-9a-f]{64} != expected 0{64}/,
		'a stale write is refused');
	is(read_file("$repo/lib/Hash.pm"), $original, 'the stale write leaves the file unchanged');

	my $ok = act({ action => 'write', path => 'lib/Hash.pm',
		content => "package Hash;\n2;\n", expect_sha256 => uc $before });
	like($ok, qr/^wrote /, 'a matching hash write succeeds (case-insensitive)');
	my $after = sha256_hex("package Hash;\n2;\n");
	my ($shown) = $ok =~ /^sha256: ([0-9a-f]{64})$/m;
	is($shown, $after, 'the guarded write prints the new sha256');

	my $new = act({ action => 'write', path => 'lib/NewHash.pm',
		content => "package NewHash;\n1;\n", expect_sha256 => ('0' x 64) });
	like($new, qr/^refused: expect_sha256 needs an existing file: lib\/NewHash\.pm/,
		'a new file cannot satisfy expect_sha256');
	ok(!-e "$repo/lib/NewHash.pm", 'the new file was not created');

	my $pstale = act({ action => 'patch', path => 'lib/Hash.pm',
		old => '2;', new => '3;', expect_sha256 => ('0' x 64) });
	like($pstale, qr/^refused: stale write: lib\/Hash\.pm/, 'a stale patch is refused');
	is(read_file("$repo/lib/Hash.pm"), "package Hash;\n2;\n", 'the stale patch leaves the file unchanged');

	my $pok = act({ action => 'patch', path => 'lib/Hash.pm',
		old => '2;', new => '3;', expect_sha256 => $after });
	like($pok, qr/^patched /, 'a matching hash patch succeeds');
	like($pok, qr/^sha256: [0-9a-f]{64}$/m, 'the guarded patch prints the new sha256');

	write_file("$repo/lib/OtherHash.pm", "package OtherHash;\n1;\n");
	my $multi = act({ action => 'patch', patches => [
		{ path => 'lib/Hash.pm', old => '3;', new => '4;', expect_sha256 => sha256_hex("package Hash;\n3;\n") },
		{ path => 'lib/OtherHash.pm', old => '1;', new => '2;', expect_sha256 => sha256_hex("package OtherHash;\n1;\n") },
	] });
	like($multi, qr/^patched /, 'per-hunk hashes allow a multi-file patch');
	like($multi, qr/^sha256 lib\/Hash\.pm: [0-9a-f]{64}$/m, 'multi-file prints per-file sha256');
	like($multi, qr/^sha256 lib\/OtherHash\.pm: [0-9a-f]{64}$/m, 'for every guarded file');
};

# --- a spent wall-clock deadline stops tools, but a final answer passes ------
{
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };
	my $refused = Manager::coding_execute(undef,
		{ action => 'read', path => 'lib/JawnOS/Domain/Coding.pm' }, {},
		{ access => 'sandbox', wall_deadline => time() - 5 });
	like($refused, qr/^refused: the run wall-clock budget is spent/,
		'a spent wall-clock deadline refuses a tool before it runs');
	my $said = Manager::coding_execute(undef, { action => 'done', text => 'bye' }, {},
		{ wall_deadline => time() - 5 });
	is($said, 'bye', 'a final say/done still passes after the deadline');
}
{
	local $Manager::coding_tool_wall_deadline = time() - 5;
	my ($out) = $Manager::coding_tool_run->([ '/bin/sh', '-c', 'echo ran' ], 30);
	like($out, qr/^refused: the run wall-clock budget is spent/,
		'the shared tool runner refuses a spent wall-clock deadline');
}
{
	local $Manager::coding_tool_wall_deadline = time() + 1;
	my ($out, $ok, $timed_out) = $Manager::coding_tool_run->(
		[ $^X, '-e', 'select(undef, undef, undef, 4); print "late"' ], 30);
	ok($timed_out, 'a tool timeout is clipped to the wall-clock deadline');
}

# --- a test run and a landing are exempt from a spent wall clock ------------
{
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts", "$repo/t");
	write_file("$repo/t/stub.t", "use Test::More; ok(1); done_testing;\n");
	write_file("$repo/scripts/run_tests.pl", 'print "RAN ", join(" ", @ARGV), "\n";');
	write_file("$repo/scripts/land_enqueue.pl", 'print "LANDED ", join(" ", @ARGV), "\n"; exit 0;');
	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	my $deadline = { wall_deadline => time() - 5 };
	my $test_out = Manager::coding_execute(undef, { action => 'test', files => ['t/stub.t'] }, {}, $deadline);
	like($test_out, qr/^RAN /, 'test is exempt from a spent wall-clock deadline');
	unlike($test_out, qr/^refused:/, 'and is not refused');
	my $land_out = Manager::coding_execute(undef, { action => 'land', message => 'x' }, {}, $deadline);
	like($land_out, qr/^LANDED /, 'land is exempt from a spent wall-clock deadline');
	unlike($land_out, qr/^refused:/, 'and is not refused');
	local $Manager::coding_tool_wall_deadline = time() - 5;
	local $Manager::coding_tool_wall_exempt = 1;
	my ($out) = $Manager::coding_tool_run->([ '/bin/sh', '-c', 'echo exempt-ran' ], 30);
	like($out, qr/exempt-ran/, 'the shared runner skips the wall refusal for an exempt tool');
}

subtest 'run carries a finite timeout clipped to the wall clock' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/repo";
	make_path("$repo/scripts");
	write_file("$repo/scripts/slow.pl", 'select(undef, undef, undef, 4); print "late";');
	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	local *Manager::coding_repo = sub { $repo };
	local $Manager::coding_run_tool_seconds = 1;
	my $out = act({ action => 'run', command => 'perl scripts/slow.pl' });
	like($out, qr/timed out after 1s/, 'a run command that outlives its timeout is killed and says so');
	unlike($out, qr/\blate\b/, 'and the slow script did not run to completion');
	local $Manager::coding_run_tool_seconds = 30;
	my $clipped = Manager::coding_execute(undef, { action => 'run', command => 'perl scripts/slow.pl' }, {},
		{ access => 'sandbox', wall_deadline => time() + 1 });
	like($clipped, qr/timed out after \d+s/, 'the run wall clock clips a longer run timeout');
};

# --- the prompt names the definition of done --------------------------------
# The finish - tests, the help topic, jawncode, the roadmap - used to arrive in
# a second run; the prompt now states it so one task completes it on its own.
my $prompt = help_source();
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
like($prompt, qr/job board/, 'the prompt tells the agent to record discovered work on the job board');
like($prompt, qr/send the job verb alone/, 'and to send the job verb alone');
like($prompt, qr/Claim before you edit/, 'the prompt tells the agent to claim before its first edit');
like($prompt, qr/send the claim verb alone/, 'and to send the claim verb alone');

done_testing();
