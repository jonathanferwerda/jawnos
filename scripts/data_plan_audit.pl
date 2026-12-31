#!/usr/bin/env perl
# data_plan_audit.pl - the data-plan registry, audited (read-only).
#
#   perl scripts/data_plan_audit.pl [--days N] [--db PATH] [--json] [--help]
#
# The planner answers a data question from an approved rule: a closed phrase
# pattern plus a typed plan/action stored in __president/data_plan_rules. This
# script reports whether those rules still hold up:
#
#   a. every live rule (name, kind, priority, confidence, words, format,
#      examples, review date, source) and whether data_plan_rule_validate still
#      accepts it - a table/column/period that moved is named, not guessed;
#   b. every example: does the matcher pick THIS rule, and does the planner
#      resolve the fields the example expects (a broken example is reported);
#   c. conflicts: two rules that tie on an example;
#   d. expired rules and rules whose review_after is within seven days;
#   e. hits and misses from the recent guide_turn ledger: a turn whose model is
#      `rule:<name>` is a hit; a question that matches a rule's words/pattern but
#      was answered off the deterministic paths is a rule_miss candidate; a
#      failed turn close to an example is a correction_candidate. Only the
#      person's question text is printed, capped.
#
# Strictly read-only: the database is opened with PRAGMA query_only = 1 and the
# script never writes a row, a setting or a file. A rule-driven turn records
# `rule:<name>` in its model, so the ledger is the hit/miss telemetry and no
# per-turn counter write is needed.
#
# Exit 0 when the audit ran (findings are not failures), 2 on usage/setup errors.
use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use lib "$Bin/../lib";

use File::Spec ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Mojo::JSON ();
use JawnOS::DB;

# CLI text is arbitrary Unicode (decoded JSON, question text, em dashes); the
# encoding layer encodes character strings on the way out instead of warning
# Wide character in print.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $ROOT = File::Spec->rel2abs("$Bin/..");

# ---- command line -----------------------------------------------------------

my %opt;
GetOptions(
	\%opt, 'days=i', 'db=s', 'json', 'help|h',
) or usage(2);
usage(0) if $opt{'help'};

my $DAYS = defined $opt{'days'} ? $opt{'days'} : 7;
if ($DAYS < 1) {
	print STDERR "data plan audit: --days wants a positive number of days\n";
	exit 2;
}
my $DB_PATH = defined $opt{'db'} && length $opt{'db'}
	? $opt{'db'} : './database/jawnos.db';
$DB_PATH = File::Spec->rel2abs($DB_PATH)
	unless File::Spec->file_name_is_absolute($DB_PATH);
unless (-e $DB_PATH) {
	print STDERR "data plan audit: no database at $DB_PATH - run this from the house's own tree\n";
	exit 2;
}

# ---- the code under test ----------------------------------------------------
# The real modules by name (no subroutines.pl, which wants a config.json), plus
# the domain loader so a name in the map is the same function the app calls.
eval {
	require JawnOS::Domain::Loader;
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Render;
	require JawnOS::Domain::Device2;
	require JawnOS::Domain::Clock;
	require JawnOS::Domain::Appointment2;
	require JawnOS::Domain::Format;
	require JawnOS::Domain::Guide;
	require JawnOS::Domain::Name;
	require JawnOS::Domain::DataCatalog;
	require JawnOS::Domain::DataQuery;
	require JawnOS::Domain::DataPlanRegistry;
	require "$ROOT/perl/help.pl";
	1;
} or do {
	my $error = $@ || 'unknown load error';
	print STDERR "data plan audit: could not load the app modules: $error\n";
	exit 2;
};

# The database helpers read through database_grabber; point every one of them at
# the requested file, read-only. device_setter is only a fallback (every rule
# read names device 'all'), but a value keeps a settings lookup from reaching for
# config.
my $ADAPTER = JawnOS::DB->new(dbfile => $DB_PATH);
my $SQL = $ADAPTER->sqlite;
my $DB = $ADAPTER;
unless (eval { $DB->query('PRAGMA query_only = 1'); 1 }) {
	print STDERR "data plan audit: could not open $DB_PATH read-only\n";
	exit 2;
}
{
	no warnings 'once';
	no warnings 'redefine';
	*subs::database_grabber = sub { return ($DB, $DB_PATH, $SQL) };
	*subs::device_setter = sub { 'computer' } unless defined &subs::device_setter;
}

