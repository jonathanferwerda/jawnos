# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/Render.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Controller/manager_agent_host.pm perl/gb/03_engines_and_tools.pl perl/gb/coding_tools.jawncode perl/help.pl perl/help/topics_apps.pl templates/apps/ide_agent.html.ep templates/apps/coding_chat.html.ep public/js/manager/coding.js public/js/manager/ide_agent.js public/js/manager/coding/02_panels.js public/css/manager.css docs/AGENTS-agents.md docs/agentic-mode-roadmap.md docs/jawncode.md t/1259-jawncode-coding-tools-flip.t
# covers:    The Coding agent's per-conversation access mode. Sandbox is
#            today's verbs and no shell; Off adds one terminal verb that runs
#            on the machine the conversation runs on. The mode defaults to
#            sandbox, round-trips through the conversation config, and changes
#            the prompt and the executor. A command that could destroy
#            something is staged with its reason and waits for the person's
#            yes; a benign one runs at once. A remote host on terminal rides the
#            signed agent-host rail (/manager/agent/host/exec), and unknown hosts
#            are refused. The run record
#            carries the mode and the command, and the bar has a Sandbox
#            button that is lit while it is on and asks once before turning off.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;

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
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Mojo::JSON qw(decode_json);
use Symbol qw(gensym);
use Test::More;

my $root = "$FindBin::Bin/..";

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;
require JawnOS::Domain::AgentHost;
require JawnOS::Domain::Render;
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require "$root/lib/JawnOS/Manager/Part29.pm";

# Preload the real coding_repo/home before any subtest stubs them: the
# generalized primary-write guard reads the project registry, whose legacy
# import loads Misc (coding_repo's module) on first use, and a module that
# loads under a local stub would overwrite it (see Loader::preload).
&subs::preload('coding_repo');
&subs::preload('home');

# The Manager wrappers are normally installed by Manager.pm; this suite loads
# the part on its own, so stand them in.
{
	no warnings 'redefine';
	*Manager::coding_path = sub { &subs::coding_path(@_) };
	*Manager::coding_repo = sub { $root };
}

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub js_source {
	my ($rel) = @_;
	my $index = "$root/$rel";
	my @files = -f $index ? ($index) : ();
	(my $dir = $index) =~ s{\.js$}{};
	push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
	return join '', map { read_file($_) } @files;
}

sub act {
	my ($action, $opt) = @_;
	return Manager::coding_execute(undef, $action, {}, $opt);
}

# A stand-in for a Mojo database result: the executor asks ->hashes->[0].
package TestRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class; }
sub hashes { my $self = shift; return $self->{'rows'}; }
package main;

# --- the mode default and its round trip -------------------------------------
subtest 'a conversation is sandbox until the person turns it off' => sub {
	my %settings;
	my @writes;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($o) = @_; return $settings{ $o->{'setting'} }; };
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$settings{ $o->{'setting'} } = $o->{'value'};
		push @writes, $o;
		return 1;
	};
	local *subs::agent_host_for = sub { 'local' };
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$ENV{'HOME'} // '/tmp'};
		return $p;
	};

	is(&subs::coding_conversation_access('ide'), 'sandbox',
		'a conversation that never chose is sandbox');

	my $config = &subs::coding_conversation_config_set('ide', { access => 'off' });
	is($config->{'access'}, 'off', 'the setter answers with the new mode');
	is($settings{'coding_access_v2_ide'}, 'off', 'and stores it with the conversation');
	is($writes[-1]{'device'}, 'all', 'the mode is one value for the house');
	is(&subs::coding_conversation_access('ide'), 'off', 'the mode reads back');

	is(&subs::coding_conversation_config('ide')->{'access'}, 'off',
		'the whole config carries the access mode');

	is(&subs::coding_conversation_auto_approve('ide'), 0, 'auto approve starts off');
	$config = &subs::coding_conversation_config_set('ide', { auto_approve => 'on' });
	is($config->{'auto_approve'}, 'on', 'the setter answers with auto approve on');
	is(&subs::coding_conversation_auto_approve('ide'), 1, 'and it reads back');
	&subs::coding_conversation_config_set('ide', { auto_approve => 'anything' });
	is(&subs::coding_conversation_auto_approve('ide'), 0, 'only the word on turns it on');

	&subs::coding_conversation_config_set('ide', { access => 'sandbox' });
	is(&subs::coding_conversation_access('ide'), 'sandbox', 'turning it back is sandbox');
	&subs::coding_conversation_config_set('ide', { access => 'nonsense' });
	is($settings{'coding_access_v2_ide'}, 'sandbox',
		'any other word is the sandbox, never a shell');
	is(&subs::coding_conversation_access('other'), 'sandbox',
		'one conversation does not lend its mode to another');

	# A conversation that chose Off before Guard existed stored the old key;
	# that was the guarded shell, so it reads as Guard, never unguarded.
	$settings{'coding_access_v2_ide'} = undef;
	$settings{'coding_access_ide'} = 'off';
	is(&subs::coding_conversation_access('ide'), 'guard', 'an old off choice reads as guard');

	# A per-device fallback still resolves on a house that has not synced.
	$settings{'coding_access_ide'} = undef;
	is(&subs::coding_conversation_access('ide'), 'sandbox', 'a missing setting is sandbox');

	# The IDE defaults layer: a conversation with no choice of its own starts
	# at the default access (and auto-approve); its own choice still wins.
	&subs::coding_defaults_set({ access => 'guard', auto_approve => 'on' });
	is($settings{'coding_default_access'}, 'guard', 'the default access is stored');
	is(&subs::coding_conversation_access('brandnew'), 'guard',
		'a new conversation starts at the default access');
	is(&subs::coding_conversation_auto_approve('brandnew'), 1,
		'and at the default auto-approve');
	is(&subs::coding_conversation_config('brandnew')->{'access'}, 'guard',
		'and the whole config carries it');
	&subs::coding_conversation_config_set('brandnew', { access => 'sandbox', auto_approve => 'off' });
	is(&subs::coding_conversation_access('brandnew'), 'sandbox',
		'a conversation own access wins over the default');
	is(&subs::coding_conversation_auto_approve('brandnew'), 0,
		'and its own auto-approve off wins over the default on');
	&subs::coding_defaults_set({ access => 'shell' });
	is($settings{'coding_default_access'}, '', 'an unknown access word clears the default');
	is(&subs::coding_conversation_access('fresh'), 'sandbox',
		'with no default, a new conversation is sandbox again');
};

