#!/usr/bin/perl

# A small, dependency-free benchmark for the jawncode warm path. It measures the
# things a Guide turn leans on when a house has many approved abilities: the
# app-action lookup, the jawncode compiler, and the two prompt builders on both
# retrieval paths.
#
#   perl scripts/jawncode_bench.pl [--definitions N[,M,...]]
#
# `--definitions` takes a comma list, a repeated flag, or one size. The default
# is 1000,10000,100000. Each size feeds synthetic rows to both prompt builders:
#
#   fallback  no index (snapshot/search answer undef); agent_tool_active_definitions
#             returns N full rows, so the builders compact and score the whole
#             shelf locally.
#   index     a compact snapshot with N rows; search returns only the matching
#             row(s); agent_tool_active_definitions dies, so the fallback cannot
#             answer.
#
# The builders retrieve rather than list: app-scoped rows plus the top K for a
# sample question, so the line and char columns stay bounded even as N grows.
# The millisecond column is the real measure of the retrieval cost. `retrieved`
# is how many times the sample question put the matching definition in the
# output.
#
# The script loads the same files t/628 and the emitter load, then chdir's to the
# repo root first because those requires are cwd-relative. It touches no
# database: the active lists and the index are local mocks. Read-only, exit 0.
use strict;
use warnings;
no warnings 'once';
use utf8;

use Cwd qw(abs_path);
use FindBin ();
use Getopt::Long qw(GetOptions);
use Time::HiRes qw(time);

use lib "$FindBin::Bin/../lib";

my $ROOT = abs_path("$FindBin::Bin/..");
chdir $ROOT or die "cannot chdir to $ROOT: $!\n";

my @sizes;
GetOptions(
	'definitions|n=s' => sub {
		my (undef, $value) = @_;
		foreach my $part ( split /\s*,\s*/, defined $value ? $value : '' ) {
			usage(2) unless $part =~ /^\d+$/ && $part > 0;
			push @sizes, 0 + $part;
		}
	},
) or usage(2);
usage(2) if @ARGV;
@sizes = (1000, 10000, 100000) unless @sizes;
{
	my %seen;
	@sizes = sort { $a <=> $b } grep { !$seen{$_}++ } @sizes;
}

sub usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/jawncode_bench.pl [--definitions N[,M,...]]\n";
	exit $code;
}

require JawnOS::Domain::Loader;
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';

sub timed {
	my ($code) = @_;
	my $t0 = time();
	my $value = $code->();
	return (time() - $t0, $value);
}

sub row {
	my ($path, $name, $defs, $calls, $ms, $lines, $chars, $retrieved) = @_;
	printf "%-9s %-22s %9s %6s %10.3f %7s %8s %9s\n",
		$path, $name, $defs, $calls, $ms,
		defined $lines ? $lines : '-',
		defined $chars ? $chars : '-',
		defined $retrieved ? $retrieved : '-';
}

my $QUESTION = 'start the griddle sausages cooking';

# A compiled capability record is shared across the synthetic rows: the
# compaction reads it and never mutates it, so the benchmark measures the work the
# builders do rather than the memory of building the fixture.
my $SHARED_COMPILED = {
	kind => 'capability',
	capability => {
		name => 'bench_cap',
		desc => 'synthetic capability',
		words => [ 'synthetic words' ],
		surfaces => [ 'guide' ],
		slots => { folder => { type => 'string', required => 1 } },
		body => [ { prim => 'say', text => 'ok' } ],
	},
};

# The definition the sample question names, in the full approved shape.
sub match_full_def {
	return {
		name => 'grill_sausages',
		desc => 'cook the sausages on the griddle',
		words => 'griddle sausages cooking breakfast',
		compiled => {
			kind => 'capability',
			capability => {
				name => 'grill_sausages',
				desc => 'cook the sausages on the griddle',
				words => [ 'griddle sausages cooking breakfast' ],
				surfaces => [ 'guide' ],
				slots => { minutes => { type => 'number', required => 1 } },
				body => [ { prim => 'say', text => 'ok' } ],
			},
		},
	};
}

# The same definition in the compact shape the index returns.
sub match_compact_row {
	return {
		name => 'grill_sausages', uuid => '', kind => 'capability',
		surfaces => [ 'guide' ], app => '', group => '',
		words => 'griddle sausages cooking breakfast',
		desc => 'cook the sausages on the griddle',
		slots => { minutes => { type => 'number', required => 1 } },
		source_hash => '', spec_hash => '', updated => 0,
	};
}

sub fake_full_rows {
	my ($n) = @_;
	my @out;
	for my $i (1 .. $n) {
		push @out, {
			name => 'bench_cap_' . $i,
			desc => 'synthetic capability',
			words => 'synthetic words ' . $i,
			compiled => $SHARED_COMPILED,
		};
	}
	push @out, &match_full_def;
	return \@out;
}

sub fake_compact_rows {
	my ($n) = @_;
	my @out;
	for my $i (1 .. $n) {
		push @out, {
			name => 'bench_cap_' . $i, uuid => '', kind => 'capability',
			surfaces => [ 'guide' ], app => '', group => '',
			words => 'synthetic words ' . $i,
			desc => 'synthetic capability',
			slots => { folder => { type => 'string', required => 1 } },
			source_hash => '', spec_hash => '', updated => 0,
		};
	}
	push @out, &match_compact_row;
	return \@out;
}

