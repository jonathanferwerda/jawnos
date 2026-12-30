#!/usr/bin/perl
package Manager;

# manager_misc11: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# POST /manager/remote_input
sub action_35907 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)) { $c->rendered(403); return; }
	# Input is the most intimate thing a peer can ask for, so it sits on the
	# Trusted rung rather than with the ordinary house actions; peer_action_scope
	# names that rung and peer_allows resolves the action through it.
	unless (&subs::peer_allows($c, $rm, 'remote_control')) {
		$c->render(json => { ok => 0, error => 'this machine needs Trusted access for remote input' });
		return;
	}
	my $raw = $c->param('events') || '[]';
	# A clipboard image is carried inline and is larger than any input batch;
	# the kind in the payload is the only reason to allow the bigger body.
	my $limit = ($raw =~ /"kind"\s*:\s*"image"/) ? 6 * 1024 * 1024 : 65536;
	my $events = length($raw) <= $limit ? eval { decode_json $raw } : undef;
	unless (ref $events eq 'ARRAY') {
		$c->render(json => { ok => 0, error => 'no events' });
		return;
	}
	# Every event is a process for the backend, so one batch cannot be made to
	# hold the worker for an unbounded time.
	$#$events = 119 if @{$events} > 120;
	my $backend = &remote_input::backend();
	my $geometry = &remote_input_geometry();
	my $probe = &remote_input_probe_start($events);
	my $applied = &remote_input_apply($events);
	my $probe_done = &remote_input_probe_finish($probe);
	my %answer = (
		ok => 1,
		applied => $applied,
		backend => $backend,
		screen => ($geometry ? [ $geometry->[0], $geometry->[1] ] : undef),
		caps => &remote_input::capabilities(),
		clipboard => $remote_input_clipboard
	);
	$answer{'probe'} = $probe_done if $probe_done;
	$c->render(json => \%answer);
}

