# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Misc.pm perl/gb/03_engines_and_tools.pl perl/help.pl public/js/manager/coding/02_panels.js
# suite: exclusive
# covers:    the Coding agent's live answer (the on_delta sink) and the `agent`
#           action: a bounded child loop with read/write scope, its own small
#           toolset, a record the parent step carries, and the live child
#           stream the parent folds into the run's current children.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
require JawnOS::Domain::Name;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);
use Test::More;

my $root = "$FindBin::Bin/..";

require JawnOS::Domain::Coding;
require JawnOS::Domain::Misc;
# Ai2 sizes the model window from the role's context and answers the model call;
# Device2 resolves which provider a model id points at. Both are lazy modules:
# load them before the stubs below, or a load inside the run would replace the
# stub with the real call. The same holds for AgentStore, whose window save the
# run calls.
require JawnOS::Domain::Ai2;
require JawnOS::Domain::Device2;
require JawnOS::Domain::AgentStore;

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return defined $body ? $body : '';
}

sub put {
	my ($path, $text) = @_;
	open(my $fh, '>', $path) or die "open $path: $!";
	print $fh $text;
	close $fh;
}

# --- the pure child rules ----------------------------------------------------
{
	# the guard resolves symlinks, so it needs a repository to resolve against
	no warnings 'redefine';
	local *subs::coding_repo = sub { $root };
ok(&subs::coding_child_write_ok('lib/JawnOS/Domain/Coding.pm', ['lib/JawnOS/Domain']),
	'a write under an allowed directory is allowed');
ok(&subs::coding_child_write_ok('lib/JawnOS/Domain/Coding.pm', ['lib/JawnOS/Domain/Coding.pm']),
	'an exact allowed file is allowed');
ok(!&subs::coding_child_write_ok('lib/JawnOS/Manager/Part29.pm', ['lib/JawnOS/Domain']),
	'a sibling path is refused');
ok(!&subs::coding_child_write_ok('.git/config', ['.']),
	'the git store is refused even under a root scope');
ok(!&subs::coding_child_write_ok('VERSION', ['.']),
	'VERSION is refused even under a root scope');
ok(!&subs::coding_child_write_ok('database/jawnos.db', ['database']),
	'the database is refused even when its directory is allowed');
ok(!&subs::coding_child_write_ok('releases/jawn.apk', ['releases']),
	'staged releases are refused');
ok(!&subs::coding_child_write_ok('desktop/mkosi/x.conf', ['desktop']),
	'the image build is refused');
ok(!&subs::coding_child_write_ok('.secrets/ssh.txt', ['.']),
	'the key store is refused even under a root scope');
ok(!&subs::coding_child_write_ok('config.json', ['.']),
	'the machine config is refused even under a root scope');
ok(!&subs::coding_child_write_ok('.shots/ticket.txt', ['.']),
	'the live ticket is refused even under a root scope');
ok(&subs::coding_child_write_ok('.shots/notes.md', ['.']),
	'the rest of the scratch folder may be written');
ok(!&subs::coding_child_write_ok("lib/a\x00b", ['.']),
	'a control character is refused');
is(&subs::coding_child_norm_path('./'), '.', 'a scope written ./ means the repo root');
is(&subs::coding_child_norm_path('/'), '.', 'and so does a bare slash');
is(&subs::coding_child_norm_path(''), '', 'an empty scope stays empty, not everything');

ok(&subs::coding_child_allowed('list'), 'a child may list');
ok(&subs::coding_child_allowed('read'), 'a child may read');
ok(&subs::coding_child_allowed('run'), 'a child may run a checked command');
ok(&subs::coding_child_allowed('grep'), 'a child may grep; the prompt asks the locator first');
ok(&subs::coding_child_allowed('locate'), 'a child may locate');
ok(&subs::coding_child_allowed('semantic'), 'a child may ask the semantic index');
ok(&subs::coding_child_allowed('git'), 'a child may read git history');
ok(&subs::coding_child_allowed('tests_for'), 'a child may find the tests that claim a path');
ok(&subs::coding_child_allowed('test'), 'a child may run the scoped tests');
ok(&subs::coding_child_allowed('help'), 'a child may read the generated app brief');
ok(!&subs::coding_child_allowed('sql'), 'sql stays the parent\'s (access-gated)');
ok(!&subs::coding_child_allowed('terminal'), 'terminal stays the parent\'s');
ok(!&subs::coding_child_allowed('web_fetch'), 'web_fetch stays the parent\'s');
ok(!&subs::coding_child_allowed('write'), 'write needs the scope check, not the bare vocabulary');
ok(!&subs::coding_child_allowed('bump'), 'a child may not bump');
ok(!&subs::coding_child_allowed('commit'), 'a child may not commit');
ok(!&subs::coding_child_allowed('push'), 'a child may not push');
ok(!&subs::coding_child_allowed('restart'), 'a child may not restart');
ok(&subs::coding_child_allowed('agent'), 'a child may start a nested subagent (bounded by depth and tree budget)');

# --- batched read-only actions ------------------------------------------------
{
	my ($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'read', path => 'a.pl' }, { action => 'locate', name => 'x' } ] }, 0);
	ok($list && !$err, 'a parent batch of reads validates');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'read', path => 'a.pl' }, { action => 'patch', path => 'a.pl' } ] }, 0);
	ok($list && !$err, 'a parent batch may carry a patch with its reads (writes roll back on refusal)');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'patch', path => 'a.pl', old => 'x', new => 'y' }, { action => 'commit', message => 'm' } ] }, 0);
	ok(!defined $list && $err =~ /cannot batch/, 'a batch carrying commit is still refused whole');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'run', command => 'perl -c x.pl' } ] }, 0);
	ok($list && !$err, 'run may batch in a primary run (each item still whitelist-checked)');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'run', command => 'perl -c x.pl' } ] }, 1);
	ok(!defined $list && $err =~ /subagent batch/, 'but run still never batches in a subagent');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ map { { action => 'read', path => "f$_.pl" } } 1 .. 7 ] }, 0);
	ok(!defined $list && $err =~ /at most/, 'a batch past the cap is refused');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { actions => [ { action => 'read', path => 'a.pl' } ] } ] }, 0);
	ok(!defined $list && $err =~ /nests/, 'a nested batch is refused');

	($list, $err) = &subs::coding_batch_validate({ action => 'read', path => 'a.pl' }, 0);
	ok(!defined $list && !defined $err, 'a single action is not a batch');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'read', path => 'a.pl' }, { action => 'grep', pattern => 'x' } ] }, 1);
	ok($list && !$err, 'a child batch may carry a grep with its reads');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'read', path => 'a.pl' }, { action => 'sql', query => 'select 1' } ] }, 1);
	ok(!defined $list && defined $err, 'a child batch is refused an access-gated verb it may not use alone');

	($list, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'list', path => 'lib' }, { action => 'read', path => 'a.pl' } ] }, 1);
	ok($list && !$err, 'a child batch of list and read validates');

	my $combined = &subs::coding_batch_combine([
		{ action => { action => 'read', path => 'a.pl' }, obs => "one\n" },
		{ action => { action => 'grep', pattern => 'needle' }, obs => 'two' },
	]);
	like($combined, qr/^\[1\/2\] read a\.pl\none\n/, 'the first batch answer is labelled with its ask');
	like($combined, qr/\[2\/2\] grep needle\ntwo/, 'the second batch answer is labelled with its ask');

	my $big = &subs::coding_batch_combine([
		{ action => { action => 'read', path => 'big.js', symbol => 'bigFn' }, obs => ('x' x 3000) . 'TAILMARKER' },
	]);
	like($big, qr/TAILMARKER/, 'a whole-function batch item passes untrimmed (6000-char item cap)');
	ok(index($big, 'batch item trimmed') < 0, 'and no trim marker rides along');

	my $huge = &subs::coding_batch_combine([
		map { { action => { action => 'read', path => "f$_.js" }, obs => 'y' x 6000 } } 1 .. 3,
	]);
	like($huge, qr/\[batch trimmed\]/, 'the whole batch observation stays capped');

	like(&subs::coding_batch_bounce({ action => 'read', path => 'a.pl' }, 0, 0, 0),
		qr/refused: that read can batch/, 'a parent single read bounces once');
	is(&subs::coding_batch_bounce({ action => 'read', path => 'a.pl' }, 0, 1, 0), '',
		'no second bounce in one run');
	is(&subs::coding_batch_bounce({ action => 'read', path => 'a.pl' }, 0, 0, 1), '',
		'no bounce once a real batch has run');
	is(&subs::coding_batch_bounce({ action => 'patch', path => 'a.pl' }, 0, 0, 0), '',
		'a write verb never bounces');
	is(&subs::coding_batch_bounce({ actions => [ { action => 'read', path => 'a.pl' } ] }, 0, 0, 0), '',
		'a batch itself never bounces');
	like(&subs::coding_batch_bounce({ action => 'list', path => 'lib' }, 1, 0, 0),
		qr/can batch/, 'a child single list bounces');
	is(&subs::coding_batch_bounce({ action => 'grep', pattern => 'x' }, 1, 0, 0), '',
		'a child grep does not bounce: it cannot batch alone');

	my %state;
	like(&subs::coding_locate_bounce({ action => 'grep', pattern => 'x', path => 'lib' }, \%state, {}),
		qr/before grepping for where something lives/, 'a first single grep bounces to locate/semantic');
	is(&subs::coding_locate_bounce({ action => 'grep', pattern => 'x' }, { once => 1 }, {}), '',
		'no second locate bounce in one run');
	is(&subs::coding_locate_bounce({ action => 'grep', pattern => 'x' }, { seen => 1 }, {}), '',
		'no locate bounce once locate/semantic has run');
	is(&subs::coding_locate_bounce({ action => 'read', path => 'a.pl' }, {}, {}), '',
		'a first read does not bounce');
	is(&subs::coding_locate_bounce({ actions => [ { action => 'grep', pattern => 'x' } ] }, {}, {}), '',
		'a batched grep does not bounce');

	{
		no warnings 'redefine';
		my ($tool_on, $block_on) = (0, 0);
		local *subs::code_index_enabled = sub { $tool_on };
		local *subs::code_index_prompt_enabled = sub { $block_on };
		is(&subs::coding_semantic_mode(), 'off', 'no semantic settings is the off mode');
		$tool_on = 1;
		is(&subs::coding_semantic_mode(), 'tool', 'the tool alone is the tool mode');
		$block_on = 1;
		is(&subs::coding_semantic_mode(), 'both', 'tool and block is the both mode');
		$tool_on = 0;
		is(&subs::coding_semantic_mode(), 'block', 'the block alone is the block mode');
	}

	is_deeply(&subs::coding_tool_counts([
		{ action => { action => 'grep', pattern => 'x' } },
		{ action => { action => 'read', path => 'a.pl', symbol => 'foo' } },
		{ action => { action => 'read', path => 'a.pl', offset => 3 } },
		{ action => { action => 'semantic', query => 'q' } },
		{ action => { action => 'done', text => 'd' } },
	]), { grep => 1, read => 2, symread => 1, semantic => 1, done => 1 },
		'tool counts tally verbs and symbol reads');
	like(module_source('lib/JawnOS/Domain/Coding.pm'), qr/semantic_mode => \(eval \{ &coding_semantic_mode\(\) \}/,
		'the run state snapshots its semantic mode at start');
	like(source('public/js/manager/coding.js'), qr/semantic block/,
		'the panel summary names the semantic mode');

	is(&subs::coding_run_calls('not-a-run'), 0, 'no banked calls for an id that is not a run');
	is(&subs::coding_run_calls(undef), 0, 'no banked calls without a run id');
	like(module_source('lib/JawnOS/Domain/Coding.pm'), qr/coding_calls/, 'the view and the push frame carry the banked call count');
	like(source('public/js/manager/coding.js'), qr/Batching: \{0\} model calls/, 'the panel summary carries the batching line');
}

