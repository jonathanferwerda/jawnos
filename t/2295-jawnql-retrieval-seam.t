#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/SemanticIndex.pm lib/JawnOS/Domain/Semantic.pm lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/Loader.pm lib/DBD/JawnQL.pm
# covers:    the jawnql slice 11 retrieval seam: one pointer/excerpt item shape
#            per index (memory, code, semantic) plus the live-readback wrapper
#            entry points, the jawnql retrieval bridge, the shared structured
#            filters and the one-call retrieval_search.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use IO::Socket::UNIX ();
use POSIX ();
use Socket qw(SOCK_STREAM);

require JawnOS::Domain::Loader;
require JawnOS::Domain::SemanticIndex;
require JawnOS::Domain::Semantic;
require JawnOS::Domain::MemoryIndex;
require JawnOS::Domain::CodeIndex;

for my $sub (qw(semantic_index_retrieve semantic_index_retrieval_item
	memory_index_retrieve memory_index_retrieval_item
	code_index_retrieve code_index_retrieval_item)) {
	ok(defined &{"subs::$sub"}, "Domain defines $sub");
}

my $mi = subs::memory_index_retrieval_item({
	source => 'note', uuid => 'u1', app => 'notes', ts => 5,
	title => 'T', excerpt => 'E', score => 0.5,
});
is($mi->{index}, 'memory', 'memory item names its index');
is($mi->{pointer}, 'note:u1', 'memory pointer is source:uuid');
ok(!defined subs::memory_index_retrieval_item({ source => 'note', uuid => '' }),
	'a memory match without a uuid is dropped');

my $ci = subs::code_index_retrieval_item({
	id => 'lib/A.pm#foo', path => 'lib/A.pm', name => 'foo', kind => 'sub',
	start => 10, end => 20, score => 0.9,
});
is($ci->{index}, 'code', 'code item names its index');
is($ci->{pointer}, 'lib/A.pm:10-20', 'code file pointer is path:start-end');
my $cj = subs::code_index_retrieval_item({
	id => 'job#00000001', path => 'agent-claims/jobs/00000001.json',
	kind => 'job', start => 1, end => 5, score => 0.4,
});
is($cj->{pointer}, 'job#00000001', 'code job pointer is the store id');

my $si = subs::semantic_index_retrieval_item({
	id => 'app:weather', kind => 'action', title => 'Weather',
	action => 'forecast_now', action_kind => 'read',
	text => 'forecast', score => 0.7,
});
is($si->{index}, 'semantic', 'semantic item names its index');
is($si->{pointer}, 'app:weather', 'semantic pointer is the document id');
is($si->{excerpt}, 'forecast', 'semantic excerpt is the document text');
is($si->{action_kind}, 'read', 'semantic item carries action_kind for the intent guard');

is(subs::memory_index_retrieve('')->{ok}, 0, 'memory retrieve refuses an empty query');
is(subs::code_index_retrieve('')->{ok}, 0, 'code retrieve refuses an empty query');
is(subs::semantic_index_retrieve('x', index => { dim => 0 })->{ok}, 0,
	'semantic retrieve without a usable index reports not ok');

# The Guide/voice scope reads through the seam (job 00000889): a stubbed
# semantic_index_retrieve, not semantic_query, drives semantic_scope, and
# the write-intent bonus / intent guard still see action_kind.
{
	local *subs::semantic_index_retrieve = sub {
		my ($text, %opts) = @_;
		is($opts{'limit'}, 24, 'semantic_scope asks the seam for 24 rows');
		return { ok => 1, backend => 'test', pointers => [
			{ pointer => 'action:budget/record_spend', id => 'action:budget/record_spend',
				kind => 'action', app => 'budget', action => 'record_spend',
				action_kind => 'write', title => 'Record Spend', excerpt => '', score => 0.90 },
			{ pointer => 'budget', id => 'budget', kind => 'doc', app => 'budget',
				topic => 'budget', action => '', action_kind => '',
				title => 'Accounting', excerpt => '', score => 0.80 },
		] };
	};
	local *subs::voice_funnel_scope_for = sub {
		my ($id) = @_;
		return { ok => 1, id => $id, app => 'budget', title => 'Accounting',
			summary => '', briefing => '', verbs => {} };
	};
	my $scope = subs::semantic_scope('i sold a tablet for 275');
	ok($scope->{'ok'}, 'semantic_scope scopes through the retrieval seam');
	is($scope->{'action'}, 'record_spend', 'and the seam write action wins for a write phrase');
	is($scope->{'semantic'}{'id'}, 'action:budget/record_spend',
		'and reports the seam pointer id');
}

