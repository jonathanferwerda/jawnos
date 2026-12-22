# tests-for: lib/JawnOS/Domain/PrivacyFilter.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Domain/EvaluationIndex.pm lib/JawnOS/Domain/Semantic.pm scripts/where.pl docs/privacy-filter.md docs/agent-write-mcp.md
# covers:    The read-side privacy boundary: the local semantic indexes
#            (code, memory, evaluation, help) keep raw text and queries, while
#            scripts/where.pl's buffered output stays fixed-label filtered

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JawnOSTest;

my $root = root();
local $ENV{'HOME'} = sandbox();

subs::preload($_) for qw(
	privacy_filter_index_state privacy_filter_apply
	code_index_chunk_file
	memory_index_chunks
	evaluation_index_build evaluation_index_query_text
	semantic_query _semantic_normalize
);

# ---------------------------------------------------------------- fixed state
{
	my $state = subs::privacy_filter_index_state();
	my $out = subs::privacy_filter_apply($state,
		'mail jane@example.com about vagina and fuck');
	like($out, qr/\[redacted email\]/, 'the index state uses a fixed email label');
	like($out, qr/\[redacted body part\]/, 'and a fixed anatomy label');
	like($out, qr/\[expletive\]/, 'and a fixed expletive label');
	unlike($out, qr/jane\@example\.com|vagina|fuck/, 'no raw values survive');
	unlike($out, qr/\[\[[A-Z]+_\d+\]\]/, 'the index state allocates no numbered tokens');
}

# ---------------------------------------------------------------- code index
# The code index is machine-local and its chunk ids/hashes must stay raw source:
# outbound filtering belongs to the embedding wire, not the chunker.
{
	my $src = "package Leak;\nsub leak {\n\tmy \$mail = 'jane\@example.com';\n"
		. "\tmy \$word = 'vagina'; # fuck\n\treturn \$word;\n}\n1;\n";
	my $chunks = subs::code_index_chunk_file('lib/Leak.pm', $src);
	ok(ref $chunks eq 'ARRAY' && @$chunks, 'the code chunker returned a chunk');
	my $all = join("\n", map { ($_->{'text'} // '') . "\n" . ($_->{'words'} // '') } @$chunks);
	my ($mail_raw) = $src =~ /my \$mail = '([^']+)'/;
	my ($anatomy_raw) = $src =~ /my \$word = '([^']+)'/;
	my ($censor_raw) = $src =~ /# ([^\n]+)/;
	like($all, qr/\Q$mail_raw\E/, 'the code chunk text keeps the raw email');
	like($all, qr/\Q$anatomy_raw\E/, 'the code chunk text keeps the raw anatomy term');
	like($all, qr/\Q$censor_raw\E/, 'the code chunk text keeps the raw censor term');
	unlike($all, qr/\[redacted email\]|\[redacted body part\]|\[expletive\]/,
		'the code chunk carries no privacy-filter placeholders');
}

