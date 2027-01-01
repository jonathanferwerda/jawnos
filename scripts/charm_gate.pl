#!/usr/bin/env perl

# charm_gate.pl - the promoted Ferwerda Charm landing comparator.
#
#   perl scripts/charm_gate.pl --range A..B [--rev REV] [--root DIR] [--baseline FILE]
#                              [--findings FILE] [--today YYYY-MM-DD] [--json]
#   perl scripts/charm_gate.pl --staged [--root DIR] ... [--json]
#   perl scripts/charm_gate.pl --worktree [--root DIR] ... [--json]
#   perl scripts/charm_gate.pl PATH ... [--root DIR] ... [--json]
#
# Promoted stable charm rules are blocking for NEW or CHANGED violations only:
#   no-flat-error-copy      a changed user-facing string must not be a bare flat
#                           failure ("An error occurred", "Something went wrong",
#                           "The request failed", "Operation failed", "Try again later")
#   no-corporate-error-copy a changed user-facing string must not be a corporate
#                           apology or ritual ("We apologize for the inconvenience",
#                           "Please be advised", "we are unable to", "as an AI", ...)
#   delete-armed-not-dialog a delete button must not ask in a dialog: the Ferwerda
#                           Charm armed delete turns red on the first press and the
#                           second press confirms (jawnosArmDelete in
#                           public/js/manager/dialog.js; .jawnos_armed in manager.css)
#   zoom-line-height-unitless a text line box must not be pinned with a pixel
#                           line-height: zoomed (or theme-text-scaled) text spills
#                           out of its container; use a unitless line-height or normal
#   zoom-fixed-height-text  a text-bearing control must not pin a pixel height:
#                           use min-height + padding, and let scrolling flex rows
#                           keep flex:0 0 auto so zoomed text stays inside the pill
# Sarcasm, humor and the rest of the Slice 4 voice corpus stay advisory in
# scripts/voice_charm_eval.pl - they are not a blocking regex.
#
# The gate is fast and source-only: it never starts a browser or UI oracle probe.
# To judge an existing Oracle findings report (or an oracle_baselines.pl
# record) with the same baseline, pass --findings FILE; the report is
# compared, no probe is launched. The promoted report rules are
# visual_flat_palette, copy_help_bloat, low_contrast and focus_not_visible:
# new ones block until fixed or accepted in the expiring baseline.
#
# Accepted legacy findings live in qa/ui/charm_baseline.json (reviewed, expiring)
# and are classified by qa/lib's comparator (scripts/charm_baseline.pl compare):
#   new               blocks here (fix or explicitly accept with an expiry)
#   accepted_baseline passes; the reason and expiry stay visible
#   fixed / expired   reported; an expired entry never accepts a finding
#
# A refusal names file/route, line/rule, evidence and the acceptance path
# (`scripts/charm_baseline.pl add/update` -> qa/ui/charm_baseline.json, reviewed
# in the charm dialog).
#
# Exit: 0 pass, 1 new violation(s), 2 usage or configuration error.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin qw($Bin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

use lib "$Bin/../lib";
require JawnOS::Domain::Loader;

binmode(STDOUT, ':encoding(UTF-8)');