# --------------------------------------------------------------- retrieval API
# Slice 11 Perl-side increment: the jawnql retrieval bridge, the shared
# structured filters and the one-call retrieval_search.
ok(defined &subs::jawnql_retrieval_service_set, 'the retrieval bridge setter is defined');
ok(defined &subs::jawnql_retrieval_service_get, 'the retrieval bridge getter is defined');
ok(defined &subs::retrieval_filter_items, 'the structured filter helper is defined');
ok(defined &subs::retrieval_service_query, 'the retrieval bridge query is defined');
ok(defined &subs::retrieval_search, 'one-call retrieval_search is defined');

my @items = (
	{ index => 'memory', pointer => 'note:u1', source => 'note', uuid => 'u1', app => 'notes', ts => 200, kind => '', score => 0.8 },
	{ index => 'memory', pointer => 'note:u2', source => 'note', uuid => 'u2', app => 'secret', ts => 900, kind => '', score => 0.7 },
	{ index => 'semantic', pointer => 'action:budget/record_spend', id => 'action:budget/record_spend', kind => 'action', app => 'budget', action_kind => 'write', title => 'Record Spend', excerpt => '', score => 0.9 },
);
is(scalar @{ subs::retrieval_filter_items(\@items, { uuid => 'u1' }) }, 1, 'uuid filters to the item');
is(scalar @{ subs::retrieval_filter_items(\@items, { app => 'budget' }) }, 1, 'app filters to the item');
is(scalar @{ subs::retrieval_filter_items(\@items, { type => 'action' }) }, 1, 'type matches an item kind');
is(scalar @{ subs::retrieval_filter_items(\@items, { kind => 'note' }) }, 2, 'kind falls back to the memory source');
is(scalar @{ subs::retrieval_filter_items(\@items, { from => 500, to => 1000 }) }, 1, 'from/to filters by ts');
is(scalar @{ subs::retrieval_filter_items(\@items, { action_kind => 'write' }) }, 1, 'action_kind filters');
is(scalar @{ subs::retrieval_filter_items(\@items, { app_allow => ['notes'] }) }, 1, 'app_allow hides the other app');
is(scalar @{ subs::retrieval_filter_items(\@items, { visible_app => sub { $_[0] ne 'secret' } }) }, 2, 'visible_app drops the hidden app');

