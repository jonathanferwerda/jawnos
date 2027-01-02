package Manager;

# manager_agent_tools: the Configure -> Plat -> QA panel for the agent-tools
# holding table.
#
# Every action here is a person action taken from that panel. The routes pass
# `person` themselves; no action reads an `actor` parameter, because the Guide
# and the Coding agent are the only other actors and they call the domain
# directly. A person may ask the Coding agent to build a proposal, but the
# status machine is what decides whether a move is allowed.
#
# The panel lists rows and the devices a patch may be merged on; it requests a
# binding or a patch, asks for a build, and approves, rejects, merges or
# disables one. Every answer is JSON and every value the domain accepts from
# here is bounded by the domain, not by this layer.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json);

# GET /manager/agent_tools - the panel's list: the bounded rows plus the
# machines a patch may be merged on. The local machine is always offered, even
# when it is not in the roster (the roster excludes it on purpose).
sub action_86200 {
	my $c = shift;

	my %opts;
	for my $key (qw(status kind)) {
		my $value = $c->param($key);
		$opts{$key} = $value if defined $value && length $value;
	}
	my $tools = eval { &subs::agent_tool_list(\%opts) };
	$tools = [] unless ref $tools eq 'ARRAY';
	my $review = eval { &subs::data_plan_rules_review(14) };
	$review = [] unless ref $review eq 'ARRAY';

	$c->render(json => {
		tools => $tools,
		devices => &agent_tools_devices(),
		plans_review => $review,
	});
}

# The device picker's choices: the machine that builds a proposal and merges a
# patch. The QA machine is the panel's default when one is chosen.
sub agent_tools_devices {
	my @devices;

	my $self = eval { &subs::signatorial_designer() };
	push @devices, {
		signatorial => (defined $self ? $self : ''),
		device      => 'local',
		hostname    => 'me',
		local       => 1,
	};

	my $machines = eval { &subs::qa_target_machines() };
	for my $machine ( ref $machines eq 'ARRAY' ? @{$machines} : () ) {
		next unless ref $machine eq 'HASH';
		push @devices, {
			signatorial => $machine->{'signatorial'},
			device      => $machine->{'device'},
			hostname    => $machine->{'hostname'},
			local       => 0,
		};
	}

	return \@devices;
}

