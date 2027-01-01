#!/usr/bin/perl
package Manager;

# manager_agent_host: the peer half of the coding-agent host rail. A local
# Manager that has chosen a remote host calls these routes over the signed peer
# rail; the host owns the repo, the worktree, the model calls and the run. Every
# action is gated exactly like POST /manager/crew/job: load the caller's
# remote_machines row, require a pinned key, a valid signature and the Trusted
# rung, else 403. The routes are in lib/JawnOS/Routes/manager_agent_host.pm.
# The package is Manager, so unqualified calls to its helpers work as they do in
# the other controller parts.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

# POST /manager/agent/host/steer
# A word to a run the host is already working. The note waits for the step in
# progress, then the run's own loop reads it as a user turn before the next
# model call - the peer half of POST /manager/coding/steer.
sub action_41216 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $id = $c->param('id') // '';
	my $text = $c->param('text') // '';
	unless ($id =~ /^[0-9]+$/) {
		my $current = &subs::coding_run_current($c->param('conversation') || 'coding');
		$id = $current->{'run'} // '';
	}
	unless ($id =~ /^[0-9]+$/ && &subs::coding_run_steer($id, $text)) {
		$c->render(json => { ok => 0, error => 'no run to steer' });
		return;
	}
	$c->render(json => { ok => 1, run => $id + 0 });
}

# GET /manager/agent/host/hosts
sub action_41201 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	$c->render(json => { hosts => &subs::agent_host_rows() });
}

# POST /manager/agent/host/heal
# The host enforces its own model setting, so this route never looks for a
# local model: the point of a remote host is that the laptop has none. The
# caller may carry the conversation's model and thinking choices; they land in
# this host's settings before the run is queued, so the host runs what the
# person chose on the device they are holding.
sub action_41202 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $task = $c->param('task') // '';
	$task =~ s/^\s+|\s+$//g;
	unless (length $task) { $c->render(json => { error => 'Tell me what to change.' }); return; }
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	# A Pen handoff carries the room its answer belongs in; the run's worker
	# files the finished answer back there (the row syncs to the other devices).
	my $pen_uuid = $c->param('pen_uuid') // '';
	$pen_uuid =~ s/[^A-Za-z0-9_-]//g;
	my %set;
	foreach my $key (qw(model thinking thinking_level folder access auto_approve)) {
		my $value = $c->param($key);
		$set{$key} = $value if defined $value;
	}
	&subs::coding_conversation_config_set($conversation, \%set) if scalar keys %set;
	my $run = eval { &subs::coding_run_enqueue($task, $conversation, undef, $pen_uuid) };
	unless ($run) {
		my $why = $@ || 'the coding queue could not be written';
		$why =~ s/\s+/ /g;
		$c->render(json => { error => 'Could not queue the run: ' . $why });
		return;
	}
	&subs::agent_host_relay_subscribe($run, $signatorial) if $signatorial;
	$c->render(json => { ok => 1, run => $run, conversation => $conversation, queued => 1 });
}

