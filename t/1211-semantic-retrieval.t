# tests-for: lib/JawnOS/Domain/Semantic.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai2.pm scripts/semantic_index.pl
# covers:    the local vector index over the help catalogue: a paraphrase with
#           no exact lexical match is ranked to the Accounting topic, an app
#           action document ranks its own words and scopes to app+action, the
#           pure-Perl and PDL backends agree, the source hash follows the
#           documents, and voice_funnel_scope uses the semantic scope when the
#           lexical matcher is empty. The model text leads with the head and its
#           declared aliases, and the 0.005 margin accepts a 0.007 lead while a
#           0.004 lead stays ambiguous. A model rebuild is incremental: an
#           unchanged document is not re-embedded, one changed document is the
#           only text sent, a model/backend change or a legacy hashless index
#           rebuilds all, and the cached index still answers.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

my $dir = tempdir(CLEANUP => 1);
my $index_path = "$dir/semantic_index.json";
local $ENV{'JAWNOS_SEMANTIC_INDEX'} = $index_path;

my @docs = (
	{ id => 'budget', app => 'budget', title => 'Accounting',
		text => 'record a sale income expense vendor tax account ledger transaction purchase' },
	{ id => 'music', app => 'music', title => 'Music',
		text => 'play pause resume skip track album music' },
	{ id => 'health', app => 'health', title => 'Health',
		text => 'weight sleep steps mood energy tired' },
);

# ---------------------------------------------------------------- the build
{
	my $built = subs::semantic_build({ documents => \@docs, dim => 128, path => $index_path });
	ok($built->{'ok'}, 'the index builds');
	is($built->{'count'}, 3, 'one vector per document');
	is($built->{'dim'}, 128, 'at the requested width');
	ok(-f $index_path, 'and writes the machine-local file');
	my $loaded = subs::semantic_load($index_path);
	ok($loaded, 'the index loads again');
	is($loaded->{'source_hash'}, subs::semantic_source_hash(\@docs), 'with the source hash');
}

# ---------------------------------------------------------------- the query
{
	my $q = subs::semantic_query('i sold a tablet for 275 and paid no tax', { path => $index_path, limit => 3 });
	ok($q->{'ok'}, 'the query runs');
	is($q->{'matches'}[0]{'id'}, 'budget', 'the money words rank Accounting first');
	is($q->{'matches'}[0]{'app'}, 'budget', 'and carry its app');

	my $pure = subs::semantic_query('i sold a tablet for 275 and paid no tax', {
		path => $index_path, limit => 3, backend => 'pure' });
	is($pure->{'backend'}, 'pure', 'the pure-Perl backend runs');
	is($pure->{'matches'}[0]{'id'}, $q->{'matches'}[0]{'id'}, 'and agrees with the default backend');

	my $scope = subs::semantic_scope('i sold a tablet for 275 and paid no tax', { path => $index_path });
	ok($scope->{'ok'}, 'the semantic scope is confident');
	is($scope->{'app'}, 'budget', 'and names Accounting');
	is($scope->{'why'}, 'semantic', 'by the semantic path');
}

# ---------------------------------------------------------------- app actions
# The catalogue names topics, not actions. An action document (the shape
# semantic_documents appends from @gb::app_actions) must let the ranker and the
# scope name budget/record_spend, with no model call.
{
	my @with_action = (
		@docs,
		# The shape semantic_documents builds from the record_spend row: head from
		# app, do and desc; body from desc and params. It does not repeat the
		# query's own words (tablet, sold, 275), so the rank is earned.
		{ id => 'action:budget/record_spend', kind => 'action', action_kind => 'write', app => 'budget',
			action => 'record_spend', title => 'Record Spend',
			head => { budget => 1, record => 1, spend => 1, ledger => 1, transaction => 1,
				account => 1, income => 1, sale => 1, expense => 1, transfer => 1,
				amount => 1, vendor => 1, item => 1, tax => 1 },
			body => { ledger => 1, transaction => 1, account => 1, income => 1,
				sale => 1, expense => 1, transfer => 1, amount => 1, vendor => 1, tax => 1 },
			text => 'budget record spend record a ledger transaction in an account income a sale an expense or a transfer with the amount vendor item and tax' },
	);
	my $action_path = "$dir/action_index.json";
	my $built = subs::semantic_build({ documents => \@with_action, dim => 128, path => $action_path });
	ok($built->{'ok'}, 'the action index builds');
	my $q = subs::semantic_query('I sold a tablet for $275', { path => $action_path, limit => 3 });
	ok($q->{'ok'}, 'the action query runs');
	is($q->{'matches'}[0]{'id'}, 'action:budget/record_spend', 'the action document ranks first for the sale words');
	is($q->{'matches'}[0]{'action'}, 'record_spend', 'and carries the exact do');
	my $scope = subs::semantic_scope('I sold a tablet for $275', { path => $action_path });
	ok($scope->{'ok'}, 'the action scope is confident');
	is($scope->{'app'}, 'budget', 'naming the app');
	is($scope->{'action'}, 'record_spend', 'and the exact action');
	is($scope->{'why'}, 'semantic-action', 'by the action path');
}

