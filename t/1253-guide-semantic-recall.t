# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Semantic.pm templates/configure/system_setting_list.html.ep public/js/manager/configure/14_guide_audit.js perl/help/topics_configure.pl
# covers:    the opt-in semantic re-rank of the Guide's lesson recall. The
#           switch (guide_semantic_recall) is off by default, so the lexical
#           path is byte-identical and the embedder is never called. When on,
#           only the bounded lexical candidates are embedded and cosine
#           reorders them, and the block keeps its shape. A missing, failing or
#           wrong-width embedder falls back to exactly the lexical block. The
#           Semantic.pm helper is tested directly too, with an injected
#           embedder: no network and no model.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require './perl/help.pl';

subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_lessons
	semantic_rerank_rows setting_setter setting_grabber update_database
);

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-semantic-recall-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::setting_deleter({ app => '__president', setting => 'guide_semantic_recall' });

my $t = 1800000000000;
# Two successful turns in one topic. The lexical path is recency-ordered, so
# the soap answer is first; the stub embedder will put the folding one first.
subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'laundry',
	timestamp => $t + 100, question => 'where is the laundry soap',
	answer => 'The soap is in the closet.', verdict => 1 });
subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'laundry',
	timestamp => $t + 90, question => 'how do I fold laundry',
	answer => 'Fold the laundry on the table.', verdict => 1 });

my $opts = { topic => 'laundry', question => 'how do I wash clothes', limit => 5 };

# A stub embedder: one vector per text, no network. The query vector points at
# "fold", the folding candidate points the same way, the soap candidate does
# not, so cosine can only order folding first.
my $stub_calls = 0;
my $stub_embedder = sub {
	my ($texts, $model, $opts) = @_;
	$stub_calls++;
	my @out;
	foreach my $text (@{ $texts || [] }) {
		my $flat = lc($text // '');
		if ($flat =~ /fold/) {
			push @out, [ 1, 0, 0 ];
		}
		elsif ($flat =~ /soap/) {
			push @out, [ 0, 1, 0 ];
		}
		else {
			# The question ("how do I wash clothes") and anything else.
			push @out, [ 1, 0, 0 ];
		}
	}
	return { ok => 1, dim => 3, embeddings => \@out };
};

sub q_lines {
	my ($block) = @_;
	return () unless defined $block && length $block;
	return ($block =~ /^- Q: (.*?) A: /mg);
}

# --------------------------------------------------------------- default off
{
	my $calls_before = $stub_calls;
	my $off = subs::guide_turn_lessons({ %$opts, embedder => $stub_embedder });
	is($stub_calls, $calls_before,
		'the setting is off by default and the embedder is never called');
	my @q = q_lines($off);
	is($q[0], 'where is the laundry soap',
		'the lexical path keeps its recency order: soap first');
	is($q[1], 'how do I fold laundry', 'and folding second');

	# The same call again is byte-identical: no semantic code ran.
	my $again = subs::guide_turn_lessons({ %$opts, embedder => $stub_embedder });
	is($again, $off, 'the off path is byte-identical between calls');
	$main::LEXICAL = $off;
}

# --------------------------------------------------------------- setting on
subs::setting_setter({ app => '__president', setting => 'guide_semantic_recall', value => 'on' });
{
	my $calls_before = $stub_calls;
	my $ranked = subs::guide_turn_lessons({ %$opts, embedder => $stub_embedder });
	ok($stub_calls > $calls_before, 'the setting on asks the injected embedder');
	my @q = q_lines($ranked);
	is($q[0], 'how do I fold laundry',
		'the re-rank moves the folding answer ahead of the soap answer');
	is($q[1], 'where is the laundry soap', 'and the soap answer follows');
	isnt($ranked, $main::LEXICAL, 'the re-ranked block differs from the lexical block');
	like($ranked, qr/^Earlier answers that worked for this person/,
		'the block keeps its header and shape');
	like($ranked, qr/^- Q: how do I fold laundry A: Fold the laundry on the table\.$/m,
		'and each line keeps its bounded Q/A form');
}

# The production wiring: no injected embedder, the model helper is stubbed at
# the boundary where the network would be.
{
	my $calls = 0;
	local *subs::ai_embedding_texts = sub {
		my ($texts) = @_;
		$calls++;
		my @out;
		foreach my $text (@{ $texts || [] }) {
			my $flat = lc($text // '');
			push @out, ($flat =~ /fold/) ? [ 1, 0, 0 ]
				: ($flat =~ /soap/) ? [ 0, 1, 0 ] : [ 1, 0, 0 ];
		}
		return { ok => 1, dim => 3, embeddings => \@out };
	};
	my $ranked = subs::guide_turn_lessons($opts);
	ok($calls > 0, 'the default embedder is the model helper, not a hidden call');
	is((q_lines($ranked))[0], 'how do I fold laundry',
		'and the production path re-ranks the same way');
	ok($ranked ne $main::LEXICAL, 'with a block that differs from the lexical one');
}

# --------------------------------------------------------------- fail open
{
	my $failing = sub { return { ok => 0, error => 'the embedder is down' } };
	my $fallback = subs::guide_turn_lessons({ %$opts, embedder => $failing });
	is($fallback, $main::LEXICAL, 'a failed embedder falls back to exactly the lexical block');

	my $dying = sub { die "no embedder today\n" };
	my $died = subs::guide_turn_lessons({ %$opts, embedder => $dying });
	is($died, $main::LEXICAL, 'a dying embedder falls back to exactly the lexical block');

	my $short = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 3, embeddings => [ [ 1, 0, 0 ] ] };
	};
	my $short_block = subs::guide_turn_lessons({ %$opts, embedder => $short });
	is($short_block, $main::LEXICAL,
		'a short vector list falls back to exactly the lexical block');

	my $wide = sub {
		my ($texts) = @_;
		my @out = map { [ 1, 0, 0 ] } @{ $texts || [] };
		$out[1] = [ 1, 0, 0, 0 ];
		return { ok => 1, dim => 3, embeddings => \@out };
	};
	my $wide_block = subs::guide_turn_lessons({ %$opts, embedder => $wide });
	is($wide_block, $main::LEXICAL,
		'a wrong-width candidate vector falls back to exactly the lexical block');
}