# POST /manager/agent/host/wake
# A gateway's idle-push wake forwarded to the machine that owns the thread: the
# peer enqueues a new observation run for an idle house Coding thread addressed
# by a team assign (the peer half of coding_team_wake_tick's forward). An
# in-flight run answers skipped=in_flight, never interrupted; a host with no
# model for the conversation answers skipped=no_model.
sub action_41220 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $conversation = $c->param('conversation') // '';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	unless (length $conversation) { $c->render(json => { ok => 0, error => 'conversation required' }); return; }
	my $task = $c->param('task') // '';
	$task =~ s/^\s+|\s+$//g;
	$task = substr($task, 0, 8000);
	$task = 'You have a team assignment waiting. Read your team mailbox and act.' unless length $task;
	my $cur = &subs::coding_run_current($conversation);
	my $state = $cur->{'state'} // '';
	if ($state eq 'queued' || $state eq 'active' || $state eq 'thinking'
		|| $state eq 'subagents' || $state eq 'awaiting_approval') {
		$c->render(json => { ok => 1, skipped => 'in_flight', run => ($cur->{'run'} // 0), conversation => $conversation });
		return;
	}
	my $cfg = &subs::coding_conversation_config($conversation);
	if (!length($cfg->{'model'} // '')) {
		$c->render(json => { ok => 1, skipped => 'no_model', conversation => $conversation });
		return;
	}
	my $run = eval { &subs::coding_run_enqueue($task, $conversation, undef, '') };
	unless ($run) {
		my $why = $@ || 'the coding queue could not be written';
		$why =~ s/\s+/ /g;
		$c->render(json => { ok => 0, error => $why, conversation => $conversation });
		return;
	}
	$c->render(json => { ok => 1, run => $run, conversation => $conversation, queued => 1 });
}

# GET /manager/agent/host/run
sub action_41203 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $id = $c->param('id') // '';
	my $view;
	if ($id =~ /^[0-9]+$/) { $view = &subs::coding_run_view($id, { from => $c->param('from') }); }
	else {
		my $conversation = $c->param('conversation') || 'coding';
		$view = &subs::coding_run_current($conversation);
	}
	my $run = $view->{'run'} // 0;
	if ($run && $signatorial && ($view->{'state'} // '') !~ /^(?:finished|failed|stale|none)$/) {
		&subs::agent_host_relay_subscribe($run, $signatorial);
	}
	$c->render(json => $view);
}

# POST /manager/agent/host/cancel
sub action_41204 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $id = $c->param('id') // '';
	my $slot = $c->param('slot') // '';
	unless ($id =~ /^[0-9]+$/) {
		my $conversation = $c->param('conversation') || 'coding';
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	if ($slot =~ /^[0-9]+$/) {
		unless ($id =~ /^[0-9]+$/ && &subs::coding_child_cancel($id, $slot)) {
			$c->render(json => { ok => 0, error => 'no such subagent' });
			return;
		}
		$c->render(json => { ok => 1, run => $id + 0, slot => $slot + 0 });
		return;
	}
	unless ($id =~ /^[0-9]+$/ && &subs::coding_run_cancel($id)) {
		$c->render(json => { ok => 0, error => 'no such run' });
		return;
	}
	&subs::agent_host_relay_subscribe($id, $signatorial) if $signatorial;
	$c->render(json => { ok => 1, run => $id + 0 });
}

# POST /manager/agent/host/approve
sub action_41205 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $id = $c->param('id') // '';
	unless ($id =~ /^[0-9]+$/) {
		my $conversation = $c->param('conversation') || 'coding';
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	my $state = $id =~ /^[0-9]+$/ ? &subs::coding_run_state_load($id) : {};
	unless (ref $state eq 'HASH' && ($state->{'state'} // '') eq 'awaiting_approval') {
		$c->render(json => { error => 'no run awaiting approval' });
		return;
	}
	unless (&subs::coding_worker_alive()) {
		$c->render(json => { error => 'the background coding process is not running, so nothing would take the answer' });
		return;
	}
	&subs::coding_verdict_set($id, 'approve');
	&subs::agent_host_relay_subscribe($id, $signatorial) if $signatorial;
	$c->render(json => { ok => 1 });
}

# POST /manager/agent/host/reject
sub action_41206 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $id = $c->param('id') // '';
	unless ($id =~ /^[0-9]+$/) {
		my $conversation = $c->param('conversation') || 'coding';
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	my $state = $id =~ /^[0-9]+$/ ? &subs::coding_run_state_load($id) : {};
	unless (ref $state eq 'HASH' && ($state->{'state'} // '') eq 'awaiting_approval') {
		$c->render(json => { error => 'no run awaiting approval' });
		return;
	}
	unless (&subs::coding_worker_alive()) {
		$c->render(json => { error => 'the background coding process is not running, so nothing would take the answer' });
		return;
	}
	&subs::coding_verdict_set($id, 'reject');
	&subs::agent_host_relay_subscribe($id, $signatorial) if $signatorial;
	$c->render(json => { ok => 1 });
}

# POST /manager/agent/host/forget
sub action_41207 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	coding_conversation_save($conversation, []);
	&subs::coding_conversation_epoch_bump($conversation);
	&agent_registry_note('coding', $conversation, []);
	$c->render(json => { ok => 1, conversation => $conversation });
}

# GET /manager/agent/host/thread
sub action_41208 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	my $turns = $kind eq 'coding' ? coding_conversation_load($name) : guide_conversation_load($name);
	my ($row) = grep { ($_->{'kind'} || '') eq $kind && ($_->{'name'} || '') eq $name } @{ &agent_registry() };
	my $config = $kind eq 'coding' ? &subs::coding_conversation_config($name) : undef;
	$c->render(json => { kind => $kind, name => $name, title => ($row ? ($row->{'title'} || '') : ''), transcript => $turns, config => $config, defaults => &subs::coding_defaults_get() });
}

# GET /manager/agent/host/agents
# The host's own conversation registry, shaped like the local list's rows so a
# gateway can merge it without translating. A coding row carries its latest run
# state; a guide row is always 'none'. `host` is this machine's identity, left
# '' when the identity is not established yet - the merging list fills the
# default host. No model is required here: the peer gate is the only condition.
sub action_41209 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	&agent_registry_adopt();
	my $me = &subs::agent_host_sig();
	my @out;
	foreach my $r ( @{ &agent_registry() } ) {
		my $kind = (($r->{'kind'} || '') eq 'coding' ? 'coding' : 'guide');
		my $name = ($r->{'name'} || '');
		my $state = 'none';
		$state = (&subs::coding_run_current($name)->{'state'} // 'none') if $kind eq 'coding';
		push @out, {
			kind => $kind,
			name => $name,
			title => ($r->{'title'} || $r->{'name'} || ''),
			turns => ($r->{'turns'} || 0) + 0,
			preview => ($r->{'preview'} || ''),
			updated => ($r->{'updated'} || $r->{'created'} || 0),
			state => $state,
			host => $me,
			archived => ($kind eq 'coding' ? &subs::coding_conversation_archived($name) : 0),
			uuid => ($r->{'uuid'} // ''),
		};
	}
	@out = sort { ($b->{'updated'} || 0) <=> ($a->{'updated'} || 0) } @out;
	$c->render(json => { agents => \@out });
}

# POST /manager/agent/host/archive
# A gateway archived or restored a conversation that lives on this host. The
# flag is house-wide here too, so the same thread reads the same way wherever it
# is opened.
sub action_41210 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { error => 'no such conversation' }) unless length $name;
	my $archived = ($c->param('archived') // '') =~ /^(?:1|on|yes|true)$/i ? 1 : 0;
	if ($kind eq 'coding') { $archived = &subs::coding_conversation_archived_set($name, $archived); }
	else { &subs::setting_setter({ app => '__president', setting => 'agent_archived_guide_' . $name, value => $archived, device => 'all' }); }
	$c->render(json => { ok => 1, kind => $kind, name => $name, archived => $archived });
}

# POST /manager/agent/host/delete
sub action_41211 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { error => 'no such conversation' }) unless length $name;
	&subs::coding_conversation_delete_local($kind, $name);
	$c->render(json => { ok => 1, kind => $kind, name => $name });
}

# POST /manager/agent/host/config
# The gateway changed a conversation's model, thinking switch or level. The run
# happens here, so the choice is stored here before the next task arrives.
sub action_41212 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my %set;
	foreach my $key (qw(model thinking thinking_level folder access auto_approve)) {
		my $value = $c->param($key);
		$set{$key} = $value if defined $value;
	}
	# '__defaults__' saves this host's IDE defaults (the layer a new thread
	# here starts from), not a conversation's choices; checked on the raw
	# param before any per-conversation write, mirroring the gateway route.
	if ((($c->param('conversation') // '') eq '__defaults__')) {
		my $defaults = &subs::coding_defaults_set(\%set);
		$c->render(json => { ok => 1, defaults => $defaults, config => { %{$defaults}, thinks => (&subs::coding_model_thinks($defaults->{'model'}) ? 1 : 0) }, host => 'local' });
		return;
	}
	my $config = &subs::coding_conversation_config_set($conversation, \%set);
	$c->render(json => { ok => 1, config => $config });
}

# POST /manager/agent/host/relay
# A host broadcasts one live coding frame here; this gateway re-sends it on its
# own websocket so a phone or tablet watching a run hosted elsewhere gets the
# same ordered frames as the host's own page. The sender must be the host this
# gateway routes that conversation to, so a trusted peer cannot paint another
# machine's thread.
sub action_41213 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $raw = $c->param('frame') // '';
	my $in = eval { decode_json($raw) };
	unless (ref $in eq 'HASH') { $c->render(json => { ok => 0, error => 'a frame is required' }); return; }
	my $conversation = defined $in->{'coding_conversation'} ? "$in->{'coding_conversation'}" : '';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { ok => 0, error => 'no conversation' }) unless length $conversation;
	my $host = &subs::agent_host_for($conversation);
	return $c->render(json => { ok => 0, error => 'not that host' }) unless length $host && $host eq $signatorial;
	my $run = $in->{'coding_run'} // 0;
	return $c->render(json => { ok => 0, error => 'no run' }) unless "$run" =~ /^[0-9]+$/;
	my %frame = (
		coding_run          => $run + 0,
		coding_conversation => $conversation,
		coding_relay        => 1,
		coding_host         => $signatorial,
	);
	foreach my $key (qw(coding_seq coding_state coding_updated coding_step_start coding_steps_len coding_final coding_version coding_error coding_title coding_land_pending coding_worktree coding_tokens_in coding_tokens_out coding_tokens_cached coding_cache_rate coding_conversation_tokens_in coding_conversation_tokens_out coding_phase coding_stop_reason coding_access)) {
		$frame{$key} = $in->{$key} if defined $in->{$key};
	}
	$frame{'coding_current'} = $in->{'coding_current'} if ref $in->{'coding_current'} eq 'HASH';
	$frame{'coding_pending_commit'} = $in->{'coding_pending_commit'} if ref $in->{'coding_pending_commit'} eq 'HASH';
	$frame{'coding_pending_terminal'} = $in->{'coding_pending_terminal'} if ref $in->{'coding_pending_terminal'} eq 'HASH';
	$frame{'coding_access'} = $in->{'coding_access'} if defined $in->{'coding_access'};
	$frame{'coding_land'} = $in->{'coding_land'} if ref $in->{'coding_land'} eq 'HASH';
	if (ref $in->{'coding_steps'} eq 'ARRAY') {
		my @steps = @{ $in->{'coding_steps'} };
		splice(@steps, 20) if @steps > 20;
		$frame{'coding_steps'} = \@steps;
	}
	&Websocket::send('server', \%frame);
	$c->render(json => { ok => 1 });
}