# ---------------------------------------------------------------- the intent guard
# A read action and a wrong-app write action can score above the ledger action.
# The scope must still choose budget/record_spend for a write phrase, and must
# never choose the write action for a read phrase.
{
	my @intent_docs = (
		{ id => 'budget', app => 'budget', title => 'Accounting',
			text => 'record a sale income expense vendor tax account ledger transaction purchase' },
		{ id => 'store', app => 'store', title => 'Store',
			text => 'store till sale sold today register total' },
		{ id => 'house', app => 'house', title => 'House',
			text => 'laundry dry wash clothing house' },
		{ id => 'action:store/sales_today', kind => 'action', action_kind => 'read',
			app => 'store', action => 'sales_today', title => 'Sales Today',
			head => { store => 1, sales => 1, sold => 1, sale => 1, today => 1, tablet => 1 },
			body => { sold => 1, sale => 1, tablet => 1, today => 1, total => 1 },
			text => 'store sales today sold sale tablet total' },
		{ id => 'action:house/set_laundry', kind => 'action', action_kind => 'write',
			app => 'house', action => 'set_laundry', title => 'Set Laundry',
			head => { house => 1, laundry => 1, dry => 1, record => 1, sold => 1, sale => 1, tablet => 1 },
			body => { laundry => 1, dry => 1, sold => 1, sale => 1, tablet => 1 },
			text => 'house laundry dry record sold sale tablet' },
		{ id => 'action:budget/record_spend', kind => 'action', action_kind => 'write',
			app => 'budget', action => 'record_spend', title => 'Record Spend',
			head => { budget => 1, record => 1, spend => 1, ledger => 1, transaction => 1,
				account => 1, income => 1, sale => 1, expense => 1, transfer => 1,
				amount => 1, vendor => 1, item => 1, tax => 1 },
			body => { ledger => 1, transaction => 1, account => 1, income => 1,
				sale => 1, expense => 1, transfer => 1, amount => 1, vendor => 1, tax => 1 },
			text => 'budget record spend record a ledger transaction in an account income a sale an expense or a transfer with the amount vendor item and tax' },
	);
	my $intent_path = "$dir/intent_index.json";
	my $built = subs::semantic_build({ documents => \@intent_docs, dim => 128, path => $intent_path });
	ok($built->{'ok'}, 'the intent index builds');

	# The wrong-app write action and the read action outscore record_spend, but
	# the write intent picks the budget write action.
	my $raw = subs::semantic_query('i sold a tablet for 275', { path => $intent_path, limit => 5 });
	is($raw->{'matches'}[0]{'id'}, 'action:house/set_laundry', 'a wrong-app write action tops the raw ranking');
	is($raw->{'matches'}[0]{'action_kind'}, 'write', 'and the query row carries its kind');
	my $write = subs::semantic_scope('i sold a tablet for 275', { path => $intent_path });
	ok($write->{'ok'}, 'the write scope is confident');
	is($write->{'app'}, 'budget', 'it names Accounting');
	is($write->{'action'}, 'record_spend', 'and the ledger write action, not the wrong app');

	# A read phrase must not return the write action.
	my $read = subs::semantic_scope('how much did I spend this week', { path => $intent_path });
	isnt($read->{'action'}, 'record_spend', 'a read question never returns the write action');

	# A read action loses to its own app's topic, and still names no write.
	my $store_read = subs::semantic_scope('how much did the store sell this week', { path => $intent_path });
	ok($store_read->{'ok'}, 'the store read scope is confident');
	is($store_read->{'id'}, 'store', 'and falls back to the read action app topic');
	isnt($store_read->{'action'}, 'record_spend', 'never naming the ledger write');
}