# The same input over one persistent socket. The HTTP route above signs and
# verifies every batch with an openssl process at each end; a live keyboard
# cannot pay that on every character. The socket is opened once, signed at the
# handshake, and frames after that are just bytes in order.
# WEBSOCKET /manager/remote_input/ws
sub action_35942 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	# The socket asks for the same Trusted rung as the HTTP route. It used to
	# check only the action name, which peer_allows read as member, so a member
	# grant could inject input after the HTTP route had refused it.
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'remote_control')) { $c->rendered(403); return; }
	my $geometry = &remote_input_geometry();
	my $hello = {
		t => 'hello',
		# The sender holds a batch until this answer, so the target applies
		# input at its own pace instead of accumulating a backlog.
		ack => 1,
		backend => &remote_input::backend(),
		screen => ($geometry ? [ $geometry->[0], $geometry->[1] ] : undef),
		caps => &remote_input::capabilities(),
	};
	$c->send(&remote_input_frame($hello));
	# Watch this machine's own pointer and keyboard for as long as the control
	# socket is open. A local event makes the remote frames wait.
	my $local_monitor;
	$c->on(message => sub($ws, $msg) {
		my $m = eval { decode_json $msg } || {};
		$local_monitor ||= &remote_input::local_monitor_start();
		# A client that attached its message handler after the 101 asks for the
		# hello again: the first one can share the upgrade's read and be emitted
		# before anyone is listening.
		if (($m->{'t'} || '') eq 'hello') {
			$ws->send(&remote_input_frame($hello));
			return;
		}
		my $events = $m->{'events'};
		$events = eval { decode_json $events } unless ref $events eq 'ARRAY';
		return unless ref $events eq 'ARRAY';
		$#$events = 119 if @{$events} > 120;
		my $want_release = grep { ref $_ eq 'HASH' && (($_->{'t'} || '') eq 'release') } @{$events};
		# The person at this machine wins. Drop the frame and the motion behind it,
		# and release only the keys or buttons the remote session was holding. A
		# frame carrying the sender's release always goes through so the hold can
		# end.
		if (!$want_release && &remote_input::local_input_active(0.35)) {
			&remote_input_release_held();
			$ws->send(&remote_input_frame({ t => 'ack', local => 1 }));
			return;
		}
		my $want_clipboard = grep { ref $_ eq 'HASH' && (($_->{'t'} || '') eq 'clipboard_get') } @{$events};
		my $probe = &remote_input_probe_start($events);
		&remote_input_apply($events);
		my $probe_done = &remote_input_probe_finish($probe);
		$log->info('remote input probe target ' . encode_json($probe_done)) if $probe_done && $log;
		# The sender holds the next batch until this answer, so a slow target
		# applies input at its own pace rather than accumulating a backlog.
		$ws->send(&remote_input_frame({ t => 'ack', ($probe_done ? (probe => $probe_done) : ()) }));
		$ws->send(&remote_input_frame({ t => 'clipboard', text => ($remote_input_clipboard // '') })) if $want_clipboard;
		# A release ends the session; the target closes the control socket so an
		# idle authenticated channel does not outlive the hold.
		if ($want_release) {
			$ws->finish;
		}
	});
	$c->on(finish => sub {
		&remote_input::local_monitor_stop($local_monitor) if $local_monitor;
	});
}

# POST /manager/remote_input/send
sub action_36160 {
	my $c = shift;
	my $uuid = $c->param('remote_uuid');
	unless ($uuid) { $c->render(json => { ok => 0, error => 'no machine selected' }); return; }
	my $events = $c->param('events') || '[]';
	# The browser bounds its own queue; this is the server's backstop against a
	# caller that ignores the rules. An image paste is the one event allowed to
	# be larger than an input batch.
	my $limit = ($events =~ /"kind"\s*:\s*"image"/) ? 6 * 1024 * 1024 : 65536;
	if (length($events) > $limit) { $c->render(json => { ok => 0, error => 'too many events at once' }); return; }
	$c->render(json => remote_input_send({
		uuid => $uuid, events => $events, browser_tab_id => $c->param('browser_tab_id')
	}));
}

# The remote_control panel's VPN button. The exit node is a property of this
# machine's own tailnet client, so the route changes it here: Linux peers run
# tailscale set, and the Android WebView uses its JawnVPN bridge instead.
# GET /manager/tailnet/status
sub action_36175 {
	my $c = shift;
	$c->render(json => &subs::tailnet_status());
}

# POST /manager/tailnet/exit
sub action_36179 {
	my $c = shift;
	$c->render(json => &subs::tailnet_set_exit($c->param('ip')));
}

# GET /manager/public_ip
sub action_36190 {
	my $c = shift;
	my $choice = &subs::public_ip_check_choice();
	if ($choice eq 'none') {
		$c->render(json => { ok => 0, ip => '', disabled => 1 });
		return;
	}
	my $now = &subs::rightNow();
	if (!$c->param('refresh') && $public_ip_memo && ($public_ip_memo->{'at'} || 0) > $now - 30000) {
		$c->render(json => { ok => ($public_ip_memo->{'ip'} ? 1 : 0), ip => $public_ip_memo->{'ip'} || '', cached => 1 });
		return;
	}
	my @urls = &subs::public_ip_check_urls();
	my $ua = Mojo::UserAgent->new(connect_timeout => 3, inactivity_timeout => 4, request_timeout => 5);
	my $try;
	$try = sub {
		my $url = shift @urls;
		unless ($url) {
			$public_ip_memo = { ip => '', at => &subs::rightNow() };
			$c->render(json => { ok => 0, ip => '' });
			return;
		}
		$ua->get_p($url)->then(sub {
			my $tx = shift;
			my $ip = '';
			if ($tx->res->is_success) {
				my $text = $tx->res->text || '';
				my ($marked) = $text =~ /^ip=(.+)$/m;
				$ip = defined $marked ? $marked : $text;
				$ip =~ s/^\s+|\s+$//g;
			}
			$ip = &subs::public_ip_only($ip);
			if ($ip) {
				$public_ip_memo = { ip => $ip, at => &subs::rightNow() };
				$c->render(json => { ok => 1, ip => $ip });
				return;
			}
			$try->();
		})->catch(sub { $try->(); });
	};
	$try->();
}

# The agents list: newest first. A row that is not open is history - the
# client keeps the open ones, and pressing a history row re-opens it.
# Work claims: who is sorting out what, so two agents - or two machines - do not
# take the same job. Stored on the 'claims' app (not one of @gb::protected), so the
# mesh merge carries them to every machine, the same way appointments stay in step.
# GET /manager/work_claims
sub action_37173 {
	my $c = shift;
	$c->render(json => { claims => &subs::work_claims() });
}

# POST /manager/work_claim
sub action_37177 {
	my $c = shift;
	my $task = $c->param('task') // '';
	$task =~ s/[^A-Za-z0-9_-]//g;
	unless (length $task) { $c->render(json => { error => 'need a task' }); return; }
	my $claim = &subs::claim_work($task, $c->param('note'));
	$c->render(json => { ok => 1, task => $task, claim => $claim });
}

# POST /manager/work_claim/release
sub action_37185 {
	my $c = shift;
	my $task = $c->param('task') // '';
	$task =~ s/[^A-Za-z0-9_-]//g;
	unless (length $task) { $c->render(json => { error => 'need a task' }); return; }
	&subs::release_work($task);
	$c->render(json => { ok => 1, task => $task });
}

# GET /manager/agents/list
sub action_37193 {
	my $c = shift;
	&agent_registry_adopt();

	# Every host may own a conversation: the house default first, then any host a
	# stored conversation already names. Only `agent_host_<conversation>` settings
	# carry a host; `agent_run_host_<run>` does not start with that prefix. The set
	# is capped so one refresh cannot fan out to an unbounded list of peers.
	my $default_host = &subs::agent_host_default();
	my $me = &subs::agent_host_sig();
	my @host_order;
	push @host_order, $default_host if $default_host ne 'local';
	my $host_setting_rows = eval {
		my $q = &subs::db_query(q{select setting, value from settings where app = ? and setting like ?}, '__president', 'agent_host_%');
		$q ? $q->hashes : [];
	} || [];
	foreach my $srow ( @{$host_setting_rows} ) {
		my $value = &subs::_agent_host_name($srow->{'value'});
		next if !length $value || $value eq 'local';
		next if length $me && $value eq $me;
		push @host_order, $value;
	}
	my %seen_host;
	my @merge_hosts;
	foreach my $h ( @host_order ) {
		next if !length $h || $h eq 'local';
		next if length $me && $h eq $me;
		next if $seen_host{$h}++;
		push @merge_hosts, $h;
	}
	@merge_hosts = @merge_hosts[0 .. 7] if @merge_hosts > 8;

	# One memoised fetch per host: the same rows name the peer's conversations
	# and carry each conversation's run state, so the rail's 5s poll does not
	# dial every peer (or every conversation) on every request. A slow or
	# sleeping peer answers [] for the window instead of stacking calls.
	my %host_rows;
	if (@merge_hosts && ref $subs::agent_host_agents_fetch eq 'CODE') {
		foreach my $host ( @merge_hosts ) {
			my $rows = $subs::agent_host_agents_fetch->($host);
			$host_rows{$host} = $rows if ref $rows eq 'ARRAY';
		}
	}
	my %remote_state;
	foreach my $host ( keys %host_rows ) {
		foreach my $row ( @{ $host_rows{$host} } ) {
			next unless ref $row eq 'HASH';
			my $kind = (($row->{'kind'} || '') eq 'coding' ? 'coding' : 'guide');
			my $name = ($row->{'name'} || '');
			next unless length $name;
			$remote_state{$kind . ':' . $name} = $row->{'state'} if defined $row->{'state'};
		}
	}

	my @out;
	foreach my $r ( @{ &agent_registry() } ) {
		my $kind = (($r->{'kind'} || '') eq 'coding' ? 'coding' : 'guide');
		my $name = ($r->{'name'} || '');
		# The host a coding conversation runs on, and its latest state. A local
		# thread reads the run record here; a remote one reads the host's rows
		# fetched above. A peer that does not answer degrades to 'none' rather
		# than blocking the list.
		my $host = $kind eq 'coding' ? &subs::agent_host_for($name) : 'local';
		my $state = 'none';
		if ($kind eq 'coding') {
			if ($host eq 'local') {
				$state = (&subs::coding_run_current($name)->{'state'} // 'none');
			}
			else {
				$state = $remote_state{'coding:' . $name} // 'none';
			}
		}
		my $row_title = ($r->{'title'} || $r->{'name'} || '');
		$row_title = &subs::coding_agent_title($name, $row_title) if $kind eq 'coding' && length $row_title;
		push @out, {
			kind => $kind,
			name => $name,
			title => $row_title,
			turns => ($r->{'turns'} || 0) + 0,
			preview => ($r->{'preview'} || ''),
			updated => ($r->{'updated'} || $r->{'created'} || 0),
			state => $state,
			host => $host,
			archived => ($kind eq 'coding' ? &subs::coding_conversation_archived($name) : 0),
		};
	}
	if (%host_rows) {
		my %index;
		my %local_at;
		for my $i ( 0 .. $#out ) {
			my $key = ($out[$i]{'kind'} // '') . ':' . ($out[$i]{'name'} // '');
			$index{$key} = $i;
			$local_at{$key} = $i;
		}
		# A conversation deleted here is tombstoned locally at once, but a
		# host may still carry its copy until the tombstone reaches it. Drop
		# those host rows now so the thread the person just deleted does not
		# flash back into the rail while the peer catches up.
		my %tombstoned;
		{
			my $tq = eval {
				&subs::db_query(q{select uuid from sync_log where tbl = ? and coalesce(scope, '') = 'single'}, 'agent_conversation');
			};
			foreach my $trow ( @{ $tq ? $tq->hashes : [] } ) {
				next unless ref $trow eq 'HASH' && defined $trow->{'uuid'} && length $trow->{'uuid'};
				$tombstoned{ $trow->{'uuid'} } = 1;
			}
		}
		foreach my $host ( @merge_hosts ) {
			my $rows = $host_rows{$host};
			next unless $rows;
			foreach my $row ( @{$rows} ) {
				next unless ref $row eq 'HASH';
				my $kind = (($row->{'kind'} || '') eq 'coding' ? 'coding' : 'guide');
				my $name = ($row->{'name'} || '');
				next unless length $name;
				next if length($row->{'uuid'} // '') && $tombstoned{ $row->{'uuid'} };
				my $key = $kind . ':' . $name;
				my $fresh = {
					kind => $kind,
					name => $name,
					title => ($row->{'title'} || $row->{'name'} || ''),
					turns => ($row->{'turns'} || 0) + 0,
					preview => ($row->{'preview'} || ''),
					updated => ($row->{'updated'} || 0),
					state => ($row->{'state'} || 'none'),
					host => $host,
					archived => (($row->{'archived'} || 0) ? 1 : 0),
				};
				# A local row wins a name clash so its stored host is kept, but
				# when that host is this peer the peer's row has the real title,
				# preview and turn count. Carry them across.
				if (exists $local_at{$key}) {
					my $at = $local_at{$key};
					my $local = $out[$at];
					if ((($local->{'host'} // '') eq $host)) {
						$local->{'title'} = $fresh->{'title'} if length $fresh->{'title'};
						$local->{'preview'} = $fresh->{'preview'} if length $fresh->{'preview'};
						$local->{'turns'} = $fresh->{'turns'} if $fresh->{'turns'} >= ($local->{'turns'} || 0);
						$local->{'updated'} = $fresh->{'updated'} if $fresh->{'updated'} > ($local->{'updated'} || 0);
						$local->{'state'} = $fresh->{'state'} if defined $fresh->{'state'};
						$local->{'archived'} = $fresh->{'archived'} if exists $fresh->{'archived'};
					}
					next;
				}
				if (exists $index{$key}) {
					# the newer of two rows from different peers is kept
					my $at = $index{$key};
					$out[$at] = $fresh if ($fresh->{'updated'} || 0) > ($out[$at]{'updated'} || 0);
					next;
				}
				push @out, $fresh;
				$index{$key} = $#out;
			}
		}
	}
	@out = sort { ($b->{'updated'} || 0) <=> ($a->{'updated'} || 0) } @out;
	# The browser cannot call the peer-gated host list, so the rail's machine
	# picker reads the roster from here. Only the fields a picker needs: a
	# manager url or a key never belongs in a page. The default row is marked.
	my @hosts;
	foreach my $h ( @{ &subs::agent_host_rows() } ) {
		my $row = {
			signatorial => ($h->{'signatorial'} // ''),
			hostname    => ($h->{'hostname'} // ''),
			local       => ($h->{'local'} ? 1 : 0),
		};
		$row->{'default'} = 1 if $h->{'default'};
		push @hosts, $row;
	}
	$c->render(json => { agents => \@out, hosts => \@hosts, default_host => $default_host });
}

# One thread's remembered turns (what a re-opened chat shows) and its title.
# GET /manager/agents/thread
sub action_37211 {
	my $c = shift;
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	# Only a coding thread can live on a peer; a guide thread is always here.
	if ($kind eq 'coding') {
		my ($host, $rm, $host_err) = &subs::agent_host_resolve($name, undef, $c->param('host'));
		if (defined $host_err && length $host_err) {
			$c->render(json => { error => $host_err });
			return;
		}
		if ($host ne 'local' && $rm) {
			my $reply = &subs::agent_host_forward($host, 'get', '/manager/agent/host/thread', { kind => $kind, name => $name });
			$c->render(json => $reply);
			return;
		}
	}
	my $turns = $kind eq 'coding' ? coding_conversation_load($name) : guide_conversation_load($name);
	# The ambient Guide thread (the bubble and the default associate) is one
	# synced conversation shared by the browser, the desktop and the phone. Its
	# archive is the history every panel reads, so the local saved turns cannot
	# shadow the voice and bubble turns the other surfaces added. A named
	# conversation keeps its own local thread and only falls back to the archive
	# when this machine has never saved it.
	if ($kind eq 'guide') {
		my $person = eval { $c->session('person_uuid') };
		$person = undef if !defined $person || ref $person || !length $person;
		unless (defined $person) {
			my $paired = eval { $c->session('app_device') || $c->session('device_uuid') };
			if (defined $paired && !ref $paired && length $paired) {
				my $row = eval { &subs::person_for_device($paired) };
				$person = $row->{'uuid'}
					if ref $row eq 'HASH' && defined $row->{'uuid'} && !ref $row->{'uuid'} && length $row->{'uuid'};
			}
		}
		my $device = &subs::device_setter();
		my $character = $c->param('character');
		$character = (defined $character && !ref $character) ? $character . '' : '';
		$character =~ s/^\s+|\s+$//g;
		my $key = &subs::guide_conversation_key({
			base => $name, person => $person, device => $device,
			(length $character ? (character => $character) : ()),
		});
		if ($key =~ /^character:/) {
			my $archived = &subs::guide_transcript_from_archive($key, {
				limit => 20, device => $device,
			});
			if (ref $archived eq 'ARRAY' && @{$archived}) {
				$turns = $archived;
			}
			elsif (!ref $turns || !@{ $turns }) {
				my $legacy = guide_conversation_load('thejawn_bubble');
				$turns = $legacy if ref $legacy eq 'ARRAY' && @{$legacy};
			}
		}
		elsif (!ref $turns || !@{ $turns }) {
			my $archived = &subs::guide_transcript_from_archive($key, {
				limit => 20, device => $device,
			});
			$turns = $archived if ref $archived eq 'ARRAY' && @{$archived};
		}
	}
	my ($row) = grep { ($_->{'kind'} || '') eq $kind && ($_->{'name'} || '') eq $name } @{ &agent_registry() };
	my $thread_title = ($row ? ($row->{'title'} || '') : '');
	$thread_title = &subs::coding_agent_title($name, $thread_title) if $kind eq 'coding' && length $thread_title;
	my $config = $kind eq 'coding' ? &subs::coding_conversation_config($name) : undef;
	$c->render(json => { kind => $kind, name => $name, title => $thread_title, agent_name => ($kind eq 'coding' ? &subs::coding_agent_name($name) : ''), transcript => $turns, config => $config, defaults => &subs::coding_defaults_get() });
}

# A guide associate's turns, saved as it goes so the history list knows where
# the thread stood. (The Coding agent's own route saves its side; this is the
# Guide half of the same registry.)
# POST /manager/agents/save
sub action_37223 {
	my $c = shift;
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	$name = 'assistant' unless length $name;
	# decode from bytes: Mojo hands params back as character strings, and a single
	# non-ASCII character (an em dash in the guide's own wording) would make
	# decode_json fail - which is how a good thread came back as an empty one.
	my $transcript_json = $c->param('transcript') // '';
	utf8::encode($transcript_json) if utf8::is_utf8($transcript_json);
	my $transcript = eval { decode_json $transcript_json } || [];
	$transcript = [] unless ref $transcript eq 'ARRAY';
	# An empty save must not wipe a thread that has something in it: a client-side
	# debounce that outlived its thread, or a decode that met a character, would
	# otherwise blank the turns the list counts. Nothing clears a conversation
	# through a save - deleting is its own route.
	unless (scalar @{$transcript}) {
		my $standing = $kind eq 'coding' ? coding_conversation_load($name) : guide_conversation_load($name);
		if (scalar @{$standing}) {
			return $c->render(json => { ok => 1, skipped => 'empty', name => $name, kind => $kind });
		}
	}
	if ($kind eq 'coding') { coding_conversation_save($name, $transcript); }
	else {
		my $warranty = &guide_message_warranty($name);
		foreach my $m ( @{$transcript} ) { $m->{'warranty'} = $warranty; }
		guide_conversation_save($name, $transcript);
	}
	# Only a save with turns names the thread in the rail: an empty save (a
	# debounce outliving its thread, e.g. after a delete) must not resurrect
	# a registry row for a conversation nobody holds any more.
	my $row = scalar @{$transcript} ? &agent_registry_note($kind, $name, $transcript) : {};
	$c->render(json => { ok => 1, title => ($row->{'title'} || ''), name => $name, kind => $kind });
}

# Throw an archived conversation away: its turns, its registry row and the
# choices it remembered. POST /manager/agents/delete
sub action_37256 {
	my $c = shift;
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { error => 'no such conversation' }) unless length $name;
	# The row the person pressed Delete on knows its host; the shared delete
	# resolves it (forwarding to its owner) and surfaces resolve errors.
	my ($ok, $error) = &subs::coding_conversation_delete($kind, $name, $c->param('host'));
	$c->render(json => { ok => $ok ? 1 : 0, error => ($ok ? undef : $error), kind => $kind, name => $name });
}

# Put a conversation in the trash, or bring it back. The flag is house-wide so
# the phone that archived it and the laptop that opens the rail agree.
# POST /manager/agents/archive
sub action_37257 {
	my $c = shift;
	my $kind = ($c->param('kind') // '') eq 'coding' ? 'coding' : 'guide';
	my $name = $c->param('name') // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { error => 'no such conversation' }) unless length $name;
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($name, undef, $c->param('host'));
	if ($kind eq 'coding' && $host ne 'local' && $rm) {
		my $reply = &subs::agent_host_forward($host, 'post', '/manager/agent/host/archive', {
			kind => $kind, name => $name, archived => ($c->param('archived') // ''),
		});
		&subs::agent_host_agents_forget($host) if ref $reply eq 'HASH' && $reply->{'ok'};
		$c->render(json => $reply);
		return;
	}
	return $c->render(json => { error => $host_err }) if length($host_err // '');
	my $archived = ($c->param('archived') // '') =~ /^(?:1|on|yes|true)$/i ? 1 : 0;
	if ($kind eq 'coding') {
		$archived = &subs::coding_conversation_archived_set($name, $archived);
	}
	else {
		&subs::setting_setter({ app => '__president', setting => 'agent_archived_guide_' . $name, value => $archived, device => 'all' });
	}
	$c->render(json => { ok => 1, kind => $kind, name => $name, archived => $archived });
}

# The associate's replies, spoken: the same house voice the watch's answers use
# (Piper first - see say_it), on the machine the person is at. The ask is the
# associate's own setting, ticked in its config menu; the route re-checks it, so
# a stale page cannot speak after the tick is off. The kind (answer, action,
# question or error) is the response-type switch under that tick: an action
# confirmation (music, a window change, an app write) is silent unless Actions
# is ticked, and the same switches drive the desktop wake listener.
# POST /manager/assistant/say
sub action_37270 {
	my $c = shift;
	my $text = $c->param('text') // '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0 }) unless length $text;
	if ((&subs::setting_grabber({ app => '__president', setting => 'assistant_speech', device => 'all' }) // '') ne 'on') {
		return $c->render(json => { ok => 0, note => 'speech is off' });
	}
	if (&subs::guide_speech_muted()) {
		return $c->render(json => { ok => 0, note => 'speech is muted' });
	}
	my $kind = lc($c->param('kind') // 'answer');
	$kind = 'answer' unless $kind =~ /^(?:answer|action|question|error)$/;
	unless (&subs::guide_speech_allowed($kind)) {
		return $c->render(json => { ok => 0, note => 'that response type is not spoken' });
	}
	my $spoken = substr($text, 0, 800);
	&subs::say_it($spoken);
	# The voice runs in a fork of its own, so the caller cannot hear it finish.
	# This estimate is a ceiling, not a target: opening the mic before the voice
	# ends cut the answer off, so keep the padding and let the client subtract
	# only its recogniser's measured warm-up.
	my $words = scalar( split /\s+/, $spoken );
	my $seconds = $words ? (0.8 + $words / 2.5) : 0;
	$c->render(json => { ok => 1, seconds => sprintf('%.2f', $seconds), ms => int($seconds * 1000) });
}

# One run of the Coding agent, queued. The work happens in perl/Coding.pl, a
# process the master keeps across a tree restart (lib/JawnOS/Domain/Coding.pm),
# so a reload or a restart no longer costs the answer. The panel polls
# /manager/coding/run for the steps as they are written.
# POST /manager/coding/heal
sub action_37291 {
	my $c = shift;
	my $task = $c->param('task') // '';
	$task =~ s/^\s+|\s+$//g;
	unless (length $task) { $c->render(json => { error => 'Tell me what to change.' }); return; }
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	# A Pen handoff names the room it came from, so the finished run can file
	# its answer back there instead of only in the IDE thread.
	my $pen_uuid = $c->param('pen_uuid') // '';
	$pen_uuid =~ s/[^A-Za-z0-9_-]//g;
	# A Pen handoff runs like the IDE thread the person is watching: copy that
	# thread's model, thinking switch and level, folder and host into the new
	# thread before the run is queued. The Pen sends the IDE's selected thread in
	# `source`; with none, the newest IDE agent thread that has settings stands in
	# (`coding_model_ide_agent_<ms>`). An ordinary IDE send names neither, so its
	# own conversation is untouched.
	my $source = $c->param('source') // '';
	$source =~ s/[^A-Za-z0-9_-]//g;
	if (!length $source && $conversation =~ /\Apen-/) {
		my $rows = eval {
			&subs::db_query(q{select setting from settings where app = ? and setting like ?},
				'__president', 'coding_model_ide_agent_%')->hashes;
		} || [];
		my @ranked;
		foreach my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			my ($ms) = ($row->{'setting'} // '') =~ /^coding_model_ide_agent_(\d+)$/;
			push @ranked, [ $ms + 0, 'ide_agent_' . $ms ] if defined $ms && length $ms;
		}
		@ranked = sort { $b->[0] <=> $a->[0] } @ranked;
		$source = $ranked[0][1] if @ranked;
	}
	if (length $source && $source ne $conversation) {
		my $src = &subs::coding_conversation_config($source);
		if (ref $src eq 'HASH') {
			&subs::coding_conversation_config_set($conversation, {
				model => $src->{'model'},
				thinking => $src->{'thinking'},
				thinking_level => $src->{'thinking_level'},
				folder => $src->{'folder'},
				host => $src->{'host'},
				access => $src->{'access'},
			});
		}
	}
	# The pane sends the model and thinking it is showing with the task, so a
	# change is effective even if the settings write that saved it is still in
	# flight. Only the fields present are touched.
	my %config_set;
	foreach my $key (qw(model thinking thinking_level folder access auto_approve)) {
		my $value = $c->param($key);
		$config_set{$key} = $value if defined $value;
	}
	&subs::coding_conversation_config_set($conversation, \%config_set) if scalar keys %config_set;
	# A remote host does the work; this machine is only the gateway, so it must
	# not insist on a local model. The host enforces its own model setting.
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, undef, $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		my $config = &subs::coding_conversation_config($conversation);
		my $reply = &subs::agent_host_forward($host, 'post', '/manager/agent/host/heal', {
			task => $task,
			conversation => $conversation,
			model => $config->{'model'},
			thinking => $config->{'thinking'},
			thinking_level => $config->{'thinking_level'},
			folder => $config->{'folder'},
			( length $pen_uuid ? ( pen_uuid => $pen_uuid ) : () ),
		});
		if (ref $reply eq 'HASH' && !($reply->{'error'} // '')) {
			&subs::agent_host_set($conversation, $host);
			&subs::agent_host_run_set($reply->{'run'}, $host) if ($reply->{'run'} // '') =~ /^[0-9]+$/;
			# The host's worker writes its own registry row; this machine needs
			# one too, or a conversation the person just started is missing from
			# the local rail. Its turns are proxied from the host.
			&agent_registry_note('coding', $conversation, [ { role => 'user', content => $task } ]);
		}
		$reply->{'host'} = $host if ref $reply eq 'HASH';
		$c->render(json => $reply);
		return;
	}
	# A local run stamps its thread with this machine's identity, so a conversation
	# started before the config setter named the machine is still addressable from
	# another device later. The run is on this machine by definition here.
	if ($host eq 'local') {
		my $mine = &subs::agent_host_sig();
		&subs::agent_host_set($conversation, $mine) if length $mine;
	}
	my $config = &subs::coding_conversation_config($conversation);
	my $model = $config->{'model'};
	unless (length($model // '')) { $c->render(json => { error => "No Coding model is set (Configure \x{2192} Platform)." }); return; }
	my $run = eval { &subs::coding_run_enqueue($task, $conversation, undef, $pen_uuid) };
	unless ($run) {
		my $why = $@ || 'the coding queue could not be written';
		$why =~ s/\s+/ /g;
		$c->render(json => { error => 'Could not queue the run: ' . $why });
		return;
	}
	# The rail needs a row for the thread this run belongs to; the note also
	# gives a new thread its title from the task.
	&agent_registry_note('coding', $conversation, [ { role => 'user', content => $task } ]);
	$c->render(json => { ok => 1, run => $run, conversation => $conversation, queued => 1, host => $host });
}

# The state of one run, or of the newest run for a conversation. This is what
# the panel polls: steps are appended by the worker between model turns, and
# the final answer lands in the same record.
# GET /manager/coding/run
sub action_37569 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $conversation = $c->param('conversation') || 'coding';
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, ($id =~ /^[0-9]+$/ ? $id : undef), $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		my %params = (conversation => $conversation);
		$params{'id'} = $id if $id =~ /^[0-9]+$/;
		# The panel sends the step count it already holds; carry it over the
		# rail too, so a peer-hosted run answers with the same short tail.
		$params{'from'} = $c->param('from') if defined $c->param('from');
		$c->render(json => &subs::agent_host_forward($host, 'get', '/manager/agent/host/run', \%params));
		return;
	}
	if ($id =~ /^[0-9]+$/) {
		$c->render(json => &subs::coding_run_view($id, { from => $c->param('from') }));
		return;
	}
	$c->render(json => &subs::coding_run_current($conversation));
}

# Stop a run after the step it is on. The worker checks the flag between model
# turns; nothing already written to the repo is rolled back.
# POST /manager/coding/cancel
sub action_37570 {
	my $c = shift;
	# The pane sends "id"; an older pane sent "run", so both are accepted. The
	# conversation fallback below still covers a request that names neither.
	my $id = $c->param('id') // $c->param('run') // '';
	my $conversation = $c->param('conversation') || 'coding';
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, ($id =~ /^[0-9]+$/ ? $id : undef), $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { error => $host_err });
		return;
	}
	my $slot = $c->param('slot') // '';
	if ($host ne 'local' && $rm) {
		my %params = (conversation => $conversation);
		$params{'id'} = $id if $id =~ /^[0-9]+$/;
		$params{'slot'} = $slot if $slot =~ /^[0-9]+$/;
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/cancel', \%params));
		return;
	}
	unless ($id =~ /^[0-9]+$/) {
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
	$c->render(json => { ok => 1, run => $id + 0 });
}

# A word to a run that is already going. The run finishes the step it is on,
# then reads the note as a new user turn and keeps going - it does not start
# over. POST /manager/coding/steer
sub action_37582 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $text = $c->param('text') // '';
	$text =~ s/^\s+|\s+$//g;
	my $conversation = $c->param('conversation') || 'coding';
	if (!length $text) {
		$c->render(json => { ok => 0, error => 'nothing to steer with' });
		return;
	}
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, ($id =~ /^[0-9]+$/ ? $id : undef), $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { ok => 0, error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		my %params = (conversation => $conversation, text => $text);
		$params{'id'} = $id if $id =~ /^[0-9]+$/;
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/steer', \%params));
		return;
	}
	unless ($id =~ /^[0-9]+$/) {
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	unless ($id =~ /^[0-9]+$/ && &subs::coding_run_steer($id, $text)) {
		$c->render(json => { ok => 0, error => 'no run to steer' });
		return;
	}
	$c->render(json => { ok => 1, run => $id + 0 });
}

# Queue a settled run's branch on the trunk. A run that used its turn budget
# after the commit leaves the branch in its worktree; this is the press that
# puts it in the landing queue. The run may live on a peer, so the request
# forwards over the signed rail exactly like cancel.
# POST /manager/coding/land
sub action_37579 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $conversation = $c->param('conversation') || 'coding';
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, ($id =~ /^[0-9]+$/ ? $id : undef), $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { ok => 0, error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		my %params = (conversation => $conversation);
		$params{'id'} = $id if $id =~ /^[0-9]+$/;
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/land', \%params));
		return;
	}
	unless ($id =~ /^[0-9]+$/) {
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	unless ($id =~ /^[0-9]+$/) {
		$c->render(json => { ok => 0, error => 'no such run' });
		return;
	}
	$c->render(json => &subs::coding_land_run($id));
}

# Compact a conversation into a handoff note and its last two turns, so the next
# run sends less history. A live run owns the thread, so the helper refuses
# until it settles; the pane may live on a peer, so the press forwards.
# POST /manager/coding/compact
sub action_37580 {
	my $c = shift;
	my $conversation = $c->param('conversation') || 'coding';
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, undef, $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { ok => 0, error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/compact',
			{ conversation => $conversation }));
		return;
	}
	$c->render(json => &subs::coding_conversation_compact($conversation));
}

# Give a conversation its row in the rail before its first task. The rail is the
# registry, and a thread only got a row when a task was sent, so a thread started
# with + New - and the draft typed into it - was missing from the list (and from
# the reload that reads it) until then. A row that already exists keeps the
# title, turns and preview its runs wrote.
# POST /manager/agents/open
sub action_37581 {
	my $c = shift;
	my $conversation = $c->param('conversation') || '';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { ok => 0, error => 'a conversation name is required' }) unless length $conversation;
	my ($existing) = grep { ($_->{'kind'} || '') eq 'coding' && ($_->{'name'} || '') eq $conversation } @{ &agent_registry() };
	if ($existing) {
		$c->render(json => { ok => 1, conversation => $conversation, existing => 1 });
		return;
	}
	# The panel's config save names the machine the thread runs on; this note only
	# puts the row in the list, with no turns and no title yet.
	my $row = &agent_registry_note('coding', $conversation, []);
	$c->render(json => { ok => 1, conversation => $conversation, title => ($row->{'title'} || '') });
}

# Remember a conversation's host, model, thinking switch or thinking level. The
# agent pane sends only what changed, so one picker cannot reset another. The run
# reads these settings when it starts; a change mid-run waits for the next task.
# POST /manager/coding/config
sub action_37573 {
	my $c = shift;
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my %set;
	foreach my $key (qw(model thinking thinking_level host folder access auto_approve)) {
		my $value = $c->param($key);
		$set{$key} = $value if defined $value;
	}
	# '__defaults__' is not a conversation: it saves the IDE defaults a new
	# thread starts from, resolved through the same host logic as a thread
	# (the host stores its own copy where its runs happen). Captured before
	# the name is sanitised/defaulted, handled before any per-conversation
	# write so no coding_<key>___defaults__ rows are ever made.
	if ((($c->param('conversation') // '') eq '__defaults__')) {
		my ($host, $rm) = &subs::agent_host_resolve('__defaults__', undef, $c->param('host'));
		if ($host ne 'local' && $rm) {
			my %forward = (conversation => '__defaults__', %set);
			my $reply = &subs::agent_host_forward($host, 'post', '/manager/agent/host/config', \%forward);
			if (ref $reply eq 'HASH' && ref $reply->{'config'} eq 'HASH') {
				my %out = %{$reply};
				$out{'host'} = $host;
				$c->render(json => \%out);
			}
			else {
				my $why = (ref $reply eq 'HASH' && $reply->{'error'}) ? $reply->{'error'} : 'the host did not take the change';
				$c->render(json => { ok => 0, error => $why, host => $host });
			}
			return;
		}
		my $defaults = &subs::coding_defaults_set(\%set);
		$c->render(json => { ok => 1, defaults => $defaults, config => { %{$defaults}, thinks => (&subs::coding_model_thinks($defaults->{'model'}) ? 1 : 0) }, host => 'local' });
		return;
	}
	my $config = &subs::coding_conversation_config_set($conversation, \%set);
	# A remote host must run the choice too, or the next task there would use the
	# model and thinking it held before this picker was touched. The panel names
	# the host on the save as the thread route does; resolving only the stored
	# host let a gateway write the choice locally while the host kept the old one,
	# and the next reload (which reads the host) put the control back.
	my ($host, $rm) = &subs::agent_host_resolve($conversation, undef, $c->param('host'));
	if ($host ne 'local' && $rm) {
		my %forward = (conversation => $conversation, %set);
		my $reply = &subs::agent_host_forward($host, 'post', '/manager/agent/host/config', \%forward);
		if (ref $reply eq 'HASH' && ref $reply->{'config'} eq 'HASH') {
			$config = $reply->{'config'};
		}
		else {
			my $why = (ref $reply eq 'HASH' && $reply->{'error'}) ? $reply->{'error'} : 'the host did not take the change';
			$c->render(json => { ok => 0, error => $why, host => $host });
			return;
		}
	}
	$c->render(json => { ok => 1, config => $config, host => $host });
}

# Add, replace or remove a project the IDE and its agents can work in. The
# registry is one house setting (see coding_project_list); this machine's
# browser writes it, and the folders it names are this machine's paths.
# POST /manager/coding/project
# Add, replace or remove a project folder. A path that is not there yet is
# answered needs_create first (the form asks, with its Cloudsync checkbox);
# create=1 makes the folder (plain, no git init - a non-git folder is worked
# in place) and cloudsync=1 then mirrors it to the house devices.
sub action_37583 {
	my $c = shift;
	if (($c->param('remove') || '') eq '1') {
		my $gone = &subs::coding_project_remove($c->param('name') || '');
		$c->render(json => { ok => $gone ? 1 : 0,
			error => ($gone ? undef : 'no such project'),
			projects => &subs::coding_project_list() });
		return;
	}
	my $path = &subs::home($c->param('path') || '');
	$path =~ s{/+$}{} unless $path eq '/';
	if (length $path && !-d $path) {
		if (($c->param('create') || '') ne '1') {
			$c->render(json => { ok => 0, needs_create => 1, path => $path,
				error => 'folder does not exist yet',
				projects => &subs::coding_project_list() });
			return;
		}
		my $made = eval { require File::Path; File::Path::make_path($path); 1 };
		if (!$made || !-d $path) {
			$c->render(json => { ok => 0, error => 'could not create that folder',
				projects => &subs::coding_project_list() });
			return;
		}
	}
	my $rec = &subs::coding_project_save({
		name => $c->param('name'), label => $c->param('label'), path => $path,
		base_ref => $c->param('base_ref'), kind => $c->param('kind'),
		test_command => $c->param('test_command'),
	});
	if (!$rec) {
		$c->render(json => { ok => 0,
			error => 'a project needs a name and a folder that exists',
			projects => &subs::coding_project_list() });
		return;
	}
	my $cloud;
	if (($c->param('cloudsync') || '') eq '1') {
		$cloud = eval { &subs::coding_project_cloudsync_register($path) }
			|| { ok => 0, error => 'cloudsync failed' };
		if (!$cloud->{'ok'}) {
			$c->render(json => { ok => 0,
				error => 'project saved, but CloudSync failed: ' . ($cloud->{'error'} || ''),
				project => $rec, cloudsync => $cloud,
				projects => &subs::coding_project_list() });
			return;
		}
	}
	$c->render(json => { ok => 1, project => $rec, cloudsync => $cloud,
		projects => &subs::coding_project_list() });
}

# A note the nightly selected as work for the Coding agent becomes an IDE
# thread. The note is the JawnOS category and is still open; its conversation is
# note-<uuid>, so the next night finds the same thread rather than making a
# second. The run completes the note when it finishes cleanly.
# POST /manager/coding/note
sub action_37575 {
	my $c = shift;
	my $uuid = $c->param('uuid') // '';
	$uuid =~ s/[^A-Za-z0-9_-]//g;
	return $c->render(json => { ok => 0, error => 'a note uuid is required' }) unless length $uuid;
	my ($note) = eval { &subs::db_select('notes', ['uuid', 'text', 'category', 'status', 'ost'], { uuid => $uuid })->hashes };
	if (ref $note ne 'HASH') {
		$c->render(json => { ok => 0, error => 'no such note' });
		return;
	}
	if (($note->{'ost'} // '') eq 'deleting') {
		$c->render(json => { ok => 1, skipped => 'deleted', conversation => 'note-' . $uuid });
		return;
	}
	if (lc($note->{'category'} // '') ne 'jawnos') {
		$c->render(json => { ok => 1, skipped => 'not for coding', conversation => 'note-' . $uuid });
		return;
	}
	if (&subs::notes_status_effective($note->{'status'}) eq 'completed') {
		$c->render(json => { ok => 1, skipped => 'completed', conversation => 'note-' . $uuid });
		return;
	}
	my $text = $note->{'text'} // '';
	$c->render(json => &subs::coding_note_thread($uuid, $text));
}

# The models this conversation may choose. Built once per catalogue signature:
# the picker opens far more often than the catalogue changes, and building it
# probes the providers. `thinks` is per model, so the pane can disable the level
# picker for a model that cannot reason.
# GET /manager/agents/models
sub action_37574 {
	my $c = shift;
	my $sig = eval { &subs::ai_catalogue_signature() } // '';
	my $hit = eval { &subs::cache_get({ app => 'mail', context => 'coding_models', subcontext => $sig }) };
	my $models;
	if (ref $hit eq 'HASH' && ref $hit->{'models'} eq 'ARRAY') { $models = $hit->{'models'}; }
	else {
		my $flat = &subs::pen_model_choices(
			&subs::ai_catalogue_available(&subs::ai_model_catalogue('chat'))
		);
		$models = [
			map {
				{
					value  => ($_->{'model'} // ''),
					name   => ($_->{'name'} // $_->{'model'} // ''),
					short  => ($_->{'short'} // ''),
					group  => ($_->{'group'} // ''),
					caps   => [ @{ ref $_->{'caps'} eq 'ARRAY' ? $_->{'caps'} : [] } ],
					paid   => ($_->{'paid'} ? 1 : 0),
					trial  => ($_->{'trial'} ? 1 : 0),
					label  => &subs::ai_model_choice_label($_),
					thinks => (&subs::ai_model_thinks($_->{'model'}) ? 1 : 0),
				}
			} grep { length($_->{'model'} // '') } @{$flat}
		];
		eval { &subs::cache_set({ app => 'mail', context => 'coding_models', subcontext => $sig, warranty => '-10m' }, { models => $models }) }
			if scalar @{$models};
	}
	my ($house_model, $house_fallback) = &subs::ai_role_models('coding_assistant');
	my $house_level = &subs::ai_role_thinking_effective('coding_assistant');
	# The folders the pane may pick from: this tree plus every location the person
	# has configured for this device. The input still accepts a typed path.
	my @folders = ( { label => 'This tree', path => &subs::home('~/jawnos') } );
	my %seen_folder = ( &subs::home('~/jawnos') => 1 );
	# Registered projects come next (the list already folds the legacy
	# *_location folders in as plain projects, deduped by path here).
	foreach my $proj (@{&subs::coding_project_list()}) {
		my $path = $proj->{'path'};
		next unless defined $path && length $path && -d $path;
		next if $seen_folder{$path}++;
		push @folders, { label => ($proj->{'label'} || $proj->{'name'}), path => $path };
	}
	my $misc = eval { &subs::misc_setting_list() } || {};
	my $device = &subs::device_setter();
	my $rows = (ref $misc eq 'HASH' && ref $misc->{$device} eq 'HASH') ? $misc->{$device} : {};
	foreach my $name ( sort grep { /_location$/ } keys %{$rows} ) {
		my $path = $rows->{$name};
		next unless defined $path && length $path;
		$path = &subs::home($path);
		next unless -d $path;
		next if $seen_folder{$path}++;
		(my $label = $name) =~ s/_location$//;
		push @folders, { label => &subs::format_name($label), path => $path };
	}
	$c->render(json => {
		models => $models,
		default_model => ($house_model // ''),
		fallback => ($house_fallback // ''),
		default_thinking => (length($house_level // '') ? 'on' : 'off'),
		default_thinking_level => &subs::ai_thinking_level($house_level),
		folders => \@folders,
		default_folder => &subs::home('~/jawnos'),
	});
}
# Approve or reject the commit a paused run is waiting on. The worker is asleep
# between two polls; it takes the answer off its own setting and either runs the
# commit it already showed or stops without one. The verdict is not written into
# the run snapshot: the worker owns that, and two writers of one blob lose one.
# POST /manager/coding/approve
sub action_37571 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $conversation = $c->param('conversation') || 'coding';
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, ($id =~ /^[0-9]+$/ ? $id : undef), $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		my %params = (conversation => $conversation);
		$params{'id'} = $id if $id =~ /^[0-9]+$/;
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/approve', \%params));
		return;
	}
	unless ($id =~ /^[0-9]+$/) {
		my $current = &subs::coding_run_current($conversation);
		$id = $current->{'run'} // '';
	}
	my $state = $id =~ /^[0-9]+$/ ? &subs::coding_run_state_load($id) : {};
	unless (ref $state eq 'HASH' && ($state->{'state'} // '') eq 'awaiting_approval') {
		$c->render(json => { error => 'no run awaiting approval' });
		return;
	}
	# A paused review is only answered by the worker that opened it.
	unless (&subs::coding_worker_alive()) {
		$c->render(json => { error => 'the background coding process is not running, so nothing would take the answer' });
		return;
	}
	&subs::coding_verdict_set($id, 'approve');
	$c->render(json => { ok => 1 });
}

# POST /manager/coding/reject
sub action_37572 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $conversation = $c->param('conversation') || 'coding';
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, ($id =~ /^[0-9]+$/ ? $id : undef), $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		my %params = (conversation => $conversation);
		$params{'id'} = $id if $id =~ /^[0-9]+$/;
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/reject', \%params));
		return;
	}
	unless ($id =~ /^[0-9]+$/) {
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
	$c->render(json => { ok => 1 });
}

# Start a fresh conversation: forget the stored thread so the next run begins clean.
# POST /manager/coding/forget
sub action_37338 {
	my $c = shift;
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, undef, $c->param('host'));
	if (defined $host_err && length $host_err) {
		$c->render(json => { error => $host_err });
		return;
	}
	if ($host ne 'local' && $rm) {
		$c->render(json => &subs::agent_host_forward($host, 'post', '/manager/agent/host/forget', { conversation => $conversation }));
		return;
	}
	coding_conversation_save($conversation, []);
	&subs::coding_conversation_epoch_bump($conversation);
	&agent_registry_note('coding', $conversation, []);
	$c->render(json => { ok => 1, conversation => $conversation });
}

# ---- the records watch (the database's self-heal) --------------------------
# The fixed audit of the appointments table for the fault classes that corrupt
# the person's numbers. This route is the dry run: it returns the findings and
# the prompt the Coding agent would be given, and writes nothing. Staging,
# approval and Apply follow the error watch's shape (staged_records).
# GET /manager/records/audit
sub action_37352 {
	my $c = shift;
	my $h = $c->param('hours');
	# hours=0 is all time
	my $hours = (defined $h && $h =~ /^[0-9]+$/) ? $h : 48;
	my $report = &subs::records_audit($hours * 3600000);
	$c->render(json => { report => $report, prompt => &subs::records_audit_prompt() });
}

# A peer that holds a session's real end (the phone's accurate copy) closes it
# here over the signed rail: no browser session, no view to fan out, and only a
# row this machine already has. This is the quiet repair the records watch
# applies locally, which is what a peer needs when its own open row has a newer
# server_time than the stopped copy and the merge skips it.
# POST /manager/records/repair
sub action_37365 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	# A peer that holds the accurate copy asks this machine to clear the records a
	# bridge bug mangled (a millisecond date read as a span of minutes). This runs
	# only the unmistakable bad-date pass, is idempotent, and writes through the
	# same tombstones the mesh already uses; the caller is a pinned, signed peer.
	if (($c->param('mode') || '') eq 'bad_dates') {
		my $res = &subs::records_repair_bad_dates();
		$c->render(json => { ok => 1, mode => 'bad_dates', %{$res} });
		return;
	}
	my $app = &subs::unformat_name($c->param('app'));
	my $uuid = $c->param('uuid');
	my $action = $c->param('action') || 'repair';
	my $stop = $c->param('stop_timestamp');
	my $start = $c->param('timestamp');
	unless ($app && $uuid) {
		$c->render(json => { ok => 0, error => 'app and uuid are required' });
		return;
	}
	my $row = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hash;
	unless ($row) { $c->render(json => { ok => 0, error => 'no such session' }); return; }
	# An orphan the accurate copy does not hold at all is removed, not closed:
	# the tombstone is what stops a peer re-adding it on the next merge.
	if ($action eq 'delete') {
		&subs::records_tombstone($app, $uuid);
		$c->render(json => { ok => 1, deleted => $uuid, app => $app });
		return;
	}
	unless (defined $stop && $stop =~ /^\d+$/) {
		$c->render(json => { ok => 0, error => 'stop_timestamp is required to repair' });
		return;
	}
	$start = $row->{'timestamp'} unless (defined $start && $start =~ /^\d+$/);
	unless (defined $start && $start =~ /^\d+$/ && $stop >= $start) {
		$c->render(json => { ok => 0, error => 'stop_timestamp must not precede the start' });
		return;
	}
	my $dur = &subs::records_repair($app, $uuid, $start, $stop);
	$c->render(json => { ok => 1, app => $app, uuid => $uuid, timestamp => $start, stop_timestamp => $stop, duration => $dur });
}

# The records watch's staging area: the findings the audit staged, each with the
# actions it proposes. Review, apply, discard - the same shape as the error
# watch's fixes, and the same rule: nothing is written until Apply.
# POST /manager/records/scan
sub action_37412 {
	my $c = shift;
	my $hours = $c->param('hours');
	my $window = (defined $hours && $hours =~ /^[0-9]+$/) ? $hours * 3600000 : 172800000;
	$c->render(json => &subs::records_stage_scan($window));
}

# GET /manager/records/fixes
sub action_37418 {
	my $c = shift;
	my $rows = eval { &subs::db_query('select * from staged_records where status in (?, ?, ?) order by ost desc limit 100', 'new', 'proposed', 'failed')->hashes } || [];
	my @out;
	foreach my $r ( @{$rows} ) {
		push @out, {
			uuid => $r->{'uuid'}, kind => $r->{'kind'}, app => $r->{'app'},
			signature => $r->{'signature'}, sample => $r->{'sample'},
			proposed => (eval { decode_json $r->{'proposed'} } || {}),
			status => $r->{'status'}, note => $r->{'note'}, last_seen => $r->{'last_seen'},
		};
	}
	$c->render(json => { findings => \@out });
}

# GET /manager/records/fixes_fixed
sub action_37432 {
	my $c = shift;
	my $rows = eval { &subs::db_query('select * from staged_records where status = ? order by ost desc limit 200', 'applied')->hashes } || [];
	$c->render(json => { fixed => [ map { { uuid => $_->{'uuid'}, kind => $_->{'kind'}, app => $_->{'app'}, sample => $_->{'sample'}, note => $_->{'note'}, last_seen => $_->{'last_seen'} } } @{$rows} ] });
}

# POST /manager/records/fixes_apply
sub action_37437 {
	my $c = shift;
	$c->render(json => &subs::records_fix_apply($c->param('uuid')));
}

# POST /manager/records/fixes_discard
sub action_37441 {
	my $c = shift;
	&subs::db_update('staged_records', { status => 'discarded' }, { uuid => $c->param('uuid') });
	$c->render(json => { discarded => $c->param('uuid') });
}

# POST /manager/records/fixes_retry
sub action_37446 {
	my $c = shift;
	&subs::db_update('staged_records', { status => 'proposed', note => '' }, { uuid => $c->param('uuid') });
	$c->render(json => { retried => $c->param('uuid') });
}

# Talk a finding through with the Coding agent before applying it: a real
# appointment can be surprisingly long, so the audit finds and the agent reads.
# POST /manager/records/fixes_ask
sub action_37453 {
	my $c = shift;
	my $answer = &subs::records_ask($c->param('uuid'), $c->param('question'), $c->param('history'));
	$c->render(json => { answer => $answer });
}

# "Leave this app alone": a class of appointment the person knows is real (a home
# stay, a long ailment). The audit never reports that app again until the setting
# is cleared by hand.
# POST /manager/records/fixes_exempt
sub action_37461 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $row = eval { &subs::db_select('staged_records', undef, { uuid => $uuid })->hash };
	my $app = $c->param('app') || ($row && $row->{'app'});
	&subs::records_exempt_add($app) if $app;
	&subs::db_update('staged_records', { status => 'discarded', note => 'left alone by the person' }, { uuid => $uuid }) if $uuid;
	$c->render(json => { exempt => $app });
}

# POST /manager/records/fixes_clear
sub action_37470 {
	my $c = shift;
	&subs::db_query('delete from staged_records');
	$c->render(json => { ok => 1 });
}

# ---- the error watch's staging area ---------------------------------------
# The watcher (President) records every new error in staged_fixes; with a Coding
# model set, the agent stages a proposed fix on the row. These routes list what
# is waiting, throw a row away, and apply one - writing its files, checking
# they compile, then the finishing routine (bump, commit, push). Restarting so
# an applied fix goes live is the person's own word, from the panel's button.
# GET /manager/coding/fixes
sub action_37481 {
	my $c = shift;
	my $rows = eval { &subs::db_query('select * from staged_fixes where status in (?, ?, ?) order by ost desc limit 50', 'new', 'proposed', 'failed')->hashes } || [];
	my @out;
	foreach my $r ( @{$rows} ) {
		my $files = eval { decode_json $r->{'files'} } || {};
		push @out, {
			uuid => $r->{'uuid'},
			source => $r->{'source'},
			signature => $r->{'signature'},
			sample => $r->{'sample'},
			tally => ($r->{'tally'} || 0) + 0,
			status => $r->{'status'},
			model => $r->{'model'},
			summary => $r->{'summary'},
			note => $r->{'note'},
			created => $r->{'ost'},
			last_seen => $r->{'last_seen'},
			files => [ map { { path => $_, bytes => length($files->{$_}) } } sort keys %{$files} ],
		};
	}
	$c->render(json => {
		fixes => \@out,
		watching => ((&subs::setting_grabber({ app => 'mail', setting => 'error_watch' }) // '') eq 'on' ? 1 : 0),
	});
}

# The fixed list: every error the watch caught and the Coding agent fixed - a
# row turns 'applied' only once the finishing routine (bump, commit, push) has
# run, and its note carries when it shipped and the version it shipped as. Read
# from Configure -> Plat's Self-healing card, under the auto-heal tick.
# GET /manager/coding/fixes_fixed
sub action_37511 {
	my $c = shift;
	my $rows = eval { &subs::db_query('select * from staged_fixes where status = ? order by ost desc limit 100', 'applied')->hashes } || [];
	my @out;
	foreach my $r ( @{$rows} ) {
		my $files = eval { decode_json $r->{'files'} } || {};
		my ($applied, $version) = (($r->{'note'} || '') =~ /^applied\s+(\d+)(?:\s+as\s+v(\S+))?/) ? ($1, $2) : (undef, undef);
		push @out, {
			uuid => $r->{'uuid'},
			source => $r->{'source'},
			signature => $r->{'signature'},
			sample => $r->{'sample'},
			summary => $r->{'summary'},
			model => $r->{'model'},
			seen => ($r->{'tally'} || 0) + 0,
			created => $r->{'ost'},
			applied => $applied,
			version => $version,
			files => [ sort keys %{$files} ],
		};
	}
	$c->render(json => { fixed => \@out });
}

# POST /manager/coding/fixes_discard
sub action_37534 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $row = &subs::db_select('staged_fixes', undef, { uuid => $uuid })->hash;
	unless ($row) { $c->render(json => { error => 'no such caught error' }); return; }
	&subs::db_update('staged_fixes', { status => 'discarded' }, { uuid => $uuid });
	$c->render(json => { discarded => $uuid });
}

# POST /manager/coding/fixes_retry
sub action_37542 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $row = &subs::db_select('staged_fixes', undef, { uuid => $uuid })->hash;
	unless ($row) { $c->render(json => { error => 'no such caught error' }); return; }
	# back to the queue: the watcher proposes it again on a later pass (for a row
	# whose proposal failed - an unreachable model, a bad key - or one that sat
	# waiting for a model that has since been set)
	&subs::db_update('staged_fixes', { status => 'new', summary => '', note => '', files => '', steps => '' }, { uuid => $uuid });
	$c->render(json => { retried => $uuid });
}

# POST /manager/coding/fixes_clear
sub action_37553 {
	my $c = shift;
	# empty the list - the queue and its history: a caught error that comes back
	# is caught again from scratch, and an applied fix lives in git, not here
	&subs::db_query('delete from staged_fixes');
	$c->render(json => { ok => 1 });
}

# POST /manager/coding/fixes_apply
sub action_37560 {
	my $c = shift;
	# the engine lives in subroutines so the watch's auto-approve reaches the same
	# code: write the files, check the Perl, bump, commit what was written, push
	my $out = eval { &subs::staged_fix_apply($c->param('uuid')) };
	$out = { error => 'the apply failed: ' . ($@ || 'no result') } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/coding/restart
sub action_37568 {
	my $c = shift;
	&subs::restart_request('the coding panel asked for a restart');
	$c->render(json => { ok => 1 });
}

# ---- fatal browser JavaScript, reported by public/js/universal.js -----------
# The watch's third ear: an uncaught exception, an unhandled promise rejection,
# or a script/stylesheet that would not load, straight from whichever page hit
# it. Recorded the way the log watch records one (signature first, so a page
# throwing every frame is one row with a tally), and only while the watch is on.
# POST /manager/js_error
sub action_37578 {
	my $c = shift;
	return $c->render(json => { ok => 0 }) unless (&subs::setting_grabber({ app => 'mail', setting => 'error_watch' }) // '') eq 'on';
	my $body = eval { decode_json($c->req->body // '') } || {};
	my $message = $body->{'message'} // $c->param('message') // '';
	my $source = $body->{'source'} // $c->param('source') // '';
	my $line = (($body->{'line'} // $c->param('line') // 0) + 0);
	my $stack = $body->{'stack'} // '';
	my $page = $body->{'page'} // '';
	my $tally = ((($body->{'count'} // 1) + 0) || 1);
	$message =~ s/\s+/ /g;
	$message =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0 }) unless length $message || length $source;
	# a floor under a runaway page: the rows are cheap, but a thousand of them is
	# not a queue anyone wants to read
	my $staged = &subs::db_query("select count(*) as n from staged_fixes where source = 'js'")->hashes->[0];
	return $c->render(json => { ok => 0, note => 'enough browser errors staged for now' }) if $staged && ($staged->{'n'} || 0) >= 200;
	my $sample = 'JavaScript error on page ' . ($page || '?') . ': ' . $message
		. ($source ? ' (' . $source . ($line ? ':' . $line : '') . ')' : '')
		. (length $stack ? "\n" . substr($stack, 0, 1200) : '');
	my $row = &subs::staged_fix_note({
		source => 'js',
		sample => $sample,
		signature_text => $message . ' (' . $source . ':' . $line . ')',
		tally => $tally,
	});
	$c->render(json => { ok => 1, signature => ($row->{'signature'} || '') });
}

# ---- live page diagnostics, reported by universal/09_webui_diag.js ----------
# POST /manager/webui_diag
# A real browser/desktop page answers a `webuiDiag` console command from the
# Coding agent's `webui` mode live. The request id is the answer file's prefix;
# the agent polls ~/.president/webui_diag and deletes answered files. Written
# to a temp name and renamed so the reader never sees half a JSON document.
sub action_37590 {
	my $c = shift;
	my $raw = $c->req->body // '';
	if (length($raw) > 262144) {
		$c->render(json => { ok => 0, error => 'body too large' });
		return;
	}
	my $body = eval { decode_json($raw) } || {};
	my $rid = $body->{'rid'} // $c->param('rid') // '';
	$rid =~ s/[^A-Za-z0-9_-]//g;
	$rid = substr($rid, 0, 80);
	my $snap = $body->{'snapshot'};
	unless (length $rid && ref $snap eq 'HASH') {
		$c->render(json => { ok => 0, error => 'rid and snapshot are required' });
		return;
	}
	my $dir = &subs::home('~/.president/webui_diag');
	my $made = eval { require File::Path; File::Path::make_path($dir); 1 };
	unless ($made) {
		$c->render(json => { ok => 0, error => 'could not open the diagnostics folder' });
		return;
	}
	my $file = "$dir/${rid}_" . &subs::random_string_creator(8) . '.json';
	my $tmp = "$file.tmp";
	my $json = eval { encode_json({ rid => $rid, at => &subs::rightNow(), snapshot => $snap }) };
	unless (defined $json && length $json) {
		$c->render(json => { ok => 0, error => 'could not encode the snapshot' });
		return;
	}
	my $wrote = eval {
		&write_file($tmp, $json);
		chmod 0600, $tmp;
		rename($tmp, $file) or die "rename: $!";
		1;
	};
	unless ($wrote) {
		unlink $tmp if -e $tmp;
		$c->render(json => { ok => 0, error => 'could not store the snapshot' });
		return;
	}
	# Bound the folder: now and then drop answers older than an hour that no
	# agent collected (a crashed run).
	if (rand() < 0.02) {
		foreach my $old ( glob("$dir/*.json") ) {
			next unless -f $old && (time() - (stat($old))[9]) > 3600;
			unlink $old;
		}
	}
	$c->render(json => { ok => 1 });
}


# GET /manager/telephony
sub action_40591 {
	my $c = shift;
	$c->render(json => { ok => 1, %{ &telephony_status() } });
}

# The page's road when it is not inside the app's WebView (no window.JawnSms):
# the tree asks the device bridge itself. This was the app-that-has-not-landed
# fallback, termux-sms-send; the bridge is the only sender now.
# POST /manager/sms/device
sub action_40666 {
	my $c = shift;
	my $digits = $c->param('digits') || '';
	my $message = $c->param('message') || '';
	$digits =~ s/\S\d(?=\d{10})//;
	my $native = $digits ? &subs::device_call('sms.send', { number => $digits, message => $message }) : undef;
	$c->render(json => { ok => $native ? 1 : 0, via => $native ? 'bridge' : 'none' });
}

# The bridge's answer (window.__jawnSmsResult posts here): the send is logged,
# so a message that failed is visible in the log even when the UI is not. A
# saved MMS row also leaves its id for the mms route's short wait, and updates
# the house row if this machine already holds it (same uuid, now linked).
# POST /manager/sms/result
sub action_40678 {
	my $c = shift;
	my $ok = $c->param('ok');
	my $error = $c->param('error') || '';
	my $via = $c->param('via') || 'sms';
	my $id = $c->param('id') || '';
	my $mms_id = $c->param('mms_id') || 0;
	my $mms_date = $c->param('mms_date') || 0;
	my $mms_thread = $c->param('mms_thread') || 0;
	my $jawn_uuid = $c->param('jawn_uuid') || '';
	$jawn_uuid =~ s/[^A-Za-z0-9]//g;
	$log->info('sms bridge result: ok=' . ($ok || '?') . ' via=' . $via . ' id=' . $id . ' mms_id=' . $mms_id . ' mms_date=' . $mms_date . ' error=' . $error);
	# Only the mms bridge's own answer is the mms outcome. The page also reports
	# the hand-over itself ('mms_command', an immediate ok) and the plain text's
	# own send ('sms'); either would overwrite the real answer before the mms
	# route reads it, leaving the house row unlinked while the picture sits in
	# the system thread with no house row pointing at it.
	if ($jawn_uuid && $via ne 'mms_command' && $via ne 'sms') {
		my $result_file = &subs::home('~/.shots/sms_mms_result_' . $jawn_uuid . '.json');
		&write_file($result_file, encode_json({ ok => $ok, via => $via, mms_id => $mms_id, mms_date => $mms_date, mms_thread => $mms_thread, error => $error, server_time => &subs::rightNow() }));
		my $row = &subs::db_select('mailbox', undef, { uuid => $jawn_uuid })->hashes->[0];
		if ($row && $mms_id) {
			&subs::db_update('mailbox', &sms_mms_row_link($mms_id, $mms_date), { uuid => $jawn_uuid });
		}
	}
	$c->render(json => { received => 1 });
}

# A message with attachments on the sms road rides an MMS. The parts arrive as
# base64 (the sending machine may be any device in the house); they are written
# where the app can read them (the house's own termux home, same UID) and the
# page is handed the paths - window.JawnSms.mms sends them, or share() hands the
# OS messaging app the first when JawnOS is not the default sms app.
# POST /manager/sms/mms
sub action_40709 {
	my $c = shift;
	my $jawn_uuid = $c->param('jawn_uuid') || '';
	$jawn_uuid =~ s/[^A-Za-z0-9]//g;
	my $digits = $c->param('digits') || '';
	my $subject = $c->param('subject') || '';
	my $parts = eval { return decode_json $c->param('parts') } || [];
	# a wifi-only tablet is a 'mobile' device in the house, but it has no radio to
	# carry an MMS; answer so a relay can fall through to the phone
	if (&subs::device_setter() eq 'mobile' && !&telephony_status()->{'telephony'}) {
		$c->render(json => { ok => 0, error => 'no telephony on this device', parts => 0 });
		return;
	}
	$digits =~ s/\D+//g;
	$digits =~ s/^1//;
	my @local;
	foreach my $p ( @{$parts} ) {
		my $data = $p->{'data'} || '';
		next unless $data;
		my $name = $p->{'name'} || 'part';
		$name =~ s{[^A-Za-z0-9._-]}{_}g;
		my $mime = $p->{'mime'} || 'image/jpeg';
		my $dir = &subs::home('~/.shots/sms_parts');
		system('mkdir', '-p', $dir) unless -e $dir;
		my $file = $dir . '/' . &subs::random_string_creator(8) . '-' . $name;
		my $bytes = decode_base64($data);
		&write_file($file, $bytes);
		push @local, { path => &bridge_path($file), mime => $mime };
	}
	my $tabs = &subs::db_query("select browser_tab_id from websockets where app = ?", 'tab')->hashes;
	if (scalar @local == 0) {
		$c->render(json => { ok => 0, error => 'no parts', parts => 0 });
	}
	elsif (scalar @{$tabs} > 0) {
		&Websocket::send('tab', { console => &sms_mms_command($digits, $subject, \@local, $jawn_uuid) });
		# The page posts the saved MMS row's id back to /manager/sms/result. Wait
		# briefly so the sender can link that system message to the house row.
		my ($mms_id, $mms_date, $mms_thread) = (0, 0, 0);
		if ($jawn_uuid) {
			my $result_file = &subs::home('~/.shots/sms_mms_result_' . $jawn_uuid . '.json');
			for my $try ( 1 .. 25 ) {
				if (-e $result_file) {
					my $answer = eval { decode_json(scalar &read_file($result_file)) };
					if ($answer && $answer->{'mms_id'}) {
						$mms_id = $answer->{'mms_id'};
						$mms_date = $answer->{'mms_date'} || 0;
						$mms_thread = $answer->{'mms_thread'} || 0;
					}
					unlink $result_file;
					last;
				}
				select(undef, undef, undef, 0.2);
			}
		}
		$c->render(json => { ok => 1, via => 'bridge', parts => scalar @local, mms_id => $mms_id, mms_date => $mms_date, mms_thread => $mms_thread });
	}
	else {
		$c->render(json => { ok => 0, error => 'no app page open for mms', parts => scalar @local });
	}
}

# GET /manager/lorawan/settings
sub action_41040 {
	my $c = shift;
	my $s = &lorawan_public_settings($c);
	$s->{'devices'} = &lorawan_devices();
	$c->render(json => { ok => 1, %{$s} });
}

# GET /manager/agents/resume
# The newest Guide conversation, as the panel re-opens it: its name, title and
# last two turns. No Guide thread answers ok=0 rather than inventing one.
sub action_37212 {
	my $c = shift;
	&agent_registry_adopt();
	my @guide = grep { ($_->{'kind'} // '') ne 'coding' } @{ &agent_registry() };
	unless (@guide) {
		$c->render(json => { ok => 0, error => 'There is no conversation to resume.' });
		return;
	}
	my ($row) = sort { ($b->{'updated'} || 0) <=> ($a->{'updated'} || 0) } @guide;
	my $name = $row->{'name'} // '';
	unless (length $name) {
		$c->render(json => { ok => 0, error => 'There is no conversation to resume.' });
		return;
	}
	my $turns = &guide_conversation_load($name);
	my ($last_user, $last_assistant);
	foreach my $t ( reverse @{$turns} ) {
		next unless ref $t eq 'HASH';
		my $role = $t->{'role'} // '';
		my $content = $t->{'content'} // '';
		$content =~ s/\s+/ /g;
		$content =~ s/^\s+|\s+$//g;
		next unless length $content;
		if ($role eq 'assistant' && !defined $last_assistant) { $last_assistant = $content; }
		elsif ($role eq 'user' && !defined $last_user) { $last_user = $content; }
	}
	$c->render(json => {
		ok => 1,
		kind => 'guide',
		name => $name,
		title => ($row->{'title'} // $name),
		preview => ($row->{'preview'} // ''),
		turns => scalar @{$turns},
		last_user => ($last_user // ''),
		last_assistant => ($last_assistant // ''),
	});
}

# POST /manager/sms/read_aloud
# Set (or clear) the rule that reads a named person's incoming texts aloud. The
# name resolves to the person's app, the same target the Chat thread files
# under. The SMS import (subs::sms_list_check) reads this setting for each
# delivered text and never speaks a private or hidden app.
sub action_40679 {
	my $c = shift;
	my $person = $c->param('person') // '';
	$person =~ s/^\s+|\s+$//g;
	my $on = lc($c->param('on') // 'on');
	$on = 'off' if $on =~ /^(?:0|no|false|off)$/;
	if ($on eq 'off') {
		&subs::setting_setter({ app => '__president', setting => 'sms_read_aloud', value => '' });
		$c->render(json => { ok => 1, on => 0, name => '', app => '' });
		return;
	}
	return $c->render(json => { ok => 0, error => 'Name a person to read texts from.' })
		unless length $person;
	my $res = eval { &subs::guide_resolve_target($person, kind => 'person') } || {};
	unless (ref $res eq 'HASH' && $res->{'ok'} && ref $res->{'target'} eq 'HASH') {
		$c->render(json => { ok => 0, error => 'I do not know ' . $person . '.' });
		return;
	}
	my $app = $res->{'target'}->{'app'} // '';
	my $name = $res->{'target'}->{'name'} // $person;
	unless (length $app) {
		$c->render(json => { ok => 0, error => 'I do not know ' . $person . '.' });
		return;
	}
	&subs::setting_setter({ app => '__president', setting => 'sms_read_aloud', value => $app });
	$c->render(json => { ok => 1, on => 1, person => $app, name => $name });
}

1;