# POST /manager/agent/host/claims
# The host owns the claim job files (a laptop's claim board is relayed from
# here). A job-scoped claim action relayed here runs against this checkout's
# board: the job read, prompt build, ready slices, slice thread start and link.
# A Teams-board action (team create, worker add/remove, move, leader, delete,
# close, assign, play, stop, prompt, queue, report, feedback) is dispatched to
# its own controller action on this checkout, so the laptop's board and its
# writes always land on the machine that owns the board. no_relay keeps a peer
# action from bouncing back; store_host records this machine's signatorial on
# the thread for the gateway that asked.
sub action_41221 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $op = $c->param('op') // '';
	my $id = $c->param('id') // '';
	my $me = &subs::agent_host_sig();
	if ($op eq 'job') {
		my $ans = eval { &subs::intelligence_claim_job($id, no_relay => 1) } || { ok => 0, error => 'The job could not be read.' };
		$c->render(json => $ans);
		return;
	}
	if ($op eq 'prompt') {
		my $ans = eval { &subs::intelligence_claim_prompt($id, no_relay => 1) } || { ok => 0, error => 'The prompt could not be built.' };
		$c->render(json => $ans);
		return;
	}
	if ($op eq 'ready') {
		my $ans = eval { &subs::intelligence_claim_ready_slices($id, no_relay => 1) } || { ok => 0, error => 'The ready slices could not be read.' };
		$c->render(json => $ans);
		return;
	}
	if ($op eq 'vote') {
		my $vote = $c->param('vote') // '';
		my $ans = eval { &subs::intelligence_claim_job_vote($id, $vote, no_relay => 1) } || { ok => 0, error => 'could not save the vote' };
		$c->render(json => $ans);
		return;
	}
	if ($op eq 'delete') {
		my $ans = eval { &subs::intelligence_claim_job_delete($id, no_relay => 1) } || { ok => 0, error => 'could not remove the job' };
		$c->render(json => $ans);
		return;
	}
	my %opts = ( no_relay => 1 );
	if ($op eq 'thread') {
		$opts{'store_host'} = $me if length $me;
		my $prompt = $c->param('prompt');
		$opts{'prompt'} = $prompt if defined $prompt && length $prompt;
		my $source = $c->param('source') // '';
		$source =~ s/[^A-Za-z0-9_-]//g;
		$opts{'source'} = $source if length $source;
		my $host = $c->param('host') // '';
		$host =~ s/^\s+|\s+$//g;
		$opts{'host'} = $host if length $host;
		my $team = $c->param('team') // '';
		$team =~ s/[^A-Za-z0-9_-]//g;
		$opts{'team'} = $team if length $team;
		my $agent = $c->param('agent') // '';
		$agent =~ s/[^A-Za-z0-9_-]//g;
		$opts{'agent'} = $agent if length $agent;
		my %config;
		for my $key (qw(model thinking thinking_level folder access auto_approve)) {
			my $value = $c->param($key);
			$config{$key} = $value if defined $value;
		}
		$opts{'config'} = \%config if scalar keys %config;
		my $ans = eval { &subs::intelligence_claim_thread_start($id, %opts) } || { ok => 0, error => 'The coding thread could not be started.' };
		$c->render(json => $ans);
		return;
	}
	if ($op eq 'link') {
		my $conversation = $c->param('conversation') // '';
		$conversation =~ s/[^A-Za-z0-9_-]//g;
		my $host = $c->param('host') // '';
		$host =~ s/^\s+|\s+$//g;
		$host = $me if !length $host || lc($host) eq 'local';
		$opts{'conversation'} = $conversation if length $conversation;
		$opts{'host'} = $host if length $host;
		my $prompt = $c->param('prompt');
		$opts{'prompt'} = $prompt if defined $prompt && length $prompt;
		my $agent = $c->param('agent') // '';
		$agent =~ s/[^A-Za-z0-9_-]//g;
		$opts{'agent'} = $agent if length $agent;
		my $ans = eval { &subs::intelligence_claim_thread_link($id, %opts) } || { ok => 0, id => $id, error => 'The slice thread could not be linked.' };
		$c->render(json => $ans);
		return;
	}
	if ($op eq 'ready_start') {
		my $raw = $c->param('slices') // '';
		my $slices = eval { decode_json($raw) };
		unless (ref $slices eq 'ARRAY') {
			$c->render(json => { ok => 0, error => 'slices must be a JSON list' }, status => 400);
			return;
		}
		$opts{'store_host'} = $me if length $me;
		my $source = $c->param('source') // '';
		$source =~ s/[^A-Za-z0-9_-]//g;
		$opts{'source'} = $source if length $source;
		my $host = $c->param('host') // '';
		$host =~ s/^\s+|\s+$//g;
		$opts{'host'} = $host if length $host;
		my $team = $c->param('team') // '';
		$team =~ s/[^A-Za-z0-9_-]//g;
		$opts{'team'} = $team if length $team;
		my %config;
		for my $key (qw(model thinking thinking_level folder access auto_approve)) {
			my $value = $c->param($key);
			$config{$key} = $value if defined $value;
		}
		$opts{'config'} = \%config if scalar keys %config;
		my $ans = eval { &subs::intelligence_claim_ready_start($id, $slices, %opts) } || { ok => 0, error => 'The ready slices could not be started.' };
		$c->render(json => $ans);
		return;
	}
	# Team and board writes are the same controller actions the browser calls;
	# they read their form parameters from this request, so the relayed client
	# gets the action's own JSON answer and status back.
	my %team_ops = (
		team_assign       => 'action_92024',
		team_return       => 'action_92025',
		team_move         => 'action_92026',
		team_leader       => 'action_92027',
		team_create       => 'action_92029',
		peasant_register  => 'action_92030',
		team_delete       => 'action_92032',
		peasant_remove    => 'action_92033',
		team_close        => 'action_92034',
		team_assign_job   => 'action_92035',
		team_assignment   => 'action_92036',
		teams_list        => 'action_92037',
		team_queue        => 'action_92038',
		team_play         => 'action_92039',
		team_stop         => 'action_92040',
		claim_report      => 'action_92041',
		feedback_job      => 'action_92042',
		feedback_status   => 'action_92043',
		team_prompt       => 'action_92044',
		team_close_check  => 'action_92045',
		claim_message     => 'action_92046',
		claim_person_messages => 'action_92047',
		claim_person_seen => 'action_92048',
	);
	if (my $action = $team_ops{$op}) {
		my $code = Manager->can($action);
		if ($code) {
			# Name the relayed board write and who sent it, so a later "did the
			# host get it?" question is answered from the host's own log (job
			# 00001341).
			eval {
				$c->app->log->info('agent host claims op=' . $op . ' from=' . (defined $signatorial && length $signatorial ? $signatorial : 'unknown'));
			};
			$code->($c);
			return;
		}
	}
	$c->render(json => { ok => 0, error => 'unknown claim operation' });
}

