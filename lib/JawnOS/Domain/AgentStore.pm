package subs;

# AgentStore: the durable main-DB home of coding and guide conversations and of
# coding runs (agentic mode, phase 5). Loaded on demand by
# lib/JawnOS/Domain/Loader.pm.
#
# Before this, a conversation lived in one `settings` blob and a run lived in
# `coding_run_<id>`. The blob truncated to 20 turns, an old run's steps vanished
# with it, and a conversation could not be read as rows. These tables keep up to
# 200 turns per conversation and every step of every run, while the live run
# snapshot and the old settings stay in place: the panel keeps polling the
# snapshot, and an unmigrated or malformed database falls back to the settings.
#
# Nothing here may take the IDE down. Every table read and write is inside an
# eval; a missing table answers "unavailable" and logs one line, and the caller
# (Part29 / Coding) keeps the settings path it used before.
use strict;
use warnings;
no warnings 'uninitialized';

use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(decode_json encode_json);

# How many turns one conversation keeps. The model context is bounded separately
# (Coding.pm keeps the last 40 for a prompt); the store is the long memory.
our $agent_store_turn_cap = 200;

# Memos: the migration runs once per process, and a failed table check is not
# retried on every request (a boot that had no table also had no rows to lose).
our $agent_store_ready;
our $agent_store_available;
our $agent_store_columns_checked;
our %agent_store_logged;

# True once the four tables exist and the old settings have been migrated. A
# setting written after the migration short-circuits the check; an unmigrated
# database starts the one-way copy exactly once.
sub agent_store_ready {
	return 1 if $agent_store_ready;
	my $flag = eval {
		&subs::setting_grabber({ app => '__president', setting => 'agent_store_migrated' });
	};
	if (defined $flag && length "$flag" && "$flag" ne '0') {
		# The marker says the copy happened, not that the tables survived a later
		# restore. One memoised probe per process keeps a missing table on the
		# settings fallback instead of silently losing a save.
		return 1 if &agent_store_available();
		return 0;
	}
	return 0 unless &agent_store_available();
	my $ok = eval { &agent_store_migrate(); 1 };
	unless ($ok) {
		&_agent_store_log('migration failed: ' . &_agent_store_reason($@));
		return 0;
	}
	$agent_store_ready = 1;
	return 1;
}

# Whether the four tables can be read at all. The probe touches rows, because a
# missing table only fails when the result is consumed. A negative answer is
# memoised too: nothing in a running process creates the table afterwards, and
# retrying four failing reads on every request would be worse than the fallback.
sub agent_store_available {
	return 1 if $agent_store_available;
	return 0 if defined $agent_store_available;
	foreach my $table (qw(agent_conversation agent_turn agent_run agent_step)) {
		my $ok = eval { &subs::db_select($table)->hashes; 1 };
		unless ($ok) {
			&_agent_store_log('table ' . $table . ' unavailable: ' . &_agent_store_reason($@));
			$agent_store_available = 0;
			return 0;
		}
	}
	$agent_store_available = 1;
	&_agent_store_ensure_columns();
	return 1;
}

