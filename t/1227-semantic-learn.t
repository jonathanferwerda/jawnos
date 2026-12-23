# tests-for: lib/JawnOS/Domain/Semantic.pm lib/JawnOS/Domain/SemanticIndex.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Guide.pm scripts/semantic_index.pl
# covers:    the learned semantic layer: successful guide_turn rows become index
#           documents, a learned row with a do in action_args names the exact
#           action, a learned hit scopes to its app and carries its action, the
#           shared hint names app/do, the model build takes its own batch and
#           timeout, and the scheduled rebuild runs in the index's own kind and
#           banks a report.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use JSON::PP ();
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
);

# ---------------------------------------------------------------- learned docs
{
	my $uuid = 'test-semantic-learn-' . $$;
	&subs::db_insert('guide_turn', {
		uuid => $uuid,
		timestamp => '' . int(time() * 1000),
		question => 'zzqx sold a tablet for 275',
		action => 'budget_record_spend',
		action_app => 'budget',
		verdict => '1',
	});
	my $docs = &subs::semantic_learned_documents({ days => 1, limit => 50 });
	my ($learned) = grep { ref $_ eq 'HASH' && ($_->{'text'} // '') =~ /zzqx/ } @{ $docs || [] };
	ok($learned, 'a successful acting turn becomes a learned document');
	if ($learned) {
		is($learned->{'kind'}, 'learned', 'marked as learned');
		is($learned->{'app'}, 'budget', 'carrying the action app');
		is($learned->{'action'}, 'budget_record_spend', 'and the action');
		ok(($learned->{'weight'} // 0) < 1, 'at a lower weight than the help pages');
	}
	&subs::db_query('delete from guide_turn where uuid = ?', $uuid);

	# A confirmed app action records the exact do in action_args. Its learned
	# document names that action and reads no other key.
	my $act = 'test-semantic-learn-action-' . $$;
	&subs::db_insert('guide_turn', {
		uuid => $act,
		timestamp => '' . int(time() * 1000),
		question => 'zzqy sold a tablet for 275',
		action => 'app',
		action_args => '{"do":"record_spend","params":{"total":"zzparamsecret"}}',
		action_app => 'budget',
		verdict => '1',
	});
	$docs = &subs::semantic_learned_documents({ days => 1, limit => 50 });
	my ($action_doc) = grep { ref $_ eq 'HASH' && ($_->{'text'} // '') =~ /zzqy/ } @{ $docs || [] };
	ok($action_doc, 'a confirmed app action becomes a learned action document');
	if ($action_doc) {
		is($action_doc->{'kind'}, 'learned-action', 'marked as a learned action');
		is($action_doc->{'action'}, 'record_spend', 'carrying the exact do');
		is($action_doc->{'action_kind'}, 'write', 'and the registry read/write kind');
		is($action_doc->{'app'}, 'budget', 'and its app');
		like($action_doc->{'title'}, qr/Record Spend/, 'with a title that names the action');
		unlike($action_doc->{'text'}, qr/zzparamsecret/, 'never reading a parameter value');
	}
	&subs::db_query('delete from guide_turn where uuid = ?', $act);

	# A failed turn teaches nothing.
	my $bad = 'test-semantic-learn-bad-' . $$;
	&subs::db_insert('guide_turn', {
		uuid => $bad,
		timestamp => '' . int(time() * 1000),
		question => 'zzqx cancel everything',
		action => 'delete',
		action_app => 'appointments',
		outcome => 'failed',
	});
	$docs = &subs::semantic_learned_documents({ days => 1, limit => 50 });
	my ($failed) = grep { ref $_ eq 'HASH' && ($_->{'text'} // '') =~ /zzqx cancel/ } @{ $docs || [] };
	ok(!$failed, 'a failed turn is not a label');
	&subs::db_query('delete from guide_turn where uuid = ?', $bad);
}

# ---------------------------------------------------------------- the merge
{
	local *subs::semantic_learned_documents = sub {
		return [ { id => 'learned:one', app => 'budget', title => 'Budget Record Spend',
			kind => 'learned', action => 'budget_record_spend', text => 'sold a tablet' } ];
	};
	my $plain = &subs::semantic_index_documents({ documents => \@docs });
	is(scalar @{$plain}, 2, 'a bare build indexes the catalogue alone');
	my $merged = &subs::semantic_index_documents({ documents => \@docs, learned => 1 });
	is(scalar @{$merged}, 3, 'the learned layer is opt-in');
	is($merged->[2]{'kind'}, 'learned', 'and keeps its kind');
}

# ---------------------------------------------------------------- the learned scope
{
	my @with_learned = (
		@docs,
		{ id => 'learned:tablet', app => 'budget', title => 'Budget Record Spend',
			kind => 'learned', action => 'budget_record_spend',
			head => { sold => 1, tablet => 1, budget_record_spend => 1 },
			body => { sold => 1, tablet => 1, bought => 1, sale => 1, tax => 1 },
			text => 'sold a tablet for 275 and paid no tax',
			weight => 0.6 },
	);
	my $path = "$dir/learned_index.json";
	my $built = &subs::semantic_build({ documents => \@with_learned, dim => 256, path => $path });
	ok($built->{'ok'}, 'the merged index builds');
	my $loaded = &subs::semantic_load($path);
	my ($row) = grep { ($_->{'id'} // '') eq 'learned:tablet' } @{ $loaded->{'docs'} || [] };
	ok($row, 'the learned document is in the index');
	is($row->{'kind'}, 'learned', 'with its kind');
	is($row->{'action'}, 'budget_record_spend', 'and its action');

	my $q = &subs::semantic_query('i sold a tablet for 275 and paid no tax', { path => $path, limit => 3 });
	ok($q->{'ok'}, 'the query runs');
	is($q->{'matches'}[0]{'kind'}, 'learned', 'the learned turn ranks first for its own words');
	is($q->{'matches'}[0]{'action'}, 'budget_record_spend', 'and carries its action');

	my $scope = &subs::semantic_scope('i sold a tablet for 275 and paid no tax', { path => $path });
	ok($scope->{'ok'}, 'the learned scope is confident');
	is($scope->{'why'}, 'semantic-learned', 'and says it came from the learned layer');
	is($scope->{'app'}, 'budget', 'and names the app');
	is($scope->{'learned'}{'action'}, 'budget_record_spend', 'with the action the turn used');

	# The shared hint prefers the action the semantic index learned when the
	# ledger's lexical memory has nothing.
	local *subs::semantic_scope = sub { return $scope };
	my $hint = &subs::guide_turn_action_hint({ question => 'i sold a tablet for 275 and paid no tax' });
	like($hint, qr/budget_record_spend/, 'the shared hint names the learned action');
}

# ---------------------------------------------------------------- the action hint
# A scope that carries the exact action makes the shared hint name app/do, not
# only the verb the turn used.
{
	local *subs::_guide_turn_action_hint_lexical = sub { return '' };
	local *subs::semantic_scope = sub {
		return { ok => 1, app => 'budget', action => 'record_spend', why => 'semantic-action' };
	};
	my $hint = &subs::guide_turn_action_hint({ question => 'i sold a tablet for 275' });
	like($hint, qr{budget/record_spend}, 'the shared hint names the exact app action');
}

# ---------------------------------------------------------------- source hash
{
	my $learned = { id => 'learned:x', app => 'budget', kind => 'learned',
		action => 'budget_record_spend', text => 'sold a tablet' };
	local *subs::semantic_learned_documents = sub { return [ $learned ] };
	my $path = "$dir/hash_index.json";
	my $built = &subs::semantic_build({ documents => \@docs, learned => 1, dim => 128, path => $path });
	ok($built->{'ok'}, 'a learned build succeeds');
	ok(!&subs::semantic_index_stale({ path => $path, learned => 1, documents => \@docs }), 'and is current with the learned layer');
	ok(&subs::semantic_index_stale({ path => $path, documents => \@docs }), 'a check without it sees a different source');
}

# ---------------------------------------------------------------- batch + timeout
{
	my $captured;
	local *subs::_semantic_embed = sub {
		my ($texts, $model, $opts) = @_;
		$captured = $opts;
		my @emb = map { [ 1, 0, 0 ] } @{ $texts || [] };
		return { ok => 1, model => ($model // 'test-embed'), dim => 3, embeddings => \@emb };
	};
	my $path = "$dir/batch_index.json";
	my $built = &subs::semantic_build({
		backend => 'ollama', model => 'test-embed', documents => \@docs, path => $path,
		batch => 8, request_timeout => 300,
	});
	ok($built->{'ok'}, 'the model build runs with explicit tuning');
	is($captured->{'batch'}, 8, 'the batch size reaches the embedding request');
	is($captured->{'request_timeout'}, 300, 'and so does the build timeout');
}

# ---------------------------------------------------------------- the scheduled rebuild
{
	my %store;
	local *subs::ai_house_me = sub { return 'testbox' };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $key = ref $q eq 'HASH' ? ($q->{'setting'} // '') : '';
		return $store{$key};
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	my $captured;
	local *subs::semantic_load = sub { return { backend => 'ollama', model => 'nomic-embed-text' } };
	local *subs::semantic_build = sub {
		my ($o) = @_;
		$captured = $o;
		return { ok => 1, count => 12, dim => 768, backend => $o->{'backend'}, model => $o->{'model'} };
	};
	local *subs::semantic_learned_documents = sub { return [ ( { id => 'x' } ) x 4 ] };
	local *subs::semantic_index_stale = sub { return 0 };

	is(&subs::semantic_index_timeout(), 300, 'the scheduled build defaults to the cold-load timeout');
	$store{'semantic_index_batch'} = '8';
	$store{'semantic_index_timeout'} = '300';
	my $ok = &subs::semantic_index_run({ reason => 'button' });
	ok($ok, 'the scheduled rebuild reports success');
	is($captured->{'learned'}, 1, 'it folds the learned turns in');
	is($captured->{'batch'}, 8, 'with the machine batch');
	is($captured->{'request_timeout'}, 300, 'and the machine timeout');
	is($captured->{'backend'}, 'ollama', 'it keeps the model backend it already had');

	my $report = &subs::semantic_index_report();
	is($report->{'ok'}, 1, 'the report is banked');
	is($report->{'count'}, 12, 'with the topic count');
	is($report->{'learned'}, 4, 'and the learned count');
	is($report->{'machine'}, 'testbox', 'for this machine');

	# A build failure keeps the old `at` and is not retried at once.
	$store{'semantic_index_report'} = JSON::PP->new->encode({ at => 1000, ok => 1, attempt => 1000 });
	local *subs::semantic_build = sub { return { ok => 0, error => 'down' } };
	local *subs::rightNow = sub { return 2000 };
	$store{'semantic_index_cadence'} = 'daily';
	$store{'semantic_index_enabled'} = 'on';
	&subs::semantic_index_run({ reason => 'button' });
	my $failed = &subs::semantic_index_report();
	is($failed->{'ok'}, 0, 'a failed rebuild is recorded');
	is($failed->{'at'}, 1000, 'and keeps the previous successful time');
	ok(!&subs::semantic_index_due(), 'the failure cooldown stops an immediate retry');
}

# ---------------------------------------------------------------- incremental learned build
# The learned layer is rebuilt every day, but a stable catalogue and an
# unchanged learned question must not reach the model again. Only the learned
# turn whose text changed is embedded.
{
	my $path = "$dir/incremental_learned.json";
	unlink $path;
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	my $texts = 0;
	my @seen;
	local *subs::ai_embedding_texts = sub {
		my ($list, $model) = @_;
		my @in = @{ $list || [] };
		$texts += scalar @in;
		push @seen, @in;
		my @emb = map { [ 1, 0, 0 ] } @in;
		return { ok => 1, model => ($model // 'test-embed'), dim => 3, embeddings => \@emb };
	};
	my $learned = { id => 'learned:one', app => 'budget', title => 'Budget Record Spend',
		kind => 'learned', action => 'budget_record_spend', text => 'sold a tablet' };
	local *subs::semantic_learned_documents = sub { return [ $learned ] };

	my $first = &subs::semantic_build({ backend => 'ollama', model => 'test-embed',
		documents => \@docs, learned => 1, path => $path });
	ok($first->{'ok'}, 'the learned model index builds');
	is($texts, 3, 'embedding the catalogue and the learned document');

	# The catalogue is unchanged; only the learned text changes, so only it is
	# embedded again.
	$texts = 0;
	@seen = ();
	$learned = { %{$learned}, text => 'sold a tablet for cash' };
	my $second = &subs::semantic_build({ backend => 'ollama', model => 'test-embed',
		documents => \@docs, learned => 1, path => $path });
	ok($second->{'ok'}, 'the learned rebuild succeeds');
	is($texts, 1, 'reusing every unchanged catalogue vector');
	is($second->{'embedded'}, 1, 'and embedding just the changed learned document');
	like(join(' ', @seen), qr/cash/, 'the changed learned text is the one embedded');
}

# ---------------------------------------------------------------- the CLI
{
	my $cli = read_file("$FindBin::Bin/../scripts/semantic_index.pl");
	like($cli, qr/'learned!'/, 'the CLI can toggle the learned layer');
	like($cli, qr/'batch=i'/, 'and takes a batch size');
	like($cli, qr/'build-timeout=i'/, 'and a build timeout');
}

like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/Semantic.pm"),
	qr/if \(\@embed_idx\) \{\s*&subs::subprocessor_keepalive\(\);\s*my \$emb = \$embed_batches->\(.*?subs::subprocessor_keepalive\(\);/s,
	'the semantic build renews the resident lease around a model call');

done_testing();