ok(&subs::coding_child_run_ok('perl -c perl/Manager.pl'), 'a compile check is allowed');
ok(&subs::coding_child_run_ok('perl scripts/tests_for.pl --files lib/x.pm'), 'a test helper is allowed');
ok(!&subs::coding_child_run_ok('perl scripts/restart.pl --reason x'), 'a restart is refused');
ok(!&subs::coding_child_run_ok('perl scripts/manager_killer.pl'), 'the killer is refused');
ok(!&subs::coding_child_run_ok('git commit -m x'), 'a commit is refused');
ok(!&subs::coding_child_run_ok('git push'), 'a push is refused');

is(&subs::coding_unwrap_final(q({"action":"done","text":"the answer"})), 'the answer',
	'a final that is an action object is unwrapped');
is(&subs::coding_unwrap_final(q({"action":"done","text":"{\"action\":\"done\",\"text\":\"nested\"}"})), 'nested',
	'a nested action is unwrapped twice');
is(&subs::coding_unwrap_final('  plain prose  '), 'plain prose', 'prose is trimmed, not changed');
is(&subs::coding_unwrap_final(undef), '', 'an empty final stays empty');

ok(&subs::coding_child_limit_ok(0, 9, 10), 'the parent may start a child before the cap');
ok(!&subs::coding_child_limit_ok(0, 10, 10), 'a child at the cap is refused');
ok(!&subs::coding_child_limit_ok(0, 2, 2), 'a child at a lower cap is refused');
ok(!&subs::coding_child_limit_ok(0, 0, 0), 'a max of 0 refuses every child');
ok(&subs::coding_child_limit_ok(1, 0, 10), 'a child at depth 1 may still start one nested child');
ok(&subs::coding_child_limit_ok(2, 0, 10), 'and a depth-2 child may start the last level');
ok(!&subs::coding_child_limit_ok(3, 0, 10), 'a child at depth 3 is at the cap and may not start one');
}

