package subs;

# AgentHost: which machine a coding conversation runs on, and the signed rail
# that reaches it. Loaded on demand by lib/JawnOS/Domain/Loader.pm.
#
# The deployment this serves: the person is on a laptop, phone or tablet looking
# at that device's localhost WebUI. The repo and the work live on the dev
# machine. So the local Manager is the authenticated gateway and a conversation
# names its host: `local` (this machine) or a `remote_machines.signatorial`. The
# browser routes accept `host`, and when it names a peer this module forwards the
# coding call over the same signed peer rail every other peer call rides
# (subs::peer_useragent + subs::peer_manager_base). Nothing here probes the
# network to build the host list; a peer that is down simply answers with an
# error and the caller degrades.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Mojo::JSON qw(decode_json encode_json);
use Mojo::URL;

# This machine's signatorial, or '' before the identity is established (an early
# boot). Never dies: a caller building a host list should still get one.
sub agent_host_sig {
	my $sig = eval { &subs::signatorial_designer() };
	return defined $sig ? $sig : '';
}

# The local host, in the same shape as a peer row. `manager` is empty because
# there is no rail to dial: a local call is an in-process call.
sub agent_host_local {
	return {
		signatorial => &agent_host_sig(),
		hostname    => (eval { &subs::machine_name() } // ''),
		local       => 1,
		manager     => '',
	};
}

# The default host a new conversation starts on: the nightly coding box when it
# is a dialable peer, this machine otherwise. `qa_nightly_device` is a house
# setting (device 'all'), so every device's rail agrees on the answer. Empty,
# 'none', this machine's own signatorial, or a name with no remote_machines row
# that carries a manager all mean local - a default must always be a host that
# can actually take the work.
sub agent_host_default {
	my $me = &agent_host_sig();
	my $nightly = eval { &subs::qa_nightly_device() };
	$nightly = '' unless defined $nightly;
	$nightly =~ s/^\s+|\s+$//g;
	return 'local' if !length $nightly || lc($nightly) eq 'none';
	return 'local' if length $me && lc($nightly) eq lc($me);
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $nightly })->hashes->[0] };
	return 'local' unless $rm && length($rm->{'manager'} // '');
	return $nightly;
}

