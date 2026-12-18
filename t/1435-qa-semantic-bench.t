# tests-for: qa/memory-index/bench.pl qa/memory-index/fixture.json qa/memory-index/README.md qa/help-semantic/bench.pl qa/help-semantic/fixture.json qa/help-semantic/README.md
# covers:    the two side-by-side semantic benchmarks: both fixtures are valid
#           JSON with unique document ids and every expected id in the corpus,
#           and both harnesses answer --self-test without Ollama.

use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;
use JSON::PP ();
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

sub fixture {
	my ($path) = @_;
	my $raw = read_file($path);
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	ok(ref $data eq 'HASH', "$path is a JSON object");
	return $data;
}

sub self_test {
	my ($script) = @_;
	my $out = qx{$^X -I$root/lib $root/$script --self-test 2>&1};
	my $rc = $? >> 8;
	is($rc, 0, "$script --self-test exits 0");
	like($out, qr/self-test ok/, "$script reports self-test ok");
	diag($out) unless $rc == 0;
	return;
}

my $memory = fixture("$root/qa/memory-index/fixture.json");
if (ref $memory eq 'HASH') {
	my @docs = @{ ref $memory->{'documents'} eq 'ARRAY' ? $memory->{'documents'} : [] };
	my @queries = @{ ref $memory->{'queries'} eq 'ARRAY' ? $memory->{'queries'} : [] };
	ok(scalar(@docs) >= 15, 'the memory fixture has at least 15 records');
	ok(scalar(@queries) >= 20, 'and at least 20 queries');
	my %id = map { ($_->{'uuid'} // '') => 1 } grep { ref $_ eq 'HASH' } @docs;
	is(scalar(keys %id), scalar(@docs), 'the memory document ids are unique');
	my @missing = grep { ref $_ eq 'HASH' && !$id{ $_->{'expect'} // '' } } @queries;
	is(scalar(@missing), 0, 'every memory query expects a document in the corpus');
}

my $help = fixture("$root/qa/help-semantic/fixture.json");
if (ref $help eq 'HASH') {
	my @docs = @{ ref $help->{'documents'} eq 'ARRAY' ? $help->{'documents'} : [] };
	my @queries = @{ ref $help->{'queries'} eq 'ARRAY' ? $help->{'queries'} : [] };
	ok(scalar(@docs) >= 20, 'the help fixture has at least 20 topics');
	ok(scalar(@queries) >= 30, 'and at least 30 queries');
	my %id = map { ($_->{'id'} // '') => 1 } grep { ref $_ eq 'HASH' } @docs;
	is(scalar(keys %id), scalar(@docs), 'the help topic ids are unique');
	my @missing = grep { ref $_ eq 'HASH' && !$id{ $_->{'expect'} // $_->{'target'} // '' } } @queries;
	is(scalar(@missing), 0, 'every help query expects a topic in the corpus');
}

self_test('qa/memory-index/bench.pl');
self_test('qa/help-semantic/bench.pl');

done_testing();
