# tests-for: lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Domain/Loader.pm scripts/memory_index.pl lib/JawnOS/Manager/Part01.pm qa/memory-index/bench.pl
# covers:    the Guide's record-memory index: a note and an appointment note
#           become bounded chunks, a sealed note is refused, a lexical build
#           ranks a paraphrase without a model, a model build reuses an
#           unchanged vector and answers by cosine, the report counts chunks
#           and records, and help_search names the by-meaning results only when
#           the exact words found nothing.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JawnOSTest;

require JawnOS::Domain::Loader;
require JawnOS::Domain::Semantic;

my $dir = tempdir(CLEANUP => 1);
my $lexical_path = "$dir/lexical.db";
my $model_path = "$dir/model.db";

# The pure helpers do not need a database.
{
	ok(subs::memory_index_readable('We chose the green tile for the kitchen.'), 'plain note text is readable');
	ok(!subs::memory_index_readable('QUJDREVG' x 20), 'a long base64 run is a sealed note, not text');
	ok(!subs::memory_index_readable('Salted__abc:::---:::aes-256-cbc:::---:::deadbeef'), 'a sealed container is refused');
	ok(!subs::memory_index_readable("   \n\t"), 'whitespace is not a note');

	my $chunks = subs::memory_index_split_text(('The kitchen tile is green. ' x 80));
	ok(ref $chunks eq 'ARRAY' && @{$chunks} > 1, 'a long note becomes more than one chunk');
	ok(length($chunks->[0]) <= $subs::MEMORY_INDEX_MAX_CHARS + $subs::MEMORY_INDEX_OVERLAP + 2, 'a chunk stays near the cap');

	my $words = subs::memory_index_words('The kitchen decisions were about tiles and tile samples');
	like($words, qr/\bkitchen\b/, 'the words line keeps the subject');
	like($words, qr/\btile\b/, 'and stems the plural to the singular');
	unlike($words, qr/\bthe\b/, 'and drops the stopword');
}

my @docs = (
	{ source => 'note', uuid => 'n1', app => 'notes', ts => 1_700_000_000_000,
		text => 'We decided the kitchen backsplash will be the green tile from the sample board.' },
	{ source => 'note', uuid => 'n2', app => 'notes', ts => 1_700_000_100_000,
		text => 'The roof quote from Ham Hardware was 4200 dollars and includes new shingles.' },
	{ source => 'appointment', uuid => 'a1', app => 'calendar', ts => 1_700_000_200_000,
		text => 'Dentist appointment about the crown on the left side.' },
);