# POST /manager/agent/host/land
# The run lives here, so its worktree does too: the local panel forwards this
# press, and the branch is queued from the machine that made it.
sub action_41214 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $id = $c->param('id') // '';
	unless ($id =~ /^[0-9]+$/) {
		my $conversation = $c->param('conversation') || 'coding';
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	unless ($id =~ /^[0-9]+$/) {
		$c->render(json => { ok => 0, error => 'no such run' });
		return;
	}
	$c->render(json => &subs::coding_land_run($id));
}

# POST /manager/agent/host/compact
# The thread lives here, so its transcript does too: the local pane forwards the
# press and the summary is written on the machine that owns the conversation.
sub action_41215 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $conversation = $c->param('conversation') || 'coding';
	$c->render(json => &subs::coding_conversation_compact($conversation));
}

# POST /manager/agent/host/exec
# Console access on this host for a coding conversation running elsewhere. The
# caller's access mode and its person-confirmed flag ride along: Sandbox is
# refused, and a Guard destructive command needs confirmed=1 (the caller staged
# it for the person's yes before forwarding).
sub action_41217 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $command = $c->param('command') // '';
	$command = "$command";
	$command =~ s/^\s+|\s+$//g;
	my $access = lc($c->param('access') // '');
	$access = ($access eq 'off' || $access eq 'guard') ? $access : 'sandbox';
	if ($access eq 'sandbox' || !length $command) {
		$c->render(json => { ok => 0, error => 'remote console needs Off or Guard access and a command' });
		return;
	}
	if (length($command) > 16384) {
		$c->render(json => { ok => 0, error => 'that command is longer than 16384 characters' });
		return;
	}
	if ($command =~ /^&/) {
		$c->render(json => { ok => 0, error => 'a leading & is not a command' });
		return;
	}
	my $confirmed = ($c->param('confirmed') // '') =~ /^(?:1|on|yes|true)$/i ? 1 : 0;
	if ($access eq 'guard' && !$confirmed && length(&subs::coding_terminal_destructive($command))) {
		$c->render(json => { ok => 0, error => 'that command could destroy something and was not confirmed by the person' });
		return;
	}
	my $timeout = $c->param('timeout') // 60;
	$timeout = 60 unless defined $timeout && "$timeout" =~ /^\d+$/;
	$timeout += 0;
	$timeout = 300 if $timeout > 300;
	$timeout = 1 if $timeout < 1;
	my $cwd = &subs::home('~/jawnos');
	$cwd = &subs::home('~') unless -d $cwd;
	my $out = eval {
		&subs::run_command('terminal', $command, undef, {
			terminal => 1,
			capture  => 1,
			cwd      => (length $cwd ? $cwd : undef),
			warranty => $timeout . 's',
		});
	};
	$out = '' unless defined $out;
	$c->render(json => { ok => 1, output => $out });
}

# POST /manager/agent/host/screen
# A screenshot of this host's display, shrunk to WebP, for the caller's Vision
# role to read. The caller names an optional display (:0); the host's own
# session display is found when it is omitted.
sub action_41218 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $display = $c->param('display') // '';
	$display = "$display";
	my $grab = eval { &subs::coding_screen_grab({ display => $display }) };
	$grab = { ok => 0, error => 'screen capture failed on the peer' } unless ref $grab eq 'HASH';
	$c->render(json => $grab);
}

# POST /manager/agent/host/webui
# This host's JawnOS WebUI diagnostics: browser JS fatals and log tails
# (mode=errors|logs), a live headless Chromium probe (mode=probe), a fast DOM
# snapshot with optional selector/text (mode=dom) or the real page snapshot
# (mode=live), including a screenshot grab for the caller's Vision role when a
# probe takes one. Read-only.
sub action_41219 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $report = eval {
		&subs::coding_webui_report({
			mode    => scalar($c->param('mode') // 'errors'),
			lines   => scalar($c->param('lines') // ''),
			grep    => scalar($c->param('grep') // ''),
			path    => scalar($c->param('path') // ''),
			seconds => scalar($c->param('seconds') // ''),
			selector => scalar($c->param('selector') // ''),
			text    => scalar($c->param('text') // ''),
		})
	};
	$report = { ok => 0, error => 'webui diagnostics failed on the peer' } unless ref $report eq 'HASH';
	$c->render(json => $report);
}

1;