# A live database can predate a column the current code writes. `agent_run`
# gained a uuid the same way the other three tables already had one: every
# db_insert adds it. A database restored or carried across a version bump kept
# the old shape, so the durable run write failed on every step while the live
# settings snapshot still worked. Add the column once, in place.
sub _agent_store_ensure_columns {
	return 1 if $agent_store_columns_checked;
	$agent_store_columns_checked = 1;
	my $columns = eval { &subs::db_query('pragma table_info(agent_run)') };
	my @names = $columns ? eval { map { $_->{'name'} // '' } @{ $columns->hashes } } : ();
	return 1 if grep { defined $_ && $_ eq 'uuid' } @names;
	eval { &subs::db_query('alter table agent_run add column uuid VARCHAR(255)') };
	&_agent_store_log('agent_run uuid migration failed: ' . &_agent_store_reason($@)) if $@;
	return 1;
}

# One conversation's turns, oldest first: the shape the chat renderer and the
# model context already use. An unavailable table answers undef so the caller
# can fall back to the setting; an empty conversation answers [].
sub agent_store_turns {
	my ($kind, $name) = @_;
	$kind = &_agent_store_kind($kind);
	$name = &_agent_store_name($name);
	return undef unless length $name;
	return undef unless &agent_store_ready();
	my $results = eval { &subs::db_select('agent_turn', undef, { kind => $kind, name => $name }) };
	return undef unless $results;
	my $raw = eval { $results->hashes } || [];
	my @indexed = map { { row => $raw->[$_], seq => $_ } } 0 .. $#{$raw};
	@indexed = sort {
		($a->{'row'}{'created_at'} // '') cmp ($b->{'row'}{'created_at'} // '')
			|| $a->{'seq'} <=> $b->{'seq'}
	} @indexed;
	return [ map {
		my $r = $_->{'row'};
		{
			role       => ($r->{'role'} // 'user'),
			content    => ($r->{'content'} // ''),
			run_id     => ($r->{'run_id'} // ''),
			warranty   => ($r->{'warranty'} // ''),
			created_at => ($r->{'created_at'} // ''),
		}
	} @indexed ];
}

# Replace a conversation's turns with $rows, keeping the newest 200, and upsert
# its registry row. Returns false when the tables are unavailable, which is the
# caller's signal to write the old setting instead. The uuids are stable so a
# retried save cannot duplicate a row.
sub agent_store_save_turns {
	my ($kind, $name, $rows) = @_;
	$kind = &_agent_store_kind($kind);
	$name = &_agent_store_name($name);
	return 0 unless length $name;
	return 0 unless &agent_store_ready();
	my $ok = eval { &_agent_store_turns_write($kind, $name, $rows, {}); 1 };
	return $ok ? 1 : 0;
}

# The agent list's rows, shaped exactly like the old `agent_conversations`
# setting: kind, name, title, preview, turns, updated, created, host. undef when
# the table is unavailable; [] when it is available and empty.
sub agent_store_registry {
	return undef unless &agent_store_ready();
	my $results = eval { &subs::db_select('agent_conversation') };
	return undef unless $results;
	my $raw = eval { $results->hashes } || [];
	my @rows = map {
		{
			kind    => ($_->{'kind'} // 'coding'),
			name    => ($_->{'name'} // ''),
			title   => ($_->{'title'} // ''),
			preview => ($_->{'preview'} // ''),
			turns   => (defined $_->{'turns'} && $_->{'turns'} =~ /^\d+$/ ? $_->{'turns'} + 0 : 0),
			updated => ($_->{'updated_at'} // ''),
			created => ($_->{'created_at'} // ''),
			host    => ($_->{'host'} // ''),
		}
	} @{$raw};
	@rows = sort {
		($b->{'updated'} // '') <=> ($a->{'updated'} // '')
			|| ($a->{'name'} // '') cmp ($b->{'name'} // '')
	} @rows;
	return \@rows;
}

# Note a conversation without rewriting its turns: the caller has just saved
# them. The title is the caller's when it has one; otherwise it is kept, and a
# Manager call may name a fresh thread with the same small model call the chat
# uses. A non-Manager caller (a test, a job) simply keeps the empty title and
# lets Part29 do the naming.
sub agent_store_registry_note {
	my ($kind, $name, $turns, $title) = @_;
	$kind = &_agent_store_kind($kind);
	$name = &_agent_store_name($name);
	return {} unless length $name;
	return {} unless &agent_store_ready();
	my $list = ref $turns eq 'ARRAY' ? $turns : [];
	my @list = @{$list};
	@list = @list[-$agent_store_turn_cap .. -1] if scalar @list > $agent_store_turn_cap;
	my ($first, $last) = &_agent_store_turns_summary(\@list);
	my $existing = &_agent_store_conversation_row($kind, $name) || {};
	my $chosen = (defined $title && length $title) ? $title : ($existing->{'title'} // '');
	if (!length $chosen && length $first && defined &Manager::agent_title) {
		$chosen = eval { Manager::agent_title($kind, $first) } // '';
	}
	if (!length $chosen && length $first) {
		# The same cut the model-free thread names use.
		$chosen = $first;
		$chosen =~ s/^(.{0,32})\b.*$/$1/;
		$chosen =~ s/\s+$//;
	}
	my $row = eval {
		&_agent_store_conversation_upsert($kind, $name, {
			title   => $chosen,
			preview => substr(($last || $first || ''), 0, 120),
			turns   => scalar @list,
			host    => ($kind eq 'guide' ? '' : (&subs::agent_host_for($name) // '')),
		});
	};
	return ref $row eq 'HASH' ? $row : {};
}

# Forget a thread: its registry row and its turns. The caller also prunes the
# old setting so it cannot resurrect a thread through the fallback.
sub agent_store_registry_forget {
	my ($kind, $name) = @_;
	$kind = &_agent_store_kind($kind);
	$name = &_agent_store_name($name);
	return 0 unless length $name;
	return 0 unless &agent_store_ready();
	my $ok = eval {
		&subs::db_delete('agent_turn', { kind => $kind, name => $name });
		&subs::db_delete('agent_conversation', { kind => $kind, name => $name });
		1;
	};
	return $ok ? 1 : 0;
}

# Per-process memory of what the durable tables already hold for a run. The
# worker appends steps; the manager may also save (a cancel), so a fresh entry
# starts from the row count rather than 0 and never re-inserts what is there.
our %agent_store_run_memo;

# The fields worth a durable rewrite. `current`, the token counts, `seq` and
# `updated` move on every live tick; writing the whole state for those was the
# bulk of a long run's database work, and none of it is history.
sub _agent_store_run_signature {
	my ($id, $state, $kind, $name, $steps_n) = @_;
	my $pending = ref $state->{'pending_commit'} eq 'HASH'
		? (eval { encode_json($state->{'pending_commit'}) } // '') : '';
	my $land = ref $state->{'land'} eq 'HASH'
		? (eval { encode_json($state->{'land'}) } // '') : '';
	return join("\x1f",
		$kind, $name,
		($state->{'state'} // ''), $steps_n,
		($state->{'final'} // ''), ($state->{'error'} // ''),
		($state->{'version'} // ''), ($state->{'finished'} // ''),
		($state->{'title'} // ''), ($state->{'worktree'} // ''),
		($state->{'host'} // ''), ($state->{'model'} // ''),
		($state->{'cancel'} ? 1 : 0), ($state->{'land_pending'} // 0),
		length($pending), $pending, length($land), $land);
}

# The durable copy of a run, without the step list. agent_step already holds
# every step once; a state_json that repeats them costs a second copy of the
# whole run on every save. The count is kept, so a load can rebuild the list
# from the rows when the live setting is gone.
sub _agent_store_run_state_json {
	my ($state, $steps_n) = @_;
	my %copy = %{ $state || {} };
	delete $copy{'steps'};
	$copy{'steps_len'} = $steps_n + 0;
	return (eval { encode_json(\%copy) } // '{}');
}

sub agent_store_run_save {
	my ($id, $state, $json) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/ && ref $state eq 'HASH';
	return 0 unless &agent_store_ready();
	my $kind = &_agent_store_kind($state->{'kind'});
	my $name = &_agent_store_name($state->{'conversation'});
	$name = 'coding' unless length $name;
	my $steps = ref $state->{'steps'} eq 'ARRAY' ? $state->{'steps'} : [];
	my $steps_n = scalar @{$steps};
	my $sig = &_agent_store_run_signature($id, $state, $kind, $name, $steps_n);
	my $now = &_agent_store_now();
	my $memo = $agent_store_run_memo{$id};
	if (!$memo) {
		# First save in this process: the worker and the manager can each save
		# the same run, so trust the table's count, not 0.
		my $have = eval {
			&subs::db_query('select count(*) as n from agent_step where run_id = ?', "$id")->hashes->[0]{'n'};
		} || 0;
		$memo = { steps => $have + 0, sig => '' };
		$agent_store_run_memo{$id} = $memo;
	}
	# A live tick changes only what the panel draws, not the durable record.
	return 1 if $memo->{'sig'} eq $sig && $memo->{'steps'} == $steps_n;
	my $host = (defined $state->{'host'} && length $state->{'host'})
		? $state->{'host'}
		: ($kind eq 'guide' ? '' : (&subs::agent_host_for($name) // ''));
	my %row = (
		id         => "$id",
		kind       => $kind,
		name       => $name,
		host       => $host,
		state      => ($state->{'state'} // ''),
		task       => ($state->{'task'} // ''),
		model      => ($state->{'model'} // ''),
		started    => ($state->{'started'} // $state->{'queued'} // ''),
		updated    => ($state->{'updated'} // $now),
		finished   => ($state->{'finished'} // ''),
		final      => ($state->{'final'} // ''),
		error      => ($state->{'error'} // ''),
		version    => ($state->{'version'} // ''),
		state_json => ((defined $json && !ref $json && length $json)
			? $json : &_agent_store_run_state_json($state, $steps_n)),
	);
	my $existing = eval { &subs::db_select('agent_run', undef, { id => "$id" })->hashes->[0] };
	my $ok = eval {
		if ($existing) {
			my %data = %row;
			delete $data{'id'};
			&subs::db_update('agent_run', \%data, { id => "$id" });
		}
		else {
			&subs::db_insert('agent_run', \%row);
		}
		1;
	};
	return 0 unless $ok;
	# Steps are appended, never rewritten: a snapshot save at each step used to
	# delete and re-insert the whole list, which is quadratic over a long run.
	# A list that shrank (a compaction) is the one case that starts over.
	my $from = $memo->{'steps'} + 0;
	if ($steps_n < $from) {
		eval { &subs::db_delete('agent_step', { run_id => "$id" }) };
		$from = 0;
	}
	for (my $seq = $from; $seq < $steps_n; $seq++) {
		my $step = $steps->[$seq];
		next unless ref $step eq 'HASH';
		my $action = ref $step->{'action'} eq 'HASH' ? $step->{'action'} : {};
		my $observation = &_agent_store_view($step->{'observation'}, 'observation');
		my $reasoning = &_agent_store_view($step->{'reasoning'}, 'reasoning');
		my $subagent = ref $step->{'subagent'} eq 'HASH'
			? (eval { encode_json($step->{'subagent'}) } // '')
			: '';
		eval {
			&subs::db_insert('agent_step', {
				uuid          => &_agent_store_uuid('step', "$id", $seq),
				run_id        => "$id",
				seq           => $seq,
				action_json   => (eval { encode_json($action) } // '{}'),
				observation   => $observation,
				reasoning     => $reasoning,
				subagent_json => $subagent,
				created_at    => ($step->{'at'} // $now),
			});
		};
	}
	$memo->{'steps'} = $steps_n;
	$memo->{'sig'} = $sig;
	$memo->{'at'} = $now;
	# A worker handles many runs over its life; keep the memo bounded.
	if (keys %agent_store_run_memo > 500) {
		my @stale = sort { ($agent_store_run_memo{$a}{'at'} // 0) <=> ($agent_store_run_memo{$b}{'at'} // 0) }
			keys %agent_store_run_memo;
		delete @agent_store_run_memo{ @stale[ 0 .. 99 ] };
	}
	return 1;
}

# The durable snapshot a load falls back to when the settings row is gone. The
# steps live once, in agent_step; the snapshot carries their count, so rebuild
# the list here rather than storing a second copy of every action.
sub agent_store_run_load {
	my ($id) = @_;
	return {} unless defined $id && $id =~ /^[0-9]+$/;
	return {} unless &agent_store_ready();
	my $row = eval { &subs::db_select('agent_run', ['state_json'], { id => "$id" })->hashes->[0] };
	return {} unless ref $row eq 'HASH' && defined $row->{'state_json'} && length $row->{'state_json'};
	my $state = eval { decode_json($row->{'state_json'}) };
	return {} unless ref $state eq 'HASH';
	my $have = ref $state->{'steps'} eq 'ARRAY' ? scalar @{$state->{'steps'}} : 0;
	my $want = (defined $state->{'steps_len'} && $state->{'steps_len'} =~ /^\d+$/)
		? $state->{'steps_len'} + 0 : $have;
	if (!$have && $want > 0) {
		my $rows = eval { &subs::db_select('agent_step', undef, { run_id => "$id" })->hashes } || [];
		my @rows = sort { ($a->{'seq'} // 0) <=> ($b->{'seq'} // 0) } @{$rows};
		my @steps;
		foreach my $step ( @rows ) {
			my $action = eval { decode_json($step->{'action_json'} || '{}') } || {};
			my $subagent = length($step->{'subagent_json'} // '')
				? eval { decode_json($step->{'subagent_json'}) } : undef;
			my %one = (
				action      => (ref $action eq 'HASH' ? $action : {}),
				observation => ($step->{'observation'} // ''),
				reasoning   => ($step->{'reasoning'} // ''),
				at          => ($step->{'created_at'} // ''),
			);
			$one{'subagent'} = $subagent if ref $subagent eq 'HASH';
			push @steps, \%one;
		}
		$state->{'steps'} = \@steps;
	}
	return $state;
}

# Copy the old settings into the tables once. Every row is guarded on its own: a
# malformed JSON blob is skipped, never allowed to abort the rest of the copy.
# The marker is set even when there was nothing to move.
sub agent_store_migrate {
	my $now = &_agent_store_now();
	my %old;
	my $raw_registry = eval {
		&subs::setting_grabber({ app => '__president', setting => 'agent_conversations' });
	};
	my $registry = eval { decode_json($raw_registry) } if defined $raw_registry && length $raw_registry;
	if (ref $registry eq 'ARRAY') {
		foreach my $row ( @{$registry} ) {
			next unless ref $row eq 'HASH';
			my $kind = &_agent_store_kind($row->{'kind'});
			my $name = &_agent_store_name($row->{'name'});
			next unless length $name;
			$old{"$kind\0$name"} = $row;
		}
	}
	# Find the conversation settings by name, then read each through the normal
	# settings reader so the house/device choice is the same as everywhere else.
	my %settings;
	my $rows = eval { &subs::db_select('settings', ['setting'], { app => '__president' })->hashes } || [];
	foreach my $row ( @{$rows} ) {
		my $setting = $row->{'setting'} // '';
		$settings{$setting} = 1 if $setting =~ /^(?:coding|guide)_conversation_/;
	}
	foreach my $setting ( sort keys %settings ) {
		eval {
			my ($kind, $name) = $setting =~ /^(coding|guide)_conversation_(.+)$/;
			next unless defined $kind && length $name;
			my $raw = &subs::setting_grabber({ app => '__president', setting => $setting });
			next unless defined $raw && length $raw;
			my $turns = eval { decode_json($raw) };
			next unless ref $turns eq 'ARRAY';
			my $note = $old{"$kind\0$name"} || {};
			&_agent_store_turns_write($kind, $name, $turns, {
				title      => ($note->{'title'} // ''),
				created_at => ($note->{'created'} // ''),
			});
		};
	}
	# A registry row with no conversation setting still names a thread: keep the
	# row (no turns to copy) so the list does not lose it.
	foreach my $key ( sort keys %old ) {
		eval {
			my ($kind, $name) = split /\0/, $key, 2;
			next unless defined $name && length $name;
			next if &_agent_store_conversation_row($kind, $name);
			next if $settings{"${kind}_conversation_$name"};
			my $note = $old{$key};
			my $turns = ($note->{'turns'} // 0);
			$turns = ($turns =~ /^\d+$/) ? $turns + 0 : 0;
			&_agent_store_conversation_upsert($kind, $name, {
				title      => ($note->{'title'} // ''),
				preview    => ($note->{'preview'} // ''),
				turns      => $turns,
				host       => ($kind eq 'guide' ? '' : (&subs::agent_host_for($name) // '')),
				created_at => ($note->{'created'} // ''),
			});
		};
	}
	eval { &subs::setting_setter({ app => '__president', setting => 'agent_store_migrated', value => 1 }); };
	return 1;
}

# ---- the row helpers ---------------------------------------------------------

sub _agent_store_kind {
	my ($kind) = @_;
	return (($kind // '') eq 'guide') ? 'guide' : 'coding';
}

sub _agent_store_name {
	my ($name) = @_;
	$name = '' unless defined $name;
	$name = "$name";
	$name =~ s/^\s+|\s+$//g;
	return substr($name, 0, 255);
}

sub _agent_store_now {
	my $now = eval { &subs::rightNow() };
	return (defined $now && $now =~ /^\d+$/) ? $now : time() * 1000;
}

# A stable uuid: the readable key with any unsafe character folded, plus a short
# digest so two names that fold the same way cannot collide.
sub _agent_store_uuid {
	my ($prefix, @parts) = @_;
	my $key = join(':', $prefix, map { defined $_ ? "$_" : '' } @parts);
	(my $safe = $key) =~ s/[^A-Za-z0-9:_.-]/_/g;
	return substr($safe, 0, 200) . ':' . substr(sha256_hex($key), 0, 12);
}

sub _agent_store_reason {
	my ($err) = @_;
	$err = '' unless defined $err;
	$err =~ s/\s+/ /g;
	$err =~ s/^\s+|\s+$//g;
	return $err;
}

sub _agent_store_log {
	my ($message) = @_;
	$message = &_agent_store_reason($message);
	return 1 unless length $message;
	return 1 if $agent_store_logged{$message}++;
	eval { &subs::log_writer('agent store: ' . substr($message, 0, 300)) };
	return 1;
}

sub _agent_store_view {
	my ($text, $kind) = @_;
	$text = '' unless defined $text;
	my $view = eval {
		$kind eq 'reasoning'
			? &subs::coding_reasoning_view($text)
			: &subs::coding_step_view($text);
	};
	return defined $view ? $view : substr($text, 0, $kind eq 'reasoning' ? 4000 : 1200);
}

# The first and last thing the person said, skipping the guide's parenthesised
# system notes. The registry's title and preview both come from here.
sub _agent_store_turns_summary {
	my ($turns) = @_;
	my $list = ref $turns eq 'ARRAY' ? $turns : [];
	my @said = grep {
		ref $_ eq 'HASH'
			&& (($_->{'role'} // '') eq 'user')
			&& length($_->{'content'} // '')
			&& ($_->{'content'} // '') !~ /^\(/
	} @{$list};
	my $first = @said ? ($said[0]->{'content'} // '') : '';
	my $last = @said ? ($said[-1]->{'content'} // '') : '';
	return ($first, $last);
}

sub _agent_store_conversation_row {
	my ($kind, $name) = @_;
	my $row = eval { &subs::db_select('agent_conversation', undef, { kind => $kind, name => $name })->hashes->[0] };
	return ref $row eq 'HASH' ? $row : undef;
}

# Upsert one conversation. A new row takes a stable uuid so a retried save
# updates rather than inserts; created_at is kept, updated_at moves.
sub _agent_store_conversation_upsert {
	my ($kind, $name, $fields) = @_;
	$fields = {} unless ref $fields eq 'HASH';
	my $existing = &_agent_store_conversation_row($kind, $name);
	my $now = &_agent_store_now();
	my $uuid = ($existing && length($existing->{'uuid'} // ''))
		? $existing->{'uuid'}
		: &_agent_store_uuid('conversation', $kind, $name);
	my %row = (
		uuid       => $uuid,
		kind       => $kind,
		name       => $name,
		title      => (defined $fields->{'title'} ? $fields->{'title'} : ($existing ? ($existing->{'title'} // '') : '')),
		preview    => (defined $fields->{'preview'} ? $fields->{'preview'} : ($existing ? ($existing->{'preview'} // '') : '')),
		host       => (defined $fields->{'host'} ? $fields->{'host'} : ($existing ? ($existing->{'host'} // '') : '')),
		turns      => (defined $fields->{'turns'} ? $fields->{'turns'} : ($existing ? ($existing->{'turns'} // 0) : 0)),
		created_at => ($existing ? ($existing->{'created_at'} // $now) : ($fields->{'created_at'} || $now)),
		updated_at => $now,
	);
	if ($existing) {
		my %data = %row;
		delete $data{'uuid'};
		delete $data{'created_at'};
		eval { &subs::db_update('agent_conversation', \%data, { uuid => $uuid }) };
	}
	else {
		eval { &subs::db_insert('agent_conversation', \%row) };
	}
	return \%row;
}

# Replace a conversation's turns and note it. A save keeps the title it has; the
# naming model call belongs to Part29's registry note, so a fresh thread is not
# named with the fallback cut here and then skipped there.
sub _agent_store_turns_write {
	my ($kind, $name, $rows, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my @list = ref $rows eq 'ARRAY' ? @{$rows} : ();
	@list = @list[-$agent_store_turn_cap .. -1] if scalar @list > $agent_store_turn_cap;
	my $now = &_agent_store_now();
	my ($first, $last) = &_agent_store_turns_summary(\@list);
	my $existing = &_agent_store_conversation_row($kind, $name) || {};
	my $conversation = &_agent_store_conversation_upsert($kind, $name, {
		title      => (defined $opt->{'title'} ? $opt->{'title'} : ($existing->{'title'} // '')),
		preview    => substr(($last || $first || ''), 0, 120),
		turns      => scalar @list,
		host       => ($kind eq 'guide' ? '' : (&subs::agent_host_for($name) // '')),
		created_at => $opt->{'created_at'},
	});
	my $conversation_uuid = $conversation->{'uuid'};
	eval { &subs::db_delete('agent_turn', { kind => $kind, name => $name }) };
	for my $index ( 0 .. $#list ) {
		my $turn = $list[$index];
		next unless ref $turn eq 'HASH';
		my $created = defined $turn->{'created_at'} ? $turn->{'created_at'}
			: (defined $turn->{'created'} ? $turn->{'created'} : $now + $index);
		eval {
			&subs::db_insert('agent_turn', {
				uuid              => &_agent_store_uuid('turn', $kind, $name, $index, $created),
				conversation_uuid => $conversation_uuid,
				kind              => $kind,
				name              => $name,
				role              => ($turn->{'role'} // 'user'),
				content           => ($turn->{'content'} // ''),
				run_id            => ($turn->{'run_id'} // ''),
				warranty          => ($turn->{'warranty'} // ''),
				created_at        => $created,
			});
		};
	}
	return 1;
}

1;