# ---------------------------------------------------------------- the fallback
{
	local *subs::voice_funnel_match = sub { return () };
	my $scope = subs::voice_funnel_scope('i sold a tablet for 275 and paid no tax');
	ok($scope && $scope->{'ok'}, 'an empty lexical match falls through to the semantic scope');
	is($scope->{'app'}, 'budget', 'and lands on Accounting');
	is($scope->{'why'}, 'semantic', 'with the semantic why');
}

# ---------------------------------------------------------------- the source
{
	my $first = subs::semantic_source_hash(\@docs);
	my @changed = map { { %{$_} } } @docs;
	$changed[0]{'text'} .= ' refund';
	my $second = subs::semantic_source_hash(\@changed);
	isnt($first, $second, 'a changed document changes the source hash');

	# The real catalogue is the source a production build uses; it must be
	# non-empty and hashable, and a build from it must not report stale.
	my $catalog = subs::semantic_documents();
	cmp_ok(scalar @{$catalog}, '>', 10, 'the help catalogue is a real document set');
	my ($appt) = grep { ($_->{'id'} // '') eq 'appointments' } @{$catalog};
	ok($appt, 'the appointments topic is a semantic document');
	my ($action_doc) = grep { ($_->{'id'} // '') eq 'action:budget/record_spend' } @{$catalog};
	ok($action_doc, 'the catalogue also carries an app-action document');
	if ($action_doc) {
		is($action_doc->{'kind'}, 'action', 'marked as an action');
		is($action_doc->{'action_kind'}, 'write', 'with its read/write kind');
		is($action_doc->{'app'}, 'budget', 'carrying its app');
		is($action_doc->{'action'}, 'record_spend', 'and its do');
	}
	like(substr($appt->{'text'} // '', 0, 180), qr/Appointments.*calendar/i,
		'the head and its aliases lead the embedded text');
	like($appt->{'text'} // '', qr/Appointments.*Appointments/s,
		'and the head is repeated before the body');
	my $real_path = "$dir/real_index.json";
	my $real = subs::semantic_build({ dim => 128, path => $real_path });
	ok($real->{'ok'}, 'the real catalogue builds');
	ok(!subs::semantic_index_stale({ path => $real_path }), 'and is not stale');
	my $real_q = subs::semantic_query('i sold a tablet for 275', { path => $real_path, limit => 20 });
	my ($read_action) = grep { ($_->{'id'} // '') eq 'action:store/sales_today' } @{ $real_q->{'matches'} || [] };
	ok($read_action, 'the read action is in the real ranking');
	is($read_action->{'action_kind'}, 'read', 'and its kind survives the hashed index and query');
}

# ---------------------------------------------------------------- the model backend
{
	my $model_path = "$dir/model_index.json";
	local *subs::ai_embedding_texts = sub {
		my ($texts, $model) = @_;
		my @emb;
		foreach my $t (@{ $texts || [] }) {
			my $flat = lc $t;
			my @v = (0, 0, 0);
			$v[0] = 1 if $flat =~ /\b(?:sale|tax|income|expense|ledger|vendor|sold|paid)\b/;
			$v[1] = 1 if $flat =~ /\b(?:music|play|track|album)\b/;
			$v[2] = 1 if $flat =~ /\b(?:sleep|weight|health)\b/;
			push @emb, \@v;
		}
		return { ok => 1, model => ($model // 'test-embed'), dim => 3, embeddings => \@emb };
	};
	my $built = subs::semantic_build({
		backend => 'ollama', model => 'test-embed', documents => \@docs, path => $model_path,
	});
	ok($built->{'ok'}, 'the model backend builds');
	is($built->{'backend'}, 'ollama', 'and records its backend');
	is($built->{'model'}, 'test-embed', 'and the model');
	my $q = subs::semantic_query('i sold a tablet for 275 and paid no tax', { path => $model_path, limit => 3 });
	ok($q->{'ok'}, 'the model query runs');
	is($q->{'backend'}, 'ollama', 'by the model backend');
	is($q->{'matches'}[0]{'id'}, 'budget', 'and ranks Accounting first');
	my $scope = subs::semantic_scope('i sold a tablet for 275 and paid no tax', { path => $model_path });
	ok($scope->{'ok'}, 'the model scope is confident');
	is($scope->{'app'}, 'budget', 'and names Accounting');

	# The model row and the query result keep the action kind too.
	my $model_action_path = "$dir/model_action_index.json";
	my @model_action_docs = (
		{ id => 'action:store/sales_today', kind => 'action', action_kind => 'read',
			app => 'store', action => 'sales_today', title => 'Sales Today',
			text => 'store sales today sold sale tablet total' },
	);
	my $action_built = subs::semantic_build({ backend => 'ollama', model => 'test-embed',
		documents => \@model_action_docs, path => $model_action_path });
	ok($action_built->{'ok'}, 'the model action index builds');
	my $action_q = subs::semantic_query('sales today', { path => $model_action_path, limit => 1 });
	is($action_q->{'matches'}[0]{'action_kind'}, 'read', 'the model query row keeps the action kind');
}

# ---------------------------------------------------------------- incremental model build
# The model is the cost, so a rebuild must reuse every document whose text did
# not change. This stub counts the texts each build actually sends, so a cached
# build is provably a zero-text call.
{
	my $inc_path = "$dir/incremental_index.json";
	unlink $inc_path;
	my $texts = 0;
	my @last;
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	local *subs::ai_embedding_texts = sub {
		my ($list, $model) = @_;
		my @in = @{ $list || [] };
		$texts += scalar @in;
		@last = @in;
		my @emb;
		foreach my $t (@in) {
			my $flat = lc $t;
			my @v = (0, 0, 0);
			$v[0] = 1 if $flat =~ /\b(?:sale|tax|income|expense|ledger|vendor|sold|paid)\b/;
			$v[1] = 1 if $flat =~ /\b(?:music|play|track|album|jukebox)\b/;
			$v[2] = 1 if $flat =~ /\b(?:sleep|weight|health)\b/;
			push @emb, \@v;
		}
		return { ok => 1, model => ($model // 'test-embed'), dim => 3, embeddings => \@emb };
	};

	my @inc = map { { %{$_} } } @docs;
	my $first = subs::semantic_build({ backend => 'ollama', model => 'test-embed', documents => \@inc, path => $inc_path });
	ok($first->{'ok'}, 'the incremental model index builds');
	is($texts, 3, 'the first build embeds every document');
	is($first->{'embedded'}, 3, 'and reports a full embed');

	# A second build with no change pays no model call at all.
	$texts = 0;
	@last = ();
	my $second = subs::semantic_build({ backend => 'ollama', model => 'test-embed', documents => \@inc, path => $inc_path });
	ok($second->{'ok'}, 'the unchanged rebuild succeeds');
	is($texts, 0, 'and embeds zero texts');
	is($second->{'embedded'}, 0, 'reporting no embedded documents');
	my $loaded = subs::semantic_load($inc_path);
	ok($loaded, 'the cached index loads');
	ok(scalar(grep { defined $_->{'text_hash'} && length $_->{'text_hash'} } @{ $loaded->{'docs'} }),
		'with a per-document text hash stored');
	my $cq = subs::semantic_query('i sold a tablet for 275 and paid no tax', { path => $inc_path, limit => 3 });
	ok($cq->{'ok'}, 'the cached index still answers');
	is($cq->{'matches'}[0]{'id'}, 'budget', 'and ranks Accounting first');

	# Changing one document embeds only that document.
	my @changed = map { { %{$_} } } @inc;
	$changed[1]{'text'} .= ' jukebox';
	$texts = 0;
	@last = ();
	my $third = subs::semantic_build({ backend => 'ollama', model => 'test-embed', documents => \@changed, path => $inc_path });
	ok($third->{'ok'}, 'the changed rebuild succeeds');
	is($texts, 1, 'and embeds only the changed document');
	is($third->{'embedded'}, 1, 'reporting one embedded document');
	like($last[0] // '', qr/jukebox/, 'the changed text is the one embedded');

	# Changing the model forces a full rebuild.
	$texts = 0;
	my $swapped = subs::semantic_build({ backend => 'ollama', model => 'other-embed', documents => \@changed, path => $inc_path });
	ok($swapped->{'ok'}, 'a model change rebuilds');
	is($texts, 3, 'embedding every document again');
	is($swapped->{'embedded'}, 3, 'and reporting a full embed');

	# Changing the backend forces a full rebuild too.
	my $switch_path = "$dir/switch_index.json";
	my $hashed = subs::semantic_build({ documents => \@inc, dim => 128, path => $switch_path });
	ok($hashed->{'ok'}, 'a hashed index builds first');
	$texts = 0;
	my $switched = subs::semantic_build({ backend => 'ollama', model => 'test-embed', documents => \@inc, path => $switch_path });
	ok($switched->{'ok'}, 'switching to the model backend rebuilds');
	is($texts, 3, 'embedding every document');

	# A legacy index (version 2, no per-document hashes) rebuilds once and
	# gains them.
	my $legacy_path = "$dir/legacy_index.json";
	my $raw = decode_json(read_file($inc_path));
	delete $_->{'text_hash'} for @{ $raw->{'docs'} };
	write_file($legacy_path, encode_json($raw));
	$texts = 0;
	my $upgraded = subs::semantic_build({ backend => 'ollama', model => 'other-embed', documents => \@changed, path => $legacy_path });
	ok($upgraded->{'ok'}, 'a legacy index rebuilds');
	is($texts, 3, 'once, embedding every document');
	my $legacy_loaded = subs::semantic_load($legacy_path);
	ok(!(grep { !defined $_->{'text_hash'} } @{ $legacy_loaded->{'docs'} }),
		'and gains the per-document hashes');
}

# ---------------------------------------------------------------- the PDL backend
{
	my $q = subs::semantic_query('i sold a tablet for 275 and paid no tax', {
		path => $index_path, limit => 3, backend => 'pure' });
	if (subs::semantic_pdl_available()) {
		my $pdl = subs::semantic_query('i sold a tablet for 275 and paid no tax', {
			path => $index_path, limit => 3, backend => 'pdl' });
		is($pdl->{'backend'}, 'pdl', 'the PDL backend runs');
		is($pdl->{'matches'}[0]{'id'}, $q->{'matches'}[0]{'id'}, 'and agrees with the pure backend');
	}
	else {
		pass('PDL is not installed; the pure backend is the tested one');
	}
}

# ---------------------------------------------------------------- the margin
{
	local *subs::semantic_query = sub {
		my ($text) = @_;
		my $gap = $text eq 'close' ? 0.007 : 0.004;
		return { ok => 1, backend => 'test', matches => [
			{ id => 'a', app => 'a', score => 0.600 },
			{ id => 'b', app => 'b', score => 0.600 - $gap },
		] };
	};
	local *subs::voice_funnel_scope_for = sub {
		my ($id) = @_;
		return { ok => 1, id => $id, app => $id, title => $id,
			summary => '', briefing => '', verbs => {} };
	};
	my $close = subs::semantic_scope('close');
	ok($close->{'ok'}, 'a 0.007 lead is a scope at the 0.005 margin');
	my $tie = subs::semantic_scope('tie');
	ok(!$tie->{'ok'} && $tie->{'ambiguous'}, 'a 0.004 lead is still ambiguous');
}

# ---------------------------------------------------------------- the failure cooldown
{
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	local $subs::SEMANTIC_EMBED_FAIL_TTL = 60;
	my $calls = 0;
	local *subs::ai_embedding_texts = sub { $calls++; return { ok => 0, error => 'down' } };
	my $one = subs::_semantic_embed(['x'], 'm');
	my $two = subs::_semantic_embed(['x'], 'm');
	ok(!$one->{'ok'} && !$two->{'ok'}, 'both calls report the failure');
	is($calls, 1, 'the cooldown serves the second failure without another request');
}

# ---------------------------------------------------------------- the CLI
# A model build needs the embedding helper, which lives behind the domain
# loader; without the preload the CLI dies "Undefined subroutine".
{
	my $cli = read_file("$FindBin::Bin/../scripts/semantic_index.pl");
	like($cli, qr{JawnOS/Domain/Loader\.pm}, 'the CLI loads the domain loader');
	like($cli, qr/preload.*ai_embedding_texts/s, 'and preloads the embedding helper');
	my $ai2 = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Ai2.pm");
	like($ai2, qr/require Mojo::UserAgent;/, 'the embedding call loads its user agent');
}

# ---------------------------------------------------------------- the local endpoint
{
	ok(subs::ai_embedding_local_url('http://localhost:11434/api/embed'), 'localhost is a local embedding endpoint');
	ok(subs::ai_embedding_local_url('http://127.0.0.1:11434/api/embed'), 'loopback is local too');
	ok(!subs::ai_embedding_local_url('https://ollama.com/api/embed'), 'the hosted endpoint still needs a key');
}

# ---------------------------------------------------------------- the endpoint
{
	local $ENV{'JAWNOS_OLLAMA_EMBED_URL'} = '';
	local *subs::setting_grabber = sub { return 'http://127.0.0.1:11434/api/embed' };
	is(subs::ai_embedding_url(), 'http://127.0.0.1:11434/api/embed', 'the machine setting picks the endpoint');
	local $ENV{'JAWNOS_OLLAMA_EMBED_URL'} = 'http://localhost:1/api/embed';
	is(subs::ai_embedding_url(), 'http://localhost:1/api/embed', 'the environment wins over the setting');
}

# ---------------------------------------------------------------- the all row
{
	local $ENV{'JAWNOS_OLLAMA_EMBED_URL'} = '';
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return '' unless ref $s eq 'HASH';
		return 'http://hub:11434/api/embed' if ($s->{'device'} // '') eq 'all';
		return '';
	};
	is(subs::ai_embedding_url(), 'http://hub:11434/api/embed',
		'a class with no row uses the house all row');
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return '' unless ref $s eq 'HASH';
		return 'http://class:11434/api/embed' if !($s->{'device'} // '');
		return 'http://hub:11434/api/embed' if ($s->{'device'} // '') eq 'all';
		return '';
	};
	is(subs::ai_embedding_url(), 'http://class:11434/api/embed',
		'a class row still wins over the all row');
}

# ---------------------------------------------------------------- the embed key
{
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return '' unless ref $s eq 'HASH';
		return 'all-token' if ($s->{'device'} // '') eq 'all'
			&& ($s->{'setting'} // '') eq 'ollama_embed_key';
		return '';
	};
	is(subs::ai_embedding_key(), 'all-token', 'the all row supplies the embedding key');
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return '' unless ref $s eq 'HASH';
		return 'class-token' if !($s->{'device'} // '')
			&& ($s->{'setting'} // '') eq 'ollama_embed_key';
		return 'all-token' if ($s->{'device'} // '') eq 'all'
			&& ($s->{'setting'} // '') eq 'ollama_embed_key';
		return '';
	};
	is(subs::ai_embedding_key(), 'class-token', 'a class key wins over the all row');
}

# ---------------------------------------------------------------- the query cache
{
	my $cache_path = "$dir/query_cache_index.json";
	my $calls = 0;
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	local *subs::ai_embedding_texts = sub {
		my ($texts, $model) = @_;
		$calls += scalar @{ $texts || [] };
		my @emb;
		foreach my $t (@{ $texts || [] }) {
			my @v = (0, 0, 0);
			my $flat = lc $t;
			$v[0] = 1 if $flat =~ /\b(?:sale|sold|paid)\b/;
			$v[1] = 1 if $flat =~ /\bmusic\b/;
			push @emb, \@v;
		}
		return { ok => 1, model => ($model // 'test-embed'), dim => 3, embeddings => \@emb };
	};
	my @docs = (
		{ id => 'sale', kind => 'help', app => 'store', title => 'Sales', text => 'sale sold paid store' },
		{ id => 'music', kind => 'help', app => 'music', title => 'Music', text => 'music play track' },
	);
	my $built = subs::semantic_build({ backend => 'ollama', model => 'cache-embed', documents => \@docs, path => $cache_path });
	ok($built->{'ok'}, 'a model index builds for the query cache test');
	$calls = 0;
	my $q1 = subs::semantic_query('i sold a tablet and paid', { path => $cache_path, limit => 1 });
	is($calls, 1, 'the first query embeds the question once');
	my $q2 = subs::semantic_query('i sold a tablet and paid', { path => $cache_path, limit => 2 });
	is($calls, 1, 'a second query with a different limit reuses the embedding and ranking');
	is(scalar @{ $q2->{'matches'} }, 2, 'and slices to the new limit');
	is($q1->{'matches'}[0]{'id'}, 'sale', 'the sale document leads for sold');
	# A caller that adjusts a score in place must not corrupt the cached ranking.
	$q2->{'matches'}[0]{'score'} = 0.001;
	$q2->{'matches'}[0]{'id'} = 'tampered';
	my $again = subs::semantic_query('i sold a tablet and paid', { path => $cache_path, limit => 2 });
	is($again->{'matches'}[0]{'id'}, 'sale', 'the cached ranking is isolated from caller mutation');
	is($calls, 1, 'and still needs no new embedding');
	my $other = subs::semantic_query('play music', { path => $cache_path, limit => 1 });
	is($calls, 2, 'a different question embeds once');
	is($other->{'matches'}[0]{'id'}, 'music', 'and ranks the music document');
	subs::semantic_build({ backend => 'ollama', model => 'cache-embed', documents => \@docs, path => $cache_path });
	$calls = 0;
	subs::semantic_query('i sold a tablet and paid', { path => $cache_path, limit => 1 });
	is($calls, 1, 'writing the index clears the query cache');
}

# ---------------------------------------------------------------- packed vectors and signed hashing
{
	my $pack_path = "$dir/packed_index.json";
	my @p = (
		{ id => 'a', app => 'a', title => 'Accounting', text => 'sale expense ledger' },
		{ id => 'b', app => 'b', title => 'Music', text => 'play pause track' },
	);
	my $built = subs::semantic_build({ documents => \@p, dim => 128, path => $pack_path });
	ok($built->{'ok'}, 'a hashed index builds for the compact format');
	my $raw = decode_json(read_file($pack_path));
	ok(!(grep { ref $_->{'head'} eq 'ARRAY' || ref $_->{'body'} eq 'ARRAY' } @{ $raw->{'docs'} }),
		'vectors are stored packed, not as JSON arrays');
	ok((grep { defined $_->{'head_f32'} && defined $_->{'body_f32'} } @{ $raw->{'docs'} }) == 2,
		'packed head and body fields are present');
	is($raw->{'hash_version'}, 2, 'the signed hashing version is recorded');
	my $loaded = subs::semantic_load($pack_path);
	ok(ref $loaded->{'docs'}[0]{'head'} eq 'ARRAY', 'load hydrates the packed vectors');
	my $q = subs::semantic_query('i bought a laptop with a payment', { path => $pack_path, limit => 1 });
	is($q->{'matches'}[0]{'id'}, 'a', 'the signed query still ranks the ledger topic');
	my $old = decode_json(read_file($pack_path));
	delete $old->{'hash_version'};
	my $old_path = "$dir/old_hash_index.json";
	write_file($old_path, encode_json($old));
	ok(subs::semantic_index_stale({ path => $old_path, documents => \@p }),
		'an unsigned hashed index is stale');
}

# ---------------------------------------------------------------- model prefix and vector reuse
{
	my $prefix_path = "$dir/prefix_index.json";
	my @ptexts;
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	local *subs::ai_embedding_texts = sub {
		my ($texts, $model) = @_;
		push @ptexts, @{$texts || []};
		return { ok => 1, model => ($model // 'nomic-embed-text'), dim => 3,
			embeddings => [ map { [1, 0, 0] } @{$texts || []} ] };
	};
	my @pdocs = (
		{ id => 'sale', app => 'budget', title => 'Accounting', text => 'sale income expense ledger' },
		{ id => 'music', app => 'music', title => 'Music', text => 'play pause track album' },
	);
	my $built = subs::semantic_build({ backend => 'ollama', model => 'nomic-embed-text',
		documents => \@pdocs, path => $prefix_path });
	ok($built->{'ok'}, 'a nomic model index builds');
	like($ptexts[0] // '', qr/^search_document: /,
		'a nomic document is embedded with its search prefix');
	my $raw = decode_json(read_file($prefix_path));
	ok($raw->{'prefix'}, 'the index records that its vectors used prefixes');
	@ptexts = ();
	my $q = subs::semantic_query('i sold a tablet and paid', { path => $prefix_path, limit => 1 });
	ok($q->{'ok'}, 'the prefixed model query runs');
	like($ptexts[0] // '', qr/^search_query: /, 'the query uses the search_query prefix');
	@ptexts = ();
	my $rr = subs::semantic_rerank_rows('i sold a tablet and paid', [
		{ text => 'sale income expense' },
		{ text => 'play pause track' },
	], { model => 'nomic-embed-text' });
	ok($rr->{'ok'}, 'a rerank runs with the cached query vector');
	ok(!(grep { /^search_query: i sold a tablet and paid$/ } @ptexts),
		'the question vector is not embedded twice');
}

# ---------------------------------------------------------------- catalogue memo
{
	my $one = subs::semantic_documents();
	my $two = subs::semantic_documents();
	is($two, $one, 'the catalogue documents are memoised in process');
}

# ---------------------------------------------------------------- model lexical fusion
{
	my $hyb_path = "$dir/model_hybrid_index.json";
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	local *subs::ai_embedding_texts = sub {
		my ($texts, $model) = @_;
		return { ok => 1, model => ($model // 'test-embed'), dim => 3,
			embeddings => [ map { [1, 0, 0] } @{$texts || []} ] };
	};
	my @hdocs = (
		{ id => 'kitchen', app => 'budget', title => 'Accounting', text => 'record a sale ledger entry' },
		{ id => 'garden', app => 'garden', title => 'Garden', text => 'water the lawn sprinkler' },
	);
	my $built = subs::semantic_build({ backend => 'ollama', model => 'test-embed',
		documents => \@hdocs, path => $hyb_path });
	ok($built->{'ok'}, 'a model index builds with row words');
	my $raw = decode_json(read_file($hyb_path));
	like($raw->{'docs'}[0]{'head_words'} // '', qr/\b(?:sale|record|accounting)\b/,
		'the model row stores its head words');
	like($raw->{'docs'}[0]{'body_words'} // '', qr/\bledger\b/,
		'and its body words');
	my $q = subs::semantic_query('sale ledger', { path => $hyb_path, limit => 2 });
	ok($q->{'ok'}, 'the hybrid model query runs');
	is($q->{'matches'}[0]{'id'}, 'kitchen',
		'IDF lexical evidence breaks a cosine tie between equal vectors');
}

# ---------------------------------------------------------------- fuzzy and shared synonyms
{
	my $fz_path = "$dir/fuzzy_index.json";
	my @fdocs = (
		{ id => 'aardvark', app => 'x', title => 'Other', text => 'water the lawn sprinkler' },
		{ id => 'fridge', app => 'kitchen', title => 'Refrigerator',
			text => 'the refrigerator compressor and email contact' },
	);
	my $built = subs::semantic_build({ documents => \@fdocs, dim => 128, path => $fz_path });
	ok($built->{'ok'}, 'the fuzzy fixture builds');
	my $raw = decode_json(read_file($fz_path));
	ok(ref $raw->{'vocab'} eq 'ARRAY' && @{ $raw->{'vocab'} },
		'the hashed index stores its vocabulary');
	my $typo = subs::semantic_query('refridgerator', { path => $fz_path, limit => 1 });
	is($typo->{'matches'}[0]{'id'}, 'fridge',
		'a typo reaches the document through the vocabulary');
	my $syn = subs::semantic_query('mail', { path => $fz_path, limit => 1 });
	is($syn->{'matches'}[0]{'id'}, 'fridge',
		'the shared VoiceFunnel synonym maps mail to email');
}

# ---------------------------------------------------------------- resumable model build
{
	my $rpath = "$dir/resume_index.json";
	unlink $rpath, "$rpath.partial.json";
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	my $calls = 0;
	my $fail_at = 2;
	local *subs::ai_embedding_texts = sub {
		my ($texts, $model, $opts) = @_;
		my $batch = (ref $opts eq 'HASH' && $opts->{'batch'}) ? int($opts->{'batch'}) : 32;
		my $cb = ref $opts eq 'HASH' ? $opts->{'on_batch'} : undef;
		my @all;
		my $bi = 0;
		for (my $i = 0; $i < @{$texts || []}; $i += $batch) {
			$calls++;
			return { ok => 0, error => 'down' } if $fail_at && $calls == $fail_at;
			my $last = $i + $batch - 1 < $#{$texts} ? $i + $batch - 1 : $#{$texts};
			my @slice = @{$texts}[$i .. $last];
			my @vecs = map {
				my @v = (0, 0, 0);
				$v[0] = 1 if /first/i; $v[1] = 1 if /second/i; $v[2] = 1 if /third/i;
				[ @v ];
			} @slice;
			$cb->($bi, \@vecs) if ref $cb eq 'CODE';
			push @all, @vecs;
			$bi++;
		}
		return { ok => 1, model => ($model // 'test-embed'), dim => 3, embeddings => \@all };
	};
	my @rdocs = (
		{ id => 'r1', app => 'a', title => 'First', text => 'first record' },
		{ id => 'r2', app => 'a', title => 'Second', text => 'second record' },
		{ id => 'r3', app => 'a', title => 'Third', text => 'third record' },
	);
	my $failed = subs::semantic_build({ backend => 'ollama', model => 'test-embed',
		documents => \@rdocs, path => $rpath, batch => 1 });
	ok(!$failed->{'ok'}, 'a build failing on its second batch fails');
	ok(-f "$rpath.partial.json", 'the first batch is persisted in the partial sidecar');
	$fail_at = 0;
	$calls = 0;
	$subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	my $resumed = subs::semantic_build({ backend => 'ollama', model => 'test-embed',
		documents => \@rdocs, path => $rpath, batch => 1 });
	ok($resumed->{'ok'}, 'the resumed build succeeds');
	is($resumed->{'embedded'}, 2, 'embedding only the two documents the failure left');
	is($calls, 2, 'with one batch call per remaining document');
	ok(!-f "$rpath.partial.json", 'and removes the sidecar on success');
}

done_testing();
