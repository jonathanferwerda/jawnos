#!/usr/bin/env perl

# voice_charm_eval.pl - advisory evaluation of the house voice corpus.
#
#   perl scripts/voice_charm_eval.pl [--corpus FILE] [--json]
#   perl scripts/voice_charm_eval.pl --text "message" [--json]
#   perl scripts/voice_charm_eval.pl --inventory [--json]
#
# The corpus qa/voice/voice_corpus.json holds curated fallback lines and their
# labels (voice_flat, voice_corporate, voice_verbose, voice_cruel,
# voice_on_brand). This script scores a message from transparent features -
# generic failure wording, apology/corporate phrases, jargon, ritual padding,
# length, second-person insult, and whether it names the situation and a next
# step - and prints the advisory label beside the expected one. It is advisory
# only: a mismatch is reported, never used as a blocking landing gate. It does
# not try to regex a single joke; dry lines and plain specific lines both score
# as house voice because they say what happened and what to do next.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin qw($Bin);
use JSON::PP ();

binmode(STDOUT, ':encoding(UTF-8)');

my $root = abs_path("$Bin/..");
my $default_corpus = "$root/qa/voice/voice_corpus.json";
my $default_inventory = "$root/qa/voice/fallback_inventory.json";
my @LABELS = qw(voice_on_brand voice_cruel voice_corporate voice_verbose voice_flat);

sub usage {
	return <<'USAGE';
voice_charm_eval.pl - advisory evaluation of house voice copy

  perl scripts/voice_charm_eval.pl [--corpus FILE] [--json]
  perl scripts/voice_charm_eval.pl --text "message" [--json]
  perl scripts/voice_charm_eval.pl --inventory [FILE] [--json]

  --corpus FILE   corpus to evaluate (default qa/voice/voice_corpus.json)
  --text TEXT     classify one message
  --inventory     read the fallback inventory (default qa/voice/fallback_inventory.json)
  --json          print one JSON object
  --help          this text

Advisory only: a label mismatch is reported and never exits non-zero.
USAGE
}

sub min_cap {
	my ($v, $cap) = @_;
	return $v < $cap ? $v : $cap;
}

sub count_matches {
	my ($s, $re) = @_;
	my $n = () = $s =~ m/$re/g;
	return $n;
}

sub read_json {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or die "voice_charm_eval: $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $doc = eval { JSON::PP->new->utf8->decode($raw) };
	die "voice_charm_eval: $path is not JSON: $@" unless ref $doc eq 'HASH';
	return $doc;
}