# A symlink is not the folder it is named after.
{
	my $root = tempdir(CLEANUP => 1);
	my $outside = tempdir(CLEANUP => 1);
	mkdir "$root/lib" or die 'mkdir lib';
	symlink($outside, "$root/lib/out") or die 'symlink out';
	symlink("$root/lib", "$root/alias") or die 'symlink alias';
	no warnings 'redefine';
	local *subs::coding_repo = sub { $root };
	ok(!&subs::coding_child_write_ok('lib/out/evil.txt', ['lib']),
		'a symlink out of the repo is not a write under an allowed folder');
	ok(&subs::coding_child_write_ok('lib/fine.txt', ['lib']),
		'a real path under the allowed folder is still allowed');
	ok(!defined &subs::coding_path('lib/out/evil.txt'),
		'the repo guard refuses a path a symlink takes outside');
	ok(defined &subs::coding_path('lib/fine.txt'),
		'and still allows a real path inside');
	like(&subs::coding_child_batch_clash([
		{ task => 'a', scope => 'write', paths => ['lib'] },
		{ task => 'b', scope => 'write', paths => ['alias'] },
	]), qr/may both write/, 'two names for one folder clash');
	# the path handed to the writer is the one that was checked, not the alias
	my $handed = &subs::coding_path('alias/fine.txt');
	is($handed, &subs::coding_real_path("$root/lib/fine.txt"),
		'the path handed back is the resolved one, so a swap cannot redirect the write');
}

# An absolute path is a real path: inside the repo it becomes its repo-relative
# name, and outside the repo it is refused instead of being flattened into a
# folder under the repo. A missing multi-level suffix keeps its order.
{
	my $dir = tempdir(CLEANUP => 1);
	my $repo = "$dir/repo";
	mkdir $repo or die 'mkdir repo';
	mkdir "$repo/lib" or die 'mkdir lib';
	my $repo_real = abs_path($repo);
	put("$repo/lib/fine.txt", "x\n");
	my $fine_real = abs_path("$repo/lib/fine.txt");
	no warnings 'redefine';
	local *subs::coding_repo = sub { $repo };
	is(&subs::coding_real_path("$repo/out/deep/file.pm"), "$repo_real/out/deep/file.pm",
		'a missing multi-level suffix keeps its order');
	is(&subs::coding_path("$repo/lib/fine.txt"), $fine_real,
		'an absolute path inside the repo resolves to that file');
	is(&subs::coding_path("$repo/lib/new/deep/file.pm"), "$repo_real/lib/new/deep/file.pm",
		'an absolute path for a new nested file resolves inside the repo');
	is(&subs::coding_path($repo), $repo_real, 'the repo root absolute path resolves to the root');
	ok(!defined &subs::coding_path('/lib/fine.txt'),
		'a leading slash is an absolute path, not a repo-relative one');
	ok(!defined &subs::coding_path('/tmp/not-the-repo/file.pm'),
		'an absolute path outside the repo is refused');
	ok(!defined &subs::coding_path("$repo/../outside/file.pm"),
		'an absolute path with .. is refused');
	symlink("$repo/lib", "$repo/alias") or die 'symlink alias';
	is(&subs::coding_path("$repo/alias/fine.txt"), $fine_real,
		'an absolute path through an in-repo symlink resolves to the real file');
	mkdir "$repo/.git" or die 'mkdir .git';
	ok(!defined &subs::coding_path("$repo/.git/config"),
		'an absolute protected path is still refused');
}

# The write itself: whole, and never through a symlink.
{
	my $dir = tempdir(CLEANUP => 1);
	my $outside = tempdir(CLEANUP => 1);
	is(&subs::coding_write_file("$dir/a.txt", "one\ntwo\n"), '', 'a plain write succeeds');
	is(read_file("$dir/a.txt"), "one\ntwo\n", 'and the content lands whole');
	my @temps = glob("$dir/a.txt.jawn-tmp-*");
	is(scalar @temps, 0, 'no temp file is left behind');
	is(&subs::coding_write_file("$dir/new/deep/b.txt", "x\n"), '', 'a missing folder is made');
	ok(-f "$dir/new/deep/b.txt", 'and the file is written');
	put("$outside/target.txt", "outside\n");
	symlink("$outside/target.txt", "$dir/link.txt") or die 'symlink target';
	like(&subs::coding_write_file("$dir/link.txt", "evil\n"), qr/symlink/,
		'a symlink is refused, not followed');
	is(read_file("$outside/target.txt"), "outside\n", 'and the file outside is untouched');
	# rewriting an executable must not hand it the plain file mode
	put("$dir/run.sh", "#!/bin/sh\n");
	chmod 0755, "$dir/run.sh";
	is(&subs::coding_write_file("$dir/run.sh", "#!/bin/sh\necho hi\n"), '', 'an existing file is rewritten');
	is((stat("$dir/run.sh"))[2] & 07777, 0755, 'and keeps its permissions');
}

# --- the configured subagent cap --------------------------------------------
{
	my $value;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { $value };
	$value = undef;
	is(&subs::coding_child_max_setting(), 30, 'a missing setting falls back to thirty');
	$value = '30';
	is(&subs::coding_child_max_setting(), 30, 'a setting of thirty is thirty');
	$value = '0';
	is(&subs::coding_child_max_setting(), 0, 'a setting of zero turns subagents off');
	$value = '99';
	is(&subs::coding_child_max_setting(), 30, 'anything above thirty is capped at thirty');
	$value = 'x';
	is(&subs::coding_child_max_setting(), 30, 'a non-numeric setting falls back to thirty');
}

# --- the configured child turn budget ---------------------------------------
{
	my $value;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { $value };
	$value = undef;
	is(&subs::coding_child_turns_setting(), 60, 'a missing turn setting falls back to sixty, the run\'s own default');
	$value = '60';
	is(&subs::coding_child_turns_setting(), 60, 'a setting of sixty is sixty');
	$value = '300';
	is(&subs::coding_child_turns_setting(), 300, 'a setting of three hundred is three hundred');
	$value = '999';
	is(&subs::coding_child_turns_setting(), 300, 'anything above three hundred is capped at three hundred');
	$value = '0';
	is(&subs::coding_child_turns_setting(), 1, 'zero turns still gives the child one turn');
	$value = 'x';
	is(&subs::coding_child_turns_setting(), 60, 'a non-numeric setting falls back to sixty');
}

# --- the run loop, with the model and the tools stubbed ----------------------
{
	package FakeJob;
	sub new { bless { id => 999, done => 0, error => '', result => undef }, shift }
	sub id { $_[0]->{'id'} }
	sub finish { $_[0]->{'done'} = 1; $_[0]->{'result'} = $_[1]; 1 }
	sub fail { $_[0]->{'done'} = 1; $_[0]->{'error'} = $_[1]; 1 }
}