# POST /manager/agent_tools/request - a person proposes a binding or a patch.
# requested_by is a literal here: the screen's session is the actor, not a field
# the request may set.
sub action_86201 {
	my $c = shift;

	my $req = { requested_by => 'person' };

	# Scalar fields: a missing one is left out so the domain's own refusal names
	# it rather than this layer inventing a value.
	for my $key (qw(kind name words desc app scope device test_path base_version base_commit model requested_turn source definition)) {
		my $value = $c->param($key);
		$req->{$key} = $value if defined $value && length $value;
	}

	# The binding document. The panel may post it whole as JSON, or post the
	# primitive, its params/args and the speech beside the top-level name and
	# words; both shapes end as one hash the domain validates.
	my $spec = &agent_tools_json($c->param('spec'));
	if (ref $spec ne 'HASH') {
		my %spec;
		for my $key (qw(name words desc primitive speech)) {
			my $value = $c->param($key);
			$spec{$key} = $value if defined $value && length $value;
		}
		for my $key (qw(params args)) {
			my $value = &agent_tools_json($c->param($key));
			$spec{$key} = $value if ref $value eq 'HASH';
		}
		$spec = \%spec if scalar keys %spec;
	}
	$req->{'spec'} = $spec if ref $spec eq 'HASH';

	# The patch: { relative path => whole file content }. An array of
	# { path, content } is accepted too, because that is the shape a list renders.
	my $files = &agent_tools_json($c->param('files'));
	if (ref $files eq 'ARRAY') {
		my %map;
		for my $entry (@{$files}) {
			next unless ref $entry eq 'HASH' && defined $entry->{'path'};
			$map{$entry->{'path'}} =
				defined $entry->{'content'} ? $entry->{'content'} : ($entry->{'body'} // '');
		}
		$files = \%map;
	}
	$req->{'files'} = $files if ref $files eq 'HASH';

	# New-macro authoring is a fingerprint path, and the unlock is a server fact, never
	# a flag the request may set: the same check definition execution makes (a live
	# grant on this screen, in a private place with no lockdown). The only client input
	# is the screen's own `device_uuid`, which the panel sends so the check keys off the
	# screen in front of the person; hooks.pl bounds its shape, media_unlock_device
	# prefers the session, and private_revealed supplies the grant row for that device.
	# A source that only declares an ordinary definition compiles without it; a source
	# with a `defmacro` is refused by the domain as
	# `macro_authoring_requires_fingerprint` and files no row. Ordinary definitions keep
	# working while locked because the flag stays off.
	if (($req->{'kind'} // '') eq 'definition') {
		my $device = eval { &Manager::media_unlock_device($c) } || $subs::request_device_uuid || '';
		my $unlocked = eval { &subs::private_reachable_now() } ? 1 : 0;
		$unlocked = 0 unless eval { &subs::private_revealed($device) };
		$req->{'fingerprint'} = 1 if $unlocked;
	}

	my $result = eval { &subs::agent_tool_create($req) };
	my $answer = &agent_tools_answer($result, $@, 'the request could not be saved');
	# The panel shows the domain code like every other refusal, but this one names a
	# step the person can take, so it also carries a sentence in on-screen words.
	if (ref $answer eq 'HASH'
		&& ($answer->{'error'} // '') eq 'macro_authoring_requires_fingerprint') {
		$answer->{'message'} = 'Writing a new macro needs the fingerprint unlock on this screen. '
			. 'Unlock it, then propose the source again.';
	}
	$c->render(json => $answer);
}

# The local machine's signatorial and hostname, and whether a panel choice is
# this machine. The panel sends the signatorial the roster shows, so a peer and
# the local build agree on the name.
sub agent_tools_self {
	my $sign = eval { &subs::signatorial_designer() } || '';
	my $host = eval { &subs::machine_hostname() } || '';
	return ($sign, $host);
}

sub agent_tools_is_self {
	my ($device) = @_;
	return 1 unless defined $device && length $device;
	return 1 if $device eq 'local';
	my ($sign, $host) = &agent_tools_self();
	return 1 if length $sign && $device eq $sign;
	return 1 if length $host && $device eq $host;
	return 0;
}

# Move a patch into `building`, accepting a row a relay already claimed. A
# retry after a quarantine is the same move.
sub agent_tools_claim_build {
	my ($uuid, $note) = @_;
	my $moved = eval { &subs::agent_tool_transition($uuid, 'building', 'coding', { note => $note }) };
	return $moved if ref $moved eq 'HASH' && $moved->{'ok'};
	my $row = eval { &subs::agent_tool_get($uuid) } || {};
	return { ok => 1, status => 'building' } if (($row->{'status'} // '') eq 'building');
	return ref $moved eq 'HASH' ? $moved : { ok => 0, error => 'the tool could not be started' };
}

# Relay one build/merge to the machine the person named, over the signed rail.
# The peer route proves the caller, proves the name is its own, and runs the
# work against its own repo. A machine that is not in the roster, or is not
# connected, is refused here rather than guessed at.
sub agent_tools_relay {
	my ($c, $action, $uuid, $device) = @_;
	return { ok => 0, error => 'no machine named' } unless defined $device && length $device;
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $device })->hashes->[0] };
	return { ok => 0, error => 'that machine is not in the house roster' } unless $rm;
	return { ok => 0, error => 'that machine is not connected' }
		unless (($rm->{'connection'} // '') eq 'active');
	my $body = eval {
		&subs::remote_relay_request($c, {
			override => 'manual',
			url => '/manager/agent_tools/relay',
			params => {
				action => $action, uuid => $uuid, device => $device,
				source_signatorial => (eval { &subs::signatorial_designer() } || ''),
			},
			type => 'post',
			remote_uuid => $rm->{'uuid'},
		});
	};
	my $why = $@;
	my $answer = eval { decode_json($body // '') };
	return { ok => 0, error => 'the relay failed: ' . ($why || 'that machine answered nothing') }
		unless ref $answer eq 'HASH';
	return $answer;
}

# A peer's relayed build/merge. Only a trusted, signed peer whose name is the
# machine the request was sent to may run it. The row must have synced here.
sub action_86207 {
	my $c = shift;
	my $signatorial = $c->param('source_signatorial') || $c->param('signatorial') || '';
	my $rm = $signatorial
		? eval { &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0] }
		: undef;
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		$c->rendered(403);
		return;
	}
	my $uuid = &agent_tools_uuid($c);
	my $action = lc($c->param('action') // '');
	my $device = $c->param('device') // '';
	my ($self_sign, $self_host) = &agent_tools_self();
	unless (($self_sign && $device eq $self_sign) || ($self_host && $device eq $self_host)) {
		$c->render(json => { ok => 0, error => 'this is not the machine the request named' });
		return;
	}
	my $row = eval { &subs::agent_tool_get($uuid) };
	unless ($row) {
		$c->render(json => { ok => 0, error => 'that tool has not synced here yet; try again' });
		return;
	}
	if ($action eq 'build') {
		unless (($row->{'kind'} // '') eq 'patch') {
			$c->render(json => { ok => 0, error => 'only a patch is built' });
			return;
		}
		my $claimed = &agent_tools_claim_build($uuid, 'building on ' . ($self_sign || $self_host));
		unless ($claimed->{'ok'}) {
			$c->render(json => &agent_tools_answer($claimed, $@, 'the tool could not be started'));
			return;
		}
		&subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			eval { &subs::agent_tool_build($uuid) };
		}, { name => 'agent tool build', warranty => '20m' });
		$c->render(json => { ok => 1, status => 'building', builder => ($self_sign || $self_host) });
		return;
	}
	if ($action eq 'merge') {
		my $result = eval { &subs::agent_tool_merge($uuid, { device => $device, actor => 'person' }) };
		$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be merged'));
		return;
	}
	$c->render(json => { ok => 0, error => 'choose build or merge' });
}

# POST /manager/agent_tools/build - a person asks the Coding agent to build a
# proposal. The chosen machine runs the Coding model and its own repo; this
# machine only asks over the signed rail. A local build moves the row to
# building now so the panel shows the work in flight.
sub action_86202 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}

	my $device = $c->param('device') // '';
	my $claimed = &agent_tools_claim_build($uuid, 'building' . (length $device ? ' on ' . $device : ''));
	unless ($claimed->{'ok'}) {
		$c->render(json => &agent_tools_answer($claimed, $@, 'the tool could not be started'));
		return;
	}

	unless (&agent_tools_is_self($device)) {
		my $relayed = &agent_tools_relay($c, 'build', $uuid, $device);
		unless ($relayed->{'ok'}) {
			eval { &subs::agent_tool_transition($uuid, 'quarantined', 'coding', {
				note => 'relay failed: ' . ($relayed->{'error'} // 'no answer'),
			}) };
		}
		$c->render(json => $relayed);
		return;
	}

	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::agent_tool_build($uuid) };
	}, { name => 'agent tool build', warranty => '20m' });

	$c->render(json => { ok => 1, status => 'building' });
}

