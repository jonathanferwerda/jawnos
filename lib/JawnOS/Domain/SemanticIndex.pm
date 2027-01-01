package subs;

# SemanticIndex: the scheduled rebuild of this machine's semantic index.
#
# The index is machine-local and derived (run/semantic_index.json), so unlike
# the Guide audit this tick runs on every machine, not only the house
# dispatcher: each device rebuilds its own vectors from the same help catalogue
# and its own successful turns. The cadence is a house setting, the report is
# this machine's own `__president` setting, and a failed build leaves the
# previous index in place and is not retried every minute.
use strict;
use warnings;
use utf8;
use JSON::PP ();
use Mojo::JSON qw(encode_json decode_json);
use Time::HiRes qw(time);
use Fcntl qw(:flock);

# The current index's backend/model, even when the file is an older version
# that semantic_load ignores. A version bump must not silently downgrade a
# model index to a hashed one.
my $semantic_current_kind = sub {
	my $current = &subs::semantic_load();
	if (ref $current eq 'HASH') {
		return {
			backend => ($current->{'backend'} // ''),
			model   => ($current->{'model'} // ''),
		};
	}
	my $file = eval { &subs::semantic_index_path() } || '';
	return {} unless length $file && -f $file;
	my $raw = eval {
		open(my $fh, '<', $file) or die "read $file: $!";
		local $/;
		my $text = <$fh>;
		close $fh;
		$text;
	};
	my $index = defined $raw ? eval { decode_json($raw) } : undef;
	return {} unless ref $index eq 'HASH';
	return {
		backend => ($index->{'backend'} // ''),
		model   => ($index->{'model'} // ''),
	};
};

# A stale index waits for the cadence, but the tick also rebuilds it soon after
# the help text or a learned turn changes. The report's attempt marker is the
# clock, so a failed build is not retried every minute.
my $SEMANTIC_STALE_COOLDOWN = 5 * 60 * 1000;
# The stale probe builds the catalogue and reads the learned turns, so it runs
# at most this often even when the index is current. A rebuild resets the
# cooldown above; this keeps the probe itself off the minute loop.
our $SEMANTIC_STALE_PROBE_AT = 0;
our $SEMANTIC_STALE_PROBE_EVERY = 5 * 60 * 1000;
# The stale catalogue hash (and learned-turn query) is the expensive part of
# the due check; cache its result for the same probe interval as the tick.
our $SEMANTIC_DUE_STALE_AT = 0;
our $SEMANTIC_DUE_STALE_RESULT = 0;

# Off pauses the scheduled rebuild without losing the cadence; Run now still
# works, and the index that exists keeps answering.
sub semantic_index_enabled {
	my $v = &subs::setting_grabber({ app => '__president', setting => 'semantic_index_enabled' });
	return 1 unless defined $v && length $v;
	return 0 if $v =~ /^(?:0|off|no|false|disabled)$/i;
	return 1;
}

sub semantic_index_cadence {
	my $c = &subs::setting_grabber({ app => '__president', setting => 'semantic_index_cadence' });
	return $c if defined $c && grep { $_ eq $c } qw/off hourly daily weekly monthly/;
	return 'daily';
}

sub semantic_index_interval {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 3600 * 1000 if $cadence eq 'hourly';
	return 86400 * 1000 if $cadence eq 'daily';
	return 7 * 86400000 if $cadence eq 'weekly';
	return 30 * 86400000 if $cadence eq 'monthly';
	return 0;
}

# How the build talks to the embedding service. A slow machine (a tablet that
# cold-loads the model) wants a small batch and a long request; a fast one can
# send 32 at a time. Zero or absent falls back to the module's own default.
sub semantic_index_batch {
	my $b = int(&subs::setting_grabber({ app => '__president', setting => 'semantic_index_batch' }) // 0);
	return 32 unless $b;
	return 1 if $b < 1;
	return 256 if $b > 256;
	return $b;
}

sub semantic_index_timeout {
	my $t = int(&subs::setting_grabber({ app => '__president', setting => 'semantic_index_timeout' }) // 0);
	# A scheduled build runs unattended; give a cold model load the time the
	# tablet needed (the first request took nearly seven minutes there).
	return 300 unless $t;
	return 5 if $t < 5;
	return 900 if $t > 900;
	return $t;
}

# The embedder a model build uses when the current index does not name one.
# nomic-embed-text is the measured help default; all-minilm is the faster
# candidate and can be chosen here (qa/help-semantic/bench.pl compares them).
sub semantic_index_model {
	my $m = &subs::setting_grabber({ app => '__president', setting => 'semantic_index_model' });
	$m = '' if !defined $m || ref $m;
	$m =~ s/^\s+|\s+$//g;
	return $m if length $m;
	return 'nomic-embed-text';
}

# Read this machine's stored report. Settings carry the machine in `device`, so
# a peer's report never replaces this machine's copy.
sub semantic_index_report {
	my $me = &ai_house_me() || 'me';
	my $raw = &subs::setting_grabber({
		app => '__president', setting => 'semantic_index_report',
		device => $me,
	});
	return {} unless defined $raw && length $raw;
	my $report = eval { JSON::PP->new->utf8->decode($raw) };
	return {} unless ref $report eq 'HASH';
	$report->{'machine'} = $me if defined $me && length $me;
	return $report;
}

sub semantic_index_bank {
	my ($report) = @_;
	return 0 unless ref $report eq 'HASH';
	my $me = &ai_house_me() || 'me';
	my $saved = eval {
		&subs::setting_setter({
			app => '__president',
			setting => 'semantic_index_report',
			device => $me,
			value => encode_json($report),
		});
	};
	return $saved ? 1 : 0;
}

sub semantic_index_next {
	return 0 unless &semantic_index_enabled();
	my $interval = &semantic_index_interval(&semantic_index_cadence());
	return 0 unless $interval;
	my $at = (&semantic_index_report()->{'at'} || 0) + 0;
	return $at ? $at + $interval : 0;
}

sub semantic_index_due {
	return 0 unless &semantic_index_enabled();
	my $interval = &semantic_index_interval(&semantic_index_cadence());
	return 0 unless $interval;
	my $report  = &semantic_index_report();
	my $at      = ($report->{'at'} || 0) + 0;
	my $attempt = ($report->{'attempt'} || 0) + 0;
	my $now     = &subs::rightNow();
	# A failed run leaves `at` where it was; the attempt marker keeps the tick
	# from retrying a broken build every minute.
	return 0 if $attempt && !$report->{'ok'} && ($now - $attempt) < 5 * 60 * 1000;
	return 1 if !$at || $now >= $at + $interval;
	# A help-topic change (or a new learned turn) marks the catalogue hash stale;
	# rebuild rather than waiting out the cadence. The probe itself is cached for
	# the probe interval so the source hash and learned query do not run every
	# minute; the backoff above still keeps a failing build from hammering the
	# model.
	if (!$SEMANTIC_DUE_STALE_AT || ($now - $SEMANTIC_DUE_STALE_AT) >= $SEMANTIC_STALE_PROBE_EVERY) {
		$SEMANTIC_DUE_STALE_AT = $now;
		$SEMANTIC_DUE_STALE_RESULT = eval { &subs::semantic_index_stale({ learned => 1 }) } ? 1 : 0;
	}
	return 1 if $SEMANTIC_DUE_STALE_RESULT;
	return 0;
}

# The slow loop asks this every minute. The cadence is the usual reason; when
# the cadence is not due, a stale index still rebuilds after the cooldown, so an
# edited help topic or a new learned turn reaches the index without waiting for
# the next scheduled run. A missing index is stale, so the first tick builds it.
# Cadence off (or the Butler switch off) leaves the rebuild to Run now.
# A Run now request is held in this machine's cache for the slow loop, so the
# button returns at once instead of holding an HTTP request open for the whole
# build. The loop takes it on its next pass.
sub semantic_index_requested_store {
	my ($reason) = @_;
	my $me = &ai_house_me() || 'me';
	eval {
		&subs::cache_set({
			app => '__president', context => 'semantic_index_requested',
			subcontext => $me, warranty => '-15m',
		}, { at => &subs::rightNow(), reason => ($reason // 'button') });
	};
	return 1;
}

sub semantic_index_requested_peek {
	my $me = &ai_house_me() || 'me';
	my $row = eval {
		&subs::cache_get({ app => '__president', context => 'semantic_index_requested', subcontext => $me });
	};
	return {} unless ref $row eq 'HASH';
	return {} if &subs::rightNow() - ($row->{'at'} || 0) > 15 * 60 * 1000;
	return $row;
}

sub semantic_index_requested_take {
	my $me = &ai_house_me() || 'me';
	my $where = { app => '__president', context => 'semantic_index_requested', subcontext => $me };
	my $row = eval { &subs::cache_get($where) };
	eval { &subs::cache_delete($where) } if ref $row eq 'HASH';
	return {} unless ref $row eq 'HASH';
	return {} if &subs::rightNow() - ($row->{'at'} || 0) > 15 * 60 * 1000;
	return $row;
}

# The running marker is what the card shows while a build holds the lock. The
# first model build can take more than ten minutes; a killed build's marker
# expires on its own, and the lock still keeps the next build from overlapping.
sub semantic_index_running {
	my $me = &ai_house_me() || 'me';
	my $row = eval {
		&subs::cache_get({ app => '__president', context => 'semantic_index_running', subcontext => $me });
	};
	return {} unless ref $row eq 'HASH';
	return {} if &subs::rightNow() - ($row->{'at'} || 0) > 30 * 60 * 1000;
	return $row;
}

sub semantic_index_mark_running {
	my ($reason) = @_;
	my $me = &ai_house_me() || 'me';
	eval {
		&subs::cache_set({
			app => '__president', context => 'semantic_index_running',
			subcontext => $me, warranty => '-30m',
		}, { at => &subs::rightNow(), reason => ($reason // '') });
	};
	return 1;
}

sub semantic_index_clear_running {
	my $me = &ai_house_me() || 'me';
	eval {
		&subs::cache_delete({ app => '__president', context => 'semantic_index_running', subcontext => $me });
	};
	return 1;
}

# One build at a time on this machine. A queued button request and the stale
# tick can meet; the second one returns without starting another model run.
my $SEMANTIC_LOCK;
sub semantic_index_lock {
	return undef if $SEMANTIC_LOCK;
	my $dir = eval { &subs::runtime_dir() } || '.';
	my $file = $dir . '/semantic_index.lock';
	open(my $fh, '>>', $file) or return undef;
	unless (flock($fh, LOCK_EX | LOCK_NB)) {
		close $fh;
		return undef;
	}
	$SEMANTIC_LOCK = $fh;
	return $fh;
}

sub semantic_index_unlock {
	return 1 unless $SEMANTIC_LOCK;
	close $SEMANTIC_LOCK;
	undef $SEMANTIC_LOCK;
	return 1;
}

sub semantic_index_tick {
	my $requested = &semantic_index_requested_take();
	if (%$requested) {
		my $reason = $requested->{'reason'} || 'button';
		my $ok = &semantic_index_run({ reason => $reason });
		# A build already holding the lock is not a failure of the request:
		# put it back so the next pass runs it.
		&semantic_index_requested_store($reason) if !$ok && %{ &semantic_index_running() };
		return $ok ? 1 : 0;
	}
	return &semantic_index_run({ reason => 'schedule' }) ? 1 : 0 if &semantic_index_due();
	return 0 unless &semantic_index_enabled();
	return 0 unless &semantic_index_interval(&semantic_index_cadence());
	my $now = &subs::rightNow();
	my $report = &semantic_index_report();
	my $tried = ($report->{'attempt'} || 0) + 0;
	return 0 if $tried && ($now - $tried) < $SEMANTIC_STALE_COOLDOWN;
	return 0 if $now - $SEMANTIC_STALE_PROBE_AT < $SEMANTIC_STALE_PROBE_EVERY;
	$SEMANTIC_STALE_PROBE_AT = $now;
	return 0 unless eval { &subs::semantic_index_stale({ learned => 1 }) };
	return &semantic_index_run({ reason => 'stale' }) ? 1 : 0;
}

# Rebuild in kind: a model index stays a model index (same backend and model),
# and a hashed index stays hashed. The current index is handed to the build as
# its cache, so a model rebuild only embeds the new or changed documents. The
# learned turns are folded in, so a phrase that worked becomes part of the next
# rebuild. The build writes atomically and a failure leaves the old file
# untouched.
sub semantic_index_run {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $lock = &semantic_index_lock();
	return 0 unless $lock;
	&semantic_index_mark_running($opt->{'reason'});
	my $started = time();
	my $current = &subs::semantic_load();
	my $kind = $semantic_current_kind->();
	my $backend = length($kind->{'backend'} // '') ? $kind->{'backend'} : 'hashed';
	my $model = length($kind->{'model'} // '') ? $kind->{'model'} : &semantic_index_model();
	my $result = eval {
		&subs::semantic_build({
			backend => $backend,
			model => $model,
			learned => 1,
			index => $current,
			batch => &semantic_index_batch(),
			request_timeout => &semantic_index_timeout(),
		});
	};
	$result = { ok => 0, error => ($@ || 'the build failed') } unless ref $result eq 'HASH';
	my $now = &subs::rightNow();
	my $ok = $result->{'ok'} ? 1 : 0;
	my $report = {
		at       => $ok ? $now : (&semantic_index_report()->{'at'} || 0),
		attempt  => $now,
		ok       => $ok,
		count    => $result->{'count'} || 0,
		dim      => $result->{'dim'} || 0,
		backend  => $result->{'backend'} || $backend,
		model    => $result->{'model'} || ($backend ne 'hashed' ? $model : ''),
		learned  => &semantic_index_learned_count(),
		embedded => $result->{'embedded'} || 0,
		stale    => eval { &subs::semantic_index_stale({ learned => 1 }) } ? 1 : 0,
		seconds  => 0 + sprintf('%.2f', time() - $started),
		reason   => ($opt->{'reason'} // ''),
		error    => ($ok ? '' : ($result->{'error'} // 'unknown error')),
	};
	&semantic_index_clear_running();
	&semantic_index_unlock();
	&semantic_index_bank($report);
	return $ok ? 1 : 0;
}

sub semantic_index_learned_count {
	my $docs = eval { &subs::semantic_learned_documents() };
	return ref $docs eq 'ARRAY' ? scalar @{$docs} : 0;
}

# One retrieval-seam item from a semantic query match (jawnql slice 11, job
# 00000872): the document pointer, kind, title and live excerpt in the same
# shape as the memory and code seams.
sub semantic_index_retrieval_item {
	my ($m) = @_;
	return undef unless ref $m eq 'HASH';
	my $id = defined $m->{'id'} ? "$m->{'id'}" : '';
	my $kind = (defined $m->{'kind'} && length $m->{'kind'}) ? "$m->{'kind'}" : 'doc';
	my $topic = (defined $m->{'topic'} && length $m->{'topic'}) ? "$m->{'topic'}"
		: (length $id ? $id : (defined $m->{'app'} ? "$m->{'app'}" : ''));
	return undef unless length $topic || length $id;
	return {
		index => 'semantic', pointer => (length $id ? $id : "$kind:$topic"), id => $id, kind => $kind,
		topic => $topic, app => ($m->{'app'} // ''), action => ($m->{'action'} // ''),
		action_kind => ($m->{'action_kind'} // ''),
		title => ($m->{'title'} // $m->{'name'} // ''),
		excerpt => ($m->{'excerpt'} // $m->{'text'} // ''),
		score => 0 + ($m->{'score'} || 0),
	};
}

# The Guide/voice retrieval seam (jawnql slice 11, job 00000872): pointers and
# excerpts over semantic_query (Semantic.pm) in the memory/code seam shape.
# The semantic corpus is help topics and app actions (no per-row private or
# sealed store), so the match's own document hash is the live excerpt. The
# native jawnql retrieval API replaces the query behind this seam.
sub semantic_index_retrieve {
	my ($text, %opts) = @_;
	# Prefer the native jawnql retrieval bridge when one is installed (slice 11).
	my $service = &retrieval_service_query('semantic', $text, \%opts,
		\&semantic_index_retrieval_item);
	return $service if $service;
	my $res = &subs::semantic_query($text, \%opts);
	unless (ref $res eq 'HASH' && $res->{'ok'}) {
		my $err = (ref $res eq 'HASH' && defined $res->{'error'}) ? "$res->{'error'}" : 'query failed';
		return { ok => 0, index => 'semantic', error => $err };
	}
	my @pointers;
	foreach my $m ( @{ $res->{'matches'} || [] } ) {
		my $item = &semantic_index_retrieval_item($m);
		push @pointers, $item if $item;
	}
	@pointers = @{ &retrieval_filter_items(\@pointers, \%opts) };
	return {
		ok => 1, index => 'semantic', backend => $res->{'backend'}, dim => $res->{'dim'},
		pointers => \@pointers,
	};
}

# --- jawnql retrieval service bridge and structured filters (slice 11) -----
#
# The native jawnql retrieval API (hybrid BM25 + quantized vector rerank and
# structured filters over the real database) is bridged into this seam by a
# coderef installed with jawnql_retrieval_service_set, mirroring
# jawncode_service_lookup_set in AgentTools.pm. Each *_index_retrieve asks the
# bridge first; the bridge receives ('retrieve', $index, $text, %opts) and
# returns { ok => 1, pointers => [...] } in the seam's pointer/excerpt item
# shape (or undef / ok => 0 to decline). The local index query is the fallback
# when no bridge is installed, when the bridge declines, or when it raises,
# so the seam never breaks.
#
# Structured filters are the same shape for every index and are applied to
# both the bridge and the local results: uuid, app, type/kind (an item's kind,
# or source for a memory match), action_kind, from/to (epoch ms against an
# item's ts) and the privacy gates visible_app (coderef) and app_allow
# (arrayref), matching DataQuery's row gate. A filter that asks for a field an
# item does not carry does not match that item.

our $JAWNQL_RETRIEVAL_SERVICE;

sub jawnql_retrieval_service_set {
	my ($code) = @_;
	$JAWNQL_RETRIEVAL_SERVICE = ref $code eq 'CODE' ? $code : undef;
	return ref $JAWNQL_RETRIEVAL_SERVICE eq 'CODE' ? 1 : 0;
}

sub jawnql_retrieval_service_get {
	return ref $JAWNQL_RETRIEVAL_SERVICE eq 'CODE' ? $JAWNQL_RETRIEVAL_SERVICE : undef;
}

# --- native jawnql retrieval socket bridge (slice 11, job 00001030) ------
#
# The service-side retrieval body (engine/crates/jawnql-service: Opcode::Retrieval
# = 16 over jawnql_fts::RetrievalIndex) is bridged into this seam by a coderef
# installed with jawnql_retrieval_service_set, mirroring the jawncode socket
# bridge. The bridge speaks the jawnqld local socket over DBD::JawnQL and
# returns raw match items in the local index query shape so each seam's own
# pointer item builder normalizes them (and the seam still re-reads every
# pointer live). No socket configured, or a socket that refuses/errors -> the
# coderef returns undef and the local index answers as before.

our %JAWNQL_RETRIEVAL_CONN;
our $JAWNQL_RETRIEVAL_AUTO_CHECKED = 0;

# The jawnqld local socket the native retrieval bridge speaks to: opts
# socket, misc/minion_jawnql_socket, else JAWNQL_SOCKET (empty when none).
sub jawnql_retrieval_socket_path {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $socket = $opts->{'socket'};
	if (!defined $socket || ref $socket || !length "$socket") {
		$socket = eval { &subs::setting_grabber({ app => 'misc', setting => 'minion_jawnql_socket' }) };
	}
	if ((!defined $socket || ref $socket || !length "$socket") && defined $ENV{'JAWNQL_SOCKET'}) {
		$socket = $ENV{'JAWNQL_SOCKET'};
	}
	return (defined $socket && !ref $socket && length "$socket") ? "$socket" : '';
}

sub _jawnql_retrieval_conn {
	my ($socket) = @_;
	return undef unless defined $socket && length $socket;
	my $key = $$ . ':' . $socket;
	my $dbh = $JAWNQL_RETRIEVAL_CONN{$key};
	if ($dbh) {
		my $alive = eval { $dbh->ping };
		return $dbh if $alive;
	}
	delete $JAWNQL_RETRIEVAL_CONN{$key};
	my $conn = eval {
		require DBI;
		require DBD::JawnQL;
		DBI->connect('dbi:JawnQL:socket=' . $socket, '', '', { RaiseError => 1, PrintError => 0 });
	};
	return undef unless $conn;
	$JAWNQL_RETRIEVAL_CONN{$key} = $conn;
	return $conn;
}

# Turn native retrieval hits into raw match items in the local index query
# shape so each seam's own pointer item builder normalizes them unchanged.
sub jawnql_retrieval_items {
	my ($index, $hits) = @_;
	my @items;
	for my $hit ( @{ ref $hits eq 'ARRAY' ? $hits : [] } ) {
		next unless ref $hit eq 'HASH';
		my $idx = (defined $hit->{'index'} && length "$hit->{'index'}")
			? "$hit->{'index'}" : (defined $index ? "$index" : '');
		my $pointer = defined $hit->{'pointer'} ? "$hit->{'pointer'}" : '';
		my $kind = defined $hit->{'kind'} ? "$hit->{'kind'}" : '';
		my $title = defined $hit->{'title'} ? "$hit->{'title'}" : '';
		my %item = (
			index => $idx, pointer => $pointer, id => $pointer,
			uuid => ($hit->{'uuid'} // ''), app => ($hit->{'app'} // ''),
			kind => $kind, source => $kind,
			action_kind => ($hit->{'action_kind'} // ''),
			ts => 0 + ($hit->{'ts'} || 0),
			title => $title, name => $title, topic => (length $title ? $title : $pointer),
			excerpt => ($hit->{'excerpt'} // ''),
			score => 0 + ($hit->{'score'} || 0),
			bm25 => $hit->{'bm25'}, vector => $hit->{'vector'},
		);
		if ($idx eq 'code' && $kind ne 'job' && $kind ne 'message'
			&& $pointer =~ /^(.*):(\d+)-(\d+)$/) {
			@item{qw(path start end)} = ($1, 0 + $2, 0 + $3);
			$item{'id'} = '';
		}
		push @items, \%item;
	}
	return \@items;
}

# One native retrieval query over the jawnqld socket: returns raw match items
# (for the seam's builders) or undef when the socket is absent/unreachable.
sub jawnql_retrieval_socket_query {
	my ($socket, $index, $text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $dbh = &_jawnql_retrieval_conn($socket);
	return undef unless $dbh;
	my $kind = defined $opts->{'type'} ? $opts->{'type'}
		: defined $opts->{'kind'} ? $opts->{'kind'} : undef;
	my $text_ok = (defined $text && !ref $text) ? "$text" : '';
	my $uuid = (defined $opts->{'uuid'} && !ref $opts->{'uuid'} && length "$opts->{'uuid'}") ? "$opts->{'uuid'}" : undef;
	my $app = (defined $opts->{'app'} && !ref $opts->{'app'} && length "$opts->{'app'}") ? "$opts->{'app'}" : undef;
	my $kfilter = (defined $kind && !ref $kind && length "$kind") ? "$kind" : undef;
	my $action = (defined $opts->{'action_kind'} && !ref $opts->{'action_kind'} && length "$opts->{'action_kind'}") ? "$opts->{'action_kind'}" : undef;
	my $from_ms = (defined $opts->{'from'} && !ref $opts->{'from'} && "$opts->{'from'}" =~ /^-?\d+$/) ? 0 + $opts->{'from'} : undef;
	my $to_ms = (defined $opts->{'to'} && !ref $opts->{'to'} && "$opts->{'to'}" =~ /^-?\d+$/) ? 0 + $opts->{'to'} : undef;
	my $limit = (defined $opts->{'limit'} && !ref $opts->{'limit'} && $opts->{'limit'} > 0) ? int($opts->{'limit'}) : 10;
	my %request = (
		index => (defined $index && !ref $index && length "$index") ? "$index" : undef,
		text => $text_ok, uuid => $uuid, app => $app, kind => $kfilter,
		action_kind => $action, from_ms => $from_ms, to_ms => $to_ms,
		include_private => $opts->{'include_private'} ? 1 : 0,
		vector => (ref $opts->{'vector'} eq 'ARRAY' ? [ map { 0 + $_ } @{ $opts->{'vector'} } ] : undef),
		limit => $limit,
	);
	my $hits = eval { $dbh->func(\%request, 'jawnql_retrieval_search') };
	return undef if $@ || ref $hits ne 'ARRAY';
	return &jawnql_retrieval_items($index, $hits);
}

# Install the native jawnql retrieval bridge into the seam when a jawnqld
# socket is configured; returns 1 when installed, 0 otherwise.
sub jawnql_retrieval_socket_install {
	my (%opts) = @_;
	my $socket = &jawnql_retrieval_socket_path(\%opts);
	return 0 unless length $socket;
	my $code = sub {
		my ($op, $index, $text, %rest) = @_;
		return undef unless defined $op && $op eq 'retrieve';
		my $items = &jawnql_retrieval_socket_query($socket, $index, $text, \%rest);
		return undef unless ref $items eq 'ARRAY';
		return { ok => 1, backend => 'jawnql', pointers => $items };
	};
	return &jawnql_retrieval_service_set($code);
}

# Lazily install the bridge once per process when a jawnqld socket is
# configured, so a running house uses the native retrieval body without an
# explicit install call. No socket configured -> the local index answers.
sub jawnql_retrieval_socket_auto {
	return 1 if $JAWNQL_RETRIEVAL_AUTO_CHECKED;
	$JAWNQL_RETRIEVAL_AUTO_CHECKED = 1;
	return 0 if ref &jawnql_retrieval_service_get() eq 'CODE';
	return &jawnql_retrieval_socket_install();
}

sub retrieval_filter_items {
	my ($items, $filters) = @_;
	$filters = {} unless ref $filters eq 'HASH';
	my $has_allow = ref $filters->{'app_allow'} eq 'ARRAY';
	my %allow = $has_allow ? map { $_ => 1 } @{ $filters->{'app_allow'} } : ();
	my $visible = ref $filters->{'visible_app'} eq 'CODE' ? $filters->{'visible_app'} : undef;
	my $type = defined $filters->{'type'} ? $filters->{'type'}
		: defined $filters->{'kind'} ? $filters->{'kind'} : undef;
	my @out;
	ITEM:
	for my $item ( @{ ref $items eq 'ARRAY' ? $items : [] } ) {
		next unless ref $item eq 'HASH';
		if (defined $filters->{'uuid'} && !ref $filters->{'uuid'} && length $filters->{'uuid'}) {
			my $uuid = defined $item->{'uuid'} ? "$item->{'uuid'}" : '';
			next ITEM unless $uuid eq "$filters->{'uuid'}";
		}
		if (defined $filters->{'app'} && !ref $filters->{'app'} && length $filters->{'app'}) {
			my $app = defined $item->{'app'} ? "$item->{'app'}" : '';
			next ITEM unless $app eq "$filters->{'app'}";
		}
		if (defined $type && !ref $type && length $type) {
			my $have = (defined $item->{'kind'} && length "$item->{'kind'}")
				? "$item->{'kind'}" : (defined $item->{'source'} ? "$item->{'source'}" : '');
			next ITEM unless $have eq "$type";
		}
		if (defined $filters->{'action_kind'} && !ref $filters->{'action_kind'} && length $filters->{'action_kind'}) {
			my $have = defined $item->{'action_kind'} ? "$item->{'action_kind'}" : '';
			next ITEM unless $have eq "$filters->{'action_kind'}";
		}
		if (defined $filters->{'from'} || defined $filters->{'to'}) {
			my $ts = defined $item->{'ts'} ? $item->{'ts'} : undef;
			next ITEM unless defined $ts && !ref $ts;
			next ITEM if defined $filters->{'from'} && $ts < $filters->{'from'};
			next ITEM if defined $filters->{'to'} && $ts > $filters->{'to'};
		}
		if ($has_allow && defined $item->{'app'}) {
			next ITEM unless $allow{ "$item->{'app'}" };
		}
		if ($visible && defined $item->{'app'} && length "$item->{'app'}"
			&& !$visible->($item->{'app'})) {
			next ITEM;
		}
		push @out, $item;
	}
	return \@out;
}

# Ask the installed jawnql retrieval bridge for one index. Returns the
# normalized, filtered pointer list hashref, or undef to fall back to the
# local index query.
sub retrieval_service_query {
	my ($index, $text, $opts, $builder) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef if $opts->{'no_service'};
	&jawnql_retrieval_socket_auto() unless ref $opts->{'service'} eq 'CODE';
	my $service = ref $opts->{'service'} eq 'CODE'
		? $opts->{'service'} : &jawnql_retrieval_service_get();
	return undef unless ref $service eq 'CODE';
	my %arg = %$opts;
	delete @arg{qw(service no_service indexes index)};
	my $hit = eval { $service->('retrieve', $index, $text, %arg) };
	return undef unless ref $hit eq 'HASH';
	return undef if exists $hit->{'ok'} && !$hit->{'ok'};
	my @pointers;
	for my $raw ( @{ ref $hit->{'pointers'} eq 'ARRAY' ? $hit->{'pointers'} : [] } ) {
		my $item = ref $builder eq 'CODE' ? $builder->($raw) : $raw;
		push @pointers, $item if ref $item eq 'HASH';
	}
	my $out = {
		ok => 1, index => $index,
		backend => (defined $hit->{'backend'} && length "$hit->{'backend'}" ? "$hit->{'backend'}" : 'jawnql'),
		pointers => &retrieval_filter_items(\@pointers, $opts),
	};
	$out->{'model'} = $hit->{'model'} if defined $hit->{'model'};
	$out->{'dim'} = $hit->{'dim'} if defined $hit->{'dim'};
	$out->{'degraded'} = $hit->{'degraded'} ? 1 : 0 if defined $hit->{'degraded'};
	return $out;
}

# One indexed request across the Guide/voice indexes: runs the requested
# seams (memory, code and semantic by default) with the shared structured
# filters and one limit, merges the pointers by score, drops a duplicate
# (index + pointer) and returns one ranked list. A failing index is recorded
# in errors and never blocks the others.
#
# Leaf/hub split (slice 11 decision 20): with recent_ms/now a leaf keeps only
# the recent local window (a memory hit older than the cutoff is withheld;
# static code/help items have no ts and stay), and with hub (a coderef called
# as ('deep', $text, %opts) returning { ok, pointers } or an arrayref) the
# hub serves deep lookups whenever a local hit was withheld, the local list
# is short of the limit, or deep => 1 asks for it. Hub hits pass the same
# structured/privacy filters and merge by score, deduped by index + pointer.
sub retrieval_search {
	my ($text, %opts) = @_;
	my @indexes = ref $opts{'indexes'} eq 'ARRAY' ? @{ $opts{'indexes'} }
		: (defined $opts{'index'} && !ref $opts{'index'} ? ($opts{'index'}) : qw(memory code semantic));
	my %known = map { $_ => 1 } qw(memory code semantic);
	my $limit = int($opts{'limit'} // 10);
	$limit = 1 if $limit < 1;
	my $now = (defined $opts{'now'} && !ref $opts{'now'} && "$opts{'now'}" =~ /^\d+$/)
		? 0 + $opts{'now'} : int(time() * 1000);
	my $recent_ms = (defined $opts{'recent_ms'} && !ref $opts{'recent_ms'} && "$opts{'recent_ms'}" =~ /^\d+$/)
		? 0 + $opts{'recent_ms'} : undef;
	my $cutoff = defined $recent_ms ? $now - $recent_ms : undef;
	my $hub = ref $opts{'hub'} eq 'CODE' ? $opts{'hub'} : undef;
	my (%seen, @pointers, @errors, @answered, $withheld);
	$withheld = 0;
	for my $name (@indexes) {
		my $key = lc(defined $name ? "$name" : '');
		next unless $known{$key};
		my %call = %opts;
		delete @call{qw(indexes index limit recent_ms now hub deep freshness)};
		$call{'limit'} = $limit;
		my $res = eval {
			no strict 'refs';
			&{ "subs::${key}_index_retrieve" }($text, %call);
		};
		if (ref $res ne 'HASH' || !$res->{'ok'}) {
			push @errors, {
				index => $key,
				error => (ref $res eq 'HASH' && defined $res->{'error'}) ? "$res->{'error'}"
					: (defined $@ && length $@ ? "$@" : 'failed'),
			};
			next;
		}
		push @answered, $key;
		for my $item ( @{ $res->{'pointers'} || [] } ) {
			next unless ref $item eq 'HASH';
			my $id = ($item->{'index'} // $key) . "\x1f" . ($item->{'pointer'} // '');
			if (defined $cutoff && defined $item->{'ts'} && !ref $item->{'ts'}
				&& "$item->{'ts'}" =~ /^\d+$/ && $item->{'ts'} < $cutoff) {
				$withheld++;
				next;
			}
			next if $seen{$id}++;
			push @pointers, $item;
		}
	}
	my $hub_asked = 0;
	if ($hub && ($opts{'deep'} || $withheld > 0 || @pointers < $limit)) {
		my %hopt = %opts;
		delete @hopt{qw(indexes index limit recent_ms now hub deep freshness)};
		$hopt{'limit'} = $limit;
		my $answer = eval { $hub->('deep', $text, %hopt) };
		$hub_asked = 1;
		my @raw = ref $answer eq 'HASH' && ref $answer->{'pointers'} eq 'ARRAY'
			? @{ $answer->{'pointers'} }
			: ref $answer eq 'ARRAY' ? @$answer : ();
		for my $item (@raw) {
			next unless ref $item eq 'HASH';
			my $filtered = &retrieval_filter_items([$item], \%opts);
			for my $hit (@$filtered) {
				my $id = ($hit->{'index'} // '') . "\x1f" . ($hit->{'pointer'} // '');
				next if $seen{$id}++;
				push @pointers, $hit;
			}
		}
	}
	@pointers = sort {
		($b->{'score'} // 0) <=> ($a->{'score'} // 0)
			|| ($a->{'index'} // '') cmp ($b->{'index'} // '')
			|| ($a->{'pointer'} // '') cmp ($b->{'pointer'} // '')
	} @pointers;
	@pointers = @pointers[ 0 .. $limit - 1 ] if @pointers > $limit;
	# Change-feed freshness signal for the local fallback (slice 11): when
	# freshness => 1, report each local index's own watermark/due state so a
	# consumer can tell a stale local index from a maintained native one.
	# Never part of the query: the native bridge reports its own maintenance.
	my %freshness;
	if ($opts{'freshness'}) {
		my $mrep = eval { &subs::memory_index_report(\%opts) } || {};
		my $mdue = eval { &subs::memory_index_due(\%opts) };
		$freshness{'memory'} = {
			ok => (ref $mrep eq 'HASH' && ($mrep->{'chunks'} // 0) > 0) ? 1 : 0,
			stale => $mdue ? 1 : 0,
			built_at => 0 + ($mrep->{'built_at'} // 0),
			indexed_watermark => 0 + ($mrep->{'source_watermark'} // 0),
			source_watermark => 0 + (eval { &subs::memory_index_source_watermark(\%opts) } // 0),
		};
		my $crep = eval { &subs::code_index_report(\%opts) } || {};
		my $cdue = eval { &subs::code_index_due(\%opts) };
		$freshness{'code'} = {
			ok => (ref $crep eq 'HASH' && $crep->{'ok'}) ? 1 : 0,
			stale => $cdue ? 1 : 0,
			chunks => 0 + ($crep->{'chunks'} // 0),
			commit => ($crep->{'commit'} // ''),
		};
		my $srep = eval { &subs::semantic_index_report() } || {};
		my $sd = eval { &subs::semantic_index_due() };
		$freshness{'semantic'} = {
			ok => (ref $srep eq 'HASH' && %$srep) ? 1 : 0,
			stale => $sd ? 1 : 0,
			built_at => 0 + ($srep->{'at'} // $srep->{'built_at'} // 0),
			model => ($srep->{'model'} // ''),
		};
	}
	my $out = {
		ok => (@answered || $hub_asked ? 1 : 0),
		indexes => \@answered,
		pointers => \@pointers,
		errors => \@errors,
		error => (@answered || $hub_asked ? undef : 'no retrieval index answered'),
		withheld => $withheld,
		hub_asked => $hub_asked,
	};
	$out->{'freshness'} = \%freshness if $opts{'freshness'};
	return $out;
}

1;
