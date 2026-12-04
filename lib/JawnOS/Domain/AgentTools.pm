package subs;

# Agent tools: the holding table for a capability the Guide asked for. The Guide
# may name an ability it does not have; it may not create one. A `binding` is a
# closed JSON spec that maps words to an action the executor already declares, and
# a person activates it by appending it to the synced __president/agent_bindings
# setting. A `patch` is whole files plus a test, built by the Coding agent in a
# sandbox and reviewed by a person. Rows here are inert data: nothing is eval'd.
#
# Status moves are actor-checked. The actor is an argument, never a route param.
# The panel passes 'person'; the Guide and the Coding agent pass their own names.
use strict;
use warnings;
use utf8;

use Cwd ();
use Digest::SHA qw(sha256_hex);
use File::Basename ();
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

# The repo this tree's tools describe. __FILE__ is <repo>/lib/JawnOS/Domain/
# AgentTools.pm, so four parents up is the root. Cwd::abs_path follows a
# symlinked load (the test sandbox) back to the real tree.
sub _agent_tool_repo {
	my $file = Cwd::abs_path(__FILE__) // __FILE__;
	my $root = File::Basename::dirname(
		File::Basename::dirname(
			File::Basename::dirname(
				File::Basename::dirname($file))));
	return $root;
}

sub _agent_tool_rows {
	my ($table, $params) = @_;
	my $q = eval { &subs::db_select($table, undef, ($params || {})) };
	return [] unless $q;
	my $rows = eval { $q->hashes } || [];
	return [ grep { ref $_ eq 'HASH' } @{ $rows } ];
}

sub _agent_tool_name_taken {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	return scalar @{ &_agent_tool_rows('agent_tools', { name => $name }) } ? 1 : 0;
}

# One printable line: no control characters, and bounded when a bound is given.
sub _agent_tool_line_ok {
	my ($text, $max) = @_;
	return 0 unless defined $text && !ref $text;
	return 0 if $text =~ /[\x00-\x1f\x7f]/;
	return 0 if defined $max && length($text) > $max;
	return 1;
}

sub _agent_tool_request_note {
	my ($req) = @_;
	my %meta;
	$meta{'effect'} = $req->{'effect'} if defined $req->{'effect'};
	$meta{'why'} = $req->{'why'} if defined $req->{'why'};
	return JSON::PP->new->canonical->encode(\%meta) if keys %meta;
	return $req->{'note'} // '';
}

sub _agent_tool_head {
	my $repo = &_agent_tool_repo();
	my $head = `git -C "$repo" rev-parse HEAD 2>/dev/null`;
	$head = '' unless defined $head;
	$head =~ s/\s+$//;
	return $head;
}

sub _agent_tool_local_name {
	my $host = eval { &subs::machine_hostname() } // '';
	return $host if length $host;
	my $sign = eval { &subs::signatorial_designer() } // '';
	return $sign if length $sign;
	return eval { &subs::device_setter() } // '';
}