# POST /manager/agent_tools/approve - a person accepts a tested row.
sub action_86203 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval { &subs::agent_tool_transition($uuid, 'approved', 'person', {}) };
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be approved'));
}

# POST /manager/agent_tools/reject - a person turns a proposal down.
sub action_86204 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval { &subs::agent_tool_transition($uuid, 'rejected', 'person', {}) };
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be rejected'));
}

# POST /manager/agent_tools/merge - a person merges an approved row. A binding
# is data and is appended here; a patch runs its verified apply on the machine
# the person named, which is this machine or a trusted peer over the relay.
sub action_86205 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $device = $c->param('device') // '';
	my $row = eval { &subs::agent_tool_get($uuid) } || {};
	if (($row->{'kind'} // '') eq 'patch' && !&agent_tools_is_self($device)) {
		my $relayed = &agent_tools_relay($c, 'merge', $uuid, $device);
		$c->render(json => $relayed);
		return;
	}
	my $result = eval {
		&subs::agent_tool_merge($uuid, { device => $device })
	};
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be merged'));
}

# POST /manager/agent_tools/disable - a person turns off a merged binding. A
# patch is reverted in the repo instead, so this is the binding's own switch.
sub action_86206 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval { &subs::agent_tool_disable($uuid) };
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be disabled'));
}