sub count_lines { my $text = shift; my $n = () = $text =~ /\n/g; return $n }
sub count_hits  { my $text = shift; my $n = () = $text =~ /grill_sausages/g; return $n }

print "jawncode benchmark, definitions=" . join(',', @sizes) . "\n";
printf "%-9s %-22s %9s %6s %10s %7s %8s %9s\n",
	'path', 'benchmark', 'defs', 'calls', 'ms', 'lines', 'chars', 'retrieved';

# ---- app_action_find: one lookup per call -----------------------------------
my $max_definitions = $sizes[-1];
my ($sample) = grep { ref $_ eq 'HASH' && length($_->{'app'} // '') && length($_->{'do'} // '') }
	@gb::app_actions;
die "no app actions loaded\n" unless $sample;
my ($app, $do) = ($sample->{'app'}, $sample->{'do'});
help::_app_action_index();
my ($ms, $found) = timed(sub {
	my $hit;
	for (1 .. $max_definitions) {
		$hit = help::app_action_find($app, $do);
	}
	return $hit;
});
die "app_action_find('$app','$do') returned nothing\n" unless $found;
row('registry', 'app_action_find', $max_definitions, $max_definitions, $ms * 1000);

# ---- capability_lang_compile: a small, real source --------------------------
my $source = '(define-capability (bench_cap)'
	. ' (words "benchmark the compiler") (desc "a synthetic benchmark capability")'
	. ' (surfaces :guide :voice)'
	. ' (slots (folder string required))'
	. ' (does (say "first") (app "email" "count" (folder $folder)) (say "last")))';
my $compile_calls = 200;
my ($compile_ms, $compiled) = timed(sub {
	my $last;
	for (1 .. $compile_calls) {
		$last = subs::capability_lang_compile($source);
	}
	return $last;
});
die 'synthetic source did not compile: ' . join(', ', @{ $compiled->{'errors'} || [] }) . "\n"
	unless ref $compiled eq 'HASH' && $compiled->{'ok'};
row('registry', 'capability_lang_compile', '-', $compile_calls, $compile_ms * 1000);

# ---- the prompt builders on both retrieval paths ----------------------------
foreach my $definitions (@sizes) {
	# fallback: no usable index, so the approved rows are compacted and scored.
	{
		$help::DEFINITION_COMPACT_SOURCE = undef;
		$help::DEFINITION_COMPACT_KEY = undef;
		$help::DEFINITION_COMPACT_ROWS = undef;
		my $house = &fake_full_rows($definitions);
		local *subs::setting_grabber = sub { return '[]' };
		local *subs::agent_tool_active_definitions = sub { return $house };
		local *subs::agent_tool_active_bindings = sub { return [] };
		local *subs::agent_tool_active_gestures = sub { return [] };
		# Both index calls answer undef: _jawncode_index_call treats that as an
		# absent index and the builders use the approved rows.
		local *subs::jawncode_index_snapshot = sub { return undef };
		local *subs::jawncode_index_search = sub { return undef };

		my ($live_ms, $live_text) = timed(sub { return help::live_ability_lines('guide', '', $QUESTION) });
		row('fallback', 'live_ability_lines', $definitions, 1, $live_ms * 1000,
			count_lines($live_text), length $live_text, count_hits($live_text));
		my ($learned_ms, $learned_text) = timed(sub { return help::learned_tool_lines(1, 'guide', '', $QUESTION) });
		row('fallback', 'learned_tool_lines', $definitions, 1, $learned_ms * 1000,
			count_lines($learned_text), length $learned_text, count_hits($learned_text));
		$help::DEFINITION_COMPACT_SOURCE = undef;
		$help::DEFINITION_COMPACT_KEY = undef;
		$help::DEFINITION_COMPACT_ROWS = undef;
	}

	# index: a compact snapshot, a search that returns only the matching row,
	# and a fallback armed to die so it cannot mask an index miss.
	{
		my $rows = &fake_compact_rows($definitions);
		my $match = &match_compact_row;
		my $match_blob = lc(join(' ', $match->{'name'}, $match->{'words'}, $match->{'desc'}));
		local *subs::setting_grabber = sub { return '[]' };
		local *subs::agent_tool_active_definitions = sub { die 'the fallback was read on the index path' };
		local *subs::agent_tool_active_bindings = sub { return [] };
		local *subs::agent_tool_active_gestures = sub { return [] };
		local *subs::jawncode_index_snapshot = sub {
			return { version => 'bench', rows => $rows, by_name => {} };
		};
		local *subs::jawncode_index_search = sub {
			my ($terms, $opts) = @_;
			$opts = {} unless ref $opts eq 'HASH';
			my $want_app = $opts->{'app'} // '';
			return [] if length $want_app;   # no synthetic row is app-scoped
			foreach my $t ( @{ ref $terms eq 'ARRAY' ? $terms : [] } ) {
				return [ $match ] if index($match_blob, lc $t) >= 0;
			}
			return [];
		};

		my ($live_ms, $live_text) = timed(sub { return help::live_ability_lines('guide', '', $QUESTION) });
		row('index', 'live_ability_lines', $definitions, 1, $live_ms * 1000,
			count_lines($live_text), length $live_text, count_hits($live_text));
		my ($learned_ms, $learned_text) = timed(sub { return help::learned_tool_lines(1, 'guide', '', $QUESTION) });
		row('index', 'learned_tool_lines', $definitions, 1, $learned_ms * 1000,
			count_lines($learned_text), length $learned_text, count_hits($learned_text));
	}
}

exit 0;