# ---------------------------------------------------------------- memory index
# The memory index is machine-local: its chunk text, excerpt and words stay raw.
{
	my $raw = 'mail jane@example.com about vagina and fuck';
	my $chunks = subs::memory_index_chunks({
		limit => 10,
		documents => [ {
			source => 'note', uuid => 'u1', app => '', ts => 1_700_000_000_000,
			title => 'Leak', text => $raw,
		} ],
	});
	ok(ref $chunks eq 'ARRAY' && @$chunks, 'the memory chunker returned a chunk');
	my $all = join("\n", map {
		($_->{'text'} // '') . "\n" . ($_->{'excerpt'} // '') . "\n" . ($_->{'words'} // '')
	} @$chunks);
	like($all, qr/\Q$raw\E/, 'the memory chunk keeps the raw text');
	unlike($all, qr/\[redacted email\]|\[redacted body part\]|\[expletive\]/,
		'the memory chunk carries no privacy-filter labels');
}

# ---------------------------------------------------------------- evaluation index
# The evaluation index is machine-local: embedded text, query text and returned
# fields stay raw.
{
	my $tmp = tempdir(CLEANUP => 1);
	my @embedded;
	my $headline = 'Report about vagina';
	my $body = 'mail jane@example.com and fuck';
	no warnings 'redefine';
	local *subs::evaluation_history_reports = sub {
		return [ {
			uuid => 'rep-1', app => 'budget', timestamp => 123,
			headline => $headline, text => $body,
		} ];
	};
	local *subs::_semantic_embed = sub {
		my ($texts, $model, $opts) = @_;
		push @embedded, @$texts;
		return { ok => 1, dim => 3, embeddings => [ map { [ 1, 0, 0 ] } @$texts ] };
	};
	local *subs::subprocessor_keepalive = sub { return 1 };
	local *subs::rightNow = sub { return 1_700_000_000_000 };
	my $r = subs::evaluation_index_build({ path => "$tmp/eval.db", model => 'test-model' });
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'the evaluation index build succeeds');
	is(scalar(@embedded), 1, 'one report text reached the embedder');
	like($embedded[0] // '', qr/\Q$headline\E/, 'the embedded report text keeps the raw headline');
	like($embedded[0] // '', qr/\Q$body\E/, 'and the raw body');
	unlike($embedded[0] // '', qr/\[redacted email\]|\[redacted body part\]|\[expletive\]/,
		'and carries no privacy-filter labels');
	my $q = 'vagina jane@example.com';
	my $qtext = subs::evaluation_index_query_text('budget', { text => $q }, undef);
	like($qtext, qr/\Q$q\E/, 'the evaluation query text stays raw');
	unlike($qtext, qr/\[redacted body part\]|\[redacted email\]/, 'with no privacy-filter labels');
}

# ---------------------------------------------------------------- help semantic index query
{
	my @embedded;
	my $title = 'vagina jane@example.com';
	no warnings 'redefine';
	local *subs::_semantic_embed = sub {
		my ($texts, $model, $opts) = @_;
		push @embedded, @$texts;
		return { ok => 1, dim => 3, embeddings => [ map { [ 1, 0, 0 ] } @$texts ] };
	};
	my $index = {
		version => $subs::SEMANTIC_VERSION,
		dim => 3,
		backend => 'ollama',
		model => 'test-model',
		docs => [ {
			id => 'health', app => 'health', title => $title,
			head => [1,0,0], body => [1,0,0], vector => [1,0,0],
		} ],
	};
	my $r = subs::semantic_query($title, { index => $index, limit => 1 });
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'the semantic query succeeds');
	like($embedded[0] // '', qr/\Q$title\E/, 'the query embedding text keeps the raw values');
	unlike($embedded[0] // '', qr/\[redacted body part\]|\[redacted email\]/, 'with no privacy-filter labels');
	my $m = ($r->{'matches'} || [])->[0] || {};
	is($m->{'title'}, $title, 'the returned title stays raw');
}

# ---------------------------------------------------------------- where.pl
{
	my $tmp = tempdir(CLEANUP => 1);
	my $file = "$tmp/where-leak.pm";
	open(my $fh, '>', $file) or die $!;
	print {$fh} "package T;\nsub vagina_thing {\n\tmy \$x = 'jane\@example.com';\n}\n1;\n";
	close $fh;
	local $ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;
	my $err = gensym();
	my $pid = open3(my $in, my $out, $err, $^X, "$root/scripts/where.pl", '--outline', $file);
	close $in;
	local $/;
	my $output = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	unlike($output, qr/vagina/, 'where.pl outline output hides the anatomy term');
	like($output, qr/\[redacted body part\]_thing/, 'and shows the fixed placeholder in the symbol name');
}

# where.pl fails closed when its privacy module cannot load
{
	my $tmp = tempdir(CLEANUP => 1);
	my $file = "$tmp/where-fail.pm";
	open(my $fh, '>', $file) or die $!;
	print {$fh} "package T;\nsub leak {\n\tmy \$x = 'jane\@example.com';\n}\n1;\n";
	close $fh;
	local $ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;
	local $ENV{'JAWNOS_PRIVACY_MODULE'} = '/nonexistent/PrivacyFilter.pm';
	my $err = gensym();
	my $pid = open3(my $in, my $out, $err, $^X, "$root/scripts/where.pl", '--outline', $file);
	close $in;
	local $/;
	my $output = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	like($output, qr/output withheld/, 'where.pl withholds output when the privacy filter is unavailable');
	unlike($output, qr/jane\@example\.com/, 'and leaks no raw value');
}

done_testing();