# A JSON document posted as a string. `undef` when it is absent or is not JSON;
# the domain refuses anything it does not recognise, so a bad shape is never
# invented into a good one here.
sub agent_tools_json {
	my ($value) = @_;
	return undef unless defined $value && length $value;
	my $decoded = eval { decode_json($value) };
	return undef unless ref $decoded;
	return $decoded;
}

# The row id, bounded before it reaches a query. The domain owns the exact shape;
# this only refuses a missing or absurdly long value.
sub agent_tools_uuid {
	my ($c) = @_;
	my $uuid = $c->param('uuid');
	return undef unless defined $uuid && length $uuid;
	return undef if length($uuid) > 255;
	return $uuid;
}

# A domain answer as JSON. A hash is passed through; a die or a bare value is
# turned into the same { ok => 0, error } shape the panel already reads.
sub agent_tools_answer {
	my ($result, $error, $fallback) = @_;
	return $result if ref $result eq 'HASH';
	$error = $fallback unless defined $error && $error =~ /\S/;
	$error =~ s/\s+/ /g;
	$error =~ s/^\s+|\s+$//g;
	return { ok => 0, error => (length $error ? $error : $fallback) };
}

# GET /manager/agent_tools/landing_queue - the landing queue view in
# Configure -> Plat -> QA. A person reads the queue on the machine chosen for
# the nightly QA run; a peer asks that machine over the signed rail and is
# answered from the queue it reached, never by hopping again.
sub action_86208 {
	my $c = shift;
	my $caller = $c->param('signatorial') // '';
	my $peer_ok = 0;
	if (length $caller) {
		my $rm = eval { &subs::peer_roster_row($caller) };
		$peer_ok = ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)
			&& &subs::peer_allows($c, $rm, 'trusted')) ? 1 : 0;
	}
	unless ($c->session('authentication') eq 'approved' || $peer_ok) {
		$c->render(json => { ok => 0, error => 'not signed in' }, status => 403);
		return;
	}

	my $authority = &subs::land_queue_authority();
	unless ($authority->{'ok'}) {
		$c->render(json => { ok => 0, error => $authority->{'error'}, authority => $authority });
		return;
	}

	my $history = $c->param('history') ? 1 : 0;
	# The card's thirty-second poll asks for `summary=1`; it needs counts, live
	# rows and the last few finished tickets, not the megabyte of history. The
	# sidecar written beside the cache answers it without decoding the cache.
	my $summary_only = ($c->param('summary') && !$history) ? 1 : 0;
	my $page = {
		start  => $c->param('start'),
		end    => $c->param('end'),
		offset => $c->param('offset'),
		limit  => $c->param('limit'),
	};

	# A peer is answered by the machine it reached. Only a person's request on
	# a machine that is not the authority hops to the authority, and only for
	# the page it asked for.
	if (!$peer_ok && !$authority->{'local'} && $history) {
		$c->render(json => &subs::land_queue_fetch({
			target  => $authority->{'target'},
			history => 1,
			%{$page},
		}));
		return;
	}

	my $snap;
	if ($peer_ok || $authority->{'local'}) {
		if ($summary_only) {
			my $dir = &subs::land_queue_dir();
			my $mtime = (defined $dir && length $dir) ? ((stat($dir))[9] // 0) : 0;
			$snap = &subs::land_queue_summary_cached(undef, $dir, $mtime);
		}
		# The thirty-second poll asks for the summary; a summary cache miss must
		# build a summary (counts and live/recent rows from the queue's index),
		# not decode every one of the thousands of history tickets.
		$snap = &subs::land_queue_snapshot($summary_only
			? { cache => 1, summary => 1 }
			: { cache => 1, history => 1 })
			unless ref $snap eq 'HASH';
	}
	else {
		my $cached = &subs::land_queue_cache_read();
		if (ref $cached eq 'HASH' && ref $cached->{'snapshot'} eq 'HASH'
			&& (($cached->{'source'} // '') eq 'remote')
			&& (time - ($cached->{'fetched_at'} // 0)) < 120) {
			$snap = $cached->{'snapshot'};
		}
		else {
			$snap = &subs::land_queue_fetch({ target => $authority->{'target'}, summary => 1 });
		}
	}
	unless (ref $snap eq 'HASH' && $snap->{'ok'}) {
		$c->render(json => {
			ok => 0,
			error => ($snap->{'error'} // 'the landing queue could not be read'),
			authority => $authority,
		});
		return;
	}
	$snap->{'authority'} = $authority;

	my $answer = &subs::land_queue_summary($snap);
	$answer->{'authority'} = $authority;
	$answer->{'page_size'} = &subs::land_queue_page_size();
	$answer->{'splice_size'} = &subs::land_queue_splice_size();
	if ($history) {
		my $slice = &subs::land_queue_history($snap, %{$page});
		$answer->{$_} = $slice->{$_} for keys %{$slice};
	}
	$c->render(json => $answer);
}

# POST /manager/agent_tools/landing_queue_peer
#
# The landing queue authority pushes its changed summary to a machine whose IDE
# Land pane is open. Authenticated by the signed peer rail; the snapshot is
# stored in the local cache and every open page is nudged to refresh in place.
sub action_86209 {
	my $c = shift;
	my $peer_sig = $c->param('signatorial') || $c->param('source_signatorial') || '';
	my $peer_rm = $peer_sig ? &subs::db_select('remote_machines', undef, { signatorial => $peer_sig })->hash : undef;
	unless (($peer_rm && $peer_rm->{'pubkey'} && &subs::peer_verify($c, $peer_rm)) || &app_peer_ok($c)) {
		$c->render(json => { ok => 0, error => 'peer signature required' }, status => 403);
		return;
	}
	my $snapshot = eval { decode_json($c->param('snapshot') // '') };
	unless (ref $snapshot eq 'HASH') {
		$c->render(json => { ok => 0, error => 'no snapshot' });
		return;
	}
	my $result = eval { &subs::land_queue_peer_accept($snapshot, $peer_sig) }
		|| { ok => 0, error => 'could not store the landing snapshot' };
	if ($result->{'ok'}) {
		my $progress = eval { &subs::land_queue_progress_frame($snapshot) };
		if (!$result->{'structural'} && $progress) {
			eval { &Websocket::send('tab', $progress) };
		}
		else {
			eval { &Websocket::send('tab', { land_queue => 'changed',
				($progress ? %$progress : ()) }) };
		}
	}
	$c->render(json => {
		ok => ($result->{'ok'} ? 1 : 0),
		signature => ($result->{'signature'} // ''),
		($result->{'error'} ? (error => $result->{'error'}) : ()),
	});
}

1;