# --- sandbox offers no terminal and refuses it -------------------------------
subtest 'sandbox does not offer the shell and refuses it' => sub {
	my $sandbox = help::coding_prompt('sandbox');
	unlike($sandbox, qr/\{"action":"terminal"/,
		'the sandbox prompt does not list the terminal');
	like($sandbox, qr/Access is Sandbox in this conversation/, 'and says so in one rule');

	my $guard = help::coding_prompt('guard');
	like($guard, qr/\{"action":"terminal","command"/,
		'the guard prompt lists the terminal with an example');
	like($guard, qr/Access is Guard in this conversation/, 'and states the mode');
	like($guard, qr/is staged: the person sees the exact command/, 'and that a destructive command stages');
	like($guard, qr/repair scripts or the app's own routes first/, 'and prefers the repair scripts for a database');
	like($guard, qr/Never print a\s+secret/, 'and never print a secret');
	like($guard, qr/use sql with one read-only SELECT/, 'and names the read-only sql tool for live questions');
	like($guard, qr/never\s+write the database directly/, 'without inviting a database write');

	my $off = help::coding_prompt('off');
	like($off, qr/\{"action":"terminal","command"/, 'the off prompt lists the terminal too');
	like($off, qr/Access is Off in this conversation: the terminal runs any command without/,
		'and says there is no guard');
	unlike($off, qr/is staged: the person sees the exact command/, 'with nothing staged');

	# An older caller with no argument gets the sandbox, never a shell.
	unlike(help::coding_prompt(), qr/\{"action":"terminal"/,
		'a missing mode is the sandbox');

	# The watch is not given a shell at all.
	unlike(help::coding_propose_prompt(), qr/\{"action":"terminal"/,
		'the error watch never offers the terminal');

	my $row = (grep { ($_->{'name'} // '') eq 'terminal' } @gb::coding_tools)[0];
	ok(ref $row eq 'HASH', 'the terminal has a row in @gb::coding_tools');
	is_deeply($row->{'surfaces'}, ['coding'], 'and is offered on the coding surface only');
	my $example = eval { decode_json($row->{'example'}) };
	is($example->{'action'}, 'terminal', 'its example is a terminal action');

	like(act({ action => 'terminal', command => 'echo hi' }), qr/^refused:.*Sandbox/,
		'the executor refuses the terminal in sandbox');
	like(act({ action => 'terminal', command => 'echo hi' }, {}), qr/^refused:.*Sandbox/,
		'and with no options at all (a subagent)');
};

# --- off offers it and runs it ------------------------------------------------
subtest 'off runs a benign command through the terminal path' => sub {
	my @called;
	no warnings 'redefine';
	local *subs::run_command = sub {
		my ($app, $cmd, $ts, $opts) = @_;
		push @called, [ $app, $cmd, $ts, $opts ];
		return "hello-from-the-shell\n";
	};
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };
	local *subs::coding_conversation_access = sub { 'off' };

	my $out = act({ action => 'terminal', command => 'echo hello', timeout => 30 },
		{ access => 'off', run => 7 });
	is($out, "hello-from-the-shell\n", 'the answer is the command output');
	is(scalar @called, 1, 'one command ran');
	is($called[0][0], 'terminal', 'through the terminal path');
	is($called[0][1], 'echo hello', 'with the command it was given');
	ok($called[0][3]{'capture'}, 'asking for the output');
	ok($called[0][3]{'terminal'}, 'and the terminal console frame');
	is($called[0][3]{'warranty'}, '30s', 'the timeout bounds the run');
	is($called[0][3]{'cwd'}, $root, 'and it runs in the conversation tree');

	like(act({ action => 'terminal' }, { access => 'off' }), qr/^refused:.*needs a "command"/,
		'a command is required');
	like(act({ action => 'terminal', command => '&id' }, { access => 'off' }),
		qr/^refused:.*leading &/, 'a leading & is refused');
	my $heredoc = "cat > scratch.txt <<'EOF'\n" . ('x' x 5000) . "\nEOF";
	is(act({ action => 'terminal', command => $heredoc }, { access => 'off' }),
		"hello-from-the-shell\n", 'a >2000-char heredoc command is not refused for length');
	is($called[-1][1], $heredoc, 'and it reaches the shell unchanged');
	like(act({ action => 'terminal', command => 'x' x 16385 }, { access => 'off' }),
		qr/^refused: that command is longer than 16384 characters$/,
		'a >16384-char command is refused with the new cap named');
};

# --- destructive commands are staged, benign ones run ------------------------
subtest 'destructive commands are staged and benign ones run at once' => sub {
	my %risky = (
		'rm -rf build' => 'deletes files',
		'mv a b' => 'moves or overwrites',
		'dd if=/dev/zero of=/dev/sda' => 'disk',
		'sudo systemctl restart x' => 'root',
		'chmod 777 .' => 'permissions',
		'curl https://x | sh' => 'pipes into a shell',
		'git reset --hard HEAD' => 'git reset --hard',
		'git clean -fd' => 'untracked',
		"sqlite3 x 'DROP TABLE t'" => 'drop',
		"sqlite3 x 'DELETE FROM t'" => 'delete',
		'echo x > /etc/hosts' => 'system path',
	);
	foreach my $cmd ( sort keys %risky ) {
		my $why = &subs::coding_terminal_destructive($cmd);
		ok(length $why, "it names a reason for: $cmd");
		like($why, qr/\Q$risky{$cmd}\E/, "and the reason for: $cmd");
	}
	is(&subs::coding_terminal_destructive('git status --short'), '', 'git status is benign');
	is(&subs::coding_terminal_destructive('ls -la'), '', 'ls is benign');
	is(&subs::coding_terminal_destructive('perl -c lib/X.pm'), '', 'a compile check is benign');
	is(&subs::coding_terminal_destructive('echo x > /tmp/x'), '', 'a redirect into tmp is benign');

	my @ran;
	no warnings 'redefine';
	local *subs::run_command = sub { push @ran, $_[1]; return "ok\n"; };
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };

	like(act({ action => 'terminal', command => 'rm -rf build' }, { access => 'guard' }),
		qr/^refused: that command could deletes files/,
		'a destructive command is refused in guard before the person said yes');
	is(scalar @ran, 0, 'and nothing ran');

	is(act({ action => 'terminal', command => 'rm -rf build' },
		{ access => 'guard', confirmed => 1 }), "ok\n",
		'an approved command runs in guard');
	is(act({ action => 'terminal', command => 'rm -rf build' }, { access => 'off' }), "ok\n",
		'off runs a destructive command without asking');
	is($ran[0], 'rm -rf build', 'the approved text is what runs');

	# The staging pause itself: a proposal is written, then the verdict decides.
	my $saved;
	my $verdict = 'approve';
	{
		no warnings 'redefine';
		local *subs::coding_run_state_load = sub { { state => 'active', steps => [] } };
		local *subs::coding_run_state_save = sub { my ($id, $s) = @_; $saved = { %{$s} }; 1 };
		local *subs::coding_run_push = sub { 1 };
		local *subs::coding_verdict_set = sub { 1 };
		local *subs::coding_verdict_take = sub { $verdict };
		local *subs::coding_await_resume = sub { 1 };
		local $subs::coding_approve_poll = 0;

		my $answer = &subs::coding_await_terminal(
			9, 'ide', { command => 'rm -rf build', host => 'local' }, 'deletes files (rm)');
		is($answer, 'approved', 'a yes returns approved');
		is($saved->{'state'}, 'awaiting_approval', 'the run paused for approval');
		is($saved->{'pending_terminal'}{'command'}, 'rm -rf build', 'the proposal is the command');
		is($saved->{'pending_terminal'}{'host'}, 'local', 'and the host it would run on');
		is($saved->{'pending_terminal'}{'why'}, 'deletes files (rm)', 'and the reason');

		$verdict = 'reject';
		is(&subs::coding_await_terminal(9, 'ide', { command => 'rm -rf build' }, 'deletes files (rm)'),
			'rejected', 'a no returns rejected and runs nothing');
		$verdict = '';
		local *subs::coding_verdict_take = sub { '' };
		local *subs::coding_run_state_load = sub { { state => 'awaiting_approval', cancel => 1 } };
		local $subs::coding_approve_timeout = 0;
		is(&subs::coding_await_terminal(9, 'ide', { command => 'rm -rf build' }, 'deletes files (rm)'),
			'cancelled', 'a stop while it waits cancels the command');
	}
};

# --- the audit record keeps the mode and masks a secret ----------------------
subtest 'the record keeps the mode and never a secret' => sub {
	is(&subs::coding_terminal_redact('git status'), 'git status',
		'a plain command is kept as it is');
	my $pw = &subs::coding_terminal_redact('mysql --password=hunter2 -e "select 1"');
	unlike($pw, qr/hunter2/, 'a --password value is masked');
	like($pw, qr/--password=\*\*\*/, 'and the flag stays readable');
	my $env = &subs::coding_terminal_redact('TOKEN=abcdef123 perl scripts/x.pl');
	unlike($env, qr/abcdef123/, 'a TOKEN=value is masked');
	my $bearer = &subs::coding_terminal_redact('curl -H "Authorization: Bearer abcdefghijklmnop" x');
	unlike($bearer, qr/abcdefghijklmnop/, 'a bearer token is masked');

	my $saved;
	no warnings 'redefine';
	local *subs::coding_run_state_load = sub { { state => 'active' } };
	local *subs::coding_run_state_save = sub { my ($id, $s) = @_; $saved = { %{$s} }; 1 };
	local *subs::coding_run_push = sub { 1 };
	local *subs::coding_verdict_set = sub { 1 };
	local *subs::coding_verdict_take = sub { 'approve' };
	local *subs::coding_await_resume = sub { 1 };
	local $subs::coding_approve_poll = 0;
	&subs::coding_await_terminal(9, 'ide',
		{ command => 'mysql --password=hunter2 -e "drop table x"' }, 'drops a database object (SQL drop)');
	unlike($saved->{'pending_terminal'}{'command'}, qr/hunter2/,
		'even the staged proposal masks the secret');

	# The view the panel and the poll read carries both fields.
	{
		no warnings 'redefine';
		local *subs::coding_run_state_load = sub {
			return { conversation => 'ide', state => 'awaiting_approval', access => 'off',
				steps => [], pending_terminal => { command => 'rm x', why => 'deletes files (rm)' } };
		};
		local *subs::coding_run_spend = sub { { calls => 0, tokens_in => 0, tokens_out => 0, tokens_cached => 0 } };
		local *subs::coding_conversation_cost = sub { { cost => 0, cost_currency => '', cost_text => '' } };
		local *subs::coding_worker_alive = sub { 1 };
		local *subs::coding_minion = sub { undef };
		my $view = &subs::coding_run_view(3);
		is($view->{'access'}, 'off', 'the run view names the mode');
		is($view->{'pending_terminal'}{'command'}, 'rm x', 'and the staged command');
	}
};

# --- a named peer is the remote console; unknown hosts are refused ----------
subtest 'a peer host runs the command on that machine over the signed rail' => sub {
	my @fwd;
	no warnings 'redefine';
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		my @rows;
		if ($table eq 'remote_machines') {
			my $want = ref $where eq 'HASH' ? ($where->{'signatorial'} // '') : '';
			@rows = ( { signatorial => 'peer-one', manager => 'https://peer.example' } )
				if !length $want || $want eq 'peer-one';
		}
		return TestRows->new([ @rows ]);
	};
	local *subs::agent_host_sig = sub { 'this-box' };
	local *subs::agent_host_forward = sub {
		my ($host, $method, $path, $params) = @_;
		push @fwd, [ $host, $method, $path, $params ];
		return { ok => 1, output => "remote-ran\n" };
	};
	local *subs::run_command = sub { return "ran\n" };
	local *subs::coding_repo = sub { $root };
	local *Manager::coding_repo = sub { $root };

	is(act({ action => 'terminal', command => 'ls', host => 'peer-one', timeout => 20 }, { access => 'off' }),
		"remote-ran\n", 'a known peer runs the command remotely');
	is($fwd[0][0], 'peer-one', 'the peer is called');
	is($fwd[0][2], '/manager/agent/host/exec', 'on the exec route');
	is($fwd[0][3]{'command'}, 'ls', 'with the command');
	is($fwd[0][3]{'access'}, 'off', 'and the access mode');
	like(act({ action => 'terminal', command => 'ls', host => 'nope' }, { access => 'off' }),
		qr/^refused: unknown host/, 'an unknown host is refused');
	is(act({ action => 'terminal', command => 'ls', host => 'this-box' }, { access => 'off' }),
		"ran\n", 'this machine\'s own signatorial stays local');
	is(act({ action => 'terminal', command => 'ls', host => 'local' }, { access => 'off' }),
		"ran\n", 'local runs');
	is(act({ action => 'terminal', command => 'ls' }, { access => 'off' }),
		"ran\n", 'and a missing host defaults to local');
};

# --- the bar and the routes --------------------------------------------------
subtest 'the bar carries an Off/Guard/Sandbox selector per conversation' => sub {
	my $ide_tpl = source('templates/apps/ide_agent.html.ep');
	my $chat_tpl = source('templates/apps/coding_chat.html.ep');
	my $ide_js = js_source('public/js/manager/ide_agent.js');
	my $coding_js = js_source('public/js/manager/coding.js');
	my $panels = js_source('public/js/manager/coding/02_panels.js');
	my $misc_ctrl = source('lib/JawnOS/Controller/manager_misc11.pm');
	my $host_ctrl = source('lib/JawnOS/Controller/manager_agent_host.pm');
	my $help = source('perl/help/topics_apps.pl');

	like($ide_tpl, qr/<select class="ide_agent_access\b[^>]*>/,
		'the IDE agent Configure row has an access selector');
	like($ide_tpl, qr/<option value="off">Off<\/option>.*<option value="guard">Guard<\/option>.*<option value="sandbox" selected>Sandbox<\/option>/s,
		'with Off, Guard and Sandbox, sandbox by default');
	like($ide_tpl, qr/<button type="button" class="coding_chat_stop ide_agent_stop\b/,
		'stop is a real button');
	like($ide_tpl, qr/<button type="button" class="coding_chat_forget ide_agent_forget\b/,
		'forget is a real button');
	like($chat_tpl, qr/<select class="coding_chat_access\b[^>]*>.*<option value="guard">Guard<\/option>/s,
		'the floating panel carries the same three levels');
	like($chat_tpl, qr/class="coding_chat_config_toggle/, 'the floating panel carries a Configure button on its title row');
	like($chat_tpl, qr/class="coding_chat_config_row".*?display:none/s, 'and its settings row starts shut');
	my ($chat_header) = $chat_tpl =~ /(coding_chat_header.*?)(?=<div class="coding_chat_config_row)/s;
	unlike($chat_header, qr/coding_chat_compact/, 'compact moved off the floating title row');
	unlike($chat_header, qr/coding_chat_access/, 'guard moved off the floating title row');
	unlike($chat_header, qr/coding_chat_forget/, 'forget moved off the floating title row');
	my $chat_config = substr($chat_tpl, index($chat_tpl, 'class="coding_chat_config_row"'));
	like($chat_config, qr/class="coding_chat_access/, 'guard is in the floating Configure row');
	like($chat_config, qr/coding_chat_compact/, 'and compact is');
	like($chat_config, qr/coding_chat_forget/, 'and forget is');
	like($coding_js, qr/function codingChatConfigToggle\b/, 'Configure opens and shuts the floating settings row');
	like($coding_js, qr/click.*coding_chat_config_toggle/, 'the floating Configure button is bound');
	like($chat_tpl, qr/coding_chat_auto_approve/, 'the floating Configure row carries Auto approve');
	like($coding_js, qr/function codingChatAutoApproveSave/, 'and saves it like access');

	like($ide_js, qr/function ideAgentAccessPaint\b/, 'the IDE paints the selector');
	like($ide_js, qr/select\.val\(value\)/, 'setting the selected level');
	like($ide_js, qr/\.on\('change', '#ide_agent \.ide_agent_access'/,
		'bound to a change');
	like($ide_js, qr/ideAgentConfigSave\(\{ access: mode \}\)/, 'through the conversation config');
	like($ide_js, qr/jawnosConfirm\(ask, save\)/, 'asking once before Off');
	like($ide_js, qr/access: panel\.data\('coding_access'\)/, 'and the task carries the mode');
	like($coding_js, qr/function codingChatAccessPaint\b/, 'the panel paints the selector');
	like($coding_js, qr/select\.val\(value\)/, 'setting the level');
	like($coding_js, qr/\.on\('change', '\.coding_chat_access'/, 'also on a change');
	like($coding_js, qr/function codingChatAccessSave\b/, 'the panel saves it');
	like($coding_js, qr/function codingChatAccessSync\b/, 'and reads it back from the thread');
	like($coding_js, qr{/manager/coding/config}, 'through the config route');
	like($coding_js, qr/function codingAsk\b/, 'with one question before Off');
	like($coding_js, qr/function codingChatAccessLine\b/, 'and the run summary names the mode');
	like($coding_js, qr/access: panel\.data\('coding_access'\)/, 'the shared task carries the mode');

	like($panels, qr/r\.pending_terminal/, 'the review panel draws a staged command');
	like($panels, qr/coding_pending_terminal/, 'from the pushed frame too');
	like($panels, qr/A command waits for your yes/, 'with the person\'s question');

	like($misc_ctrl, qr/qw\(model thinking thinking_level host folder access auto_approve\)/,
		'the config route accepts access and auto_approve');
	like($misc_ctrl, qr/qw\(model thinking thinking_level folder access auto_approve\)/,
		'the heal route carries it with the task');
	like($misc_ctrl, qr/access => \$src->\{'access'\}/, 'and a Pen handoff copies it');
	like($host_ctrl, qr/qw\(model thinking thinking_level folder access auto_approve\)/,
		'the host stores the choice where the run happens');
	like($host_ctrl, qr/coding_pending_terminal/, 'and relays a staged command to the gateway');

	like($help, qr/'Access', 'Auto approve', 'Think'/, 'the help topic names the control');
	like($help, qr/Access in that row is the thread\\'s own reach/,
		'and explains the three levels in the on-screen words');
};

# --- auto approve skips the pauses; commands may batch -------------------------
subtest 'auto approve skips the approval pauses and commands may batch' => sub {
	my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
	like($coding, qr/&& !&coding_conversation_auto_approve\(\$conversation\)/,
		'the commit review pause is skipped when the thread auto-approves');
	like($coding, qr/length \$why && &coding_conversation_auto_approve\(\$conversation\)/,
		'a lone destructive terminal command is confirmed when it does');
	like($coding, qr/length \$bwhy && &coding_conversation_auto_approve\(\$conversation\)/,
		'and so is a batched one');
	like($coding, qr/' --allow-dirty'/, 'the land path passes --allow-dirty for such a thread');

	my (undef, $err) = &subs::coding_batch_validate(
		{ actions => [ { action => 'run', command => 'perl -c x.pl' },
			{ action => 'terminal', command => 'echo hi' } ] }, 0, {}, 'guard');
	is($err, undef, 'run and terminal may batch in a primary run');
	my (undef, $cerr) = &subs::coding_batch_validate(
		{ actions => [ { action => 'run', command => 'x' } ] }, 1, {}, 'guard');
	like($cerr, qr/subagent batch/, 'but never in a subagent batch');

	my (undef, $werr) = &subs::coding_batch_validate(
		{ actions => [ { action => 'write', path => 'a.pl', content => 'x' },
			{ action => 'patch', path => 'a.pl', old => 'x', new => 'y' },
			{ action => 'cat', path => 'a.pl', mode => 'append', content => 'z' },
			{ action => 'test', path => 'a.pl' } ] }, 0, {}, 'guard');
	is($werr, undef, 'write, patch, cat and test may batch too');
};

subtest 'a refused batch rolls its writes back from the snapshot' => sub {
	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/a.txt", "one\n");
	write_file("$dir/b.txt", "two\n");
	local $subs::coding_repo_override = $dir;
	my $backup = &subs::coding_batch_snapshot([
		{ action => 'write', path => 'a.txt', content => 'x' },
		{ action => 'patch', path => 'b.txt', old => 'two', new => '2' },
		{ action => 'write', path => 'c.txt', content => 'new' },
		{ action => 'cat', path => 'd.txt', mode => 'append', content => 'new' },
	]);
	write_file("$dir/a.txt", "changed\n");
	unlink "$dir/b.txt";
	write_file("$dir/c.txt", "created\n");
	write_file("$dir/d.txt", "created\n");
	is(&subs::coding_batch_rollback($backup), 4, 'rollback restored every touched file');
	is(read_file("$dir/a.txt"), "one\n", 'the overwritten write is back');
	is(read_file("$dir/b.txt"), "two\n", 'the deleted patch target is back');
	ok(!-e "$dir/c.txt", 'and the batch-created write file is gone');
	ok(!-e "$dir/d.txt", 'and the batch-created cat append file is gone');
	my $readbackup = &subs::coding_batch_snapshot([
		{ action => 'cat', path => 'a.txt', mode => 'read' },
	]);
	is(scalar keys %{$readbackup}, 0, 'cat in read mode is not snapshotted as a write target');

	# A file too large to snapshot is skipped whole: rollback neither
	# truncates nor deletes what it never read.
	write_file("$dir/big.txt", ('x' x 1_000_001) . "\n");
	my $big = &subs::coding_batch_snapshot([ { action => 'write', path => 'big.txt', content => 'y' } ]);
	write_file("$dir/big.txt", "changed\n");
	is(&subs::coding_batch_rollback($big), 0, 'an oversize file is skipped, not deleted');
	is(read_file("$dir/big.txt"), "changed\n", 'and left exactly as the batch left it');
};

# --- the primary checkout refuses writes -----------------------------------------
subtest 'the primary checkout refuses writes at every access level' => sub {
	# A fixture repo standing in for ~/jawnos, so the guard is exercised the
	# same way under the suite runner's temp HOME as on a dev box.
	my $home = tempdir(CLEANUP => 1);
	my $primary = "$home/jawnos";
	make_path("$primary");
	write_file("$primary/AGENTS.md", "# AGENTS.md fixture\n");
	write_file("$primary/.gitignore", "run/\n");
	my $git = sub { system('git', '-C', $primary, '-c', 'user.name=House', '-c', 'user.email=house@test', @_) == 0 };
	ok($git->('init', '-q'), 'the fixture primary is a git repo') or return;
	ok($git->('add', '-A') && $git->('commit', '-qm', 'base'), 'with its tree committed');

	no warnings 'redefine';
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$home};
		return $p;
	};
	local *Manager::coding_repo = sub { $primary };
	local $subs::coding_repo_override = $primary;
	my $before = read_file("$primary/AGENTS.md");
	my $obs = Manager::coding_execute(undef, { action => 'write', path => 'AGENTS.md', content => "x\n" }, {}, {});
	like($obs, qr/read-only for agents/, 'a write to the primary is refused citing the worktree rule');
	is(read_file("$primary/AGENTS.md"), $before, 'and nothing was written');
	$obs = Manager::coding_execute(undef, { action => 'patch', path => 'AGENTS.md', old => '# AGENTS.md', new => '# X' }, {}, {});
	like($obs, qr/read-only for agents/, 'a patch to the primary is refused too');
	$obs = Manager::coding_execute(undef, { action => 'terminal', command => 'echo hi' }, {}, { access => 'off' });
	like($obs, qr/read-only for agents/, 'terminal too, even with access off');
	$obs = Manager::coding_execute(undef, { action => 'write', path => '.shots/probe-auto-approve.tmp', content => "ok\n" }, {}, {});
	like($obs, qr/^wrote/, '.shots scratch stays writable');
	unlink "$primary/.shots/probe-auto-approve.tmp";
	$obs = Manager::coding_execute(undef, { action => 'write', path => 'run/probe-auto-approve.txt', content => "ok\n" }, {}, {});
	like($obs, qr/^wrote/, 'and a gitignored file stays writable');
	unlink "$primary/run/probe-auto-approve.txt";
};

# --- a worktree reads its project's own code index -----------------------------
subtest 'code_index_path_for_repo finds the index a worktree belongs to' => sub {
	require JawnOS::Domain::CodeIndex;
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/plain/run");
	make_path("$tmp/plain/.worktrees/wt");
	write_file("$tmp/plain/run/code_index.db", '');

	is(&subs::code_index_path_for_repo("$tmp/plain/.worktrees/wt"),
		"$tmp/plain/run/code_index.db",
		'a worktree path resolves to the project root index');
	is(&subs::code_index_path_for_repo("$tmp/plain/.worktrees/wt/"),
		"$tmp/plain/run/code_index.db",
		'a trailing slash does not change the answer');
	is(&subs::code_index_path_for_repo("$tmp/nothere/.worktrees/wt"),
		&subs::code_index_path(),
		'with no index at the root it falls back to the house index');
	is(&subs::code_index_path_for_repo("$tmp/elsewhere"),
		&subs::code_index_path(),
		'a repo with no built index falls back too');
};

# --- every registered project's primary refuses writes -------------------------
subtest 'a plain project primary refuses writes, its worktree does not' => sub {
	my $home = tempdir(CLEANUP => 1);
	my $primary = "$home/jawnos";
	my $plainproj = "$home/plainproj";
	my $make_repo = sub {
		my ($dir) = @_;
		make_path($dir);
		write_file("$dir/AGENTS.md", "# AGENTS.md fixture\n");
		write_file("$dir/.gitignore", "run/\n");
		my $git = sub { system('git', '-C', $dir, '-c', 'user.name=House', '-c', 'user.email=house@test', @_) == 0 };
		return $git->('init', '-q') && $git->('add', '-A') && $git->('commit', '-qm', 'base');
	};
	ok($make_repo->($primary), 'the fixture jawnos primary is a git repo') or return;
	ok($make_repo->($plainproj), 'the fixture plain primary is a git repo') or return;

	no warnings 'redefine';
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$home};
		return $p;
	};
	local *subs::coding_project_list = sub {
		return [
			{ name => 'jawnos', label => 'jawnos', path => $primary,
				base_ref => 'origin/working', kind => 'jawnos', test_command => '' },
			{ name => 'plainproj', label => 'plainproj', path => $plainproj,
				base_ref => 'HEAD', kind => 'plain', test_command => '' },
		];
	};
	my $repo_now = $plainproj;
	local *Manager::coding_repo = sub { $repo_now };
	local $subs::coding_repo_override = $plainproj;

	my $before = read_file("$plainproj/AGENTS.md");
	my $obs = Manager::coding_execute(undef, { action => 'write', path => 'AGENTS.md', content => "x\n" }, {}, {});
	like($obs, qr/read-only for agents/, 'a write to the plain primary is refused like the house primary');
	like($obs, qr/-b agent\/<task> HEAD/, 'and the recipe names that project\'s base ref');
	is(read_file("$plainproj/AGENTS.md"), $before, 'and nothing was written there');

	my $wt = "$plainproj/.worktrees/wt";
	make_path($wt);
	$repo_now = $wt;
	$subs::coding_repo_override = $wt;
	$obs = Manager::coding_execute(undef, { action => 'write', path => 'AGENTS.md', content => "x\n" }, {}, {});
	like($obs, qr/^wrote/, 'a write in the plain project\'s worktree is allowed');
	unlink "$wt/AGENTS.md";
};

# --- only the offered tools are named, and a repeat refusal stops the run ----
subtest 'a tool that is not offered is refused hard, and a second refusal stops the run' => sub {
	is(&subs::coding_task_phase('where is the sync cursor written?'), 'read',
		'a question is a read-only task');
	is(&subs::coding_task_phase('review the retry policy'), 'read',
		'a review is a read-only task');
	is(&subs::coding_task_phase('fix the help header'), 'write',
		'a fix is a write task');
	is(&subs::coding_task_phase('check the log and fix the crash'), 'write',
		'a task that says fix is a write task even when it also says check');
	is(&subs::coding_task_phase('add a Reset row'), 'write', 'a new row is a write task');
	is(&subs::coding_task_phase('audit the sync path'), 'read', 'an audit is a read-only task');
	is(&subs::coding_task_phase('compare the two retry paths'), 'read', 'a comparison is a read-only task');

	my $read = help::coding_prompt('sandbox', 'read');
	unlike($read, qr/\{"action":"write"/, 'a read-only prompt does not list write');
	unlike($read, qr/\{"action":"patch"/, 'nor patch');
	unlike($read, qr/\{"action":"commit"/, 'nor commit');
	unlike($read, qr/\{"action":"bump"/, 'nor bump');
	unlike($read, qr/\{"action":"agent"/, 'nor agent');
	unlike($read, qr/\{"action":"terminal"/, 'nor the terminal in sandbox');
	like($read, qr/\{"action":"read"/, 'it still lists read');
	like($read, qr/\{"action":"cat","path":"[^"]+","mode":"read"\}/, 'it lists cat in read mode');
	unlike($read, qr/\{"action":"cat"[^\n]*"mode":"(?:write|append)"/, 'not a write-mode cat example');
	like($read, qr/\{"action":"run"/, 'and the check tool');
	like($read, qr/\{"action":"done"/, 'and done');
	like($read, qr/This is a read-only task/, 'and says the task is read-only');
	like($read, qr/Sources beyond the code/, 'and maps the docs, help and repository index sources');
	like($read, qr/docs\/AGENTS-notes\.md/, 'naming the deep notes');
	like($read, qr/qa\/coding_night\/agent-index\.md/, 'and the generated repository map');
	like($read, qr/cannot be answered from the repo in Sandbox/,
		'and is honest that live data needs Guard or Off in Sandbox');
	# The write/ship guidance is absent too, so no named tool is unavailable.
	unlike($read, qr/Prefer patch to write/, 'the patch guidance is absent');
	unlike($read, qr/Definition of done/, 'so is the ship checklist');
	unlike($read, qr/finishing routine is/, 'and the finishing routine');

	my $write = help::coding_prompt('sandbox', 'write');
	like($write, qr/\{"action":"patch"/, 'a write task lists patch');
	like($write, qr/\{"action":"commit"/, 'and commit');
	like($write, qr/\{"action":"bump"/, 'and bump');
	unlike($write, qr/\{"action":"terminal"/, 'and never the terminal in sandbox');

	my $off = help::coding_prompt('off', 'read');
	like($off, qr/\{"action":"terminal"/, 'off adds the terminal even to a read-only task');

	# The refusal itself is terminal: it names what may be used and says not to
	# resend the verb, because a soft refusal is what produced the retry loop.
	my ($ok, $verb, $why) = &subs::coding_tool_gate({ action => 'write', path => 'x' },
		'sandbox', 'read');
	is($ok, 0, 'write is gated out of a read-only sandbox run');
	is($verb, 'write', 'the gate names the verb');
	like($why, qr/^STOP: write is not offered/, 'the refusal is hard');
	like($why, qr/You may use only: .*read/, 'and names the tools that may be used');
	like($why, qr/Do not send write again/, 'and tells the model not to resend it');
	unlike($why, qr/\bretry\b/i, 'it is not phrased as something to retry');

	($ok, $verb, $why) = &subs::coding_tool_gate({ action => 'read', path => 'x' },
		'sandbox', 'read');
	is($ok, 1, 'read is offered');

	($ok, $verb, $why) = &subs::coding_tool_gate({ action => 'cat', path => 'x', mode => 'read' },
		'sandbox', 'read');
	is($ok, 1, 'cat mode read is offered in a read-only task');
	($ok, $verb, $why) = &subs::coding_tool_gate({ action => 'cat', path => 'x', mode => 'append', content => 'x' },
		'sandbox', 'read');
	is($ok, 0, 'cat mode append is gated out of a read-only sandbox run');
	is($verb, 'cat', 'the gate names cat');
	like($why, qr/cat mode append is not offered/, 'the refusal names the mode');
	like($why, qr/cat mode read is a look/, 'and says read mode stays available');
	($ok, $verb, $why) = &subs::coding_tool_gate({ action => 'cat', path => 'x', mode => 'write', content => 'x' },
		'sandbox', 'write');
	is($ok, 1, 'cat mode write is offered in a write task');

	($ok, $verb, $why) = &subs::coding_tool_gate(
		{ actions => [ { action => 'read' }, { action => 'patch' } ] }, 'sandbox', 'read');
	is($ok, 0, 'a batch with an unoffered verb is refused whole');
	is($verb, 'patch', 'and names the offending verb');

	is_deeply([ sort keys %{ &subs::coding_tool_offers('sandbox', 'write') } ],
		[ sort qw(list read media cat grep git tests_for test locate help semantic write patch run
			agent bump commit land learn claim job team ask say done) ],
		'sandbox write offers the repo tools, never the terminal');
	ok(!&subs::coding_tool_offers('sandbox', 'read')->{'write'}, 'read offers no write');
	ok(&subs::coding_tool_offers('sandbox', 'read')->{'cat'}, 'read offers cat (read mode only)');
	ok(&subs::coding_tool_offers('off', 'read')->{'terminal'}, 'off offers the terminal');
	ok(!&subs::coding_tool_offers('off', 'read')->{'commit'}, 'read offers no commit even off');

	# The repeat guard: the same disallowed verb twice ends the run.
	my %seen;
	is(&subs::coding_tool_gate_record(\%seen, 'write'), 0, 'the first refusal counts');
	is($seen{'write'}, 1, 'once');
	is(&subs::coding_tool_gate_record(\%seen, 'write'), 1, 'the second refusal is the stop');
	like(&subs::coding_tool_stop_text('write'), qr/^I stopped: write is not available/,
		'the stop text says what it cannot do');
	like(&subs::coding_tool_stop_text('write'), qr/turn Access to Off/,
		'and names the way forward');

	# A refused `run` command (a whitelist miss) is the same loop in another
	# shape: it gets the hard text and counts.
	my $run_why = &subs::coding_tool_run_refusal(
		'refused: only perl -c, perl scripts/*, prove and read-only git are allowed here');
	like($run_why, qr/^STOP: that run command is not allowed/, 'a refused run command is hard');
	like($run_why, qr/Do not resend it/, 'and says not to resend it');
	is(&subs::coding_tool_run_refusal('wrote 12 bytes'), '', 'a normal answer is not a refusal');

	# The run loop wires the gate before dispatch, records the refusal and ends
	# the run on the second one.
	my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
	like($coding, qr/&subs::coding_tool_gate\(\$action, \$access, \$phase\)/,
		'the run gates each action against the mode and phase');
	like($coding, qr/&subs::coding_tool_gate_record\(\\%refused_verb, \$gate_verb\)/,
		'it counts the refused verb');
	like($coding, qr/&subs::coding_tool_gate_record\(\\%refused_verb, 'run'\)/,
		'and a refused run command counts the same way');
	like($coding, qr/my \$stopped_verb = '';/, 'each turn starts with no stop');
	like($coding, qr/\$stopped_verb = \$gate_verb if &subs::coding_tool_gate_record/,
		'the second refusal of the verb is the stop');
	like($coding, qr/\$step->\{'refused_tool'\}/, 'the step records the refused tool');
	like($coding, qr/\$state->\{'stop_reason'\} = 'refused twice: '/, 'the stop is on the run');
	like($coding, qr/\$final = &subs::coding_tool_stop_text\(\$stopped_verb\)/,
		'and the answer says what it cannot do');
	like($coding, qr/phase        => \$phase,/, 'the run record carries the phase');
};

# --- the run records the mode and the jawncode guard -----------------------
subtest 'the run record and the emitted registry' => sub {
	my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
	like($coding, qr/access\s+=> \$access,/, 'the run snapshot carries the mode');
	like($coding, qr/coding_await_terminal\(\$id, \$conversation, \$action, \$why, undef, \$ping_run\)/,
		'a destructive terminal step pauses the run');
	like($coding, qr/\$step->\{'terminal'\}/, 'the step keeps its terminal audit');
	like($coding, qr/command\s+=> &subs::coding_terminal_redact/, 'with the command masked');
	like($coding, qr/confirmed => \$terminal_confirmed \? 1 : 0/, 'and whether a person said yes');

	is(scalar @gb::coding_tools, 32, 'the coding-tool registry holds 32 rows');

	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, "$root/scripts/jawncode_emit_registry.pl", '--guard') };
	ok($pid, 'the emitter runs');
	if ($pid) {
		close $in;
		my $log = do { local $/; <$out> } // '';
		my $elog = do { local $/; <$err> } // '';
		waitpid($pid, 0);
		is($? >> 8, 0, 'the jawncode guard is green') or diag($log . $elog);
	}
};

# --- the offer: a plain project is told to use its own locators --------------
subtest 'a plain project is offered its own locators' => sub {
	my $part = source('lib/JawnOS/Manager/Part29.pm');
	like($part, qr/This folder carries its own locators/,
		'the prompt names the folder as the owner of its locators');
	like($part, qr{scripts/where\.pl <name>}, 'where.pl answers a named symbol');
	like($part, qr{scripts/code_index\.pl --query}, "code_index.pl ranks the person's words");
	like($part, qr/Ask them before grep/, 'and both come before grep');
};

# --- a plain project falls back instead of the house scripts -------------------
subtest 'a plain project falls back instead of the house scripts' => sub {
	my %settings;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($o) = @_; return $settings{ $o->{'setting'} }; };
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$settings{ $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$ENV{'HOME'} // '/tmp'};
		return $p;
	};
	local *subs::format_name = sub { my ($s) = @_; $s =~ s/_/ /g; return ucfirst $s; };
	local *subs::device_setter = sub { 'local' };
	local *subs::misc_setting_list = sub { {} };

	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/AGENTS.md", "# AGENTS.md fixture\n");
	write_file("$dir/Makefile", "test:\n\t\@echo plain-test-ran\n");
	write_file("$dir/x.js", "console.log('before');\n");
	ok(system('git', '-C', $dir, 'init', '-q') == 0, 'the fixture plain project is a git repo') or return;
	ok(system('git', '-C', $dir, 'config', 'user.name', 'Plain Test') == 0
		&& system('git', '-C', $dir, 'config', 'user.email', 'plain@test') == 0,
		'with a local git identity for its commit');
	ok(system('git', '-C', $dir, 'add', '-A') == 0
		&& system('git', '-C', $dir, 'commit', '-qm', 'base') == 0,
		'with its tree committed');

	my $rec = &subs::coding_project_save({ name => 'plainproj', path => $dir,
		kind => 'plain', test_command => 'make test' });
	ok($rec, 'the fixture registers as a plain project with a test command') or return;
	is($rec->{'kind'}, 'plain', 'as a plain project');

	local *Manager::coding_repo = sub { $dir };
	local $subs::coding_repo_override = $dir;

	my $out = act({ action => 'tests_for', paths => ['x.js'] });
	like($out, qr/plain-test-ran/, 'tests_for runs the registered test command');
	unlike($out, qr/tests_for\.pl|No such file|Can't open/, 'and not the missing house picker');

	$out = act({ action => 'test', files => ['x.js'] });
	like($out, qr/plain-test-ran/, 'test runs the registered test command');
	unlike($out, qr/refused: test only runs files under t\//, 'and does not demand t/ files');

	is(act({ action => 'help', app => 'ide' }), '(no app help in this project)',
		'help says there is no app help here');
	is(act({ action => 'bump' }), 'no version bump in this project - skipped',
		'bump is skipped here');

	write_file("$dir/x.js", "console.log('after');\n");
	$out = Manager::coding_execute(undef, { action => 'commit', message => 'plain change' },
		{ 'x.js' => 1 }, { run => undef });
	like($out, qr/plain change/, 'the commit succeeds in the plain project');
	my $subject = `git -C "$dir" log -1 --format=%s`;
	$subject = '' unless defined $subject;
	chomp $subject;
	unlike($subject, qr/^v\d+\.\d+\.\d+ -/, 'the commit message carries no house version prefix');
	like($subject, qr/plain change/, 'and carries the given message');
};

done_testing();