# The bridge is preferred; a declining or raising bridge falls back to the
# local index query with its own error.
{
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	my @seen;
	is(subs::jawnql_retrieval_service_set(sub {
		push @seen, [ @_ ];
		return { ok => 1, backend => 'service', pointers => [
			{ id => 'action:budget/record_spend', kind => 'action', app => 'budget', action_kind => 'write', title => 'Record Spend', text => 'svc', score => 0.95 },
			{ id => 'app:secret', kind => 'doc', app => 'secret', title => 'Secret', text => 's', score => 0.5 },
		] };
	}), 1, 'a retrieval service bridge can be installed');
	my $r = subs::semantic_index_retrieve('record spend', app_allow => ['budget']);
	ok($r->{ok}, 'the bridge answer is ok');
	is($r->{backend}, 'service', 'the seam uses the bridge backend');
	is(scalar @{$r->{pointers}}, 1, 'the structured app_allow filter drops the hidden bridge hit');
	is($r->{pointers}[0]{action_kind}, 'write', 'the bridge pointer keeps its action_kind');
	is($seen[0][0], 'retrieve', 'the bridge receives the retrieve method');
	is($seen[0][1], 'semantic', 'the bridge receives the index name');
	is($seen[0][2], 'record spend', 'the bridge receives the query text');
	my $local = subs::semantic_index_retrieve('x', path => '/nonexistent/semantic_index.json', no_service => 1);
	ok(!$local->{ok}, 'no_service bypasses the bridge');

	subs::jawnql_retrieval_service_set(sub { return { ok => 0, error => 'nope' } });
	my $fall = subs::semantic_index_retrieve('x', path => '/nonexistent/semantic_index.json');
	ok(!$fall->{ok}, 'a declining bridge falls back to the local index query');
	isnt($fall->{error}, 'nope', 'the fallback reports the local error, not the bridge error');

	subs::jawnql_retrieval_service_set(sub { die "bridge down\n" });
	my $raised = subs::code_index_retrieve('x', path => '/nonexistent/code_index.db');
	ok(!$raised->{ok}, 'a raising bridge falls back to the local index query');
	is($raised->{index}, 'code', 'the fallback stays on the same index');
	subs::jawnql_retrieval_service_set(undef);
	ok(!defined subs::jawnql_retrieval_service_get(), 'the bridge can be cleared');
}

# One indexed request merges the seams by score and drops duplicate pointers.
{
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	local *subs::_memory_index_live_batch = sub {
		return { 'note:u1' => { ok => 1, source => 'note', uuid => 'u1', app => 'notes', ts => 1, title => 'N', excerpt => 'e' } };
	};
	subs::jawnql_retrieval_service_set(sub {
		my ($method, $index) = @_;
		return { ok => 1, backend => 'service', pointers => $index eq 'memory'
			? [ { source => 'note', uuid => 'u1', app => 'notes', ts => 1, title => 'N', excerpt => 'e', score => 0.4 } ]
			: $index eq 'code'
			? [ { id => 'job#00000001', kind => 'job', score => 0.9 } ]
			: [ { id => 'action:x', kind => 'action', app => 'budget', action_kind => 'read', title => 'X', text => 'x', score => 0.6 } ] };
	});
	my $all = subs::retrieval_search('anything', limit => 10);
	ok($all->{ok}, 'one indexed request answers');
	is_deeply($all->{indexes}, [ 'memory', 'code', 'semantic' ], 'all three indexes answered');
	is_deeply([ map { $_->{index} } @{$all->{pointers}} ], [ 'code', 'semantic', 'memory' ], 'pointers are merged by score');
	is_deeply($all->{errors}, [], 'no index errored');
	my $one = subs::retrieval_search('anything', index => 'semantic');
	ok($one->{ok}, 'a single-index request answers');
	is_deeply($one->{indexes}, ['semantic'], 'only the requested index answered');
	is(scalar @{$one->{pointers}}, 1, 'the single index returns its pointer');
	subs::jawnql_retrieval_service_set(undef);
}