# True when $device names this machine by hostname, signatorial, device kind, or
# the name on its own remote_machines row.
sub _agent_tool_is_this_machine {
	my ($device) = @_;
	return 0 unless defined $device && length $device;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sign = eval { &subs::signatorial_designer() } // '';
	my $kind = eval { &subs::device_setter() } // '';
	return 1 if (length $host && $device eq $host)
		|| (length $sign && $device eq $sign)
		|| (length $kind && $device eq $kind);
	foreach my $rm ( @{ &_agent_tool_rows('remote_machines', {}) } ) {
		my $self = (length $host && ($rm->{'hostname'} // '') eq $host)
			|| (length $sign && ($rm->{'signatorial'} // '') eq $sign);
		next unless $self;
		return 1 if $device eq ($rm->{'name'} // '')
			|| $device eq ($rm->{'hostname'} // '')
			|| $device eq ($rm->{'signatorial'} // '')
			|| $device eq ($rm->{'device'} // '');
	}
	return 0;
}

# The two kinds of request the holding table accepts.
sub agent_tool_kinds {
	return qw(binding patch);
}

# The statuses a row may hold. `terminal` is the absence of a move, not a status.
sub agent_tool_statuses {
	return qw(proposed building built tested approved quarantined merged rejected);
}

# Canonical JSON (sorted keys, no whitespace) -> lowercase hex SHA-256. Both the
# reviewer's pin and the stored spec use this, so drift is a plain string compare.
sub agent_tool_hash {
	my ($data) = @_;
	$data = {} unless defined $data;
	return sha256_hex(JSON::PP->new->canonical->encode($data));
}

# A binding is one closed primitive with declared arguments. Returns the clean,
# canonical spec and its hash; refuses anything the executor would not accept.
sub agent_tool_binding_validate {
	my ($spec) = @_;
	return { ok => 0, error => 'spec_not_object' } unless ref $spec eq 'HASH';
	my $name = $spec->{'name'} // '';
	return { ok => 0, error => 'bad_name' } unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	return { ok => 0, error => 'name_taken' } if &_agent_tool_name_taken($name);
	my $words = $spec->{'words'} // '';
	return { ok => 0, error => 'bad_words' } unless &_agent_tool_line_ok($words, 200);
	my $desc = $spec->{'desc'} // '';
	return { ok => 0, error => 'bad_desc' } unless &_agent_tool_line_ok($desc, 300);
	my $speech = $spec->{'speech'} // '';
	return { ok => 0, error => 'bad_speech' } unless &_agent_tool_line_ok($speech, 300);
	my $primitive = $spec->{'primitive'} // '';
	my %allowed = map { $_ => 1 } qw(say open_app find play_music app);
	return { ok => 0, error => 'bad_primitive' } unless $allowed{$primitive};
	my $params = ref $spec->{'params'} eq 'HASH' ? $spec->{'params'} : {};
	my $args = ref $spec->{'args'} eq 'HASH' ? $spec->{'args'} : {};
	foreach my $key (keys %{$params}) {
		return { ok => 0, error => 'bad_param_name' } unless &_agent_tool_line_ok($key, 500);
		return { ok => 0, error => 'bad_param_value' } unless &_agent_tool_line_ok($params->{$key}, 500);
	}
	foreach my $key (keys %{$args}) {
		return { ok => 0, error => 'bad_arg_name' } unless &_agent_tool_line_ok($key, 500);
		return { ok => 0, error => 'bad_arg_value' } unless &_agent_tool_line_ok($args->{$key}, 500);
	}
	if ($primitive eq 'say') {
		return { ok => 0, error => 'say_needs_text' } unless defined $params->{'text'} && length $params->{'text'};
	}
	elsif ($primitive eq 'open_app') {
		return { ok => 0, error => 'open_app_needs_app' } unless defined $params->{'app'} && length $params->{'app'};
	}
	elsif ($primitive eq 'find') {
		my $query = defined $params->{'query'} && length $params->{'query'} ? $params->{'query'} : $args->{'query'};
		return { ok => 0, error => 'find_needs_query' } unless defined $query && length $query;
	}
	elsif ($primitive eq 'play_music') {
		my $query = defined $params->{'query'} && length $params->{'query'} ? $params->{'query'} : $args->{'query'};
		return { ok => 0, error => 'play_music_needs_query' } unless defined $query && length $query;
	}
	elsif ($primitive eq 'app') {
		my $app = $params->{'app'} // '';
		my $do = $params->{'do'} // '';
		return { ok => 0, error => 'app_needs_app_and_do' } unless length $app && length $do;
		return { ok => 0, error => 'unlock_not_allowed' } if $do eq 'unlock' || $app eq 'unlock';
		unless (defined &help::app_action_find) {
			my $repo = &_agent_tool_repo();
			eval { require "$repo/perl/help.pl"; 1 };
		}
		my $action = eval { &help::app_action_find($app, $do) };
		return { ok => 0, error => 'unknown_action' } unless $action;
		my $declared = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {};
		foreach my $key (keys %{$args}) {
			return { ok => 0, error => 'unknown_arg' } unless exists $declared->{$key};
		}
	}
	my %clean = (name => $name, primitive => $primitive);
	$clean{'words'} = $words if length $words;
	$clean{'desc'} = $desc if length $desc;
	$clean{'speech'} = $speech if length $speech;
	$clean{'params'} = { %{$params} } if keys %{$params};
	$clean{'args'} = { %{$args} } if keys %{$args};
	my $hash = &agent_tool_hash(\%clean);
	return { ok => 1, spec => \%clean, hash => $hash };
}

# The repo-relative path a patch may write. subs::error_watch_path already refuses
# the secrets, the database files and the control characters; the guard and
# approval surface is refused on top. The volume test must be allowed to declare
# its action in perl/gb/13_voice_actions_media.pl and perl/gb/03_engines_and_tools.pl.
sub agent_tool_path_ok {
	my ($rel) = @_;
	my $abs = eval { &subs::error_watch_path($rel) };
	return 0 unless $abs;
	my $r = eval { &subs::error_watch_rel($rel) } // '';
	$r =~ s{^\./+}{};
	$r =~ s{^/+}{};
	return 0 unless length $r;
	my %exact = map { $_ => 1 } qw(
		lib/JawnOS/Domain/AgentTools.pm
		lib/JawnOS/Controller/manager_agent_tools.pm
		lib/JawnOS/Routes/manager_agent_tools.pm
		perl/gb/01_state_and_defaults.pl
		scripts/verify_change.pl
		scripts/tests_for.pl
		scripts/run_tests.pl
		scripts/land_enqueue.pl
		scripts/agent_land.pl
		config.json
	);
	return 0 if $exact{$r};
	return 0 if $r =~ m{^(?:\.git|\.secrets|\.president|database|releases|voices)(?:/|$)};
	return 0 if $r eq '.env' || $r =~ m{(?:^|/)\.env(?:$|\.)};
	return 1;
}

# Record a request. A binding is validated before it is stored; a patch must
# carry 1..10 whole files, a test inside them, allowed paths, and the size caps.
sub agent_tool_create {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $requested_by = $req->{'requested_by'} // '';
	return { ok => 0, error => 'bad_requester' } unless $requested_by =~ /^(?:guide|person)$/;
	my $kind = $req->{'kind'} // '';
	return { ok => 0, error => 'bad_kind' } unless grep { $_ eq $kind } agent_tool_kinds();
	if (defined $req->{'status'} && length $req->{'status'} && $req->{'status'} ne 'proposed') {
		return { ok => 0, error => 'bad_status' };
	}
	my $now = &subs::rightNow();
	my %row = (
		created_at => $now,
		updated_at => $now,
		server_time => $now,
		ost => $now,
		kind => $kind,
		status => 'proposed',
		requested_by => $requested_by,
		base_version => eval { &subs::jawn_version() } // '',
		base_commit => &_agent_tool_head(),
		note => &_agent_tool_request_note($req),
	);
	$row{'requested_turn'} = $req->{'requested_turn'} if defined $req->{'requested_turn'};
	$row{'model'} = $req->{'model'} if defined $req->{'model'};
	if ($kind eq 'binding') {
		my $spec = $req->{'spec'};
		return { ok => 0, error => 'spec_not_object' } unless ref $spec eq 'HASH';
		$spec = { %{$spec}, name => $req->{'name'} }
			if !defined $spec->{'name'} && defined $req->{'name'};
		my $valid = &agent_tool_binding_validate($spec);
		return { ok => 0, error => $valid->{'error'} } unless $valid->{'ok'};
		my $clean = $valid->{'spec'};
		$row{'name'} = $clean->{'name'};
		$row{'words'} = $clean->{'words'} // $req->{'words'} // '';
		$row{'desc'} = $clean->{'desc'} // $req->{'desc'} // '';
		$row{'spec'} = JSON::PP->new->canonical->encode($clean);
		$row{'spec_hash'} = $valid->{'hash'};
		$row{'app'} = $clean->{'params'}->{'app'}
			if ref $clean->{'params'} eq 'HASH' && defined $clean->{'params'}->{'app'};
		$row{'scope'} = $req->{'scope'} // 'house';
		$row{'device'} = $req->{'device'} // 'all';
	}
	elsif ($kind eq 'patch') {
		my $name = $req->{'name'} // '';
		return { ok => 0, error => 'bad_name' } unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		return { ok => 0, error => 'name_taken' } if &_agent_tool_name_taken($name);
		$row{'name'} = $name;
		$row{'words'} = $req->{'words'} // '';
		$row{'desc'} = $req->{'desc'} // '';
		$row{'scope'} = $req->{'scope'} // 'trunk';
		$row{'device'} = $req->{'device'} // '';
		$row{'app'} = $req->{'app'} if defined $req->{'app'};
		$row{'files'} = '';
		$row{'test_path'} = '';
		$row{'spec_hash'} = '';
		my $files = $req->{'files'};
		# A Guide proposal carries no files yet: the Coding agent fills them when a
		# person asks for the build. A patch that arrives pre-built is checked now.
		if (ref $files eq 'HASH' && scalar keys %{$files}) {
			my @paths = sort keys %{$files};
			return { ok => 0, error => 'file_count' } unless @paths >= 1 && @paths <= 10;
			my $total = 0;
			foreach my $rel (@paths) {
				return { ok => 0, error => 'bad_path: ' . $rel } unless &agent_tool_path_ok($rel);
				my $content = $files->{$rel};
				return { ok => 0, error => 'bad_content: ' . $rel } unless defined $content && !ref $content;
				my $length = length $content;
				return { ok => 0, error => 'file_too_large: ' . $rel } if $length > 200 * 1024;
				$total += $length;
			}
			return { ok => 0, error => 'total_too_large' } if $total > 500 * 1024;
			my $test_path = $req->{'test_path'} // '';
			return { ok => 0, error => 'bad_test_path' } unless length $test_path && exists $files->{$test_path};
			return { ok => 0, error => 'bad_test_path' } unless &agent_tool_path_ok($test_path);
			$row{'files'} = encode_json($files);
			$row{'test_path'} = $test_path;
			$row{'spec_hash'} = &agent_tool_hash({ files => $files, test_path => $test_path });
		}
		elsif (defined $req->{'test_path'} && length $req->{'test_path'}) {
			return { ok => 0, error => 'bad_test_path' };
		}
	}
	else {
		return { ok => 0, error => 'bad_kind' };
	}
	$row{'uuid'} = &subs::random_string_creator(15);
	my $inserted = &subs::db_insert('agent_tools', \%row);
	return { ok => defined $inserted ? 1 : 0, error => defined $inserted ? undef : 'insert_failed', uuid => $row{'uuid'} };
}

# Move a row within the contract's matrix. An unknown edge, a terminal row or the
# wrong actor is refused; $extra carries the columns the move records.
sub agent_tool_transition {
	my ($uuid, $to, $actor, $extra) = @_;
	return { ok => 0, error => 'no_uuid' } unless defined $uuid && length $uuid;
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	$to = '' unless defined $to;
	$actor = '' unless defined $actor;
	my $from = $row->{'status'} // '';
	return { ok => 0, error => 'terminal' } if $from eq 'merged' || $from eq 'rejected';
	my %needs = (
		'proposed|building' => 'coding',
		'proposed|rejected' => 'person',
		'building|built' => 'coding',
		'building|quarantined' => 'coding',
		'built|tested' => 'coding',
		'built|quarantined' => 'coding',
		'tested|approved' => 'person',
		'tested|rejected' => 'person',
		'approved|merged' => 'person',
		'approved|rejected' => 'person',
		'quarantined|building' => 'coding',
	);
	my $need;
	if ($from eq 'proposed' && $to eq 'approved') {
		# A binding is data, not code: a person may approve it from proposed.
		# A patch still has to be built and tested first.
		return { ok => 0, error => 'unknown_transition' }
			unless ($row->{'kind'} // '') eq 'binding';
		$need = 'person';
	}
	else {
		$need = $needs{$from . '|' . $to};
		return { ok => 0, error => 'unknown_transition' } unless defined $need;
	}
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq $need;
	my %update = (status => $to, updated_at => &subs::rightNow());
	if (ref $extra eq 'HASH') {
		foreach my $key (keys %{$extra}) {
			next if $key eq 'uuid' || $key eq 'status' || $key eq 'created_at' || $key eq 'ost';
			$update{$key} = $extra->{$key};
		}
	}
	my $ok = eval { &subs::db_update('agent_tools', \%update, { uuid => $uuid }); 1 };
	return { ok => 0, error => 'update_failed' } unless $ok;
	return { ok => 1, status => $to };
}

# A row with its spec and files decoded. undef when there is no such row.
sub agent_tool_get {
	my ($uuid) = @_;
	return undef unless defined $uuid && length $uuid;
	my ($row) = @{ &_agent_tool_rows('agent_tools', { uuid => $uuid }) };
	return undef unless $row;
	$row->{'spec'} = eval { decode_json($row->{'spec'}) }
		if defined $row->{'spec'} && length $row->{'spec'};
	$row->{'files'} = eval { decode_json($row->{'files'}) }
		if defined $row->{'files'} && length $row->{'files'};
	return $row;
}

# Bounded, newest first. The filter is a plain hash so the ordinary db_select path
# answers it; ordering and the cap are applied here.
sub agent_tool_list {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $limit = $opts->{'limit'} // 100;
	$limit = int($limit);
	$limit = 1 if $limit < 1;
	$limit = 500 if $limit > 500;
	my %params;
	$params{'kind'} = $opts->{'kind'} if defined $opts->{'kind'} && length $opts->{'kind'};
	$params{'status'} = $opts->{'status'} if defined $opts->{'status'} && length $opts->{'status'};
	my @rows = @{ &_agent_tool_rows('agent_tools', \%params) };
	@rows = sort { ($b->{'created_at'} // 0) <=> ($a->{'created_at'} // 0) } @rows;
	splice @rows, $limit if @rows > $limit;
	foreach my $row (@rows) {
		$row->{'spec'} = eval { decode_json($row->{'spec'}) }
			if defined $row->{'spec'} && length $row->{'spec'};
		$row->{'files'} = eval { decode_json($row->{'files'}) }
			if defined $row->{'files'} && length $row->{'files'};
	}
	return \@rows;
}

# The bindings a person has activated: the canonical specs in the synced
# __president/agent_bindings setting. That setting can lag a machine behind (a
# peer's settings pull may be held, as the laptop's was), so the merged row is
# also read: it is the record the setting is derived from, and it arrives with
# the agent_tools table. A disabled binding keeps its row and a note; it stays
# out of both.
sub agent_tool_active_bindings {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_bindings', device => 'all' }) };
	my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	my @rows = grep { ref $_ eq 'HASH' } @{$list};
	my %have = map { ($_->{'name'} // '') => 1 } @rows;
	foreach my $row ( @{ &_agent_tool_rows('agent_tools', { kind => 'binding', status => 'merged' }) } ) {
		my $name = $row->{'name'} // '';
		next unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		next if $have{$name};
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $spec = eval { decode_json($row->{'spec'} // '') };
		next unless ref $spec eq 'HASH';
		push @rows, $spec;
		$have{$name} = 1;
	}
	return \@rows;
}

# Build a patch with the Coding agent's existing propose loop. One model run, the
# existing step cap and purse; nothing here is applied. The files, test and
# verifier result land on the tool row, which moves to built or quarantined.
sub agent_tool_build {
	my ($uuid, $actor) = @_;
	$actor = 'coding' unless defined $actor && length $actor;
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq 'coding';
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	return { ok => 0, error => 'binding_needs_no_build' } unless ($row->{'kind'} // '') eq 'patch';
	my $status = $row->{'status'} // '';
	return { ok => 0, error => 'bad_status' }
		unless $status eq 'proposed' || $status eq 'quarantined' || $status eq 'building';
	my $off = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_tools_off' }) };
	return { ok => 0, error => 'disabled' } if defined $off && $off eq 'on';
	if ($status ne 'building') {
		my $move = &agent_tool_transition($uuid, 'building', 'coding');
		return { ok => 0, error => $move->{'error'} } unless $move->{'ok'};
	}
	my $meta = eval { decode_json($row->{'note'} // '') };
	$meta = {} unless ref $meta eq 'HASH';
	my $sample = join("\n",
		'words: ' . ($row->{'words'} // ''),
		'app: ' . ($row->{'app'} // ''),
		'effect: ' . ($meta->{'effect'} // ''),
		'why: ' . ($meta->{'why'} // ''),
	);
	my $staged_uuid = &subs::random_string_creator(15);
	&subs::db_insert('staged_fixes', {
		uuid => $staged_uuid,
		source => 'agent_tool',
		signature => 'tool:' . $uuid,
		sample => $sample,
		status => 'new',
		model => $row->{'model'},
	});
	my ($staged) = @{ &_agent_tool_rows('staged_fixes', { uuid => $staged_uuid }) };
	return { ok => 0, error => 'stage_failed' } unless $staged;
	eval { &subs::coding_propose_fix($staged); 1 };
	my ($back) = @{ &_agent_tool_rows('staged_fixes', { uuid => $staged_uuid }) };
	$back = {} unless $back;
	my $files = eval { decode_json($back->{'files'} // '') };
	$files = {} unless ref $files eq 'HASH';
	my @names = sort keys %{$files};
	# The propose loop's own guard is error_watch_path; a tool patch is held to
	# the stricter surface too, and to the same 10-file / 500 KB caps.
	my (%accepted, @problems);
	my $total = 0;
	foreach my $rel (@names) {
		if (!&agent_tool_path_ok($rel)) { push @problems, 'refused path: ' . $rel; next; }
		my $content = $files->{$rel};
		$content = '' unless defined $content;
		my $length = length $content;
		if ($length > 200 * 1024) { push @problems, 'file too large: ' . $rel; next; }
		$total += $length;
		$accepted{$rel} = $content;
	}
	if (scalar(keys %accepted) > 10 || $total > 500 * 1024) {
		push @problems, 'the proposed change is over the file cap';
		%accepted = ();
	}
	@names = sort keys %accepted;
	my $test_path = '';
	foreach my $rel (@names) {
		if ($rel =~ m{^t/.*\.t$}) { $test_path = $rel; last; }
	}
	$test_path = $row->{'test_path'}
		if !length $test_path && defined $row->{'test_path'} && exists $accepted{$row->{'test_path'}};
	push @problems, 'the proposal has no test file' unless length $test_path;
	foreach my $rel (@names) {
		my $problem = eval { &subs::coding_verify_text($rel, $accepted{$rel}) } // '';
		push @problems, $rel . ': ' . $problem if length $problem;
	}
	push @problems, 'the Coding agent proposed no file change' unless @names;
	my $test_status = @problems ? 'failed' : 'passed';
	my $note = $back->{'summary'} // '';
	my $steps = eval { decode_json($back->{'steps'} // '') };
	if (ref $steps eq 'ARRAY' && @{$steps}) {
		my @text = map {
			my $action = ref $_->{'action'} eq 'HASH' ? encode_json($_->{'action'}) : '';
			$action . ' -> ' . ($_->{'observation'} // '')
		} @{$steps};
		$note .= ($note ? "\n\n" : '') . "steps:\n" . join("\n", @text);
	}
	my %extra = (
		files => @names ? encode_json(\%accepted) : '',
		test_path => $test_path,
		test_status => $test_status,
		test_log => @problems ? join("\n", @problems) : 'ok',
		note => $note,
		model => $back->{'model'} // $row->{'model'},
		base_commit => &_agent_tool_head(),
	);
	# The person reviews the *built* files, so the pin moves with them.
	$extra{'spec_hash'} = &agent_tool_hash({ files => \%accepted, test_path => $test_path }) if @names;
	my $to = (@names && !@problems) ? 'built' : 'quarantined';
	my $done = &agent_tool_transition($uuid, $to, 'coding', \%extra);
	return { ok => 0, error => $done->{'error'} // 'transition_failed' } unless $done->{'ok'};
	return $to eq 'built'
		? { ok => 1, status => 'built' }
		: { ok => 0, error => 'test_failed', status => 'quarantined' };
}

# Merge a reviewed row. A binding is appended to the synced setting; a patch is
# applied locally by staged_fix_apply on the machine the person names. Refuses on
# spec drift, a moved base commit, or a patch merge aimed at another machine.
sub agent_tool_merge {
	my ($uuid, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $actor = $opts->{'actor'} // 'person';
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq 'person';
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	my $off = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_tools_off' }) };
	return { ok => 0, error => 'disabled' } if defined $off && $off eq 'on';
	my $kind = $row->{'kind'} // '';
	my $status = $row->{'status'} // '';
	my $now = &subs::rightNow();
	my $version = eval { &subs::jawn_version() } // '';
	if ($kind eq 'binding') {
		# A binding has no build or test step, but it still takes two presses:
		# a person approves it from proposed, then merges it.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
		my $spec = $row->{'spec'};
		return { ok => 0, error => 'spec_missing' } unless ref $spec eq 'HASH';
		my $hash = &agent_tool_hash($spec);
		return { ok => 0, error => 'spec_drift' }
			if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $hash ne $row->{'spec_hash'};
		my @keep = grep { ($_->{'name'} // '') ne ($spec->{'name'} // '') } @{ &agent_tool_active_bindings() };
		push @keep, $spec;
		&subs::setting_setter({
			app => '__president',
			setting => 'agent_bindings',
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
		&subs::db_update('agent_tools', {
			status => 'merged',
			updated_at => $now,
			merged_at => $now,
			merged_device => 'all',
			merged_version => $version,
		}, { uuid => $uuid });
		return { ok => 1, version => $version, device => 'all' };
	}
	return { ok => 0, error => 'bad_kind' } unless $kind eq 'patch';
	return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
	my $files = $row->{'files'};
	return { ok => 0, error => 'no_files' } unless ref $files eq 'HASH' && scalar keys %{$files};
	return { ok => 0, error => 'no_test' }
		unless length($row->{'test_path'} // '') && ($row->{'test_status'} // '') eq 'passed';
	my $spec_hash = &agent_tool_hash({ files => $files, test_path => ($row->{'test_path'} // '') });
	return { ok => 0, error => 'spec_drift' }
		if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $spec_hash ne $row->{'spec_hash'};
	my $head = &_agent_tool_head();
	if (defined $row->{'base_commit'} && length $row->{'base_commit'} && length $head && $row->{'base_commit'} ne $head) {
		return { ok => 0, error => 'base_commit_drift', commit => $head };
	}
	my $device = $opts->{'device'};
	$device = &_agent_tool_local_name() unless defined $device && length $device;
	return { ok => 0, error => 'merge_on_device', device => $device }
		unless &_agent_tool_is_this_machine($device);
	my $staged_uuid = &subs::random_string_creator(15);
	&subs::db_insert('staged_fixes', {
		uuid => $staged_uuid,
		source => 'agent_tool',
		signature => 'tool:' . $uuid,
		status => 'proposed',
		summary => $row->{'desc'} // $row->{'name'} // 'agent tool',
		files => encode_json($files),
	});
	my $applied = eval { &subs::staged_fix_apply($staged_uuid) } || { error => ($@ || 'no result') };
	return { ok => 0, error => ($applied->{'error'} // 'apply_failed'), checks => $applied->{'checks'} }
		if $applied->{'error'};
	my $merged_version = $applied->{'version'} // $version;
	my $done = &agent_tool_transition($uuid, 'merged', 'person', {
		merged_at => $now,
		merged_device => $device,
		merged_version => $merged_version,
	});
	return { ok => 0, error => $done->{'error'} // 'transition_failed' } unless $done->{'ok'};
	return {
		ok => 1,
		version => $merged_version,
		commit => $applied->{'commit'},
		push => $applied->{'push'},
		device => $device,
	};
}

# Disable a merged binding by a person's press. The name leaves the synced setting
# so the executor stops offering it; the row keeps its history and a disabled flag
# in note (no new column). A patch is disabled by a revert, not here.
sub agent_tool_disable {
	my ($uuid, $actor) = @_;
	$actor = 'person' unless defined $actor && length $actor;
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq 'person';
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	return { ok => 0, error => 'not_a_binding' } unless ($row->{'kind'} // '') eq 'binding';
	return { ok => 0, error => 'bad_status' } unless ($row->{'status'} // '') eq 'merged';
	my $spec = $row->{'spec'};
	my $name = ref $spec eq 'HASH' ? ($spec->{'name'} // '') : '';
	return { ok => 0, error => 'spec_missing' } unless length $name;
	my @keep = grep { ($_->{'name'} // '') ne $name } @{ &agent_tool_active_bindings() };
	&subs::setting_setter({
		app => '__president',
		setting => 'agent_bindings',
		device => 'all',
		value => JSON::PP->new->canonical->encode(\@keep),
	});
	my $note = $row->{'note'} // '';
	$note .= ($note ? "\n" : '') . 'disabled ' . &subs::rightNow();
	&subs::db_update('agent_tools', { note => $note, updated_at => &subs::rightNow() }, { uuid => $uuid });
	return { ok => 1 };
}

1;
