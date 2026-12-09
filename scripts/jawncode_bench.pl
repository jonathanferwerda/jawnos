#!/usr/bin/perl

# A small, dependency-free benchmark for the jawncode warm path. It measures the
# three things a Guide turn leans on when a house has many approved abilities:
# the app-action lookup, the jawncode compiler, and the two prompt builders.
#
#   perl scripts/jawncode_bench.pl [--definitions N]
#
# Default N is 10000. N is the number of app_action_find calls and the number of
# synthetic definitions fed to the prompt builders. The builders retrieve rather
# than list: app-scoped rows plus the top K for a sample question, so the line and
# char columns stay bounded even as N grows. The millisecond column is the real
# measure of the retrieval cost. `retrieved` is how many of the synthetic
# definitions the sample question actually put in the prompt.
#
# The script loads the same files t/628 and the emitter load, then chdir's to the
# repo root first because those requires are cwd-relative. It touches no
# database: the active lists are local mocks and the Stage 1 index is masked, so
# both columns measure the same fallback path. Read-only, exit 0.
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

my $definitions = 10000;
GetOptions('definitions|n=i' => \$definitions) or usage(2);
usage(2) if @ARGV;
$definitions = 1 if $definitions < 1;

sub usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/jawncode_bench.pl [--definitions N]\n";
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
	my ($name, $calls, $ms, $lines, $chars, $retrieved) = @_;
	printf "%-26s %8s %10.3f %7s %8s %9s\n",
		$name, $calls, $ms,
		defined $lines ? $lines : '-',
		defined $chars ? $chars : '-',
		defined $retrieved ? $retrieved : '-';
}

print "jawncode benchmark, definitions=$definitions\n";
printf "%-26s %8s %10s %7s %8s %9s\n", 'benchmark', 'calls', 'ms', 'lines', 'chars', 'retrieved';

# ---- app_action_find: one lookup per call -----------------------------------
my ($sample) = grep { ref $_ eq 'HASH' && length($_->{'app'} // '') && length($_->{'do'} // '') }
	@gb::app_actions;
die "no app actions loaded\n" unless $sample;
my ($app, $do) = ($sample->{'app'}, $sample->{'do'});
help::_app_action_index();
my ($ms, $found) = timed(sub {
	my $hit;
	for (1 .. $definitions) {
		$hit = help::app_action_find($app, $do);
	}
	return $hit;
});
die "app_action_find('$app','$do') returned nothing\n" unless $found;
row('app_action_find', $definitions, $ms * 1000);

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
row('capability_lang_compile', $compile_calls, $compile_ms * 1000);

# ---- the prompt builders with N fake active definitions ---------------------
my @fake;
for my $i (1 .. $definitions) {
	my $name = 'bench_cap_' . $i;
	my $desc = 'synthetic capability ' . $i;
	push @fake, {
		name => $name,
		desc => $desc,
		words => 'synthetic words ' . $i,
		compiled => {
			kind => 'capability',
			capability => {
				name => $name,
				desc => $desc,
				words => [ 'synthetic words ' . $i ],
				surfaces => [ 'guide' ],
				slots => { folder => { type => 'string', required => 1 } },
				body => [ { prim => 'say', text => 'ok' } ],
			},
		},
	};
}
# One definition the sample question names, so the retrieval path has a real hit
# to find rather than only misses.
my $question = 'start the griddle sausages cooking';
push @fake, {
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

my ($live, $learned);
{
	# The active lists are read-only mocks; no database is opened and no setting
	# is touched. setting_grabber answers the guide_verbs read with an empty list.
	# The Stage 1 index is masked so both builders measure the fallback path over
	# the same synthetic rows.
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_definitions = sub { return \@fake };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::provides = sub { return 0 };

	my ($live_ms, $live_text) = timed(sub { return help::live_ability_lines('guide', '', $question) });
	my ($learned_ms, $learned_text) = timed(sub { return help::learned_tool_lines(1, 'guide', '', $question) });
	$live = $live_text;
	$learned = $learned_text;

	my $live_lines = () = $live =~ /\n/g;
	my $learned_lines = () = $learned =~ /\n/g;
	my $live_hits = () = $live =~ /grill_sausages/g;
	my $learned_hits = () = $learned =~ /grill_sausages/g;
	row('live_ability_lines', 1, $live_ms * 1000, $live_lines, length $live, $live_hits);
	row('learned_tool_lines', 1, $learned_ms * 1000, $learned_lines, length $learned, $learned_hits);
}

exit 0;