# Bridge answers get the same live-row read-back as local queries: a memory
# bridge hit is re-read live (stale title/ts replaced, a hidden/deleted record
# dropped) and a code bridge hit is read from the live checkout (missing file
# dropped, excerpt refreshed).
{
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	subs::jawnql_retrieval_service_set(sub {
		my ($method, $index) = @_;
		return { ok => 1, backend => 'service', pointers => $index eq 'memory'
			? [ { source => 'note', uuid => 'u1', app => 'notes', ts => 1, title => 'stale', excerpt => 'stale', score => 0.9 },
			    { source => 'note', uuid => 'gone', app => 'notes', ts => 2, title => 'gone', excerpt => 'gone', score => 0.8 } ]
			: [] };
	});
	local *subs::_memory_index_live_batch = sub {
		return { 'note:u1' => { ok => 1, source => 'note', uuid => 'u1', app => 'notes',
			ts => 42, title => 'Live title', excerpt => 'live excerpt', when => 'today' } };
	};
	my $r = subs::memory_index_retrieve('x');
	ok($r->{ok}, 'the memory bridge answer is ok');
	is(scalar @{$r->{pointers}}, 1, 'a memory bridge pointer that is no longer live is dropped');
	is($r->{pointers}[0]{pointer}, 'note:u1', 'the live memory pointer stays');
	is($r->{pointers}[0]{title}, 'Live title', 'the live title replaces the bridge title');
	is($r->{pointers}[0]{excerpt}, 'live excerpt', 'the live excerpt replaces the bridge excerpt');
	is($r->{pointers}[0]{ts}, 42, 'the live ts replaces the bridge ts');
	subs::jawnql_retrieval_service_set(undef);
}
{
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	my $dir = tempdir(CLEANUP => 1);
	mkdir "$dir/src" or die $!;
	open my $fh, '>', "$dir/src/Live.pm" or die $!;
	print {$fh} "line one\nline two\nline three\n";
	close $fh;
	subs::jawnql_retrieval_service_set(sub {
		return { ok => 1, backend => 'service', pointers => [
			{ id => 'src/Live.pm#a', path => 'src/Live.pm', name => 'live', kind => 'sub', start => 2, end => 3, excerpt => 'stale', score => 0.9 },
			{ id => 'src/Gone.pm#b', path => 'src/Gone.pm', name => 'gone', kind => 'sub', start => 1, end => 2, excerpt => 'stale', score => 0.8 },
		] };
	});
	my $r = subs::code_index_retrieve('x', repo => $dir);
	ok($r->{ok}, 'the code bridge answer is ok');
	is(scalar @{$r->{pointers}}, 1, 'a code bridge pointer whose file is gone is dropped');
	is($r->{pointers}[0]{pointer}, 'src/Live.pm:2-3', 'the live code pointer stays');
	like($r->{pointers}[0]{excerpt}, qr/line two/, 'the code bridge excerpt is refreshed from the live file');
	subs::jawnql_retrieval_service_set(undef);
}

# Leaf/hub split: a leaf keeps the recent local window and asks the hub coderef
# for deep lookups when a local hit was withheld or the list is short; hub hits
# pass the same filters and merge by score, deduped.
{
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	my $now = 1_800_000_000_000;
	my $day = 86_400_000;
	subs::jawnql_retrieval_service_set(sub {
		my ($method, $index) = @_;
		return { ok => 1, backend => 'service', pointers => $index eq 'memory'
			? [ { source => 'note', uuid => 'fresh', app => 'notes', ts => $now - 1000, score => 0.8 },
			    { source => 'note', uuid => 'old', app => 'notes', ts => $now - 10 * $day, score => 0.9 } ]
			: $index eq 'code'
			? [ { id => 'job#1', kind => 'job', score => 0.5 } ]
			: [] };
	});
	local *subs::_memory_index_live_batch = sub {
		my ($rows) = @_;
		my %out;
		for my $r (@$rows) {
			$out{'note:' . $r->{uuid}} = { ok => 1, source => 'note', uuid => $r->{uuid}, app => 'notes',
				ts => $r->{ts}, title => $r->{uuid}, excerpt => $r->{uuid} };
		}
		return \%out;
	};
	my @hub_seen;
	my $hub = sub {
		my ($method, $text, %o) = @_;
		push @hub_seen, [ $method, $text, \%o ];
		return { ok => 1, pointers => [
			{ index => 'memory', pointer => 'note:old', source => 'note', uuid => 'old', app => 'notes', ts => $now - 10 * $day, title => 'old', excerpt => 'deep', score => 0.7 },
			{ index => 'memory', pointer => 'note:fresh', source => 'note', uuid => 'fresh', app => 'notes', ts => $now - 1000, title => 'fresh', excerpt => 'fresh', score => 0.6 },
			{ index => 'memory', pointer => 'note:secret', app => 'secret', ts => $now - 10 * $day, score => 0.99 },
		] };
	};
	my $r = subs::retrieval_search('q', now => $now, recent_ms => 5 * $day, hub => $hub, app_allow => ['notes'], limit => 10);
	ok($r->{ok}, 'the leaf/hub search answers');
	is($r->{withheld}, 1, 'a local memory hit older than the recent window is withheld');
	is($r->{hub_asked}, 1, 'the hub is asked when the window withheld a hit');
	is($hub_seen[0][0], 'deep', 'the hub is called with the deep method');
	is($hub_seen[0][1], 'q', 'the hub receives the query text');
	is_deeply([ map { $_->{pointer} } @{$r->{pointers}} ],
		[ 'note:fresh', 'note:old', 'job#1' ],
		'the recent local hit and the hub deep hit merge by score; duplicates and filtered apps drop');
	my $nohub = subs::retrieval_search('q', now => $now, recent_ms => 5 * $day, app_allow => ['notes'], limit => 10);
	is(scalar @{$nohub->{pointers}}, 2, 'without a hub the old local hit stays withheld');
	is($nohub->{hub_asked}, 0, 'no hub is asked when none is given');
	my $deep_only = subs::retrieval_search('q', now => $now, deep => 1, hub => $hub, limit => 10);
	is($deep_only->{hub_asked}, 1, 'deep => 1 asks the hub even with recent local hits');
	subs::jawnql_retrieval_service_set(undef);
}

