# tests-for: lib/JawnOS/Domain/PrivacyFilter.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Domain/EvaluationIndex.pm lib/JawnOS/Domain/Semantic.pm scripts/where.pl docs/privacy-filter.md docs/agent-write-mcp.md
# covers:    The read-side privacy boundary: fixed-label filtering in the
#            memory, evaluation and help semantic indexes, their query text,
#            scripts/where.pl's buffered output, and the code index staying raw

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
	_semantic_privacy_state _semantic_privacy_text
	_memory_index_privacy_text _evaluation_index_privacy_text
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
{
	my $chunks = subs::memory_index_chunks({
		limit => 10,
		documents => [ {
			source => 'note', uuid => 'u1', app => '', ts => 1_700_000_000_000,
			title => 'Leak', text => 'mail jane@example.com about vagina and fuck',
		} ],
	});
	ok(ref $chunks eq 'ARRAY' && @$chunks, 'the memory chunker returned a chunk');
	my $all = join("\n", map {
		($_->{'text'} // '') . "\n" . ($_->{'excerpt'} // '') . "\n" . ($_->{'words'} // '')
	} @$chunks);
	unlike($all, qr/jane\@example\.com|vagina|fuck/,
		'the memory chunk text, excerpt and words hide the raw values');
	like($all, qr/\[redacted email\]/, 'the memory chunk carries the email label');
	like($all, qr/\[redacted body part\]/, 'the memory chunk carries the anatomy label');
	like($all, qr/\[expletive\]/, 'the memory chunk carries the expletive label');
}

# ---------------------------------------------------------------- evaluation index
{
	my $tmp = tempdir(CLEANUP => 1);
	my @embedded;
	no warnings 'redefine';
	local *subs::evaluation_history_reports = sub {
		return [ {
			uuid => 'rep-1', app => 'budget', timestamp => 123,
			headline => 'Report about vagina', text => 'mail jane@example.com and fuck',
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
	unlike($embedded[0] // '', qr/vagina|jane\@example\.com|fuck/,
		'the embedded evaluation text hides the raw values');
	like($embedded[0] // '', qr/\[redacted body part\]/, 'and carries the anatomy label');
	my $qtext = subs::evaluation_index_query_text('budget', { text => 'vagina jane@example.com' }, undef);
	unlike($qtext, qr/vagina|jane\@example\.com/, 'the evaluation query text is filtered too');
	like($qtext, qr/\[redacted body part\]/, 'and carries the anatomy label');
}

# ---------------------------------------------------------------- help semantic index query
{
	my @embedded;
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
			id => 'health', app => 'health', title => '[redacted body part]',
			head => [1,0,0], body => [1,0,0], vector => [1,0,0],
		} ],
	};
	my $r = subs::semantic_query('vagina jane@example.com', { index => $index, limit => 1 });
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'the semantic query succeeds');
	unlike($embedded[0] // '', qr/vagina|jane\@example\.com/, 'the query embedding text hides the raw values');
	like($embedded[0] // '', qr/\[redacted body part\]/, 'and carries the anatomy label');
}

# ---------------------------------------------------------------- fail closed
{
	# A filter that dies must never hand the raw text back to a reader that
	# stores or shows it; every index helper falls back to a fixed label.
	no strict 'refs';
	my $state = subs::privacy_filter_index_state();
	my $raw = 'mail jane@example.com';
	no warnings 'redefine';
	local *subs::privacy_filter_apply = sub { die "boom\n" };
	for my $helper (qw(
		_semantic_privacy_text
		_memory_index_privacy_text _evaluation_index_privacy_text
	)) {
		my $got = eval { &{"subs::$helper"}($state, $raw) };
		is($got, '[redacted]', "$helper fails closed when the filter dies");
		my $nostate = eval { &{"subs::$helper"}(undef, $raw) };
		is($nostate, '[redacted]', "$helper fails closed without a state");
	}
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