# The host registry: this machine first, then every remote_machines row that
# carries a manager url (a row with none cannot be dialled). No network probe is
# made here - the list must render even when a peer is asleep. The local row is
# skipped from the peers so its signatorial is not listed twice. The row that
# matches agent_host_default() is marked so the picker can preselect it.
sub agent_host_rows {
	my $default = &agent_host_default();
	my @rows = ( &agent_host_local() );
	$rows[0]->{'default'} = 1 if $default eq 'local';
	my $me = $rows[0]->{'signatorial'};
	my $rms = eval { &subs::db_select('remote_machines')->hashes } || [];
	foreach my $rm ( @{$rms} ) {
		my $manager = $rm->{'manager'} // '';
		next unless length $manager;
		my $sig = $rm->{'signatorial'} // '';
		next if length $me && $sig eq $me;
		my $row = {
			signatorial => $sig,
			hostname    => ($rm->{'hostname'} // $rm->{'fqdn'} // $sig),
			manager     => $manager,
			local       => 0,
			ip          => ($rm->{'ip'} // ''),
			fqdn        => ($rm->{'fqdn'} // ''),
		};
		$row->{'default'} = 1 if $default ne 'local' && $sig eq $default;
		push @rows, $row;
	}
	return \@rows;
}

# A conversation's stored host. The setting name is `agent_host_<conversation>`
# under __president, the same app the run records use. A conversation that never
# chose one is local, so an old thread keeps working with no migration.
# A conversation's host is one value for the house: every machine with the same
# settings sends the conversation to the same peer. The old per-device row is
# the fallback for a conversation chosen before the value was shared. A host
# that is this machine's own signatorial resolves as local, so the host can read
# the shared value without dialing itself.
sub agent_host_for {
	my ($conversation) = @_;
	my $name = &_agent_host_clean($conversation);
	my $host = &subs::setting_grabber({
		app     => '__president',
		setting => 'agent_host_' . $name,
		device  => 'all',
	});
	$host = &subs::setting_grabber({
		app     => '__president',
		setting => 'agent_host_' . $name,
	}) unless defined $host;
	my $host_name = &_agent_host_name($host);
	my $me = &agent_host_sig();
	return 'local' if length $me && $host_name eq $me;
	return $host_name;
}

# Remember a conversation's host. '' and 'local' are stored explicitly rather
# than deleted, so a person can move a run back to this machine after choosing a
# peer and the choice is still readable from the store.
sub agent_host_set {
	my ($conversation, $host) = @_;
	my $name = &_agent_host_clean($conversation);
	my $host_name = &_agent_host_name($host);
	&subs::setting_setter({
		app     => '__president',
		setting => 'agent_host_' . $name,
		value   => $host_name,
		device  => 'all',
	});
	return $host_name;
}

# The host that owns one run. Kept per run (not only per conversation) so a
# later poll of a specific run still reaches the machine that ran it, even after
# the conversation has been pointed elsewhere. Numeric ids only: a run id is a
# Minion job id.
sub agent_host_run_set {
	my ($run_id, $host) = @_;
	return '' unless defined $run_id && $run_id =~ /^[0-9]+$/;
	my $host_name = &_agent_host_name($host);
	&subs::setting_setter({
		app     => '__president',
		setting => 'agent_run_host_' . $run_id,
		value   => $host_name,
	});
	return $host_name;
}

sub agent_host_run_get {
	my ($run_id) = @_;
	return '' unless defined $run_id && $run_id =~ /^[0-9]+$/;
	my $host = &subs::setting_grabber({
		app     => '__president',
		setting => 'agent_run_host_' . $run_id,
	});
	return '' unless defined $host && length $host;
	return &_agent_host_name($host);
}

# Which host a browser call is really for. Precedence: an explicit host, then
# the run's host, then the conversation's host, then local. The second value is
# the remote_machines row when the host is a peer (undef for local). A host that
# is not a known signatorial is refused: the third value carries the reason and
# the caller stays on local rather than silently running the work elsewhere.
sub agent_host_resolve {
	my ($conversation, $run_id, $explicit) = @_;
	my @candidates;
	push @candidates, &_agent_host_name($explicit) if defined $explicit && length $explicit;
	my $run_host = &agent_host_run_get($run_id);
	push @candidates, $run_host if length $run_host;
	my $conversation_host = &agent_host_for($conversation);
	push @candidates, $conversation_host if length $conversation_host;
	push @candidates, 'local';
	my $me = &agent_host_sig();
	foreach my $host ( @candidates ) {
		return ('local', undef) if !length $host || $host eq 'local';
		return ('local', undef) if length $me && $host eq $me;
		my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $host })->hashes->[0] };
		return ($host, $rm) if $rm && length($rm->{'manager'} // '');
		return ('local', undef, 'unknown agent host: ' . $host);
	}
	return ('local', undef);
}

# Call a route on a peer's manager. The path is the peer route itself
# (/manager/agent/host/...); the caller's signatorial rides in the query string
# because that is what the peer's gate loads the row from, and peer_useragent
# signs the request at the same time. Returns the decoded JSON hash, or
# { error => ... } when the peer is unknown, unreachable or answers badly. A
# peer failure must never take the local Manager down, so nothing here dies.
# An optional fifth argument bounds a non-interactive call: connect_timeout,
# inactivity_timeout and request_timeout are passed to the user agent when set.
sub agent_host_forward {
	my ($host, $method, $path, $params, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $host_name = &_agent_host_name($host);
	return { error => 'no remote host named' } if !length $host_name || $host_name eq 'local';
	return { error => 'that is this machine, so there is no peer to call' }
		if length( &agent_host_sig() ) && $host_name eq &agent_host_sig();
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $host_name })->hashes->[0] };
	return { error => 'unknown agent host: ' . $host_name } unless $rm && length($rm->{'manager'} // '');
	my ($ua, $peer) = &subs::peer_useragent($rm);
	return { error => 'no address for ' . $host_name } unless $ua;
	my $bound = sub {
		$ua->connect_timeout($opts->{'connect_timeout'}) if defined $opts->{'connect_timeout'};
		$ua->inactivity_timeout(defined $opts->{'inactivity_timeout'} ? $opts->{'inactivity_timeout'} : 10);
		$ua->request_timeout($opts->{'request_timeout'}) if defined $opts->{'request_timeout'};
		return $ua;
	};
	$path = '' unless defined $path;
	$path = '/' . $path unless $path =~ m{^/};
	my $method_name = lc(defined $method ? $method : 'get');
	my $base = &subs::peer_manager_base($peer->{'manager'}) . $path;
	my $me = &agent_host_sig();
	my $form = ref $params eq 'HASH' ? { %{$params} } : {};
	$form->{'signatorial'} = $me if length $me;
	my $res;
	my $died = '';
	if ($method_name eq 'post') {
		$res = eval { $bound->()->post($base, form => $form)->result };
		$died = $@ || '';
	}
	else {
		my $url = Mojo::URL->new($base);
		$url->query($form);
		$res = eval { $bound->()->get($url)->result };
		$died = $@ || '';
	}
	if (!$res) {
		# The eval swallowed why the transport died (a connect or inactivity
		# timeout, a refused or reset connection), so every failure read as
		# the bare "the peer did not answer" a person could not act on (job
		# 00001341). Name only a mapped plain reason to the person; keep a
		# short class token - never the raw exception text, which can carry a
		# URL, host/port or a ticket - for the server log (review note).
		$died =~ s/\s+/ /g;
		$died =~ s/^\s+|\s+$//g;
		my $why = 'could not reach it';
		my $class = 'transport_error';
		if ($died =~ /connect.?timeout|connect.*timed out/i) { $why = 'could not connect in time'; $class = 'connect_timeout' }
		elsif ($died =~ /inactivity.?timeout|timed out/i) { $why = 'went quiet before it answered'; $class = 'inactivity_timeout' }
		elsif ($died =~ /refused/i) { $why = 'refused the connection'; $class = 'refused' }
		elsif ($died =~ /reset|closed|broken pipe|EOF/i) { $why = 'closed the connection'; $class = 'closed' }
		return {
			error => 'the peer did not answer (' . $why . ')',
			cause => $class,
		};
	}
	my $code = $res->code // 0;
	my $raw = defined $res->body ? $res->body : '';
	my $body = length $raw ? eval { decode_json($raw) } : undef;
	return $body if ref $body eq 'HASH';
	# The peer answered, but not in the JSON this rail speaks. Name the reason
	# rather than only the symptom: every agent-host action requires the Trusted
	# rung, so a signed machine below it gets a 403 page, and a key the peer did
	# not accept gets the Gate page (served with a 200). Both parse as "not
	# JSON", so the bare status left the person reading a network fault.
	my $why = 'the peer did not return JSON (HTTP ' . $code . ')';
	if ($code == 403) {
		$why = 'the peer refused this machine (HTTP 403) - agent work needs the Trusted rung there';
	}
	elsif ($raw =~ m{<title>\s*Gate\s*</title>}i) {
		$why = "the peer served its Gate page, so it did not accept this machine's key";
	}
	return { error => $why, status => $code };
}