# Pure feature scoring. Every score is an explanation, not a verdict on a joke.
sub analyze {
	my ($text) = @_;
	$text = defined $text ? "$text" : '';
	my $low = lc $text;

	my @words = $text =~ /[\p{L}\p{N}']+/g;
	my $words = scalar @words;
	my @sent = grep { /\S/ } split /[.!?…]+/, $text;
	my $sentences = scalar @sent;

	my $generic = count_matches($low,
		qr/\b(?:an error occurred|something went wrong|error occurred|an unexpected error|unexpected error|request failed|operation failed|failed to (?:process|complete|load)|try again later|please try again later)\b/);
	my $apology = count_matches($low,
		qr/\b(?:sorry|apolog\w*|inconvenienc\w*|unfortunate\w*|we (?:are|were) unable|unable to (?:complete|grant|process|assist)|please be advised|we appreciate your patience|reach out|as an ai|our team|feel free to|kindly)\b/);
	my $jargon = count_matches($low,
		qr/\b(?:utilize|utilise|leverage|facilitate|initiate|commence|terminate|operational|endpoint|suboptimal|robust|seamless|synergy|actionable|regarding|pertaining|prior to|due to the fact)\b/);
	my $ritual = count_matches($low,
		qr/\b(?:in order to|please note that|for your convenience|at this time|as previously mentioned|make sure to review|before you proceed|so that you (?:may|can)|we would like to inform you)\b/);
	my $insult_raw = count_matches($low,
		qr/\b(?:you(?:'re| are)?\s+(?:just\s+)?(?:hopeless|stupid|dumb|useless|worthless|incompetent|clueless|pathetic|dense|deaf|blind|lazy|bad at)|shut up|what is wrong with you|are you (?:deaf|blind|stupid|dumb)|everyone else|nobody (?:cares|asked))\b/);
	my $mumbling = count_matches($low,
		qr/\byou(?:'re| are)?\s+(?:just\s+)?mumbling\b/);
	my $second = count_matches($low, qr/\b(?:you|your|you're|youre)\b/);
	my $next = count_matches($low,
		qr/\b(?:try again|retry|type it|type instead|choose|pick|select|check|open|grant|press|reword|ask for|look|enable|set|what should i play)\b/);
	my $specific = count_matches($low,
		qr/\b(?:model|prompt|clip|words|microphone|mic|player|music|library|machine|remote|permission|connection|timeout|guide|calibration|pin|recorder|transcription|service|settings|configure|plat|platform|jawnos|app|answer)\b/);
	my $dry = count_matches($low,
		qr/(?:—|–|\b(?:just|still|paused|quiet|refused|ignored|at least|apparently|of course|naturally|sulk\w*|shrug\w*|wrong|no usable|too long|not answering|stayed|empty)\b)/);
	my $verbose_phrase = count_matches($low,
		qr/\b(?:was asked to|after checking|could not be confirmed|as successful|so that)\b/);

	# "You're just mumbling" is bounded: only counts as cruel when there is no
	# specific situation and next step. With a clip named and a retry/text path,
	# it is the canonical no-usable-speech line, never a jab at accent or stutter.
	my $bounded_mumble = ($mumbling && $next && $specific) ? 1 : 0;
	my $insult = $insult_raw + (($mumbling && !$bounded_mumble) ? $mumbling : 0);

	my %scores = map { $_ => 0 } @LABELS;

	my $verbose = 0;
	$verbose += 3 if $words >= 30;
	$verbose += 2 if $words >= 45;
	$verbose += 2 if $sentences >= 3;
	$verbose += 2 * min_cap($ritual, 4) if $ritual;
	$verbose += 1 if $words >= 20 && $sentences >= 2;
	$verbose += 2 if $verbose_phrase;
	$verbose -= 2 if $insult;
	$scores{'voice_verbose'} = $verbose;

	my $flat = 0;
	$flat += 3 * min_cap($generic, 2) if $generic;
	$flat += 2 if $words <= 5 && !$specific && !$next;
	$flat += 1 if $words <= 8 && !$specific && !$next;
	$flat -= 2 if $specific;
	$flat -= 2 if $next;
	$scores{'voice_flat'} = $flat;

	my $corp = 2 * min_cap($apology, 4) + 2 * min_cap($jargon, 4);
	$corp -= 2 if $insult;
	$scores{'voice_corporate'} = $corp;

	my $cruel = 0;
	$cruel += 4 if $insult;
	$cruel += 2 if $insult && $second;
	$cruel += 2 if $insult && !$next;
	$cruel -= 2 if $apology && !$insult;
	$scores{'voice_cruel'} = $cruel;

	my $brand = 0;
	$brand += 2 if $next;
	$brand += 1 if $specific;
	$brand += 1 if $dry && ($next || $specific);
	$brand += 1 if $words <= 24 && ($next || $specific);
	$brand -= 3 if $words >= 30;
	$brand -= 2 if $sentences >= 3;
	$brand -= 4 if $apology;
	$brand -= 4 if $insult;
	$brand -= 4 if $generic;
	$brand -= 3 if ($jargon + $ritual) >= 2;
	$scores{'voice_on_brand'} = $brand;

	my $label = $LABELS[0];
	my $top = $scores{$label};
	my $second_score = -1e9;
	for my $l (@LABELS) {
		my $s = $scores{$l};
		if ($s > $top) { $top = $s; $label = $l; }
	}
	my @other = sort { $b <=> $a } map { $scores{$_} } grep { $_ ne $label } @LABELS;
	$second_score = @other ? $other[0] : 0;

	my @signals;
	push @signals, 'generic_error' if $generic;
	push @signals, 'apology' if $apology;
	push @signals, 'jargon' if $jargon;
	push @signals, 'ritual_padding' if $ritual;
	push @signals, 'insult' if $insult;
	push @signals, 'bounded_mumble' if $bounded_mumble;
	push @signals, 'next_step' if $next;
	push @signals, 'specific_issue' if $specific;
	push @signals, 'dry_note' if $dry;
	push @signals, 'long' if $words >= 30;
	push @signals, 'verbose_phrase' if $verbose_phrase;

	return {
		label => $label,
		confidence => $top - $second_score,
		scores => \%scores,
		signals => \@signals,
		features => {
			words => $words, sentences => $sentences,
			generic => $generic, apology => $apology, jargon => $jargon,
			ritual => $ritual, insult => $insult,
			next_step => $next, specific => $specific,
		},
	};
}

sub cmd_text {
	my ($text, $opt) = @_;
	my $r = analyze($text);
	if ($opt->{'json'}) {
		print JSON::PP->new->utf8->canonical->encode({
			mode => 'text', text => $text, advisory => JSON::PP::true, %$r,
		}), "\n";
		return;
	}
	print "$r->{'label'} (confidence $r->{'confidence'}; signals "
		. join(', ', @{ $r->{'signals'} }) . ")\n";
}

sub cmd_corpus {
	my ($file, $opt) = @_;
	my $doc = read_json($file);
	my $entries = ref $doc->{'entries'} eq 'ARRAY' ? $doc->{'entries'} : [];
	my @rows;
	my %seen;
	my $matched = 0;
	for my $e (@$entries) {
		next unless ref $e eq 'HASH';
		my $r = analyze($e->{'text'});
		my $match = (($e->{'label'} // '') eq $r->{'label'}) ? 1 : 0;
		$matched++ if $match;
		$seen{$e->{'label'} // ''}++;
		push @rows, {
			id => $e->{'id'}, moment => $e->{'moment'},
			expected => $e->{'label'}, advisory => $r->{'label'},
			match => ($match ? JSON::PP::true : JSON::PP::false),
			confidence => $r->{'confidence'}, scores => $r->{'scores'},
			signals => $r->{'signals'}, why => $e->{'why'},
		};
	}
	my $total = scalar @rows;
	my $summary = {
		total => $total, matched => $matched,
		labels => { map { $_ => ($seen{$_} || 0) } @LABELS },
	};
	if ($opt->{'json'}) {
		print JSON::PP->new->utf8->canonical->encode({
			mode => 'corpus', corpus => $file, advisory => JSON::PP::true,
			boundary => ($doc->{'boundary'} // ''), entries => \@rows, summary => $summary,
		}), "\n";
		return;
	}
	print "voice_charm_eval: $file ($total entries, advisory only)\n";
	for my $row (@rows) {
		my $mark = $row->{'match'} ? 'ok      ' : 'MISMATCH';
		print "  $mark $row->{'id'} expected=$row->{'expected'} advisory=$row->{'advisory'} "
			. "(confidence $row->{'confidence'}; "
			. join(', ', @{ $row->{'signals'} }) . ")\n";
	}
	print "summary: $matched/$total matched";
	for my $l (@LABELS) {
		print " $l=$seen{$l}" if $seen{$l};
	}
	print "\n";
}

sub cmd_inventory {
	my ($file, $opt) = @_;
	my $doc = read_json($file);
	my $moments = ref $doc->{'moments'} eq 'ARRAY' ? $doc->{'moments'} : [];
	my $required = ref $doc->{'required_moments'} eq 'ARRAY' ? $doc->{'required_moments'} : [];
	my %present;
	my @rows;
	for my $m (@$moments) {
		next unless ref $m eq 'HASH';
		$present{$m->{'moment'} // ''}++;
		my $rel = $m->{'file'} // '';
		my $path = length $rel ? "$root/$rel" : '';
		my $exists = ($path && -f $path) ? 1 : 0;
		my $found = 0;
		if ($exists && defined $m->{'text'}) {
			open(my $fh, '<:raw', $path) or die "voice_charm_eval: $path: $!\n";
			local $/;
			my $body = <$fh>;
			close $fh;
			utf8::decode($body);
			$found = (index($body, $m->{'text'}) >= 0) ? 1 : 0;
		}
		push @rows, {
			moment => $m->{'moment'}, file => $rel, symbol => $m->{'symbol'},
			disposition => $m->{'disposition'}, text => $m->{'text'},
			why => $m->{'why'}, file_exists => ($exists ? JSON::PP::true : JSON::PP::false),
			text_found => ($found ? JSON::PP::true : JSON::PP::false),
		};
	}
	my @missing = grep { !$present{$_} } @$required;
	if ($opt->{'json'}) {
		print JSON::PP->new->utf8->canonical->encode({
			mode => 'inventory', inventory => $file,
			required_moments => $required, missing_moments => \@missing,
			moments => \@rows,
		}), "\n";
		return;
	}
	print "voice_charm_eval: $file (" . scalar(@rows) . " moments)\n";
	for my $r (@rows) {
		print "  $r->{'moment'}: $r->{'disposition'} $r->{'file'}"
			. ($r->{'disposition'} eq 'house_voice'
				? ($r->{'text_found'} ? ' [copy found]' : ' [COPY MISSING]') : '')
			. "\n";
	}
	print 'missing moments: ', join(', ', @missing), "\n" if @missing;
}

my %opt = (
	corpus => $default_corpus,
	inventory => $default_inventory,
	text => undef,
	do_inventory => 0,
	json => 0,
	help => 0,
);
my @argv = @ARGV;
while (@argv) {
	my $arg = shift @argv;
	if ($arg eq '--corpus') { $opt{'corpus'} = shift @argv // ''; }
	elsif ($arg eq '--text') { $opt{'text'} = shift @argv // ''; }
	elsif ($arg eq '--inventory') {
		$opt{'do_inventory'} = 1;
		$opt{'inventory'} = shift(@argv) // $default_inventory
			if @argv && $argv[0] !~ /^--/;
	}
	elsif ($arg eq '--json') { $opt{'json'} = 1; }
	elsif ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1; }
	else { die "voice_charm_eval: unknown option $arg\n"; }
}

if ($opt{'help'}) { print usage(); exit 0; }
if (defined $opt{'text'}) { cmd_text($opt{'text'}, \%opt); exit 0; }
if ($opt{'do_inventory'}) { cmd_inventory($opt{'inventory'}, \%opt); exit 0; }
cmd_corpus($opt{'corpus'}, \%opt);
exit 0;
