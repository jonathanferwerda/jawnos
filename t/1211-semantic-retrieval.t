# tests-for: lib/JawnOS/Domain/Semantic.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai2.pm scripts/semantic_index.pl
# covers:    the local vector index over the help catalogue: a paraphrase with
#           no exact lexical match is ranked to the Accounting topic, the
#           pure-Perl and PDL backends agree, the source hash follows the
#           documents, and voice_funnel_scope uses the semantic scope when the
#           lexical matcher is empty. The model text leads with the head and its
#           declared aliases, and the 0.005 margin accepts a 0.007 lead while a
#           0.004 lead stays ambiguous.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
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
	like(substr($appt->{'text'} // '', 0, 180), qr/Appointments.*calendar/i,
		'the head and its aliases lead the embedded text');
	like($appt->{'text'} // '', qr/Appointments.*Appointments/s,
		'and the head is repeated before the body');
	my $real_path = "$dir/real_index.json";
	my $real = subs::semantic_build({ dim => 128, path => $real_path });
	ok($real->{'ok'}, 'the real catalogue builds');
	ok(!subs::semantic_index_stale({ path => $real_path }), 'and is not stale');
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

done_testing();