# ---- relaying a host's live frames to the gateway that is watching ----------
# A gateway (the phone) forwards a run to this host and polls it. The host's
# coding worker pushes its frame on this host's websocket, which the gateway's
# page cannot hear. The gateway registers itself here when it forwards or polls;
# the worker sends a short signed POST of the frame to each registered gateway,
# and the gateway's peer route re-broadcasts it on its own websocket. A failure
# backs that gateway off for a while, so a sleeping phone cannot stall the run.

our %agent_host_relay_fail;

sub agent_host_relay_targets {
	my ($run_id) = @_;
	return [] unless defined $run_id && $run_id =~ /^[0-9]+$/;
	my $raw = &subs::setting_grabber({ app => '__president', setting => 'agent_relay_run_' . $run_id });
	return [] unless defined $raw && length $raw;
	my $me = &agent_host_sig();
	my (@out, %seen);
	foreach my $name ( split /[,\s]+/, $raw ) {
		my $host = &_agent_host_name($name);
		next unless length $host && $host ne 'local';
		next if length $me && $host eq $me;
		next if $seen{$host}++;
		push @out, $host;
		last if @out >= 4;
	}
	return \@out;
}

# Remember that one gateway is watching one run. The list is bounded; a later
# watcher is put first so a handoff from the laptop to the phone reaches the
# device the person just picked up.
sub agent_host_relay_subscribe {
	my ($run_id, $host) = @_;
	return 0 unless defined $run_id && $run_id =~ /^[0-9]+$/;
	my $host_name = &_agent_host_name($host);
	return 0 unless length $host_name && $host_name ne 'local';
	return 0 if length( &agent_host_sig() ) && $host_name eq &agent_host_sig();
	my $targets = &agent_host_relay_targets($run_id);
	return 1 if grep { $_ eq $host_name } @{$targets};
	unshift @{$targets}, $host_name;
	splice(@{$targets}, 4) if @{$targets} > 4;
	&subs::setting_setter({
		app     => '__president',
		setting => 'agent_relay_run_' . $run_id,
		value   => join(',', @{$targets}),
	});
	return 1;
}