# Index freshness signal: freshness => 1 reports each local index's watermark and
# stale flag in the result without changing the query.
{
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	local *subs::memory_index_report = sub { { ok => 1, chunks => 3, built_at => 10, source_watermark => 20 } };
	local *subs::memory_index_due = sub { 1 };
	local *subs::memory_index_source_watermark = sub { 30 };
	local *subs::code_index_report = sub { { ok => 1, chunks => 5, commit => 'abc' } };
	local *subs::code_index_due = sub { 0 };
	local *subs::semantic_index_report = sub { { at => 40, model => 'm' } };
	local *subs::semantic_index_due = sub { 0 };
	subs::jawnql_retrieval_service_set(sub { return { ok => 1, backend => 'service', pointers => [] } });
	my $plain = subs::retrieval_search('q');
	ok(!exists $plain->{freshness}, 'freshness is absent unless requested');
	my $r = subs::retrieval_search('q', freshness => 1);
	ok($r->{ok}, 'the freshness search answers');
	is($r->{freshness}{memory}{stale}, 1, 'a due memory index reports stale');
	is($r->{freshness}{memory}{indexed_watermark}, 20, 'the memory indexed watermark is reported');
	is($r->{freshness}{memory}{source_watermark}, 30, 'the memory source watermark is reported');
	is($r->{freshness}{code}{stale}, 0, 'a current code index reports not stale');
	is($r->{freshness}{code}{chunks}, 5, 'the code chunk count is reported');
	is($r->{freshness}{semantic}{built_at}, 40, 'the semantic built_at is reported');
	is($r->{freshness}{semantic}{model}, 'm', 'the semantic model is reported');
	subs::jawnql_retrieval_service_set(undef);
}

