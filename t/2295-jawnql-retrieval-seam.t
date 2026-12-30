#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/SemanticIndex.pm lib/JawnOS/Domain/Semantic.pm lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/Loader.pm
# covers:    the jawnql slice 11 retrieval seam: one pointer/excerpt item shape
#            per index (memory, code, semantic) plus the live-readback wrapper
#            entry points.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;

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

done_testing();