sub agent_host_relay_forget {
	my ($run_id) = @_;
	return 0 unless defined $run_id && $run_id =~ /^[0-9]+$/;
	&subs::setting_deleter({ app => '__president', setting => 'agent_relay_run_' . $run_id });
	return 1;
}

# POST the frame to each registered gateway. A healthy peer answers in
# milliseconds; one that is asleep is remembered and skipped for a while. The
# caller is the coding worker, so this never dies and never waits for a verdict.
sub agent_host_relay {
	my ($run_id, $frame) = @_;
	return 0 unless defined $run_id && $run_id =~ /^[0-9]+$/ && ref $frame eq 'HASH';
	my $targets = &agent_host_relay_targets($run_id);
	return 0 unless scalar @{$targets};
	my $now = time;
	my $form = { frame => encode_json($frame), signatorial => &agent_host_sig() };
	my $sent = 0;
	my $one = sub {
		my ($host) = @_;
		my $rm = &subs::db_select('remote_machines', undef, { signatorial => $host })->hashes->[0];
		return 0 unless $rm && length($rm->{'manager'} // '');
		my ($ua, $peer) = &subs::peer_useragent($rm);
		return 0 unless $ua && $peer;
		$ua->connect_timeout(1)->inactivity_timeout(2)->request_timeout(3);
		my $url = &subs::peer_manager_base($peer->{'manager'}) . '/manager/agent/host/relay';
		my $tx = $ua->post($url, form => $form);
		return 0 if !$tx || $tx->error;
		return 1;
	};
	foreach my $host ( @{$targets} ) {
		next if ($agent_host_relay_fail{$host} || 0) > $now;
		my $ok = eval { $one->($host) };
		if ($ok) { $sent++ }
		else { $agent_host_relay_fail{$host} = $now + 15 }
	}
	return $sent;
}

# A host's shaped agent rows, memoised for a few seconds. The rail calls
# /manager/agents/list every 5s; without a cache each poll dials every peer that
# might hold a conversation. Five seconds keeps a conversation that just started
# on a host visible promptly while bounding a slow or sleeping peer to one call
# per window. A failed call is remembered longer (as an empty list) so a down
# host cannot stack requests or block every poll. Never dies: a caller always
# gets an arrayref.
our %agent_host_agents_memo;
our $agent_host_agents_fetch = sub {
	my ($host) = @_;
	my $host_name = &_agent_host_name($host);
	return [] if !length $host_name || $host_name eq 'local';
	my $now = time;
	my $memo = $agent_host_agents_memo{$host_name};
	my $ttl = ($memo && $memo->{'ok'}) ? 5 : 30;
	return $memo->{'rows'} if $memo && defined $memo->{'at'} && ($now - $memo->{'at'}) < $ttl;
	my $reply = eval { &agent_host_forward($host_name, 'get', '/manager/agent/host/agents', {},
		{ connect_timeout => 2, inactivity_timeout => 3, request_timeout => 4 }) };
	my $ok = ref $reply eq 'HASH' && !($reply->{'error'} // '') && ref $reply->{'agents'} eq 'ARRAY';
	my $rows = $ok ? $reply->{'agents'} : [];
	$agent_host_agents_memo{$host_name} = { at => $now, ok => $ok ? 1 : 0, rows => $rows };
	return $rows;
};

# Drop a host's memoised agent list (a delete or archive just changed it, so
# the next rail refresh must not resurrect the row from the memo).
sub agent_host_agents_forget {
	my ($host) = @_;
	my $host_name = &_agent_host_name($host);
	delete $agent_host_agents_memo{$host_name} if length $host_name;
	return 1;
}

# A conversation name keyed the same way coding_run_current keys it, so the
# host setting and the run setting always name the same thread.
sub _agent_host_clean {
	my ($conversation) = @_;
	$conversation = '' unless defined $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	return $conversation;
}

# A host name from a param or the store: trimmed, restricted to the characters a
# signatorial can hold, and local when empty. `local` is matched case-blind so a
# lowercase choice is not treated as a peer.
sub _agent_host_name {
	my ($host) = @_;
	$host = '' unless defined $host;
	$host =~ s/^\s+|\s+$//g;
	$host =~ s/[^A-Za-z0-9_-]//g;
	return 'local' if !length $host || lc($host) eq 'local';
	return $host;
}

1;
