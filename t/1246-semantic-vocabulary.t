# tests-for: lib/JawnOS/Domain/Semantic.pm lib/JawnOS/Domain/HealthVocabulary.pm lib/JawnOS/Domain/VoiceFunnel.pm perl/help.pl
# covers:    The health vocabulary is in the semantic index. A paraphrase with
#            no lexical overlap ("my noggin is pounding", "I feel discouraged")
#            ranks the vocabulary document, the scope is Health's feel action,
#            and the canonical term rides to the prompt. The source hash
#            follows the vocabulary, so a rebuild picks up a new feeling.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use Test::More;
use File::Temp qw(tempdir);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

my $root = root();
local $ENV{HOME} = sandbox();
subs::preload($_) for qw(
	db_query db_insert setting_grabber setting_setter rightNow device_setter
	update_database health_zone_names health_kind_names
);
require "$root/lib/JawnOS/Domain/HealthVocabulary.pm";

my $dir = tempdir(CLEANUP => 1);
my $index_path = "$dir/semantic_index.json";
local $ENV{'JAWNOS_SEMANTIC_INDEX'} = $index_path;

my $vocab_docs = subs::semantic_health_vocabulary_documents();
ok(ref $vocab_docs eq 'ARRAY' && @{$vocab_docs}, 'the vocabulary makes semantic documents');
my ($discouraged_doc) = grep { ($_->{'vocabulary'}{'term'} // '') eq 'discouraged' } @{$vocab_docs};
ok($discouraged_doc, 'a canonical feeling has a document');
is($discouraged_doc->{'app'}, 'health', 'under Health');
is($discouraged_doc->{'action'}, 'feel', 'for the feel action');
is($discouraged_doc->{'vocabulary'}{'weather'}, 'low', 'carrying its weather');

# A tiny index is enough: the vocabulary documents plus a Health topic.
my @docs = (
	@{ $vocab_docs },
	{ id => 'health', app => 'health', title => 'Health',
		text => 'health body feeling mood pain sore tired sleep weight' },
);
my $built = subs::semantic_build({ documents => \@docs, dim => 512, path => $index_path });
ok($built->{'ok'}, 'the vocabulary index builds');

my $scope = subs::semantic_scope('my noggin is pounding', { path => $index_path });
ok($scope->{'ok'}, 'a paraphrase with no lexical overlap scopes');
is($scope->{'app'}, 'health', 'to Health');
is($scope->{'action'}, 'feel', 'and the feel action');
is($scope->{'why'}, 'semantic-vocabulary', 'by the vocabulary path');
# The semantic row names one term, while the lexical prompt reads every term
# the words carry. "Noggin" is the head even when the nearest vector is another
# health word, so the prompt is the authority for the zone.
like(subs::health_vocabulary_prompt('my noggin is pounding'), qr/"head"/,
	'the prompt carries the body zone');

my $disc = subs::semantic_scope('I feel discouraged', { path => $index_path });
ok($disc->{'ok'}, 'a discouraged feeling scopes');
is($disc->{'app'}, 'health', 'to Health');
is($disc->{'action'}, 'feel', 'and the feel action');
my $dprompt = subs::health_vocabulary_prompt('I feel discouraged');
like($dprompt, qr/discouraged/, 'the prompt names the discouraged feeling');
like($dprompt, qr/low_mood/, 'and the low_mood kind');

my $knuckles = subs::semantic_scope('my knuckles are sore', { path => $index_path });
ok($knuckles->{'ok'}, 'a knuckle phrase scopes');
my $kprompt = subs::health_vocabulary_prompt('my knuckles are sore');
like($kprompt, qr/(?:hand|finger)_(?:left|right)/, 'the prompt names a hand or finger zone');

# --------------------------------------------------------- the source hash
my $with = subs::semantic_source_hash(\@docs);
my $without = subs::semantic_source_hash([
	grep { ($_->{'kind'} // '') ne 'vocabulary' } @docs
]);
isnt($with, $without, 'the source hash follows the vocabulary documents');

# --------------------------------------------------------- the prompt line
my $prompt = subs::health_vocabulary_prompt('I feel discouraged and my lower back hurts');
like($prompt, qr/discouraged/, 'the prompt names the feeling');
like($prompt, qr/lower_back/, 'and the body zone');
my $voice = module_source('lib/JawnOS/Domain/VoiceFunnel.pm');
like($voice, qr/health_vocabulary_prompt/, 'the voice prompt reads the vocabulary');
my $guide = help_source();
like($guide, qr/health_vocabulary_prompt/, 'the typed Guide prompt reads it too');

sub read_file_slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "$path: $!";
	local $/;
	return <$fh>;
}

done_testing();