my %opt = (
	root => undef,
	range => undef,
	rev => undef,
	staged => 0,
	worktree => 0,
	baseline => 'qa/ui/charm_baseline.json',
	findings => undef,
	rules => undef,
	today => '',
	json => 0,
	help => 0,
);
GetOptions(
	'root=s'   => \$opt{'root'},
	'range=s'  => \$opt{'range'},
	'rev=s'    => \$opt{'rev'},
	'staged'   => \$opt{'staged'},
	'worktree' => \$opt{'worktree'},
	'baseline=s' => \$opt{'baseline'},
	'findings=s' => \$opt{'findings'},
	'rules=s'  => \$opt{'rules'},
	'today=s'  => \$opt{'today'},
	'json'     => \$opt{'json'},
	'help|h'   => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

my $root = defined $opt{'root'} ? abs_path($opt{'root'}) : abs_path("$Bin/..");
die "charm_gate: --root directory does not exist\n"
	unless defined $root && length $root && -d $root;

my $mode = ($opt{'range'} ? 'range' : '') || ($opt{'staged'} ? 'staged' : '')
	|| ($opt{'worktree'} ? 'worktree' : '');
my @explicit = map { normalize_path($_) } @ARGV;
die "charm_gate: choose one of --range, --staged, --worktree or PATH args\n"
	if !length $mode && !@explicit;

my $today = length $opt{'today'} ? $opt{'today'} : subs::charm_baseline_today();
die "charm_gate: --today must be a YYYY-MM-DD date\n"
	unless subs::charm_baseline_date_valid($today);
my %untracked_path;
my (%diff_lines, %diff_seen);
my $diff_prepared = 0;
my %fix_by_rule;

# --- the promoted rules -----------------------------------------------------

my @PROMOTED_RULES = (
	{
		rule => 'no-flat-error-copy',
		re => qr/\b(?:an error occurred|something went wrong|the request failed|request failed|operation failed|try again later)\b/i,
		anchors => [ 'an error occurred', 'something went wrong', 'the request failed', 'request failed', 'operation failed', 'try again later' ],
		detail => 'a flat generic failure says nothing about what happened or what to do next',
		fix => 'say what happened and what to do next (or name the retry / text path)',
	},
	{
		rule => 'no-corporate-error-copy',
		re => qr/\b(?:we apologize for the inconvenience|please be advised|we are unable to|we were unable to|we appreciate your patience|at your earliest convenience|reach out to our team|as an ai)\b/i,
		anchors => [ 'we apologize', 'please be advised', 'we are unable', 'we were unable', 'we appreciate your patience', 'at your earliest convenience', 'reach out to our team', 'as an ai' ],
		detail => 'corporate apology or ritual instead of a person saying what happened next',
		fix => 'replace the corporate apology with the concrete cause and the next step',
	},
	{
		rule => 'delete-armed-not-dialog',
		re => qr/(?:jawnosConfirm|(?<![\w\$])confirm)\s*\(\s*(?:[A-Za-z_\$][\w\$]*T\s*\(\s*)?['"](?:delete|remove|discard|purge|erase|forget|clear\s+all|wipe|throw\s+[^'"]{0,30}?\baway)\b/i,
		anchors => [ 'delete', 'remove', 'discard', 'purge', 'erase', 'forget', 'clear', 'wipe', 'away' ],
		class => [ 'js', 'ep' ],
		detail => 'a delete button asks in a dialog instead of arming red on the first press and confirming on the second',
		fix => 'use jawnosArmDelete(button, do_delete) from public/js/manager/dialog.js: the first press turns the button red and arms it, the second press deletes',
	},
	{
		rule => 'zoom-line-height-unitless',
		re => qr/(?:^|[;{\s])line-height\s*:\s*-?\d*\.?\d+px\b/i,
		anchors => [ 'line-height' ],
		class => [ 'css', 'ep', 'js' ],
		detail => 'a pixel line-height pins the line box so zoomed or theme-text-scaled words spill out of their container',
		fix => 'use a unitless line-height (1.2-1.4) or normal so the line box grows with the text; keep row height on min-height + padding',
	},
	{
		rule => 'zoom-fixed-height-text',
		re => qr/(?:^|[;{\s])height\s*:\s*\d+(?:\.\d+)?px\s*;(?=[^\n{}]*font-size\s*:\s*(?:1[2-9]|[2-9]\d)(?:\.\d+)?px)[^\n{}]*font-size\s*:/i,
		anchors => [ 'font-size' ],
		class => [ 'css', 'ep', 'js' ],
		detail => 'a fixed pixel height on a text-bearing control clips or lets zoomed text hang out of its box',
		fix => 'use min-height + padding or height:auto; a scrolling flex column keeps each row flex:0 0 auto; a scrolling box uses max-height + overflow:auto',
	},
);

my @PROMOTED_REPORT_RULES = qw(
	visual_flat_palette copy_help_bloat low_contrast focus_not_visible
);

# --- optional extra promoted rules (a rule pack; see --rules) -------------------
# The rule list is meant to grow toward a thousand rules, so rules can arrive in
# a JSON pack instead of being baked into this file. Each entry: rule (name),
# pattern (regex body), flags (optional, i/m/s/x), anchors (lowercase literal
# words or phrases, at least one of which must occur in a line for the pattern
# to have a chance - see build_rule_index), class (optional: js, css, perl, ep),
# detail and fix. A rule without anchors still runs on every line, just slower.

my @EXTRA_RULES;
if (defined $opt{'rules'} && length $opt{'rules'}) {
	my $rules_path = $opt{'rules'};
	$rules_path = "$root/$rules_path" unless $rules_path =~ m{^/} || -f $rules_path;
	my $raw = slurp($rules_path);
	finish_errors("cannot read rules '$opt{'rules'}'") unless defined $raw;
	my $doc = eval { JSON::PP->new->utf8->decode($raw) };
	finish_errors("rules '$opt{'rules'}' is not JSON: $@") unless ref $doc eq 'ARRAY' || ref $doc eq 'HASH';
	my $list = ref $doc eq 'ARRAY' ? $doc : ($doc->{'rules'} || []);
	finish_errors("rules '$opt{'rules'}' holds no rules") unless ref $list eq 'ARRAY' && @$list;
	my $n = 0;
	for my $r (@$list) {
		$n++;
		next unless ref $r eq 'HASH';
		my $name = defined $r->{'rule'} && !ref $r->{'rule'} ? "$r->{'rule'}" : '';
		my $pattern = defined $r->{'pattern'} && !ref $r->{'pattern'} ? "$r->{'pattern'}" : '';
		finish_errors("rules '$opt{'rules'}': rule $n needs a name and a pattern") unless length $name && length $pattern;
		my $flags = defined $r->{'flags'} && !ref $r->{'flags'} ? "$r->{'flags'}" : '';
		$flags =~ s/[^imsxadlpu]//g;
		my $re = eval { length $flags ? qr/(?$flags:$pattern)/ : qr/$pattern/ };
		finish_errors("rules '$opt{'rules'}': rule '$name' does not compile: $@") unless ref $re eq 'Regexp';
		my $anchors = ref $r->{'anchors'} eq 'ARRAY'
			? [ map { defined $_ && !ref $_ && length $_ ? lc "$_" : () } @{ $r->{'anchors'} } ] : [];
		push @EXTRA_RULES, {
			rule => $name, re => $re, anchors => $anchors,
			class => (ref $r->{'class'} eq 'ARRAY' ? [ map { lc "$_" } @{ $r->{'class'} } ] : undef),
			detail => (defined $r->{'detail'} ? "$r->{'detail'}" : "$name rule"),
			fix => (defined $r->{'fix'} ? "$r->{'fix'}"
				: 'fix the finding or accept it in the reviewed baseline with a reason and expiry'),
		};
	}
}

# --- the reviewed baseline ---------------------------------------------------

my $baseline_label = $opt{'baseline'};
my $baseline_raw;
if ($baseline_label =~ m{^/}) {
	$baseline_raw = slurp($baseline_label);
}
elsif (defined $opt{'rev'} && length $opt{'rev'}) {
	$baseline_raw = git_show($opt{'rev'}, $baseline_label);
	$baseline_raw = slurp("$root/$baseline_label") unless defined $baseline_raw;
}
else {
	$baseline_raw = slurp("$root/$baseline_label");
}
if (!defined $baseline_raw) {
	finish_errors("cannot read baseline '$baseline_label' (default qa/ui/charm_baseline.json)");
}
my $baseline = eval { JSON::PP->new->utf8->decode($baseline_raw) };
finish_errors("baseline '$baseline_label' is not JSON: $@") unless ref $baseline eq 'HASH';
my $baseline_errors = subs::charm_baseline_validate_doc($baseline);
finish_errors($baseline_errors) if @$baseline_errors;

# --- changed paths and their changed lines -----------------------------------

my @changed = length $mode ? changed_paths($mode) : @explicit;
my %seen;
@changed = grep { length && !$seen{$_}++ } @changed;
my @sources = grep { is_charm_source($_) } @changed;

my (@source_hits, %source_lines);
my $rule_index = build_rule_index(@PROMOTED_RULES, @EXTRA_RULES);
for my $path (@sources) {
	my $class = file_class($path);
	my @lines = changed_lines($path);
	for my $ln (@lines) {
		my $text = $ln->{'text'};
		next if is_comment_line($text);
		for my $rule (rules_for_line($rule_index, $text, $class)) {
			my $evidence = clip($text, 200);
			push @source_hits, {
				route => $path, path => $path, rule => $rule->{'rule'},
				line => $ln->{'line'}, evidence => $evidence,
				detail => $rule->{'detail'}, fix => $rule->{'fix'},
			};
			push @{ $source_lines{$path}{ $rule->{'rule'} } }, {
				line => $ln->{'line'}, evidence => $evidence,
			};
		}
	}
}

# --- optional existing findings report (never a browser probe) --------------

my @report_findings;
my $findings_source = $opt{'findings'};
if (defined $findings_source && length $findings_source) {
	my $raw;
	if ($findings_source =~ m{^/}) {
		$raw = slurp($findings_source);
	}
	elsif (defined $opt{'rev'} && length $opt{'rev'}) {
		$raw = git_show($opt{'rev'}, $findings_source);
		$raw = slurp("$root/$findings_source") unless defined $raw;
	}
	else {
		$raw = slurp("$root/$findings_source");
	}
	finish_errors("cannot read findings '$findings_source'") unless defined $raw;
	my $fraw = eval { JSON::PP->new->utf8->decode($raw) };
	finish_errors("findings '$findings_source' is not JSON: $@") unless defined $fraw;
	@report_findings = extract_findings($fraw);
	if (!@report_findings) {
		finish_errors("findings '$findings_source' held no findings (want an array or findings/routes/pages/engines)");
	}
}

# --- one comparator over the source and optional report findings -------------

my @current = map { {
	route => $_->{'route'}, rule => $_->{'rule'}, count => 1,
	detail => $_->{'detail'}, evidence => $_->{'evidence'},
} } @source_hits;
push @current, @report_findings if @report_findings;

my $cmp = subs::charm_baseline_compare($baseline, \@current, today => $today);

# Attach source lines (and the acceptance path) to every new finding so a refusal
# names file/route, line/rule, evidence and what to do about it.
my @violations;
for my $row (@{ $cmp->{'new'} || [] }) {
	my $route = $row->{'route'} // '';
	my $rule  = $row->{'rule'} // '';
	my $hits = $source_lines{$route}{$rule} || [];
	my $count = int($row->{'count'} || 0);
	my @pick = @$hits;
	@pick = @$hits[ -$count .. -1 ] if @$hits && $count > 0 && @$hits > $count;
	my $accept = accept_hint($route, $rule, $row);
	if (@pick) {
		for my $h (@pick) {
			push @violations, {
				path => $route, route => $route, rule => $rule, line => $h->{'line'},
				evidence => $h->{'evidence'}, detail => ($row->{'detail'} // ''),
				expired => $row->{'expired'}, expires => ($row->{'expires'} // ''),
				baseline_status => ($row->{'baseline_status'} // 'new'),
				fix => fix_hint($rule), accept_path => $accept,
			};
		}
		next;
	}
	push @violations, {
		route => $route, rule => $rule, count => $count,
		evidence => ($row->{'evidence'} || $row->{'detail'} || ''),
		detail => ($row->{'detail'} // ''),
		expired => $row->{'expired'}, expires => ($row->{'expires'} // ''),
		baseline_status => ($row->{'baseline_status'} // 'new'),
		fix => fix_hint($rule), accept_path => $accept,
	};
}

my $report = {
	ok => @violations ? 0 : 1,
	mode => length $mode ? $mode : 'paths',
	root => $root,
	rev => defined $opt{'rev'} ? $opt{'rev'} : undef,
	today => $today,
	baseline_file => $baseline_label,
	baseline_entries => scalar @{ $baseline->{'entries'} || [] },
	changed_files => scalar @changed,
	source_files_judged => scalar @sources,
	source_hits => scalar @source_hits,
	findings_source => $findings_source,
	source_rules => [ map { $_->{'rule'} } @{ $rule_index->{'rules'} } ],
	report_rules => [@PROMOTED_REPORT_RULES],
	violations => \@violations,
	new => ($cmp->{'new'} || []),
	accepted => ($cmp->{'accepted'} || []),
	fixed => ($cmp->{'fixed'} || []),
	expired => ($cmp->{'expired'} || []),
	new_count => ($cmp->{'new_count'} || 0),
	accepted_count => ($cmp->{'accepted_count'} || 0),
	charm_violations => ($cmp->{'charm_violations'} || 0),
	score => ($cmp->{'score'} || 0),
	trend => ($cmp->{'trend'} || {}),
	advisory => JSON::PP::false,
	errors => [],
};

if ($opt{'json'}) {
	print JSON::PP->new->canonical->encode($report), "\n";
	exit(@violations ? 1 : 0);
}

if (!$report->{'source_files_judged'} && !@report_findings) {
	print "charm_gate: no changed source files\n";
	exit 0;
}
if (!@violations) {
	print 'charm_gate: pass (' . $report->{'source_files_judged'} . ' changed source file(s)'
		. ($report->{'accepted_count'} ? ', ' . $report->{'accepted_count'} . ' accepted baseline' : '')
		. ")\n";
	exit 0;
}

print 'charm_gate: ' . scalar(@violations) . " new charm violation(s):\n";
for my $v (@violations) {
	my $where = defined $v->{'line'} ? "$v->{'path'}:$v->{'line'}" : ($v->{'route'} // '');
	print "  $where  $v->{'rule'}"
		. (defined $v->{'count'} && $v->{'count'} > 1 ? " (x$v->{'count'})" : '') . "\n";
	print "    evidence: $v->{'evidence'}\n" if defined $v->{'evidence'} && length $v->{'evidence'};
	print "    detail:   $v->{'detail'}\n" if defined $v->{'detail'} && length $v->{'detail'};
	print "    baseline expired $v->{'expires'}; renew it with an explicit update\n"
		if $v->{'baseline_status'} && $v->{'baseline_status'} eq 'expired' && length($v->{'expires'} // '');
	print "    fix:      $v->{'fix'}\n" if length($v->{'fix'} // '');
	print "    accept:   $v->{'accept_path'}\n" if length($v->{'accept_path'} // '');
}
print "\nThe fast source charm rules are blocking for new/changed copy; accepted legacy\n"
	. "findings stay explicit and expiring in qa/ui/charm_baseline.json.\n";
exit 1;

# --- rules and helpers -------------------------------------------------------

# --- the rule index: anchors so a thousand rules stay cheap -------------------
# A rule may name lowercase literal anchors: at least one of them MUST occur
# (case-insensitively) in a line whenever its pattern can match. The index maps
# each anchor's longest word to the rules anchored on it, so a changed line only
# meets the handful of rules whose words it actually contains instead of every
# rule in the list; the pattern still decides the match (anchors are only a
# necessary condition). A rule with no anchors, or an anchor with no word of two
# characters, always runs. An optional class (js, css, perl, ep) narrows a rule
# to file families. Lists of 24 rules or fewer keep the plain direct loop.
# An anchor that the pattern does not require only costs work; an anchor that is
# required only sometimes would hide matches - give anchors the pattern always
# needs. Detail: docs/ferwerda-charm-roadmap.md "Rule performance".
sub file_class {
	my ($path) = @_;
	return 'js' if $path =~ /\.(?:js|mjs|cjs)$/i;
	return 'css' if $path =~ /\.css$/i;
	return 'ep' if $path =~ /\.ep$/i;
	return 'perl' if $path =~ /\.(?:pm|pl)$/i;
	return 'other';
}

sub build_rule_index {
	my (@rules) = @_;
	my (@prepared, @unanchored, %word_index, %order);
	my $n = 0;
	for my $rule (@rules) {
		next unless ref $rule eq 'HASH';
		my $name = $rule->{'rule'};
		next unless defined $name && length $name && !exists $order{$name};
		$order{$name} = $n++;
		$fix_by_rule{$name} = $rule->{'fix'} if defined $rule->{'fix'};
		my @anchors = grep { length } map { lc "$_" }
			@{ ref $rule->{'anchors'} eq 'ARRAY' ? $rule->{'anchors'} : [] };
		my $class = ref $rule->{'class'} eq 'ARRAY'
			? { map { lc($_) => 1 } @{ $rule->{'class'} } } : undef;
		my $id = scalar @prepared;
		push @prepared, { %$rule, anchors => \@anchors, class => $class };
		next unless @anchors;
		my ($keyed, %seen_key) = (0);
		for my $anchor (@anchors) {
			my @words = grep { length >= 2 } $anchor =~ /[a-z0-9_]+/g;
			my ($key) = sort { length($b) <=> length($a) || $a cmp $b } @words;
			next unless defined $key;
			$keyed = 1;
			next if $seen_key{$key}++;
			push @{ $word_index{$key} }, $id;
		}
		push @unanchored, $id unless $keyed;
	}
	return {
		rules => \@prepared,
		word_index => \%word_index,
		unanchored => \@unanchored,
		use_index => (scalar(@prepared) > 24 ? 1 : 0),
	};
}

sub rules_for_line {
	my ($index, $text, $class) = @_;
	my $rules = $index->{'rules'};
	my @candidates;
	if (!$index->{'use_index'}) {
		@candidates = (0 .. $#$rules);
	}
	else {
		my %seen = map { $_ => 1 } @{ $index->{'unanchored'} };
		@candidates = keys %seen;
		my $wi = $index->{'word_index'};
		my $lc = lc $text;
		for my $word ($lc =~ /[a-z0-9_]{2,}/g) {
			my $ids = $wi->{$word} or next;
			for my $id (@$ids) { next if $seen{$id}++; push @candidates, $id; }
		}
		@candidates = sort { $a <=> $b } @candidates;
	}
	my $lc_text;
	my @out;
	for my $id (@candidates) {
		my $rule = $rules->[$id];
		next if $rule->{'class'} && !$rule->{'class'}{$class};
		my $anchors = $rule->{'anchors'};
		if (@$anchors) {
			$lc_text = lc $text unless defined $lc_text;
			my $hit = 0;
			for my $a (@$anchors) { if (index($lc_text, $a) >= 0) { $hit = 1; last; } }
			next unless $hit;
		}
		next unless $text =~ $rule->{'re'};
		push @out, $rule;
	}
	return @out;
}

sub is_charm_source {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 0 unless $path =~ /\.(?:pm|pl|js|mjs|cjs|ep|css)$/;
	return 0 if $path =~ m{^t/} || $path =~ m{^docs/} || $path =~ m{^qa/};
	return 0 if $path =~ m{^scripts/(?:charm_gate|voice_charm_eval|charm_baseline)\.pl$};
	return 0 if $path =~ m{/vendor/} || $path =~ /\.min\.js$/;
	return 0 if $path =~ m{^(?:\.pio|build|database)/};
	return 1;
}

sub is_comment_line {
	my ($text) = @_;
	$text =~ s/^\s+//;
	return 1 if $text =~ m{^(?:#|//|\*|/\*)};
	return 0;
}

sub fix_hint {
	my ($rule) = @_;
	return $fix_by_rule{$rule} if defined $fix_by_rule{$rule} && length $fix_by_rule{$rule};
	return 'fix the finding or accept it in the reviewed baseline with a reason and expiry';
}

sub accept_hint {
	my ($route, $rule, $row) = @_;
	my $cmd = defined $opt{'findings'} && length $opt{'findings'} ? 'add' : 'add/update';
	my $ev = clip($row->{'evidence'} || $row->{'detail'} || 'evidence from the finding', 120);
	$ev =~ s/'/'"'"'/g;
	my $extras = ($row->{'baseline_status'} // '') eq 'expired' ? 'update' : 'add';
	return "fix it, or review and accept it in $baseline_label with "
		. "scripts/charm_baseline.pl $extras --route '$route' --rule '$rule' "
		. "--evidence '$ev' --reason 'why it can stay' --owner '<owner>' --expires YYYY-MM-DD "
		. "(then it shows in the charm review dialog with its reason and expiry)";
}

sub clip {
	my ($text, $max) = @_;
	$text = '' unless defined $text;
	$text = "$text";
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return length($text) > $max ? substr($text, 0, $max) . '...' : $text;
}

sub normalize_path {
	my ($path) = @_;
	return '' unless defined $path;
	$path =~ s/\\/\//g;
	$path =~ s/^\.\///;
	$path =~ s/^\.worktrees\/[^\/]+\///;
	return $path;
}

sub git {
	my @args = @_;
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	open(my $fh, '-|', 'git', '-C', $root, @args) or return (127, '');
	local $/;
	my $out = <$fh>;
	$out = '' unless defined $out;
	close $fh;
	return ($? >> 8, $out);
}

sub git_show {
	my ($rev, $path) = @_;
	my ($rc, $out) = git('show', "$rev:$path");
	utf8::decode($out) if $rc == 0 && !utf8::is_utf8($out);
	return $rc == 0 ? $out : undef;
}

sub slurp {
	my ($file) = @_;
	open my $fh, '<:raw', $file or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return undef unless defined $text;
	utf8::decode($text) unless utf8::is_utf8($text);
	return $text;
}

sub changed_paths {
	my ($which) = @_;
	my ($rc, $out);
	if ($which eq 'range') {
		($rc, $out) = git('diff', '--name-only', '--no-renames', $opt{'range'});
		die "charm_gate: git diff $opt{'range'} failed\n" if $rc != 0;
	}
	elsif ($which eq 'staged') {
		($rc, $out) = git('diff', '--cached', '--name-only', '--no-renames');
		die "charm_gate: git diff --cached failed\n" if $rc != 0;
	}
	elsif ($which eq 'worktree') {
		my @paths;
		my ($trc, $tout) = git('diff', '--name-only', '--no-renames');
		die "charm_gate: git diff failed\n" if $trc != 0;
		push @paths, map { normalize_path($_) } split /\n/, $tout;
		my ($urc, $uout) = git('ls-files', '--others', '--exclude-standard');
		die "charm_gate: git ls-files --others failed\n" if $urc != 0;
		for my $p (map { normalize_path($_) } split /\n/, $uout) {
			next unless length $p;
			$untracked_path{$p} = 1;
			push @paths, $p;
		}
		return grep { length } @paths;
	}
	my @paths;
	for my $line (split /\n/, $out) {
		my $path = normalize_path($line);
		push @paths, $path if length $path;
	}
	return @paths;
}

sub untracked_file {
	my ($path) = @_;
	return $untracked_path{$path} ? 1 : 0;
}

sub unchanged_all_lines {
	my ($path) = @_;
	my $text;
	if (defined $opt{'rev'} && length $opt{'rev'}) {
		$text = git_show($opt{'rev'}, $path);
	}
	$text = slurp("$root/$path") unless defined $text;
	return () unless defined $text;
	my @out;
	my $n = 0;
	for my $line (split /\n/, $text, -1) {
		$n++;
		push @out, { line => $n, text => $line };
	}
	return @out;
}

# One `git diff --unified=0` for the whole change set instead of one per changed
# path: a landing that touches 200 files used to spawn 200 git children before a
# rule ran. A path the batch parse did not see (an untracked file, a quoted
# path) falls back to its own diff, so the answer never depends on the parse.
sub prepare_diff_lines {
	return if $diff_prepared++;
	return unless length $mode && ($mode eq 'range' || $mode eq 'staged' || $mode eq 'worktree');
	my @diffargs = ('-c', 'core.quotepath=false', 'diff', '--unified=0', '--no-color', '--no-renames');
	push @diffargs, '--cached' if $mode eq 'staged';
	push @diffargs, $opt{'range'} if $mode eq 'range';
	my ($rc, $out) = git(@diffargs);
	return if $rc != 0;
	utf8::decode($out) unless utf8::is_utf8($out);
	my ($cur_path, $cur);
	for my $line (split /\n/, $out, -1) {
		if ($line =~ m{^\+\+\+ b/(.*)$}) {
			$cur_path = normalize_path($1);
			$diff_seen{$cur_path} = 1;
			$diff_lines{$cur_path} ||= [];
			next;
		}
		if ($line =~ m{^(?:diff --git |\+\+\+ /dev/null)}) { $cur_path = undef; next; }
		next unless defined $cur_path;
		if ($line =~ /^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@/) { $cur = int($1); next; }
		if ($line =~ /^\+(?!\+\+)/) {
			push @{ $diff_lines{$cur_path} }, { line => $cur, text => substr($line, 1) };
			$cur++;
			next;
		}
		if ($line =~ /^ /) { $cur++; next; }
	}
}

sub changed_lines {
	my ($path) = @_;
	if (!length $mode) {
		return unchanged_all_lines($path);
	}
	if ($mode eq 'worktree' && untracked_file($path)) {
		return unchanged_all_lines($path);
	}
	prepare_diff_lines();
	if ($diff_seen{$path}) {
		my $lines = $diff_lines{$path} || [];
		return @$lines;
	}
	my @diffargs = ('diff', '--unified=0', '--no-color');
	push @diffargs, '--cached' if $mode eq 'staged';
	push @diffargs, $opt{'range'} if $mode eq 'range';
	push @diffargs, '--', $path;
	my ($rc, $out) = git(@diffargs);
	return () if $rc != 0;
	utf8::decode($out) unless utf8::is_utf8($out);
	my @out;
	my $cur = 0;
	for my $line (split /\n/, $out, -1) {
		if ($line =~ /^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@/) {
			$cur = int($1);
			next;
		}
		if ($line =~ /^\+(?!\+\+)/) {
			push @out, { line => $cur, text => substr($line, 1) };
			$cur++;
			next;
		}
		if ($line =~ /^ /) { $cur++; next; }
	}
	return @out;
}

sub extract_findings {
	my ($doc) = @_;
	return @$doc if ref $doc eq 'ARRAY';
	return () unless ref $doc eq 'HASH';
	my @out;
	my $push = sub {
		my ($f, $route) = @_;
		return unless ref $f eq 'HASH';
		my %g = %$f;
		if (!defined $g{'route'} || !length $g{'route'}) { $g{'route'} = defined $route ? $route : ''; }
		$g{'route'} =~ s{^https?://[^/]+}{} unless ref $g{'route'};
		push @out, \%g;
	};
	if (ref $doc->{'findings'} eq 'ARRAY') {
		$push->($_, $doc->{'route'}) for @{ $doc->{'findings'} };
		return @out;
	}
	if (ref $doc->{'routes'} eq 'ARRAY') {
		for my $r (@{ $doc->{'routes'} }) {
			next unless ref $r eq 'HASH';
			my $route = $r->{'route'} // $r->{'path'} // $r->{'url'} // '';
			for my $f (@{ ref $r->{'findings'} eq 'ARRAY' ? $r->{'findings'} : [] }) {
				$push->($f, $route);
			}
		}
		return @out;
	}
	if (ref $doc->{'pages'} eq 'ARRAY') {
		for my $pg (@{ $doc->{'pages'} }) {
			next unless ref $pg eq 'HASH';
			my $route = $pg->{'route'} // $pg->{'path'} // $pg->{'url'} // $pg->{'key'} // '';
			$push->($_, $route) for @{ ref $pg->{'findings'} eq 'ARRAY' ? $pg->{'findings'} : [] };
			if (ref $pg->{'probe'} eq 'HASH' && ref $pg->{'probe'}{'findings'} eq 'ARRAY') {
				$push->($_, $route) for @{ $pg->{'probe'}{'findings'} };
			}
			if (!ref $pg->{'findings'} && ref $pg->{'rules'} eq 'ARRAY') {
				for my $rule (@{ $pg->{'rules'} }) {
					next unless defined $rule && length "$rule";
					$push->({ rule => "$rule", count => 1,
						detail => 'oracle baseline finding',
						evidence => "recorded rule $rule" }, $route);
				}
			}
		}
		return @out;
	}
	if (ref $doc->{'engines'} eq 'HASH') {
		for my $name (sort keys %{ $doc->{'engines'} }) {
			my $d = $doc->{'engines'}{$name};
			next unless ref $d eq 'HASH' && ref $d->{'findings'} eq 'ARRAY';
			$push->($_, '') for @{ $d->{'findings'} };
			last;
		}
	}
	return @out;
}

sub finish_errors {
	my ($errors) = @_;
	$errors = [ $errors ] unless ref $errors eq 'ARRAY';
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({ ok => JSON::PP::false, errors => $errors }), "\n";
	}
	else {
		print STDERR "charm_gate: error: $_\n" for @$errors;
	}
	exit 2;
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
charm_gate.pl - the promoted Ferwerda Charm landing comparator

  perl scripts/charm_gate.pl --range A..B [--rev REV] [--root DIR] [--baseline FILE]
                             [--findings FILE] [--today YYYY-MM-DD] [--json]
  perl scripts/charm_gate.pl --staged | --worktree | PATH ... [same options]

  --range A..B   judge new/changed lines in the git diff A..B
  --rev REV      read files and qa/ui/charm_baseline.json from this revision
  --staged       judge added/changed lines staged for commit
  --worktree     judge changed lines and untracked files in the working tree
  --baseline FILE  reviewed expiring baseline (default qa/ui/charm_baseline.json)
  --findings FILE  judge an existing Oracle findings report with the same baseline
                   (never launches a browser/UI probe)
  --rules FILE   extra promoted rules from a JSON pack (rule, pattern, flags,
                 anchors, class, detail, fix) - the rule list is meant to grow
                 toward a thousand rules; anchors keep a line cheap (Rule
                   performance in docs/ferwerda-charm-roadmap.md)
  --today DATE   YYYY-MM-DD for baseline expiry (default today)

Promoted blocking rules: no-flat-error-copy, no-corporate-error-copy and
delete-armed-not-dialog (stable error-copy and delete-press rules only;
humor/sarcasm and the rest of the voice corpus stay advisory in
scripts/voice_charm_eval.pl). A delete button never opens a dialog: the first
press arms it red and the second press confirms (jawnosArmDelete in
public/js/manager/dialog.js). Promoted report rules (visual_flat_palette,
copy_help_bloat, low_contrast, focus_not_visible) block new findings from an
existing Oracle findings or oracle_baselines report with the same expiring baseline. New or changed violations are refused;
accepted baseline entries pass with their reason and expiry, and expired entries
never accept a finding. Review or accept with scripts/charm_baseline.pl.

Exit: 0 pass, 1 new violation(s), 2 usage/configuration error.
USAGE
	exit $code;
}