# The document seam has no live database. The module's visibility and time
# helpers are the only neighbours it reaches; pin them so the test is hermetic.
{
	no warnings 'redefine';
	local *subs::app_private_now = sub { return 0 };
	local *subs::app_hidden_now = sub { return 0 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::clock_zone_text = sub { return 'December 01, 2026' };
	local *subs::memory_index_record_text = sub { return { ok => 0, hidden => 1 } };

	my $built = subs::memory_index_build({
		documents => \@docs, path => $lexical_path, backend => 'lexical',
		model => 'all-minilm', source_watermark => 1,
	});
	ok($built->{'ok'}, 'the lexical index builds');
	is($built->{'count'}, 3, 'one chunk per short record');
	is($built->{'backend'}, 'lexical', 'and records its backend');

	my $q = subs::memory_index_query('what tile did we pick for the kitchen', {
		path => $lexical_path, backend => 'lexical', allow_index_text => 1,
	});
	ok($q->{'ok'}, 'the lexical query runs');
	is(scalar @{ $q->{'matches'} }, 1, 'only the record that shares a word is returned');
	is($q->{'matches'}[0]{'uuid'}, 'n1', 'and it is the kitchen note');
	like($q->{'matches'}[0]{'excerpt'}, qr/green tile/, 'with its own excerpt');

	my $report = subs::memory_index_report({ path => $lexical_path });
	ok($report->{'ok'}, 'the report reads the index');
	is($report->{'chunks'}, 3, 'counting the chunks');
	is($report->{'records'}, 3, 'and the records they point at');
}

# A model build, with a deterministic stand-in for the embedder. The build
# reuses an unchanged vector on a second pass; the query then ranks by cosine.
{
	no warnings 'redefine';
	local *subs::app_private_now = sub { return 0 };
	local *subs::app_hidden_now = sub { return 0 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::clock_zone_text = sub { return 'December 01, 2026' };
	local *subs::memory_index_record_text = sub { return { ok => 0, hidden => 1 } };
	my $calls = 0;
	local *subs::_semantic_embed = sub {
		my ($texts, $model, $opts) = @_;
		$calls += scalar @{$texts};
		my @out;
		foreach my $text ( @{$texts} ) {
			my @v = (0, 0, 0);
			$v[0] = 1 if $text =~ /kitchen|tile|backsplash/i;
			$v[1] = 1 if $text =~ /roof|shingle/i;
			$v[2] = 1 if $text =~ /dentist|crown/i;
			push @out, \@v;
		}
		return { ok => 1, dim => 3, embeddings => \@out };
	};

	my $first = subs::memory_index_build({
		documents => \@docs, path => $model_path, backend => 'ollama',
		model => 'fake-mini', source_watermark => 1,
	});
	ok($first->{'ok'}, 'the model index builds');
	is($first->{'embedded'}, 3, 'every chunk is embedded on the first pass');
	is($calls, 3, 'and the embedder saw each chunk once');

	$calls = 0;
	my $second = subs::memory_index_build({
		documents => \@docs, path => $model_path, backend => 'ollama',
		model => 'fake-mini', source_watermark => 1,
	});
	ok($second->{'ok'}, 'a second build succeeds');
	is($second->{'embedded'}, 0, 'and reuses every unchanged vector');
	is($second->{'dim'}, 3, 'and keeps the dimension from the reused vectors');
	is($calls, 0, 'so the embedder is not called again');
	my $reused_report = subs::memory_index_report({ path => $model_path });
	is($reused_report->{'dim'}, 3, 'the report keeps the model dimension too');

	my $q = subs::memory_index_query('which tile goes in the kitchen', {
		path => $model_path, allow_index_text => 1,
	});
	ok($q->{'ok'}, 'the model query runs');
	is($q->{'matches'}[0]{'uuid'}, 'n1', 'the cosine ranks the kitchen note first');
	ok(!$q->{'degraded'}, 'and the model path did not degrade');
	$calls = 0;
	my $again = subs::memory_index_query('which tile goes in the kitchen', {
		path => $model_path, allow_index_text => 1,
	});
	ok($again->{'ok'}, 'a repeated model query runs');
	is($calls, 0, 'reusing the cached query embedding');
}

# A dense chunk keeps its tail in the lexical half. The index cap sits above a
# bounded chunk; the query cap stays small. A long inventory or packing list is
# the shape: the one findable phrase is the very last thing written.
{
	no warnings 'redefine';
	local *subs::app_private_now = sub { return 0 };
	local *subs::app_hidden_now = sub { return 0 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::clock_zone_text = sub { return 'December 01, 2026' };
	local *subs::memory_index_record_text = sub { return { ok => 0, hidden => 1 } };

	my @filler = map { "item$_" } 1 .. 90;
	my $dense = 'Inventory: ' . join(', ', @filler) . ', and the saffron jar.';
	my @all = split /\s+/, subs::memory_index_words($dense);
	my ($at) = grep { $all[$_] eq 'saffron' } 0 .. $#all;
	ok(defined $at && $at >= 80, 'the lexical half keeps a phrase past the old 80-word ceiling');
	my @capped = split /\s+/, subs::memory_index_words(join(' ', @filler), $subs::MEMORY_INDEX_QUERY_WORDS);
	is(scalar(@capped), $subs::MEMORY_INDEX_QUERY_WORDS, 'a query is still held to its own cap');

	my $dense_path = "$dir/dense.db";
	my $dense_build = subs::memory_index_build({
		documents => [
			{ source => 'note', uuid => 'd1', app => 'notes', ts => 1_700_000_300_000,
				text => 'A short note about the kettle and the mug.' },
			{ source => 'note', uuid => 'd2', app => 'work', ts => 1_700_000_400_000,
				text => $dense },
		],
		path => $dense_path, backend => 'lexical', model => 'all-minilm',
		source_watermark => 1,
	});
	ok($dense_build->{'ok'}, 'a dense note builds into a lexical index');
	my $dense_q = subs::memory_index_query('saffron', {
		path => $dense_path, backend => 'lexical', allow_index_text => 1,
	});
	is($dense_q->{'matches'}[0]{'uuid'}, 'd2', 'and the phrase at the end still finds the record');
}

# help_search gains the by-meaning block only when the exact words miss.
{
	no warnings 'redefine';
	require "$FindBin::Bin/../lib/JawnOS/Manager/Part01.pm";
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::search_measure_matches = sub { return ([], 0) };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::app_private_now = sub { return 0 };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::memory_index_path = sub { return $dir . '/assist.db' };
	local *subs::memory_index_query = sub {
		return { ok => 1, matches => [ {
			source => 'note', uuid => 'n1', app => 'notes', ts => 1_700_000_000_000,
			title => 'Kitchen', excerpt => 'the green tile from the sample board',
			when => 'December 01, 2026', score => 0.8,
		} ] };
	};
	open(my $fh, '>', $dir . '/assist.db') or die $!;
	close $fh;

	my $r = Manager::help_search('backsplash colour', undef);
	is_deeply($r->{'memory'}, [ {
		index => 'memory', pointer => 'note:n1',
		source => 'note', uuid => 'n1', app => 'notes', ts => 1_700_000_000_000,
		title => 'Kitchen', excerpt => 'the green tile from the sample board',
		when => 'December 01, 2026', score => 0.8,
	} ], 'the by-meaning matches ride on the search result');
	like(Manager::help_search_summary($r), qr/by meaning: notes December 01, 2026 the green tile/,
		'and the prompt summary names them');
}

# A long model build inside the evaluation loop renews the resident lease per batch.
like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/MemoryIndex.pm"),
	qr/for \(my \$i = 0;.*?subprocessor_keepalive\(\).*?&_semantic_embed.*?subprocessor_keepalive\(\)/s,
	'the memory index keeps its resident lease alive per embedding batch');

# --- IDF, title words, incremental delta and partial resume -----------------
{
	no warnings 'redefine';
	local *subs::app_private_now = sub { return 0 };
	local *subs::app_hidden_now = sub { return 0 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::clock_zone_text = sub { return 'December 01, 2026' };
	local *subs::memory_index_record_text = sub { return { ok => 0, hidden => 1 } };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::appointment_private_now = sub { return 0 };

	# Title words are stored separately for the lexical title boost.
	my $tchunks = subs::memory_index_chunks({ documents => [
		{ source => 'note', uuid => 'tw', app => 'notes', ts => 1, title => 'Kitchen Tile',
			text => 'the sample board' },
	] });
	like($tchunks->[0]{'title_words'}, qr/\bkitchen\b/, 'the chunk stores title words');

	# IDF: a rare term outweighs a common one when only lexical scoring runs.
	my @idf_docs = (
		{ source => 'note', uuid => 'ia', app => 'notes', ts => 1_700_000_000_000, text => 'widget only' },
		{ source => 'note', uuid => 'ib', app => 'notes', ts => 1_700_000_000_001, text => 'widget only' },
		{ source => 'note', uuid => 'ic', app => 'notes', ts => 1_700_000_000_002, text => 'widget only' },
		{ source => 'note', uuid => 'iz', app => 'notes', ts => 1_700_000_000_003, text => 'zebra only' },
	);
	my $idf_path = "$dir/idf.db";
	my $idf_built = subs::memory_index_build({ documents => \@idf_docs, path => $idf_path,
		backend => 'lexical', model => 'all-minilm', source_watermark => 1 });
	ok($idf_built->{'ok'}, 'the IDF fixture builds');
	my $idf_q = subs::memory_index_query('widget zebra', {
		path => $idf_path, backend => 'lexical', allow_index_text => 1,
	});
	is($idf_q->{'matches'}[0]{'uuid'}, 'iz', 'the rare-term record outranks the common-term record');

	# Incremental update: the changed chunk updates, the removed chunk leaves
	# both the chunk table and the FTS mirror, and the counts follow.
	my $inc_path = "$dir/inc.db";
	my @inc_docs = (
		{ source => 'note', uuid => 'm1', app => 'notes', ts => 1_700_000_000_000, text => 'kitchen tile parcel' },
		{ source => 'note', uuid => 'm2', app => 'notes', ts => 1_700_000_000_001, text => 'roof shingle order' },
	);
	subs::memory_index_build({ documents => \@inc_docs, path => $inc_path, backend => 'lexical',
		model => 'all-minilm', source_watermark => 1 });
	my @inc_next = (
		{ source => 'note', uuid => 'm2', app => 'notes', ts => 1_700_000_000_001, text => 'roof shingle order cedar' },
		{ source => 'note', uuid => 'm3', app => 'notes', ts => 1_700_000_000_002, text => 'garden hose reel' },
	);
	my $inc_built = subs::memory_index_build({ documents => \@inc_next, path => $inc_path,
		backend => 'lexical', model => 'all-minilm', source_watermark => 2 });
	ok($inc_built->{'ok'}, 'the incremental lexical rebuild succeeds');
	my $inc_report = subs::memory_index_report({ path => $inc_path });
	is($inc_report->{'chunks'}, 2, 'the removed record is gone from the chunk count');
	is($inc_report->{'records'}, 2, 'and from the record count');
	my $gone = subs::memory_index_query('parcel', {
		path => $inc_path, backend => 'lexical', allow_index_text => 1,
	});
	is(scalar @{ $gone->{'matches'} || [] }, 0, 'the removed record no longer answers');
	my $new = subs::memory_index_query('cedar', {
		path => $inc_path, backend => 'lexical', allow_index_text => 1,
	});
	is($new->{'matches'}[0]{'uuid'}, 'm2', 'the changed record answers with its new text');
	if ($inc_built->{'fts'}) {
		require DBI;
		my $h = DBI->connect("dbi:SQLite:dbname=$inc_path", '', '', { RaiseError => 1, PrintError => 0 });
		my ($fts_n) = $h->selectrow_array('select count(*) from chunk_fts');
		$h->disconnect;
		is($fts_n, 2, 'the FTS mirror follows the delta');
	}

	# A killed model build keeps its completed batches in a sidecar and the
	# resumed build embeds only what is left.
	local $subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	my $p_path = "$dir/partial_memory.db";
	my @p_docs = (
		{ source => 'note', uuid => 'p1', app => 'notes', ts => 1_700_000_000_000, text => 'first record alpha' },
		{ source => 'note', uuid => 'p2', app => 'notes', ts => 1_700_000_000_001, text => 'second record beta' },
		{ source => 'note', uuid => 'p3', app => 'notes', ts => 1_700_000_000_002, text => 'third record gamma' },
	);
	my $calls = 0;
	my $fail_at = 2;
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		$calls++;
		return { ok => 0, error => 'down' } if $fail_at && $calls == $fail_at;
		my @emb = map {
			my @v = (0, 0, 0);
			$v[0] = 1 if /first/i; $v[1] = 1 if /second/i; $v[2] = 1 if /third/i;
			[ @v ];
		} @{$texts || []};
		return { ok => 1, dim => 3, embeddings => \@emb };
	};
	my $failed = subs::memory_index_build({ documents => \@p_docs, path => $p_path,
		backend => 'ollama', model => 'fake-mini', source_watermark => 1, batch => 1 });
	ok(!$failed->{'ok'}, 'a build that fails on its second batch reports failure');
	ok(-f "$p_path.partial.json", 'the completed first batch is kept in the sidecar');
	$fail_at = 0;
	$calls = 0;
	$subs::SEMANTIC_EMBED_FAIL_UNTIL = 0;
	my $resumed = subs::memory_index_build({ documents => \@p_docs, path => $p_path,
		backend => 'ollama', model => 'fake-mini', source_watermark => 1, batch => 1 });
	ok($resumed->{'ok'}, 'the resumed build succeeds');
	is($resumed->{'embedded'}, 2, 'embedding only the two chunks the failure left');
	is($calls, 2, 'with one call per remaining chunk');
	ok(!-f "$p_path.partial.json", 'and removes the sidecar on success');
}

done_testing();
