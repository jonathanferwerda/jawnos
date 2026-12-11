# tests-for: lib/JawnOS/Domain/CodeIndex.pm scripts/code_index.pl
# covers:    the Coding agent's code index: the symbol chunker, the text hash,
#            the pure cosine, the on/off setting, and the loader mapping. The
#            build and query paths need the embedding service and are exercised
#            by qa/code-index/bench.pl and the live A/B.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
require JawnOS::Domain::Loader;
require JawnOS::Domain::CodeIndex;

my @subs = qw(
	code_index_path code_index_model code_index_enabled code_index_text_hash
	code_index_chunk_file code_index_chunks code_index_build code_index_query
	code_index_context code_index_report _code_index_git_head _code_index_db _code_index_cosine
);
is_deeply(
	[ grep { !subs::provides($_) } @subs ],
	[],
	'every code_index_* sub is registered in the domain loader'
);

# --- the chunker ------------------------------------------------------------
my $pm = "package Thing;\n\n# Queue a run.\nsub enqueue {\n\treturn 1;\n}\n\nsub other {\n\treturn 2;\n}\n";
my $chunks = subs::code_index_chunk_file('lib/Thing.pm', $pm);
is(scalar @{$chunks}, 2, 'one chunk per sub');
is($chunks->[0]{'id'}, 'lib/Thing.pm#enqueue', 'the id names the path and symbol');
is($chunks->[0]{'kind'}, 'sub', 'the kind is sub');
like($chunks->[0]{'text'}, qr/Queue a run/, 'the doc comment is in the chunk');
like($chunks->[0]{'text'}, qr/return 1/, 'and the body');
is($chunks->[1]{'id'}, 'lib/Thing.pm#other', 'the second sub is its own chunk');

my $dup = "sub same {\n\t1;\n}\nsub same {\n\t2;\n}\n";
my $dc = subs::code_index_chunk_file('lib/Dup.pm', $dup);
is(scalar @{$dc}, 2, 'two same-named subs are two chunks');
isnt($dc->[0]{'id'}, $dc->[1]{'id'}, 'and their ids differ');

my $js = "/* Pin the spot. */\nfunction pinSpot(el) {\n\treturn el;\n}\n";
my $jc = subs::code_index_chunk_file('public/js/x.js', $js);
is($jc->[0]{'id'}, 'public/js/x.js#pinSpot', 'a JS function is a chunk');
is($jc->[0]{'kind'}, 'function', 'with its kind');

# --- the hash and the pure cosine -------------------------------------------
is(subs::code_index_text_hash('abc'), subs::code_index_text_hash('abc'), 'the text hash is stable');
isnt(subs::code_index_text_hash('abc'), subs::code_index_text_hash('abd'), 'and changes with the text');
is(subs::_code_index_cosine([1, 0], [1, 0]), 1, 'cosine of identical vectors is 1');
is(subs::_code_index_cosine([1, 0], [0, 1]), 0, 'orthogonal vectors score 0');

# --- the on/off setting -----------------------------------------------------
{
	local *subs::setting_grabber = sub { return $_[0]{'setting'} eq 'coding_semantic' ? 'on' : undef };
	ok(subs::code_index_enabled(), 'on enables the tool');
	local *subs::setting_grabber = sub { return $_[0]{'setting'} eq 'coding_semantic' ? 'off' : undef };
	ok(!subs::code_index_enabled(), 'off disables it');
	local *subs::setting_grabber = sub { return undef };
	ok(!subs::code_index_enabled(), 'an unset value is off');
}

like(read_file("$root/scripts/code_index.pl"), qr/'build'/, 'the CLI can build the index');

# --- the automatic retrieval block -----------------------------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	write_file("$tmp/lib/Thing.pm", "line one\nline two\nline three\n");
	local *subs::code_index_enabled = sub { 1 };
	local *subs::code_index_query = sub {
		return { ok => 1, model => 'granite', matches => [
			{ path => 'lib/Thing.pm', start => 2, end => 3, name => 'thing', kind => 'sub', score => 0.9 },
		] };
	};
	my $ctx = subs::code_index_context('where is thing', { repo => $tmp, limit => 1 });
	like($ctx, qr/lib\/Thing\.pm:2-3/, 'the block names the hunk');
	like($ctx, qr/line two/, 'and includes the code');
	local *subs::code_index_enabled = sub { 0 };
	is(subs::code_index_context('where is thing', { repo => $tmp }), '', 'off means no block');
}

done_testing();