sub run_fake_job {
	my ($responder, $execute, $subagent_max) = @_;
	$subagent_max = '2' unless defined $subagent_max;
	my %state;
	my @snapshots;
	my @executed;
	my @saved_turns;
	my $calls = 0;
	my $saw_sink = 0;
	my $clock = 1000;
	my $job = FakeJob->new;
	{
		no warnings 'redefine';
		# The job sets its repo from this helper; a real worktree would touch git.
		local $subs::coding_conversation_repo = sub { $root };
		local *subs::rightNow = sub { $clock += 1000 };
		local *subs::setting_grabber = sub {
			my ($arg) = @_;
			return $subagent_max if ref $arg eq 'HASH' && ($arg->{'setting'} // '') eq 'coding_subagents';
			my $s = ref $arg eq 'HASH' ? ($arg->{'setting'} // '') : '';
			return undef if $s =~ /_character$/;
			return 'fake-model';
		};
		local *subs::setting_setter = sub { 1 };
		local *subs::home = sub { my $p = shift; $p = '' unless defined $p; $p =~ s{^~}{$root}; return $p };
		local *subs::agent_host_for = sub { q(local) };
		# Keep the shared claim board out of the test run: a real /home checkout
		# may hold messages for another thread.
		local *subs::claim_message_common_dir = sub { '/nonexistent-claim-common' };
		local *subs::ai_role_thinking_effective = sub { '' };
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($model, $fallback, $messages, $thinking, $role, $opt) = @_;
			# Keep-warm pings are not turns: answer silently without advancing the
			# scripted conversation.
			return ([ { type => 'text', text => '.' } ], undef)
				if ref $opt eq 'HASH' && $opt->{'ping'};
			$calls++;
			if (ref $opt eq 'HASH' && ref $opt->{'on_delta'} eq 'CODE') {
				$saw_sink = 1;
				$opt->{'on_delta'}->('reasoning', 'considering ');
				$opt->{'on_delta'}->('text', 'the answer');
			}
			my ($text, $err) = $responder->($calls);
			return (undef, $err) if $err;
			return ([ { type => 'reasoning', text => "why $calls" },
			          { type => 'text', text => $text } ], undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $type) = @_;
			$type = 'text' unless defined $type && length $type;
			return join '', map { $_->{'text'} } grep { ($_->{'type'} // '') eq $type } @{ $parts || [] };
		};
		local *subs::coding_run_state_save = sub {
			my ($id, $st) = @_;
			$state{$id} = $st;
			push @snapshots, {
				%$st,
				current => (ref $st->{'current'} eq 'HASH' ? { %{$st->{'current'}} } : $st->{'current'}),
			};
			1;
		};
		local *subs::coding_run_state_load = sub { $state{ $_[0] } || {} };
		local *subs::coding_run_push = sub { 1 };
		local *subs::coding_review_setting = sub { 0 };
		local *subs::jawn_version = sub { '9.9.9' };
		local *Manager::coding_conversation_load = sub { [] };
		local *Manager::coding_conversation_save = sub {
			my ($conv, $rows) = @_;
			@saved_turns = map { { %$_ } } @{ $rows || [] };
			return 1;
		};
		# The pass window is a per-conversation file; a subagent test does not
		# exercise the carry, so keep it out of the tree.
		local *subs::agent_store_window_load = sub { undef };
		local *subs::agent_store_window_save = sub { 1 };
		local *Manager::coding_system_prompt = sub { 'system' };
		local *Manager::coding_execute = sub {
			my ($c, $action) = @_;
			push @executed, $action->{'action'} // '';
			return $execute ? $execute->(@_) : 'ok';
		};
		local *Manager::agent_registry_note = sub { { title => 'A title' } };
		&subs::coding_run_job($job, { task => 'do it', conversation => 'selftest' });
	}
	return ( $state{999} || {}, $job, $calls, \@executed, \@snapshots, $saw_sink, \@saved_turns );
}

# A parent hands one read to a child, the child finishes, and the parent ships.
{
	my ($state, $job, $calls, $executed, $snapshots, $saw_sink, $saved_turns) = run_fake_job(sub {
		my $n = shift;
		return ('{"action":"agent","task":"find the cursor","scope":"read","paths":[]}', undef) if $n == 1;
		# The child's first single read bounces into a batch; resent alone, it runs.
		return ('{"action":"read","path":"lib/JawnOS/Domain/Coding.pm"}', undef) if $n == 2 || $n == 3;
		return ('{"action":"done","text":"the cursor is in sync_cursors"}', undef) if $n == 4;
		return ('{"action":"done","text":"parent finished"}', undef);
	});
	is($calls, 5, 'the parent and the child each take their turns');
	ok($saw_sink, 'the parent passes an on_delta sink to the model');
	is($state->{'state'}, 'finished', 'the parent run finishes');
	is($state->{'final'}, 'parent finished', 'the parent keeps its own last word');
	is($state->{'children'}, 1, 'one child is counted on the run');
	is(scalar @{ $state->{'steps'} || [] }, 2, 'the agent step and the parent done step are recorded');
	is($state->{'steps'}[0]{'action'}{'action'}, 'agent', 'the first parent step is the agent action');
	like($state->{'steps'}[0]{'observation'}, qr/^subagent:/, 'the observation names the subagent');
	my $child = $state->{'steps'}[0]{'subagent'};
	ok(ref $child eq 'HASH', 'the parent step carries the child record');
	is($child->{'task'}, 'find the cursor', 'the child record keeps its task');
	is($child->{'scope'}, 'read', 'the scope defaults to read');
	is(scalar @{ $child->{'steps'} || [] }, 2, 'the child records the bounce and the read it did');
	is($child->{'steps'}[0]{'action'}{'action'}, 'read', 'the bounced step is the read');
	like($child->{'steps'}[0]{'observation'}, qr/^refused: that read can batch/, 'the first single read bounces into a batch');
	is($child->{'steps'}[1]{'action'}{'action'}, 'read', 'the resent read is the step that ran');
	is($child->{'final'}, 'the cursor is in sync_cursors', 'the child final reaches the record');
	is($child->{'model'}, 'fake-model', 'the child record names the model it ran on');
	is($child->{'name'}, 'find the cursor', 'and its thread name');
	ok(($child->{'started'} // 0) > 0, 'and when it started');
	ok(defined $child->{'ms'}, 'and how long it took');
	is($saved_turns->[0]{'run_id'}, 999, 'the ask turn carries the run id');
	is($saved_turns->[1]{'run_id'}, 999, 'and so does the answer turn');
	is_deeply($executed, [ 'read', 'done' ], 'the parent never sends agent to the toolset');
	ok($job->{'done'} && !$job->{'error'}, 'the Minion job is finished');

	my ($live) = grep { ref $_->{'current'} eq 'HASH' && length($_->{'current'}{'live_text'} // '') } @$snapshots;
	ok($live, 'a live snapshot reaches the panel while the model writes');
	is($live->{'current'}{'live_text'}, 'the answer', 'the live text is what the sink saw');
	is($live->{'current'}{'live_reasoning'}, 'considering ', 'the live reasoning is kept beside it');
	is($live->{'current'}{'state'}, 'thinking', 'the live line is a thinking state');
}

# A parent batch of reads lands as labelled steps, so the record shows the
# batch rode in one reply instead of reading as two single steps.
{
	my ($state, $job, $calls, $executed) = run_fake_job(sub {
		my $n = shift;
		return ('{"actions":[{"action":"read","path":"a.pl"},{"action":"grep","pattern":"needle","path":"lib"}]}', undef) if $n == 1;
		return ('{"action":"done","text":"batched"}', undef);
	});
	is($calls, 2, 'one batch reply and the done take two calls');
	is($state->{'state'}, 'finished', 'the batched run finishes');
	is(scalar @{ $state->{'steps'} || [] }, 3, 'the batch items and the done are recorded');
	like($state->{'steps'}[0]{'observation'}, qr/^\[1\/2\] read a\.pl\nok/, 'the first batch step carries its [1/N] label');
	like($state->{'steps'}[1]{'observation'}, qr/^\[2\/2\] grep lib\nok/, 'the second batch step carries its label');
	is_deeply($executed, [ 'read', 'grep', 'done' ], 'both batch items execute in the one turn');
	ok($job->{'done'} && !$job->{'error'}, 'the Minion job is finished');
}

# A first single grep bounces to locate/semantic once; semantic is asked on its
# own (a batch with semantic and grep is refused), then the literal grep runs.
{
	my ($state, $job, $calls, $executed) = run_fake_job(sub {
		my $n = shift;
		return ('{"action":"grep","pattern":"needle","path":"lib"}', undef) if $n == 1;
		return ('{"action":"semantic","query":"where the needle lives"}', undef) if $n == 2;
		return ('{"action":"grep","pattern":"needle","path":"lib"}', undef) if $n == 3;
		return ('{"action":"done","text":"located"}', undef);
	});
	is($calls, 4, 'the bounced grep, semantic, the literal and done take four calls');
	like($state->{'steps'}[0]{'observation'}, qr/^refused: before grepping/, 'the first single grep bounces');
	is($state->{'steps'}[1]{'action'}{'action'}, 'semantic', 'semantic is its own reply');
	is($state->{'steps'}[2]{'action'}{'action'}, 'grep', 'the literal grep follows it');
	is_deeply($executed, [ 'semantic', 'grep', 'done' ], 'the bounced grep never executes; the resent one does');
	ok($job->{'done'} && !$job->{'error'}, 'the Minion job is finished');
}

# A read-scope child that tries to write is refused, and the toolset never sees
# the write; the parent still finishes.
{
	my ($state, $job, $calls, $executed) = run_fake_job(sub {
		my $n = shift;
		return ('{"action":"agent","task":"edit it","scope":"read","paths":["lib/JawnOS/Domain"]}', undef) if $n == 1;
		return ('{"action":"write","path":"lib/JawnOS/Domain/Coding.pm","content":"x"}', undef) if $n == 2;
		return ('{"action":"done","text":"could not write"}', undef) if $n == 3;
		return ('{"action":"done","text":"parent done"}', undef);
	});
	my $child = $state->{'steps'}[0]{'subagent'};
	is(scalar @{ $child->{'steps'} || [] }, 1, 'the refused write is still a child step');
	like($child->{'steps'}[0]{'observation'}, qr/^refused:/, 'the child is told the write was refused');
	ok(!grep({ $_ eq 'write' } @$executed), 'the toolset never ran the refused write');
	is($state->{'state'}, 'finished', 'a refused child write does not fail the parent');
	is($state->{'final'}, 'parent done', 'the parent finishes its own run');
}

# A write-scope child's multi-hunk patch is judged on every hunk path, not
# just the top one: an allowed top path with a hunk outside the scope is
# refused before the toolset ever sees it.
{
	my ($state, $job, $calls, $executed) = run_fake_job(sub {
		my $n = shift;
		return ('{"action":"agent","task":"edit it","scope":"write","paths":["lib/JawnOS/Domain"]}', undef) if $n == 1;
		return ('{"action":"patch","path":"lib/JawnOS/Domain/Coding.pm","patches":[{"old":"a","new":"b"},{"path":"perl/help.pl","old":"c","new":"d"}]}', undef) if $n == 2;
		return ('{"action":"done","text":"child done"}', undef) if $n == 3;
		return ('{"action":"done","text":"parent done"}', undef);
	});
	my $child = $state->{'steps'}[0]{'subagent'};
	like($child->{'steps'}[0]{'observation'}, qr/^refused:/,
		'a hunk outside the write scope refuses the patch');
	ok(!grep({ $_ eq 'patch' } @$executed), 'the toolset never ran the out-of-scope patch');
}

# The third child in one run is refused, and the parent is told why.
{
	my ($state, $job) = run_fake_job(sub {
		my $n = shift;
		return ('{"action":"agent","task":"one","scope":"read"}', undef) if $n == 1;
		return ('{"action":"done","text":"one done"}', undef) if $n == 2;
		return ('{"action":"agent","task":"two","scope":"read"}', undef) if $n == 3;
		return ('{"action":"done","text":"two done"}', undef) if $n == 4;
		return ('{"action":"agent","task":"three","scope":"read"}', undef) if $n == 5;
		return ('{"action":"done","text":"parent done"}', undef);
	});
	is($state->{'children'}, 2, 'two children are counted, the third is not');
	like($state->{'steps'}[2]{'observation'}, qr/^subagent failed: .*2 subagents/,
		'the refused third child says the run has used its two');
	is($state->{'state'}, 'finished', 'the parent continues after a refused child');
}

# A setting of zero refuses the agent action outright, and the parent continues.
{
	my ($state, $job) = run_fake_job(sub {
		my $n = shift;
		return ('{"action":"agent","task":"one","scope":"read"}', undef) if $n == 1;
		return ('{"action":"done","text":"parent done"}', undef);
	}, undef, '0');
	ok(!($state->{'children'} // 0), 'no child is counted when subagents are off');
	like($state->{'steps'}[0]{'observation'}, qr/^subagent failed: .*0 subagents/,
		'the refused child says subagents are off');
	is($state->{'state'}, 'finished', 'the parent continues with subagents off');
	is($state->{'final'}, 'parent done', 'the parent still finishes its run');
}

# --- one action may ask for several subagents --------------------------------
{
	my @one = &subs::coding_action_tasks({ action => 'agent', task => 'read it', scope => 'write', paths => ['lib'] });
	is(scalar @one, 1, 'a single task is one task');
	is($one[0]{'scope'}, 'write', 'the single task keeps its scope');

	my @many = &subs::coding_action_tasks({ action => 'agent', tasks => [
		{ task => 'a', scope => 'read' },
		'not an object',
		{ task => 'b', scope => 'read' },
	] });
	is(scalar @many, 2, 'a tasks list drops entries that are not objects');
	is($many[1]{'task'}, 'b', 'the list keeps the order it was asked for');

	is(scalar(&subs::coding_action_tasks({ action => 'agent' })), 0, 'no task is no task');
	is(scalar(&subs::coding_action_tasks({ action => 'agent', tasks => [], task => 'fallback' })), 1,
		'an empty list falls back to the single task');
}

# Two write-scope tasks may not share paths; read-only children may overlap.
{
	no warnings 'redefine';
	local *subs::coding_repo = sub { $root };
	like(&subs::coding_child_batch_clash(
		[ { task => 'a', scope => 'write', paths => ['lib/JawnOS'] },
		  { task => 'b', scope => 'write', paths => ['lib/JawnOS/Domain'] } ]),
		qr/may both write/, 'a nested write scope clashes with its parent');
	is(&subs::coding_child_batch_clash(
		[ { task => 'a', scope => 'write', paths => ['lib/JawnOS'] },
		  { task => 'b', scope => 'write', paths => ['public/js'] } ]),
		'', 'two separate write scopes do not clash');
	is(&subs::coding_child_batch_clash(
		[ { task => 'a', scope => 'read', paths => ['lib'] },
		  { task => 'b', scope => 'read', paths => ['lib'] } ]),
		'', 'read-only tasks may read the same paths at once');
	like(&subs::coding_child_batch_clash(
		[ { task => 'a', scope => 'write', paths => ['.'] },
		  { task => 'b', scope => 'write', paths => ['lib'] } ]),
		qr/may both write/, 'a root write scope clashes with anything');

	# the refusal names the tasks by their place in the list the model sent,
	# not by their place among the writers
	like(&subs::coding_child_batch_clash([
		{ task => 'read it', scope => 'read' },
		{ task => 'one', scope => 'write', paths => ['lib'] },
		{ task => 'two', scope => 'write', paths => ['lib/JawnOS'] },
	]), qr/tasks 2 and 3/, 'the refusal counts every task, not only the writers');
}

# A cancelled run stops the batch it is waiting on, and every task still gets
# an answer the parent can record.
{
	no warnings 'redefine';
	local *subs::coding_run_subagent = sub {
		select(undef, undef, undef, 1);
		return { task => 'x', scope => 'read', paths => [], steps => [], touched => [] };
	};
	local *subs::coding_run_state_load = sub { { cancel => 1 } };
	local *subs::rightNow = sub { 1000 };
	my $out = &subs::coding_run_subagents(
		[ { task => 'a', scope => 'read' }, { task => 'b', scope => 'read' } ],
		{ run => 5, model => 'm' }
	);
	is($out->{'stopped'}, 'cancelled', 'a cancelled run stops the batch');
	is(scalar @{ $out->{'records'} }, 2, 'every task still gets a record');
	like($out->{'records'}[0]{'error'} // '', qr/cancelled/, 'and is told the run stopped');
}

# A fork per task: the children run in their own processes, come back in the
# order asked for, and a child's write is the parent's to commit.
{
	my $dir = tempdir(CLEANUP => 1);
	my $pid_log = "$dir/pids";
	my %state;
	my @snaps;
	my @executed;
	my %commit_touched;
	my $parent_calls = 0;
	my $job = FakeJob->new;
	local $ENV{'SUBPID_LOG'} = $pid_log;
	{
		no warnings 'redefine';
		local *subs::coding_repo = sub { $root };
		local $subs::coding_conversation_repo = sub { $root };
		# This fake job has no conversation worktree of its own; the seed would
		# otherwise pick up the test run's own uncommitted source.
		local *subs::coding_worktree_touched = sub { {} };
		local *subs::rightNow = sub { 1000 };
		local *subs::setting_grabber = sub {
			my ($arg) = @_;
			return '9' if ref $arg eq 'HASH' && ($arg->{'setting'} // '') eq 'coding_subagents';
			my $s = ref $arg eq 'HASH' ? ($arg->{'setting'} // '') : '';
			return undef if $s =~ /_character$/;
			return 'fake-model';
		};
		local *subs::setting_setter = sub { 1 };
		local *subs::ai_role_thinking_effective = sub { '' };
		local *subs::home = sub { my $p = shift; $p = '' unless defined $p; $p =~ s{^~}{$root}; return $p };
		local *subs::agent_host_for = sub { q(local) };
		# Keep the shared claim board out of the test run: a real /home checkout
		# may hold messages for another thread.
		local *subs::claim_message_common_dir = sub { '/nonexistent-claim-common' };
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($model, $fallback, $messages, $thinking, $role, $opt) = @_;
			# A keep-warm ping is not a turn and must not advance the script.
			return ([ { type => 'text', text => '.' } ], undef)
				if ref $opt eq 'HASH' && $opt->{'ping'};
			# The history and the instruction are two messages; a child is told
			# apart by its task line in the history, which is the first one.
			my $prompt = ref $messages eq 'ARRAY'
				? join("\n", map { ref $_ eq 'HASH' ? ($_->{'content'} // '') : '' } @$messages)
				: '';
			if ($prompt =~ /SUBAGENT TASK:/) {
				# a child: say which process it is, write once, then finish
				if (open(my $fh, '>>', $ENV{'SUBPID_LOG'})) { print $fh "$$\n"; close $fh; }
				my $text = $prompt =~ /OBSERVATION:/
					? '{"action":"done","text":"child done"}'
					: '{"action":"write","path":"docs/kid.md","content":"x"}';
				return ([ { type => 'text', text => $text } ], undef);
			}
			$parent_calls++;
			my $text = $parent_calls == 1
				? '{"action":"agent","tasks":[{"task":"one","scope":"write","paths":["docs"]},{"task":"two","scope":"read"}]}'
				: $parent_calls == 2
				? '{"action":"commit","message":"kid work"}'
				: '{"action":"done","text":"parent done"}';
			return ([ { type => 'text', text => $text } ], undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $type) = @_;
			$type = 'text' unless defined $type && length $type;
			return join '', map { $_->{'text'} } grep { ($_->{'type'} // '') eq $type } @{ $parts || [] };
		};
		local *subs::coding_run_state_save = sub {
			$state{ $_[0] } = $_[1];
			push @snaps, {
				children => $_[1]{'children'},
				current  => (ref $_[1]{'current'} eq 'HASH' ? { %{ $_[1]{'current'} } } : $_[1]{'current'}),
			};
			1;
		};
		local *subs::coding_run_state_load = sub { $state{ $_[0] } || {} };
		local *subs::coding_run_push = sub { 1 };
		local *subs::coding_review_setting = sub { 0 };
		local *subs::jawn_version = sub { '9.9.9' };
		local *Manager::coding_conversation_load = sub { [] };
		local *Manager::coding_conversation_save = sub { 1 };
		# The pass window is a per-conversation file; a subagent test does not
		# exercise the carry, so keep it out of the tree.
		local *subs::agent_store_window_load = sub { undef };
		local *subs::agent_store_window_save = sub { 1 };
		local *Manager::coding_system_prompt = sub { 'system' };
		local *Manager::coding_execute = sub {
			my ($c, $action, $touched) = @_;
			$touched->{ $action->{'path'} } = 1 if ($action->{'action'} // '') eq 'write' && defined $action->{'path'};
			%commit_touched = %{ $touched || {} } if ($action->{'action'} // '') eq 'commit';
			push @executed, $action->{'action'} // '';
			return 'ok';
		};
		local *Manager::agent_registry_note = sub { { title => 'A title' } };
		&subs::coding_run_job($job, { task => 'do it', conversation => 'selftest' });
	}

	is($state{999}{'children'}, 2, 'both tasks are counted on the run');
	is(scalar @{ $state{999}{'steps'} || [] }, 4, 'each child is a step, then the commit and the done');
	is($state{999}{'steps'}[0]{'subagent'}{'task'}, 'one', 'the first record is the first task');
	is($state{999}{'steps'}[1]{'subagent'}{'task'}, 'two', 'the second record is the second task');
	like($state{999}{'steps'}[0]{'observation'}, qr/^subagent: child done/, 'a child answer reads as before');
	my @pids = -f $pid_log ? do { open(my $fh, '<', $pid_log); grep { /^\d+$/ } <$fh> } : ();
	ok(scalar @pids >= 2, 'the children asked the model');
	is(scalar(keys %{ +{ map { $_ => 1 } @pids } }), 2, 'and they asked from two different processes');
	is_deeply([ sort keys %commit_touched ], [ 'docs/kid.md' ],
		"a subagent's write reaches the parent's commit");
	# the panel is told the batch is running, and how far it has got
	my @prog = grep { ref $_->{'current'} eq 'HASH' && ($_->{'current'}{'state'} // '') eq 'subagents' } @snaps;
	ok(scalar @prog, 'a batch is shown as subagents working');
	is($prog[0]{'current'}{'total'}, 2, 'with the size of the batch');
	is($prog[0]{'current'}{'done'}, 0, 'starting at none done');
	my @done = map { $_->{'current'}{'done'} } @prog;
	ok(scalar(grep { $_ >= 1 } @done), 'and counts a child as it finishes');
	is((sort { $a <=> $b } @done)[-1], 2, 'until the batch is complete');
	# each finished child is named while the others still run
	my @kids = map { @{ $_->{'current'}{'children'} || [] } } grep {
		ref $_->{'current'} eq 'HASH' && ($_->{'current'}{'state'} // '') eq 'subagents'
	} @snaps;
	ok(scalar @kids, 'a finished child is listed while the batch runs');
	is($kids[0]{'ok'}, 1, 'a child that answered is shown as done');
	like($kids[0]{'said'}, qr/child done/, 'with what it said');
}

# A batch whose write scopes overlap is refused whole, and the run continues.
{
	my %state;
	my $calls = 0;
	my $job = FakeJob->new;
	{
		no warnings 'redefine';
		local *subs::coding_repo = sub { $root };
		local $subs::coding_conversation_repo = sub { $root };
		local *subs::rightNow = sub { 1000 };
		local *subs::setting_grabber = sub {
			my ($arg) = @_;
			return '9' if ref $arg eq 'HASH' && ($arg->{'setting'} // '') eq 'coding_subagents';
			my $s = ref $arg eq 'HASH' ? ($arg->{'setting'} // '') : '';
			return undef if $s =~ /_character$/;
			return 'fake-model';
		};
		local *subs::setting_setter = sub { 1 };
		local *subs::home = sub { my $p = shift; $p = '' unless defined $p; $p =~ s{^~}{$root}; return $p };
		local *subs::agent_host_for = sub { q(local) };
		# Keep the shared claim board out of the test run: a real /home checkout
		# may hold messages for another thread.
		local *subs::claim_message_common_dir = sub { '/nonexistent-claim-common' };
		local *subs::ai_role_thinking_effective = sub { '' };
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($model, $fallback, $messages, $thinking, $role, $opt) = @_;
			return ([ { type => 'text', text => '.' } ], undef)
				if ref $opt eq 'HASH' && $opt->{'ping'};
			$calls++;
			my $text = $calls == 1
				? '{"action":"agent","tasks":[{"task":"a","scope":"write","paths":["lib/JawnOS"]},{"task":"b","scope":"write","paths":["lib/JawnOS/Domain"]}]}'
				: '{"action":"done","text":"parent done"}';
			return ([ { type => 'text', text => $text } ], undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $type) = @_;
			$type = 'text' unless defined $type && length $type;
			return join '', map { $_->{'text'} } grep { ($_->{'type'} // '') eq $type } @{ $parts || [] };
		};
		local *subs::coding_run_state_save = sub { $state{ $_[0] } = $_[1]; 1 };
		local *subs::coding_run_state_load = sub { $state{ $_[0] } || {} };
		local *subs::coding_run_push = sub { 1 };
		local *subs::coding_review_setting = sub { 0 };
		local *subs::jawn_version = sub { '9.9.9' };
		local *Manager::coding_conversation_load = sub { [] };
		local *Manager::coding_conversation_save = sub { 1 };
		# The pass window is a per-conversation file; a subagent test does not
		# exercise the carry, so keep it out of the tree.
		local *subs::agent_store_window_load = sub { undef };
		local *subs::agent_store_window_save = sub { 1 };
		local *Manager::coding_system_prompt = sub { 'system' };
		local *Manager::coding_execute = sub { 'ok' };
		local *Manager::agent_registry_note = sub { { title => 'A title' } };
		&subs::coding_run_job($job, { task => 'do it', conversation => 'selftest' });
	}
	is($calls, 2, 'an overlapping batch never reaches the model');
	ok(!($state{999}{'children'} // 0), 'and no child is counted');
	like($state{999}{'steps'}[0]{'observation'}, qr/may both write/, 'the refusal names the clash');
	is($state{999}{'state'}, 'finished', 'the parent continues after the refusal');
	ok(defined $state{999}{'steps'}[0]{'ms'}, 'the refused step still carries the time its frame shows');
}

# The view says how much of the subagent budget the run has used, so a panel can
# show it without reading the saved state itself.
{
	no warnings 'redefine';
	local *subs::coding_run_state_load = sub { { state => 'active', children => 3 } };
	local *subs::coding_worker_alive = sub { 1 };
	local *subs::coding_minion = sub { undef };
	my $view = &subs::coding_run_view(11);
	is($view->{'children'}, 3, 'the view says how many subagents the run has used');
}
# A child's generation time comes back with its record; a forked child cannot
# write the parent's snapshot, so the parent adds it up for the stats line.
my $coding_src = module_source('lib/JawnOS/Domain/Coding.pm');
like(sub_body($coding_src, 'coding_run_subagent'), qr/\$record->\{'model_ms'\} = \$model_ms/,
	'a subagent returns the time its own model calls took');
like(sub_body($coding_src, 'coding_run_subagent'), qr/coding_child_turns_setting/,
	'a subagent reads its turn budget from the configured setting');
like(sub_body($coding_src, 'coding_run_job'), qr/\$r->\{'model_ms'\} \/\/ 0/,
	'and the parent adds every child\'s time to the run');

# --- patch: exact, unique, and small ----------------------------------------
{
	my ($out, $line, $count) = &subs::coding_patch_text("a\nb\nc\n", 'b', 'B');
	is($out, "a\nB\nc\n", 'an exact block is replaced');
	is($line, 2, 'and the line is reported');
	is($count, 1, 'with one match');

	my (undef, undef, undef, $why) = &subs::coding_patch_text("a\n", 'z', 'y');
	like($why, qr/no match/, 'a missing block is refused');

	my ($many, undef, $n) = &subs::coding_patch_text("x\ny\nx\n", 'x', 'z', 1);
	is($many, "z\ny\nz\n", 'all replaces every match');
	is($n, 2, 'and says how many');

	(undef, undef, undef, $why) = &subs::coding_patch_text("x\ny\nx\n", 'x', 'z');
	like($why, qr/ambiguous/, 'a repeated block is ambiguous without all');

	(undef, undef, undef, $why) = &subs::coding_patch_text("a\n", 'a', 'a');
	like($why, qr/identical/, 'an unchanged patch is refused');

	my ($literal) = &subs::coding_patch_text("a\n", 'a', '$x\\1');
	is($literal, "\$x\\1\n", 'the replacement is literal, not interpolated');
	my ($meta) = &subs::coding_patch_text("a+b\n", 'a+b', 'a-b');
	is($meta, "a-b\n", 'the old block is literal, not a pattern');
}

# --- a read can be one range ------------------------------------------------
{
	is(&subs::coding_read_range("a\nb\nc\nd\n", 2, 2), "b\nc", 'a range reads only those lines');
	is(&subs::coding_read_range("a\nb\n", 2, 99), 'b', 'a short file stops at its end');
	is(&subs::coding_read_range("a\nb\n", 9, 2), 'no such range', 'past the end is refused');
}

# --- the prompt and the tool list -------------------------------------------
my $tools = source('perl/gb/03_engines_and_tools.pl');
like($tools, qr/name => 'agent'/, 'the Coding tool list offers agent');
like($tools, qr/"action":"agent"/, 'the agent entry has an example');
like($tools, qr/scope.*read|read.*scope/s, 'the agent entry names the read scope');
like($tools, qr/scope.*write|write.*scope/s, 'the agent entry names the write scope');
like($tools, qr/cannot ship/, 'the agent entry says it cannot ship');
like($tools, qr/"tasks"/, 'the agent entry offers the batch form');
like($tools, qr/at the same time/, 'the agent entry says a batch runs at once');
like($tools, qr/name => 'patch'/, 'the Coding tool list offers patch');
like($tools, qr/"symbol"\s*:\s*"coding_read_range"/, 'the read entry shows a symbol example');

my $help = help_source();
like($help, qr/Use agent for a self-contained investigation or a scoped edit/,
	'the coding prompt tells the agent when to use a subagent');
like($help, qr/A subagent may start its own\s+subagents/, 'the coding prompt says a subagent may nest, bounded');
like($help, qr/they run at the same\s+time/, 'the coding prompt says a batch runs at once');
like($help, qr/Prefer patch to write/, 'the coding prompt tells the agent to prefer patch');
like($help, qr/try jawncode first/, 'the coding prompt prefers jawncode for a Guide capability');
like($help, qr/Say\s+"jawncode: \.\.\."/, 'and tells the agent to say so in the conversation');
like($help, qr/with --guard/, 'and to run the source guard after regenerating');
like($help, qr/%CAPABILITY_POLICY/, 'and points a policy capability at help.pl');
like($help, qr/--policy-module-out/, 'and regenerates the policy module');

# --- a child's live state is additive ----------------------------------------
{
	no warnings 'redefine';
	local *subs::rightNow = sub { 1000 };
	# A finished record may carry the live fields without changing its one-line
	# summary: the parent's transcript still reads the child's last word.
	my $record = {
		task    => 'find it',
		scope    => 'read',
		paths    => [],
		touched  => [],
		steps    => [ { action => { action => 'read', path => 'lib/x.pm' }, observation => 'ok' } ],
		final    => 'the answer',
		state    => 'done',
		reasoning => 'because',
	};
	is(&subs::coding_child_line($record), 'subagent: the answer',
		'a finished record with live fields still reads as its last word');
	is(&subs::coding_child_line({ %$record, final => '', error => 'boom' }),
		'subagent failed: boom', 'and a failed record still names the error');

	# The parent folds a child's append-only events into current.children[]
	# without the child ever touching the parent's snapshot.
	my $dir = tempdir(CLEANUP => 1);
	my @events = (
		{ at => 1, kind => 'thinking', reasoning => 'looking around' },
		{ at => 2, kind => 'acting', step => 'read lib/JawnOS/Domain/Coding.pm' },
		{ at => 3, kind => 'acting', step => 'run perl -c lib/x.pm' },
		{ at => 4, kind => 'done', said => 'found it', ok => 1 },
	);
	put("$dir/0.events", join('', map { encode_json($_) . "\n" } @events));
	my $state = { current => { state => 'subagents', total => 1, done => 0, children => [] } };
	my %pos;
	my $n = &subs::coding_child_events_merge($state, 1, $dir, \%pos, ['find it']);
	is($n, scalar @events, 'every new event line is folded in');
	my $kid = $state->{current}{children}[0];
	is($kid->{slot}, 0, 'the live child keeps its slot');
	is($kid->{task}, 'find it', 'and the task it was given');
	is($kid->{state}, 'done', 'the latest event decides its state');
	is($kid->{reasoning}, 'looking around', 'the latest reasoning is kept');
	is_deeply($kid->{steps}, [ 'read lib/JawnOS/Domain/Coding.pm', 'run perl -c lib/x.pm' ],
		'its steps are one-line rows');
	is($kid->{said}, 'found it', 'and its finished summary');
	is($state->{current}{done}, 1, 'a finished child moves the done count');
	is(&subs::coding_child_events_merge($state, 1, $dir, \%pos, ['find it']), 0,
		'a second read finds nothing new');

	# A child cannot make the snapshot large: reasoning is capped to its head and
	# only the newest few steps survive.
	my $big = tempdir(CLEANUP => 1);
	my @many = ( { at => 0, kind => 'thinking', reasoning => ('r' x 5000) } );
	push @many, { at => $_, kind => 'acting', step => "step $_" } foreach 1 .. 8;
	put("$big/0.events", join('', map { encode_json($_) . "\n" } @many));
	my $st2 = { current => { state => 'subagents', total => 1, done => 0, children => [] } };
	&subs::coding_child_events_merge($st2, 1, $big, {}, ['t']);
	my $k2 = $st2->{current}{children}[0];
	is(length($k2->{reasoning}), $subs::coding_child_event_bytes + 1,
		'reasoning is capped to its head plus the cut mark');
	is(scalar @{ $k2->{steps} }, $subs::coding_child_steps_max,
		'and only the newest steps are kept');
	is($k2->{steps}[-1], 'step 8', 'the tail of the steps is what survives');
}

# --- a child's Stop is its own flag ------------------------------------------
{
	my %set;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $set{ $a->{'setting'} }; };
	local *subs::setting_setter = sub { my ($a) = @_; $set{ $a->{'setting'} } = $a->{'value'}; 1 };
	local *subs::rightNow = sub { 4242 };
	is(&subs::coding_child_cancel_requested(77, 1), 0, 'no Stop flag means the child runs');
	is(&subs::coding_child_cancel(77, 1), 1, 'a Stop flag is written for one slot');
	is(&subs::coding_child_cancel_requested(77, 1), 1, 'that child sees its Stop');
	is(&subs::coding_child_cancel_requested(77, 2), 0, 'its sibling does not');
	is(&subs::coding_child_cancel_requested(78, 1), 0, 'nor another run');
	is(&subs::coding_child_cancel('x', 1), 0, 'a non-numeric run is refused');
	is(&subs::coding_child_name("  find   the cursor  ", 0), 'find the cursor',
		'a child thread name is one trimmed line of its task');
	is(&subs::coding_child_name('', 2), 'subagent 3', 'and a blank task falls back to its number');
}

# --- source: the live child stream and the inline guard ---------------------
{
	my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
	like($coding, qr/\$opt->\{'on_delta'\}->/, 'a child calls on_delta with its reasoning and text');
	like($coding, qr/\$opt->\{'on_step'\}->/, 'and on_step after each action it pushes');
	like($coding, qr/\$scratch\/\$slot\.events/, 'each child writes its own .events file');
	like($coding, qr/&coding_child_events_merge\(/, 'the parent merges those event files');
	like($coding, qr/\$kid->\{'state'\}/, 'into a live child state, not the parent snapshot');

	my $panels = source('public/js/manager/coding/02_panels.js');
	like($panels, qr/\.coding_chat:not\(\[drag_armed\]\):not\(\[inline\]\)/,
		'the inline chat is never armed and floated');
	like($panels, qr/coding_chat_subagent_live/,
		'a child that is still working gets a compact live block');
	like($panels, qr/coding_chat_subagent_step/,
		'and its steps are one-line rows');
	like($panels, qr/kid\.reasoning/,
		'with its latest reasoning, set through .text()');
}

done_testing();