# --- native jawnql retrieval socket bridge (slice 11, job 00001030) -------
{
	require DBD::JawnQL;
	my $body = DBD::JawnQL::_encode_retrieval_search({
		index => 'memory', text => 'garden gate', app => 'notes',
		kind => 'note', action_kind => 'read', from_ms => 100, to_ms => 200,
		include_private => 1, limit => 3,
	});
	my ($ver, $op, $flags) = unpack('C C v', substr($body, 0, 4));
	is($ver, 1, 'retrieval wire version is 1');
	is($op, 1, 'retrieval op is search');
	is($flags, 0x0001 | 0x0004 | 0x0008 | 0x0010 | 0x0020 | 0x0040 | 0x0080,
		'retrieval flags carry index/app/kind/action_kind/from/to/include_private');
	is(substr($body, -4), pack('V', 3), 'retrieval limit is the trailing u32');

	my $hit = pack('v', 6) . 'memory'
		. pack('v', 8) . 'note:u-1'
		. pack('v', 3) . 'u-1'
		. pack('v', 5) . 'notes'
		. pack('v', 4) . 'note'
		. pack('v', 4) . 'read'
		. pack('q<', 1700000000000)
		. pack('v', 4) . 'Gate'
		. pack('v', 7) . 'garden '
		. pack('d<', 1.5)
		. pack('C', 1) . pack('d<', 2.5)
		. pack('C', 0);
	my $payload = pack('C V', 1, 1) . $hit;
	my $hits = DBD::JawnQL::_decode_retrieval_reply($payload);
	is(scalar(@$hits), 1, 'one retrieval hit decodes');
	is($hits->[0]{pointer}, 'note:u-1', 'the hit pointer decodes');
	is($hits->[0]{ts}, 1700000000000, 'the hit timestamp decodes');
	is($hits->[0]{score}, 1.5, 'the hit score decodes');
	is($hits->[0]{bm25}, 2.5, 'bm25 decodes when present');
	ok(!defined $hits->[0]{vector}, 'an absent vector decodes as undef');
	eval { DBD::JawnQL::_decode_retrieval_reply($payload . "\0") };
	like($@, qr/trailing/, 'trailing bytes after a retrieval reply are refused');

	my $items = subs::jawnql_retrieval_items('memory', $hits);
	is($items->[0]{source}, 'note', 'the bridge item carries source for the memory builder');
	my $mem = subs::memory_index_retrieval_item($items->[0]);
	is($mem->{pointer}, 'note:u-1', 'the memory builder turns a bridge hit into its pointer');
	my $sem_items = subs::jawnql_retrieval_items('semantic', [
		{ index => 'semantic', pointer => 'app:weather', uuid => 'u2', app => 'weather',
		  kind => 'action', action_kind => 'read', title => 'Weather', excerpt => 'forecast', score => 0.7 },
	]);
	my $sem = subs::semantic_index_retrieval_item($sem_items->[0]);
	is($sem->{pointer}, 'app:weather', 'the semantic builder keeps the bridge pointer');
	is($sem->{action_kind}, 'read', 'the semantic builder keeps action_kind');
	my $code_items = subs::jawnql_retrieval_items('code', [
		{ index => 'code', pointer => 'lib/A.pm:10-20', kind => 'source', title => 'foo', excerpt => 'x', score => 0.9 },
	]);
	my $code = subs::code_index_retrieval_item($code_items->[0]);
	is($code->{pointer}, 'lib/A.pm:10-20', 'the code builder keeps a path:start-end pointer');

	my $saved_env = $ENV{JAWNQL_SOCKET};
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	local *subs::setting_grabber = sub { '' };
	$ENV{JAWNQL_SOCKET} = '';
	is(subs::jawnql_retrieval_socket_path({}), '', 'no socket configured reports empty');
	is(subs::jawnql_retrieval_socket_install(), 0, 'no socket installs no bridge');
	$ENV{JAWNQL_SOCKET} = '/nonexistent/jawnqld.sock';
	is(subs::jawnql_retrieval_socket_path({}), '/nonexistent/jawnqld.sock', 'JAWNQL_SOCKET names the socket');
	is(subs::jawnql_retrieval_socket_install(), 1, 'a configured socket installs the bridge');
	my $installed = subs::jawnql_retrieval_service_get();
	ok(ref $installed eq 'CODE', 'the bridge coderef is installed');
	ok(!defined $installed->('retrieve', 'memory', 'q'), 'an unreachable socket declines so the local index answers');
	subs::jawnql_retrieval_service_set(undef);
	$ENV{JAWNQL_SOCKET} = $saved_env;
}