my $NOW = eval { subs::rightNow() };
$NOW = time * 1000 unless defined $NOW && $NOW =~ /^\d+$/;
my $SOON = $NOW + 7 * 86400 * 1000;
my $SINCE = $NOW - $DAYS * 86400 * 1000;

# ---- reading the rules ------------------------------------------------------

# Both live sources: the synced setting (the live list) and merged agent_tools
# plan rows (the review record whose settings pull may not have arrived). A name
# seen in the setting wins, exactly as data_plan_rules_active decides.
sub read_rule_entries {
	my @entries;
	my %seen;
	my $raw = eval {
		subs::setting_grabber({ app => '__president', setting => 'data_plan_rules', device => 'all' })
	};
	my $list = defined $raw && length $raw ? eval { Mojo::JSON::decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	for my $entry (@{$list}) {
		next unless ref $entry eq 'HASH';
		next if $seen{ $entry->{'name'} // '' }++;
		push @entries, { origin => 'setting', rule => $entry };
	}
	my $rows = eval { subs::db_select('agent_tools', undef, { kind => 'plan', status => 'merged' }) };
	my $all = eval { $rows ? $rows->hashes : [] } || [];
	for my $row (@{$all}) {
		next unless ref $row eq 'HASH';
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $spec = eval { Mojo::JSON::decode_json($row->{'spec'} // '') };
		next unless ref $spec eq 'HASH';
		next if $seen{ $spec->{'name'} // '' }++;
		$spec->{'spec_hash'} = $row->{'spec_hash'} if defined $row->{'spec_hash'};
		push @entries, { origin => 'agent_tools', rule => $spec };
	}
	return \@entries;
}

# Validate one raw entry the way the matcher will: strip the stored hash, run
# the closed validator, then compare the recomputed hash with the stored one.
sub inspect_entry {
	my ($entry) = @_;
	my $rule = $entry->{'rule'} || {};
	my $stored_hash = $rule->{'spec_hash'};
	my %copy = %{$rule};
	delete $copy{'spec_hash'};
	my $check = eval { subs::data_plan_rule_validate(\%copy) };
	my $valid = (ref $check eq 'HASH' && $check->{'ok'}) ? 1 : 0;
	my %out = (
		name         => $rule->{'name'} // '',
		origin       => $entry->{'origin'},
		valid        => $valid,
		hash_ok      => 1,
		expired      => 0,
		review_soon  => 0,
		kind         => $rule->{'kind'},
		priority     => $rule->{'priority'},
		confidence   => $rule->{'confidence'},
		words        => $rule->{'words'},
		format       => $rule->{'format'},
		examples     => $rule->{'examples'},
		review_after => $rule->{'review_after'},
		source       => $rule->{'source'},
	);
	if (!$valid) {
		$out{'error'} = $check ? ($check->{'error'} // 'invalid') : ($@ || 'validation_died');
		return \%out;
	}
	my $spec = $check->{'spec'};
	$out{'spec'} = $spec;
	for my $key (qw(kind priority confidence words format examples review_after source)) {
		$out{$key} = $spec->{$key} if defined $spec->{$key};
	}
	if (defined $stored_hash && length $stored_hash && $stored_hash ne $check->{'hash'}) {
		# The planner skips a drifted hash; report it instead of trusting it.
		$out{'hash_ok'} = 0;
		$out{'error'} = 'hash_mismatch';
	}
	if (defined $out{'review_after'} && $out{'review_after'} =~ /^\d+$/) {
		$out{'expired'} = 1 if $out{'review_after'} < $NOW;
		$out{'review_soon'} = 1
			if $out{'review_after'} >= $NOW && $out{'review_after'} <= $SOON;
		$out{'review_date'} = audit_date($out{'review_after'});
	}
	return \%out;
}

# ---- matching the examples --------------------------------------------------

# Recursive loose equality: a numeric string and a number are the same value,
# which is what SQLite hands back for an id or a count.
sub value_equal {
	my ($want, $have) = @_;
	if (ref $want eq 'HASH') {
		return 0 unless ref $have eq 'HASH';
		for my $key (keys %{$want}) {
			return 0 unless value_equal($want->{$key}, $have->{$key});
		}
		return 1;
	}
	if (ref $want eq 'ARRAY') {
		return 0 unless ref $have eq 'ARRAY' && @{$want} == @{$have};
		for my $i (0 .. $#{$want}) {
			return 0 unless value_equal($want->[$i], $have->[$i]);
		}
		return 1;
	}
	return 0 unless defined $have;
	return 0 if ref $have;
	if ($want =~ /\A-?\d+(?:\.\d+)?\z/ && $have =~ /\A-?\d+(?:\.\d+)?\z/) {
		return $want == $have ? 1 : 0;
	}
	return "$want" eq "$have" ? 1 : 0;
}

# Flatten a planner result to the fields an example can name: a money action
# exposes { action, <params> }; a data plan is the plan itself.
sub result_fields {
	my ($result) = @_;
	return undef unless ref $result eq 'HASH';
	if (($result->{'action'} // '') eq 'money') {
		return { action => 'money', %{ ref $result->{'params'} eq 'HASH' ? $result->{'params'} : {} } };
	}
	return $result->{'plan'} if ref $result->{'plan'} eq 'HASH';
	return undef;
}

sub example_matches {
	my ($expect, $fields) = @_;
	return (0, 'the planner returned no plan or action') unless ref $fields eq 'HASH';
	for my $key (sort keys %{ $expect || {} }) {
		return (0, "$key expected '$expect->{$key}'")
			unless value_equal($expect->{$key}, $fields->{$key});
	}
	return (1);
}

# ---- the audit --------------------------------------------------------------

sub audit {
	my @findings;
	my @rules;
	my @active;

	for my $entry (@{ read_rule_entries() }) {
		my $info = inspect_entry($entry);
		push @rules, $info;
		if (!$info->{'valid'}) {
			push @findings, {
				type   => 'invalid_rule',
				rule   => $info->{'name'},
				origin => $info->{'origin'},
				error  => $info->{'error'},
			};
			next;
		}
		if (!$info->{'hash_ok'}) {
			push @findings, {
				type   => 'hash_mismatch',
				rule   => $info->{'name'},
				origin => $info->{'origin'},
			};
			next;
		}
		if ($info->{'expired'}) {
			push @findings, {
				type         => 'expired',
				rule         => $info->{'name'},
				review_after => $info->{'review_after'},
				review_date  => $info->{'review_date'},
			};
			next;
		}
		if ($info->{'review_soon'}) {
			push @findings, {
				type         => 'review_soon',
				rule         => $info->{'name'},
				review_after => $info->{'review_after'},
				review_date  => $info->{'review_date'},
			};
		}
		push @active, $info;
	}

	my ($checked, @conflict_seen);
	for my $info (@active) {
		my $spec = $info->{'spec'};
		for my $example (@{ $spec->{'examples'} || [] }) {
			next unless ref $example eq 'HASH';
			my $question = $example->{'question'} // '';
			next unless length $question;
			$checked++;
			my $match = eval { subs::data_plan_rule_match($question) };
			if (ref $match eq 'HASH' && ref $match->{'conflict'} eq 'ARRAY') {
				my @names = map { $_->{'name'} // '' } @{ $match->{'conflict'} };
				my $key = join("\0", $question, sort @names);
				unless (grep { $_ eq $key } @conflict_seen) {
					push @conflict_seen, $key;
					push @findings, {
						type     => 'conflict',
						question => audit_excerpt($question),
						rules    => [ sort @names ],
					};
				}
				next;
			}
			if (!(ref $match eq 'HASH' && ref $match->{'rule'} eq 'HASH')) {
				push @findings, {
					type     => 'example_mismatch',
					rule     => $info->{'name'},
					question => audit_excerpt($question),
					detail   => 'no rule matched the example',
				};
				next;
			}
			my $winner = $match->{'rule'}{'name'} // '';
			if ($winner ne $info->{'name'}) {
				push @findings, {
					type     => 'example_mismatch',
					rule     => $info->{'name'},
					question => audit_excerpt($question),
					detail   => "matched '$winner' instead",
				};
				next;
			}
			my $plan = eval { subs::data_plan_rule_plan($question) };
			my ($ok, $diff) = example_matches($example->{'expect'}, result_fields($plan));
			unless ($ok) {
				push @findings, {
					type     => 'example_mismatch',
					rule     => $info->{'name'},
					question => audit_excerpt($question),
					detail   => $diff,
				};
			}
		}
	}

	# ---- correction evidence from the turn ledger ---------------------------
	my @allowed_path = qw(data fast intent cache);
	my %allowed = map { $_ => 1 } @allowed_path;
	my %failed_outcome = map { $_ => 1 } qw(failed undone ignored repeated unverified);
	my $turns = eval {
		subs::db_query(
			q{select uuid, timestamp, question, path, model, outcome, action_ok from guide_turn
			  where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?
			  order by cast(timestamp as integer) desc limit 200},
			$SINCE, $NOW,
		)->hashes->to_array;
	};
	$turns = [] unless ref $turns eq 'ARRAY';
	my (%miss_seen, %correction_seen, %rule_hits, %rule_misses);
	for my $row (@{$turns}) {
		next unless ref $row eq 'HASH';
		my $question = $row->{'question'} // '';
		next unless length $question;
		my $norm = normalize_question($question);
		my $path = lc($row->{'path'} // '');
		my $on_data_path = $allowed{$path} ? 1 : 0;
		# A rule-driven turn records `rule:<name>` in the turn's model, so the
		# audit can count hits from the ledger without a second write per turn.
		my $model = $row->{'model'} // '';
		$rule_hits{$1}++ if $model =~ /^rule:(.+)$/;

		my $match = eval { subs::data_plan_rule_match($question) };
		my $winner = (ref $match eq 'HASH' && ref $match->{'rule'} eq 'HASH')
			? ($match->{'rule'}{'name'} // '') : '';
		my %conflict = map { ($_->{'name'} // '') => 1 }
			(ref $match eq 'HASH' && ref $match->{'conflict'} eq 'ARRAY'
				? @{ $match->{'conflict'} } : ());

		my $outcome = lc($row->{'outcome'} // '');
		my $failed = ($failed_outcome{$outcome} ? 1 : 0)
			|| (($row->{'action_ok'} // '') eq '0' ? 1 : 0);

		for my $info (@active) {
			my $name = $info->{'name'};
			my $spec = $info->{'spec'};
			my $hit = ($winner eq $name || $conflict{$name}) ? 1 : 0;
			unless ($hit) {
				for my $word (@{ $spec->{'words'} || [] }) {
					next unless defined $word && length $word;
					if (has_phrase($norm, $word)) {
						$hit = 1;
						last;
					}
				}
			}
			next unless $hit;

			my $excerpt = audit_excerpt($question);
			if (!$on_data_path) {
				$rule_misses{$name}++;
				my $key = join("\0", $name, $norm);
				unless ($miss_seen{$key}++) {
					push @findings, {
						type     => 'rule_miss',
						rule     => $name,
						question => $excerpt,
						path     => ($path || 'none'),
					};
				}
			}
			if ($failed) {
				for my $example (@{ $spec->{'examples'} || [] }) {
					next unless ref $example eq 'HASH';
					next unless question_close($question, $example->{'question'});
					my $key = join("\0", $name, $norm);
					unless ($correction_seen{$key}++) {
						push @findings, {
							type     => 'correction_candidate',
							rule     => $name,
							question => $excerpt,
							path     => ($path || 'none'),
							outcome  => ($outcome || 'failed'),
						};
					}
					last;
				}
			}
		}
	}

	# Hits and misses are the ledger's own count; a miss is a question whose
	# words reach the rule but whose turn did not run it.
	for my $info (@active) {
		$info->{'hits'}   = $rule_hits{ $info->{'name'} } // 0;
		$info->{'misses'} = $rule_misses{ $info->{'name'} } // 0;
	}

	my %count;
	$count{ $_->{'type'} }++ for @findings;
	return {
		generated_at   => time,
		days           => $DAYS,
		database       => $DB_PATH,
		read_only      => 1,
		now            => $NOW,
		rule_count     => scalar @rules,
		active_count   => scalar @active,
		examples       => $checked,
		turns_read     => scalar @{$turns},
		rules          => [ map { { %{$_} } } @rules ],
		findings       => \@findings,
		summary        => {
			rules                => scalar @rules,
			active               => scalar @active,
			invalid              => ($count{'invalid_rule'} || 0),
			hash_mismatch        => ($count{'hash_mismatch'} || 0),
			expired              => ($count{'expired'} || 0),
			review_soon          => ($count{'review_soon'} || 0),
			examples             => $checked,
			example_mismatch     => ($count{'example_mismatch'} || 0),
			conflict             => ($count{'conflict'} || 0),
			rule_hits            => scalar(grep { ($_->{'hits'} // 0) > 0 } @active),
			rule_misses          => ($count{'rule_miss'} || 0),
			correction_candidate => ($count{'correction_candidate'} || 0),
		},
	};
}

# ---- small helpers ----------------------------------------------------------

sub normalize_question {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9']+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub has_phrase {
	my ($text, $phrase) = @_;
	return 0 unless defined $text && defined $phrase && length $phrase;
	return $text =~ /(?<![a-z0-9])\Q$phrase\E(?![a-z0-9])/ ? 1 : 0;
}

sub audit_excerpt {
	my ($text, $cap) = @_;
	$cap = 160 unless defined $cap && $cap > 0;
	return '' unless defined $text && length $text;
	my $s = "$text";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s = substr($s, 0, $cap) . '...' if length($s) > $cap;
	return $s;
}

sub audit_date {
	my ($ms) = @_;
	return '' unless defined $ms && $ms =~ /^\d+$/;
	my $zone = eval { subs::clock_zone_house() } // 'UTC';
	my $text = eval { subs::clock_zone_text($ms, $zone, '%Y-%m-%d') };
	return defined $text ? $text : '';
}

sub question_tokens {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^a-z0-9\s]//g;
	my %seen;
	return [ grep { length($_) > 2 && !$seen{$_}++ } split /\s+/, $s ];
}

# A cheap lexical closeness: the Jaccard overlap of the content words. Two
# phrasings of the same question share most words; a different question does not.
sub question_close {
	my ($a, $b) = @_;
	my %left = map { $_ => 1 } @{ question_tokens($a) };
	my %right = map { $_ => 1 } @{ question_tokens($b) };
	return 0 unless %left && %right;
	my $shared = grep { $right{$_} } keys %left;
	my $union = keys(%left) + keys(%right) - $shared;
	return $union ? ($shared / $union >= 0.6 ? 1 : 0) : 0;
}

# ---- printing ---------------------------------------------------------------

sub print_report {
	my ($report) = @_;
	printf "DATA PLAN AUDIT (%d days, %s)\n", $report->{'days'}, $report->{'database'};
	printf "rules: %d (%d active); examples: %d checked; turns: %d read\n",
		$report->{'summary'}{'rules'}, $report->{'summary'}{'active'},
		$report->{'summary'}{'examples'}, $report->{'turns_read'};

	print "\nrules:\n";
	for my $rule (@{ $report->{'rules'} }) {
		my $state = !$rule->{'valid'} ? 'INVALID:' . ($rule->{'error'} // '')
			: !$rule->{'hash_ok'} ? 'HASH-MISMATCH'
			: $rule->{'expired'} ? 'EXPIRED'
			: $rule->{'review_soon'} ? 'REVIEW-SOON'
			: 'ok';
		printf "  %-28s %-8s prio=%-3s conf=%-4s %s\n",
			$rule->{'name'}, $rule->{'kind'} // '',
			defined $rule->{'priority'} ? $rule->{'priority'} : '-',
			defined $rule->{'confidence'} ? $rule->{'confidence'} : '-',
			$state;
		my @words = @{ ref $rule->{'words'} eq 'ARRAY' ? $rule->{'words'} : [] };
		print '      words: ', join(' | ', @words), "\n" if @words;
		print '      format: ', ($rule->{'format'} // ''), "\n"
			if defined $rule->{'format'} && length $rule->{'format'};
		print '      review: ', ($rule->{'review_date'} // $rule->{'review_after'} // 'none'),
			"\n" if defined $rule->{'review_after'};
		print '      hits: ', ($rule->{'hits'} // 0), ', misses: ', ($rule->{'misses'} // 0), "\n"
			if defined $rule->{'hits'} || defined $rule->{'misses'};
		for my $example (@{ ref $rule->{'examples'} eq 'ARRAY' ? $rule->{'examples'} : [] }) {
			next unless ref $example eq 'HASH';
			print '      example: ', audit_excerpt($example->{'question'}, 100), "\n";
		}
	}

	my @findings = @{ $report->{'findings'} };
	if (@findings) {
		print "\nfindings:\n";
		for my $finding (@findings) {
			my $type = $finding->{'type'} // '?';
			if ($type eq 'conflict') {
				print "  conflict: ", ($finding->{'question'} // ''), ' -> ',
					join(', ', @{ $finding->{'rules'} || [] }), "\n";
			}
			elsif ($type eq 'expired' || $type eq 'review_soon') {
				print "  $type: ", ($finding->{'rule'} // ''), ' (',
					($finding->{'review_date'} // $finding->{'review_after'} // ''), ")\n";
			}
			elsif ($type eq 'example_mismatch') {
				print "  example_mismatch: ", ($finding->{'rule'} // ''), ': ',
					($finding->{'question'} // ''), ' (', ($finding->{'detail'} // ''), ")\n";
			}
			elsif ($type eq 'rule_miss' || $type eq 'correction_candidate') {
				print "  $type: ", ($finding->{'rule'} // ''), ': ',
					($finding->{'question'} // ''), ' [path=', ($finding->{'path'} // ''), "]\n";
			}
			else {
				print "  $type: ", ($finding->{'rule'} // ''), ' (', ($finding->{'error'} // ''), ")\n";
			}
		}
	}
	else {
		print "\nno findings.\n";
	}

	my $summary = $report->{'summary'};
	print "\nsummary: ", join(', ',
		map { $_ . '=' . $summary->{$_} }
		grep { $summary->{$_} }
		qw(invalid hash_mismatch expired review_soon example_mismatch conflict rule_misses correction_candidate)
	), "\n" if grep { $summary->{$_} }
		qw(invalid hash_mismatch expired review_soon example_mismatch conflict rule_misses correction_candidate);
	print "done - nothing written.\n";
	return;
}

sub usage {
	my ($code) = @_;
	my $text = <<'USAGE';
data_plan_audit.pl - the data-plan registry, audited (read-only)

  perl scripts/data_plan_audit.pl [--days N] [--db PATH] [--json] [--help]

  --days N    how many calendar days of guide_turn to read (default 7)
  --db PATH   the database to read (default ./database/jawnos.db)
  --json      print the same report as one JSON object
  --help      this text

Reports each live rule and whether it still validates, each example's match and
resolved fields, conflicting rules, expired/review-soon rules, and rule_miss /
correction_candidate evidence from recent guide_turn rows. Opens the database
with PRAGMA query_only = 1 and writes nothing. There is no per-turn hit/miss
write yet: this audit is the telemetry.
USAGE
	my $fh = $code ? \*STDERR : \*STDOUT;
	print $fh $text;
	exit $code;
}

# ---- main -------------------------------------------------------------------

my $report = audit();

if ($opt{'json'}) {
	print JSON::PP->new->canonical->pretty->encode($report), "\n";
}
else {
	print_report($report);
}

exit 0;