subs::setting_deleter({ app => '__president', setting => 'guide_semantic_recall' });

# --------------------------------------------------------------- the helper
{
	my $rows = [
		{ id => 'soap', text => 'the soap is in the closet' },
		{ id => 'fold', text => 'fold the laundry on the table' },
	];
	my $ranked = subs::semantic_rerank_rows('how do I wash clothes', $rows,
		{ embedder => $stub_embedder });
	ok($ranked->{'ok'}, 'semantic_rerank_rows answers ok with an injected embedder');
	is_deeply([ map { $_->{'id'} } @{ $ranked->{'rows'} } ], [ 'fold', 'soap' ],
		'and orders the caller rows by cosine');
	is($ranked->{'rows'}[0], $rows->[1], 'the caller hashes come back unchanged');
	is(scalar @{ $ranked->{'scores'} }, 2, 'with one score per candidate');

	my $failed = subs::semantic_rerank_rows('q', $rows,
		{ embedder => sub { return { ok => 0, error => 'down' } } });
	ok(!$failed->{'ok'}, 'an embedder failure answers ok => 0');
	is($failed->{'error'}, 'down', 'and carries the embedder error');

	my $one = subs::semantic_rerank_rows('q', [ $rows->[0] ],
		{ embedder => $stub_embedder });
	ok(!$one->{'ok'}, 'fewer than two candidates is not a re-rank');

	my $no_query = subs::semantic_rerank_rows('', $rows,
		{ embedder => $stub_embedder });
	ok(!$no_query->{'ok'}, 'an empty question is not a re-rank');
}

# --------------------------------------------------------------- the wiring
{
	require JawnOS::Domain::Loader;
	ok(subs::provides('semantic_rerank_rows'),
		'the domain loader exposes semantic_rerank_rows');
	my $template = read_file(root() . '/templates/configure/system_setting_list.html.ep');
	like($template, qr/class="guide_semantic_recall"/,
		'the Sys panel carries the re-rank switch');
	like($template, qr/setting\s*=>\s*'guide_semantic_recall'/,
		'and it reads the guide_semantic_recall setting');
	my $js = read_file(root() . '/public/js/manager/configure/14_guide_audit.js');
	like($js, qr/setting:\s*'guide_semantic_recall'/,
		'the panel script writes the guide_semantic_recall setting');
	my $help = read_file(root() . '/perl/help/topics_configure.pl');
	like($help, qr/Re-rank earlier answers by meaning is off by default/,
		'and the Configure topic names the switch');
}

done_testing();