# --- native retrieval socket bridge end to end (fake jawnqld) ---------
# The socket-installed bridge coderef must answer the seam's { ok, pointers }
# bridge shape: a bare item list is ignored by retrieval_service_query, so the
# seam silently fell back to the local index. This drives the real codec over a
# fake jawnqld socket (Hello, Auth, Opcode::Retrieval=16, Bye), asserts the
# request fields and that memory_index_retrieve keeps the bridge hit after the
# live row read-back.
{
	local $ENV{JAWNQL_SOCKET};
	local $subs::JAWNQL_RETRIEVAL_SERVICE;
	local $subs::JAWNQL_RETRIEVAL_AUTO_CHECKED = 0;
	local %subs::JAWNQL_RETRIEVAL_CONN = ();
	local *subs::setting_grabber = sub { '' };
	local *subs::_memory_index_live_batch = sub {
		my ($items) = @_;
		my %rows;
		for my $it (@{ ref $items eq 'ARRAY' ? $items : [] }) {
			next unless ref $it eq 'HASH';
			my $key = ($it->{'source'} // '') . ':' . ($it->{'uuid'} // '');
			$rows{$key} = { ok => 1, source => $it->{'source'}, uuid => $it->{'uuid'},
				app => $it->{'app'}, ts => 1700000000000,
				title => "Live $key", excerpt => 'live excerpt', when => 'live' };
		}
		return \%rows;
	};
	my $dir = tempdir(CLEANUP => 1);
	my $sock_path = "$dir/jawnqld.sock";
	my $server = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $sock_path, Listen => 1)
		or die "fake retrieval server listen: $!";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		my $token = '0123456789abcdef';
		my $session = 42;
		my $ok = 0;
		my $conn = $server->accept or POSIX::_exit(1);
		my $read_exact = sub {
			my ($n) = @_;
			my $buf = '';
			while (length($buf) < $n) {
				my $chunk = '';
				my $got = sysread($conn, $chunk, $n - length $buf);
				POSIX::_exit($ok ? 0 : 2) unless defined $got && $got > 0;
				$buf .= $chunk;
			}
			return $buf;
		};
		my $send = sub {
			my ($opcode, $id, $payload) = @_;
			print $conn pack('V C C v V', length $payload, $opcode, 0, 0, $id) . $payload;
			$conn->flush;
		};
		my $str = sub { my ($v) = @_; return pack('v', length $v) . $v };
		while (1) {
			my $head = eval { $read_exact->(12) } or last;
			my ($len, $opcode, $flags, $reserved, $id) = unpack('V C C v V', $head);
			my $payload = $len ? $read_exact->($len) : '';
			if ($opcode == 1) {    # Hello
				$send->(6, $id, pack('Q<', $session) . $token);
			}
			elsif ($opcode == 2) { # Auth
				$send->(6, $id, "\1");
			}
			elsif ($opcode == 16) { # Retrieval
				my ($sid, $tok) = unpack('Q< a16', substr($payload, 0, 24));
				my $body = substr($payload, 24);
				my ($ver, $op, $rflags) = unpack('C C v', substr($body, 0, 4));
				my $at = 4;
				my $take = sub {
					my ($l) = unpack('v', substr($body, $at, 2));
					my $s = substr($body, $at + 2, $l);
					$at += 2 + $l;
					return $s;
				};
				my %req = (text => $take->());
				$req{'index'}       = $take->() if $rflags & 0x0001;
				$req{'uuid'}        = $take->() if $rflags & 0x0002;
				$req{'app'}         = $take->() if $rflags & 0x0004;
				$req{'kind'}        = $take->() if $rflags & 0x0008;
				$req{'action_kind'} = $take->() if $rflags & 0x0010;
				$at += 8 if $rflags & 0x0020;
				$at += 8 if $rflags & 0x0040;
				if ($rflags & 0x0100) {
					my ($dim) = unpack('V', substr($body, $at, 4));
					$at += 4 + $dim * 4;
				}
				my ($limit) = unpack('V', substr($body, $at, 4));
				$at += 4;
				if ($sid == $session && $tok eq $token && $ver == 1 && $op == 1
					&& $req{'text'} eq 'garden gate' && ($req{'index'} // '') eq 'memory'
					&& ($req{'app'} // '') eq 'notes' && $limit == 5
					&& $at == length $body) {
					my $hit = sub {
						my (%h) = @_;
						my $out = $str->($h{'index'}) . $str->($h{'pointer'})
							. $str->($h{'uuid'} // '') . $str->($h{'app'} // '')
							. $str->($h{'kind'} // '') . $str->($h{'action_kind'} // '')
							. pack('q<', $h{'ts'} // 0) . $str->($h{'title'} // '')
							. $str->($h{'excerpt'} // '') . pack('d<', $h{'score'} // 0);
						$out .= defined $h{'bm25'}
							? pack('C', 1) . pack('d<', $h{'bm25'}) : pack('C', 0);
						$out .= defined $h{'vector'}
							? pack('C', 1) . pack('d<', $h{'vector'}) : pack('C', 0);
						return $out;
					};
					my $h1 = $hit->(index => 'memory', pointer => 'note:u-9', uuid => 'u-9',
						app => 'notes', kind => 'note', action_kind => 'read',
						ts => 1700000000000, title => 'Garden Gate', excerpt => 'gate',
						score => 1.25, bm25 => 2.5);
					my $h2 = $hit->(index => 'memory', pointer => 'note:u-hidden', uuid => 'u-hidden',
						app => 'secret', kind => 'note', action_kind => 'read',
						ts => 1700000000000, title => 'Hidden', excerpt => 'h', score => 0.5);
					$send->(6, $id, pack('C V', 1, 2) . $h1 . $h2);
					$ok = 1;
				}
				else {
					$send->(7, $id, "SVC_BAD_FRAME\0unexpected retrieval request");
				}
			}
			elsif ($opcode == 8) { # Bye
				$send->(6, $id, '');
				last;
			}
			else {
				$send->(7, $id, "SVC_BAD_FRAME\0unexpected opcode $opcode");
			}
		}
		POSIX::_exit($ok ? 0 : 2);
	}
	$ENV{JAWNQL_SOCKET} = $sock_path;
	is(subs::jawnql_retrieval_socket_path({}), $sock_path, 'the retrieval socket path comes from JAWNQL_SOCKET');
	is(subs::jawnql_retrieval_socket_install(), 1, 'the socket bridge installs on a live fake jawnqld');
	my $bridge = subs::jawnql_retrieval_service_get();
	ok(ref $bridge eq 'CODE', 'the socket bridge coderef is installed');
	my $answer = $bridge->('retrieve', 'memory', 'garden gate', limit => 5, app => 'notes');
	ok(ref $answer eq 'HASH' && $answer->{'ok'}, 'the socket bridge answers the seam hash shape');
	is(ref $answer->{'pointers'}, 'ARRAY', 'the socket bridge carries a pointers list');
	is($answer->{'pointers'}[0]{pointer}, 'note:u-9', 'the native hit pointer survives the bridge');
	my $seamed = subs::memory_index_retrieve('garden gate', app => 'notes', app_allow => ['notes'], limit => 5);
	ok($seamed->{'ok'}, 'memory_index_retrieve answers through the socket bridge');
	is($seamed->{'backend'}, 'jawnql', 'the seam reports the jawnql bridge backend');
	is(scalar @{ $seamed->{'pointers'} || [] }, 1, 'the structured filter drops the secret bridge hit');
	is($seamed->{'pointers'}[0]{pointer}, 'note:u-9', 'the live memory pointer is kept');
	is($seamed->{'pointers'}[0]{title}, 'Live note:u-9', 'the bridge hit is re-read live for its title');
	is($seamed->{'pointers'}[0]{excerpt}, 'live excerpt', 'the bridge hit is re-read live for its excerpt');
	is($seamed->{'pointers'}[0]{score}, 1.25, 'the bridge score is kept');
	for my $conn (values %subs::JAWNQL_RETRIEVAL_CONN) { eval { $conn->disconnect } }
	%subs::JAWNQL_RETRIEVAL_CONN = ();
	{
		local $SIG{ALRM} = sub { kill 'KILL', $pid };
		alarm 15;
		waitpid($pid, 0);
		alarm 0;
	}
	is($? >> 8, 0, 'the fake jawnqld saw the retrieval request and exited cleanly');
	subs::jawnql_retrieval_service_set(undef);
	delete $ENV{JAWNQL_SOCKET};
}

done_testing();
