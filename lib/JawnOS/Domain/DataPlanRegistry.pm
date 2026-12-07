package subs;

# DataPlanRegistry: a phrase -> typed plan rule as data.
#
# The Guide's data questions are answered by a plan (a typed DataQuery read or a
# read-only money action). The phrase -> plan mappings used to live only in
# perl/help.pl; this module makes the common ones data: a closed JSON rule a
# person approves in Configure -> Agent Tools, stored in the synced setting
# __president/data_plan_rules. No regex, no SQL and no eval reach a rule; the
# pattern is a closed word list and the plan is checked against DataCatalog and
# DataQuery::data_query_sql before anything can answer with it.
#
# The shared seam (both the planner and AgentTools use it):
#   data_plan_rule_validate($rule)   -> { ok, spec, hash, error }
#   data_plan_rule_hash($rule)       -> lowercase hex SHA-256 of canonical JSON
#   data_plan_rules_active(%opts)    -> [ approved, unexpired rule hashes ]
#   data_plan_rule_match($q, %opts)  -> winner/conflict/undef   (matcher)
#   data_plan_rule_plan($q, %opts)   -> planner-shaped result    (match + apply)
#   data_plan_format($fmt, $v, %opts)-> { say, final => 1 }      (formatter)
#
# This file's first half (validate/hash/active) is the safety boundary and is
# complete; the matcher/planner/formatter half is filled by the registry change
# and its tests. A rule is data: the merged agent_tools row is the review record
# and the synced setting is the live list.
use strict;
use warnings;
use utf8;

use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Mojo::JSON qw(decode_json);

# The closed vocabularies. A rule that names anything else is refused by name.
my %DATA_PLAN_RULE_KEY = map { $_ => 1 }
	qw(name words pattern kind data action format examples priority confidence
	read_only review_after source requested_turn notes);
my %DATA_PLAN_RULE_PATTERN_KEY = map { $_ => 1 } qw(all any none slots);
my %DATA_PLAN_RULE_KIND = map { $_ => 1 } qw(data action);
my %DATA_PLAN_RULE_FORMAT = map { $_ => 1 }
	qw(count duration date time_of_day money_speech rows);
my %DATA_PLAN_RULE_SLOT_TYPE = map { $_ => 1 } qw(string number date period);
my %DATA_PLAN_RULE_SLOT_FROM = map { $_ => 1 } qw(quoted app vendor period);
my %DATA_PLAN_RULE_METRIC = map { $_ => 1 }
	qw(count rows sum avg min max duration);
# The periods perl/help.pl can turn into bounds. A rule may not invent one.
my %DATA_PLAN_RULE_PERIOD = map { $_ => 1 } qw(
	today yesterday this_week last_week this_month last_month this_year
	last_year trailing_year since_christmas
);
my %DATA_PLAN_RULE_MONEY_MODE = map { $_ => 1 } qw(spend);

my $DATA_PLAN_RULE_CAP = 200;
my $DATA_PLAN_RULE_EXAMPLES_MAX = 5;
my $DATA_PLAN_RULE_WORDS_MAX = 12;
my $DATA_PLAN_RULE_PHRASES_MAX = 20;

# A rule's phrase list is normalized, so the matcher and the author agree on
# what "in the last year" looks like. The period phrases mirror perl/help.pl's
# @DATA_PLAN_PERIOD, used only when that module is not loaded (the app loads
# it; a matcher unit test may not).
my %DATA_PLAN_RULE_PERIOD_PHRASE = (
	'since last christmas'      => 'since_christmas',
	'since christmas'           => 'since_christmas',
	'in the last year'          => 'trailing_year',
	'over the last year'        => 'trailing_year',
	'in the past year'          => 'trailing_year',
	'over the past year'        => 'trailing_year',
	'in the last 12 months'     => 'trailing_year',
	'in the last twelve months' => 'trailing_year',
	'over the last 12 months'   => 'trailing_year',
	'last twelve months'        => 'trailing_year',
	'last 12 months'            => 'trailing_year',
	'trailing year'             => 'trailing_year',
	'the past year'             => 'trailing_year',
	'past year'                 => 'trailing_year',
	'last week'                 => 'last_week',
	'last month'                => 'last_month',
	'last year'                 => 'last_year',
	'this week'                 => 'this_week',
	'this month'                => 'this_month',
	'this year'                 => 'this_year',
	'yesterday'                 => 'yesterday',
	'today'                     => 'today',
);

# A small stop-word set for an `after:<word>` slot: the tail is trimmed of
# these at both ends so "on the cigarettes please" is "cigarettes". Words that
# can be a real name ("home", "store") are deliberately absent.
my %DATA_PLAN_RULE_STOP = map { $_ => 1 } qw(
	a an the this that these those it its my our your their his her
	all any some every each how what when where which who why many much
	time total altogether overall so far please now
	spend spends spent spending on at for from in of to and or
	did do does have has had was were is are been being
	i me we us you he she they them
	last past next year month week day since over
);

# A tiny process cache for the live list. The key is the raw synced setting
# plus the merged rows' signature, so a changed setting or a newly merged row
# re-reads; nothing here writes. Eight keys is plenty: a turn asks once, and a
# test that changes the setting gets a fresh entry, not a stale one.
my %DATA_PLAN_RULE_CACHE;
my $DATA_PLAN_RULE_CACHE_MAX = 8;

# --- canonical form ----------------------------------------------------------

# Canonical JSON (sorted keys, no whitespace) -> lowercase hex SHA-256. The
# reviewer's pin and the stored spec use this, so drift is a string compare.
sub data_plan_rule_hash {
	my ($data) = @_;
	$data = {} unless defined $data;
	return sha256_hex(JSON::PP->new->canonical->encode($data));
}

# One printable line, optionally bounded. No control characters and no refs.
sub _data_plan_rule_text_ok {
	my ($text, $max) = @_;
	return 0 unless defined $text && !ref $text;
	return 0 if $text =~ /[\x00-\x1f\x7f]/;
	return 0 if defined $max && length($text) > $max;
	return 1;
}

sub _data_plan_rule_name_ok {
	my ($name) = @_;
	return defined $name && !ref $name && $name =~ /^[a-z][a-z0-9_]{1,40}$/ ? 1 : 0;
}

# The matcher compares normalized text on both sides. A phrase is stored in its
# normalized form so the canonical hash does not depend on the author's spacing.
sub _data_plan_rule_normalize_text {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9']+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# --- validation --------------------------------------------------------------

# A rule is a closed JSON object. Returns the cleaned, canonical spec and its
# hash, or a named error. This never touches agent_tools: name uniqueness is the
# caller's concern, so the same validator can check a live setting entry.
sub data_plan_rule_validate {
	my ($rule) = @_;
	return { ok => 0, error => 'rule_not_object' } unless ref $rule eq 'HASH';
	for my $key (sort keys %{$rule}) {
		return { ok => 0, error => "unknown_rule_key:$key" }
			unless $DATA_PLAN_RULE_KEY{$key};
	}

	my $name = $rule->{'name'} // '';
	return { ok => 0, error => 'bad_name' } unless &_data_plan_rule_name_ok($name);

	my $words = $rule->{'words'};
	return { ok => 0, error => 'bad_words' } unless ref $words eq 'ARRAY';
	return { ok => 0, error => 'bad_words' }
		unless @{$words} >= 1 && @{$words} <= $DATA_PLAN_RULE_WORDS_MAX;
	my @clean_words;
	for my $word (@{$words}) {
		return { ok => 0, error => 'bad_words' } unless &_data_plan_rule_text_ok($word, 200);
		my $norm = &_data_plan_rule_normalize_text($word);
		return { ok => 0, error => 'bad_words' } unless length $norm;
		push @clean_words, $norm;
	}

	my $pattern = $rule->{'pattern'};
	return { ok => 0, error => 'bad_pattern' } unless ref $pattern eq 'HASH';
	for my $key (sort keys %{$pattern}) {
		return { ok => 0, error => "unknown_pattern_key:$key" }
			unless $DATA_PLAN_RULE_PATTERN_KEY{$key};
	}
	my %clean_pattern;
	my $hits = 0;
	for my $list (qw(all any none)) {
		next unless defined $pattern->{$list};
		my $phrases = $pattern->{$list};
		return { ok => 0, error => "bad_pattern:$list" } unless ref $phrases eq 'ARRAY';
		return { ok => 0, error => "bad_pattern:$list" } if @{$phrases} > $DATA_PLAN_RULE_PHRASES_MAX;
		my @clean;
		for my $phrase (@{$phrases}) {
			return { ok => 0, error => "bad_pattern:$list" }
				unless &_data_plan_rule_text_ok($phrase, 200);
			my $norm = &_data_plan_rule_normalize_text($phrase);
			return { ok => 0, error => "bad_pattern:$list" } unless length $norm;
			push @clean, $norm;
		}
		$hits += scalar @clean if $list ne 'none';
		$clean_pattern{$list} = \@clean if @clean;
	}
	return { ok => 0, error => 'empty_pattern' } unless $hits;

	my $slots = $pattern->{'slots'};
	if (defined $slots) {
		return { ok => 0, error => 'bad_slots' } unless ref $slots eq 'HASH';
		return { ok => 0, error => 'bad_slots' } if scalar keys %{$slots} > 16;
		my %clean_slots;
		for my $slot (sort keys %{$slots}) {
			return { ok => 0, error => 'bad_slot_name' }
				unless defined $slot && !ref $slot && $slot =~ /^[a-z][a-z0-9_]{0,30}$/;
			my $spec = $slots->{$slot};
			return { ok => 0, error => "bad_slot:$slot" } unless ref $spec eq 'HASH';
			for my $key (sort keys %{$spec}) {
				return { ok => 0, error => "unknown_slot_key:$key" }
					unless $key eq 'type' || $key eq 'required' || $key eq 'from';
			}
			my $type = $spec->{'type'} // 'string';
			return { ok => 0, error => "bad_slot_type:$slot" } unless $DATA_PLAN_RULE_SLOT_TYPE{$type};
			my $required = $spec->{'required'} ? 1 : 0;
			my $from = $spec->{'from'} // 'quoted';
			return { ok => 0, error => "bad_slot_from:$slot" }
				unless &_data_plan_rule_slot_from_ok($from);
			$clean_slots{$slot} = {
				type => $type,
				required => $required,
				from => $from,
			};
		}
		$clean_pattern{'slots'} = \%clean_slots if keys %clean_slots;
	}

	my $kind = $rule->{'kind'} // '';
	return { ok => 0, error => 'bad_kind' } unless $DATA_PLAN_RULE_KIND{$kind};

	my $format = $rule->{'format'} // '';
	return { ok => 0, error => 'bad_format' } unless $DATA_PLAN_RULE_FORMAT{$format};

	return { ok => 0, error => 'not_read_only' } unless $rule->{'read_only'};

	my $priority = $rule->{'priority'};
	$priority = 50 unless defined $priority;
	return { ok => 0, error => 'bad_priority' }
		unless defined $priority && !ref $priority && $priority =~ /^\d+$/ && $priority <= 100;

	my $confidence = $rule->{'confidence'};
	$confidence = 0.9 unless defined $confidence;
	return { ok => 0, error => 'bad_confidence' }
		unless defined $confidence && !ref $confidence
			&& $confidence =~ /^\d+(?:\.\d+)?$/ && $confidence <= 1;

	my $examples = $rule->{'examples'};
	return { ok => 0, error => 'bad_examples' } unless ref $examples eq 'ARRAY';
	return { ok => 0, error => 'bad_examples' }
		unless @{$examples} >= 1 && @{$examples} <= $DATA_PLAN_RULE_EXAMPLES_MAX;
	my @clean_examples;
	for my $example (@{$examples}) {
		return { ok => 0, error => 'bad_example' } unless ref $example eq 'HASH';
		for my $key (sort keys %{$example}) {
			return { ok => 0, error => "unknown_example_key:$key" }
				unless $key eq 'question' || $key eq 'expect';
		}
		my $question = $example->{'question'} // '';
		return { ok => 0, error => 'bad_example_question' }
			unless &_data_plan_rule_text_ok($question, 300) && length($question);
		return { ok => 0, error => 'bad_example_expect' }
			unless ref $example->{'expect'} eq 'HASH';
		push @clean_examples, {
			question => $question,
			expect   => { %{ $example->{'expect'} } },
		};
	}

	my $review_after = $rule->{'review_after'};
	if (defined $review_after) {
		return { ok => 0, error => 'bad_review_after' }
			unless !ref $review_after && $review_after =~ /^\d+$/ && $review_after <= 9_000_000_000_000;
	}
	my $source = $rule->{'source'} // 'guide';
	return { ok => 0, error => 'bad_source' } unless &_data_plan_rule_text_ok($source, 40);
	my $requested_turn = $rule->{'requested_turn'} // '';
	return { ok => 0, error => 'bad_requested_turn' }
		if length($requested_turn) && !&_data_plan_rule_text_ok($requested_turn, 80);
	my $notes = $rule->{'notes'} // '';
	return { ok => 0, error => 'bad_notes' }
		if length($notes) && !&_data_plan_rule_text_ok($notes, 500);

	my %clean = (
		name       => $name,
		words      => \@clean_words,
		pattern    => \%clean_pattern,
		kind       => $kind,
		format     => $format,
		examples   => \@clean_examples,
		priority   => 0 + $priority,
		confidence => 0 + $confidence,
		read_only  => 1,
		source     => $source,
	);
	$clean{'review_after'} = 0 + $review_after if defined $review_after;
	$clean{'requested_turn'} = $requested_turn if length $requested_turn;
	$clean{'notes'} = $notes if length $notes;

	if ($kind eq 'data') {
		my $check = &_data_plan_rule_data_check($rule->{'data'}, $clean_pattern{'slots'} || {});
		return $check unless $check->{'ok'};
		$clean{'data'} = $check->{'plan'};
	}
	else {
		my $check = &_data_plan_rule_action_check($rule->{'action'}, $clean_pattern{'slots'} || {});
		return $check unless $check->{'ok'};
		$clean{'action'} = $check->{'action'};
	}

	my $json = JSON::PP->new->canonical->encode(\%clean);
	return { ok => 1, spec => \%clean, hash => sha256_hex($json), json => $json };
}

sub _data_plan_rule_slot_from_ok {
	my ($from) = @_;
	return 0 unless defined $from && !ref $from && length $from;
	return 1 if $DATA_PLAN_RULE_SLOT_FROM{$from};
	if ($from =~ /^after:(.+)$/) {
		my $word = $1;
		return 0 unless &_data_plan_rule_text_ok($word, 60);
		my @tokens = split ' ', &_data_plan_rule_normalize_text($word);
		return 0 unless @tokens >= 1 && @tokens <= 3;
		return 1;
	}
	return 0;
}

# A slot reference is { slot => 'name' }. Anything else that looks like a ref is
# refused; a bare string/number is a literal the plan is validated with.
sub _data_plan_rule_slot_ref {
	my ($value, $slots) = @_;
	return undef unless ref $value eq 'HASH';
	my @keys = sort keys %{$value};
	return undef unless @keys == 1 && $keys[0] eq 'slot';
	my $name = $value->{'slot'};
	return undef unless defined $name && !ref $name && length $name && $slots->{$name};
	return $name;
}

# Replace every slot reference and the plan's symbolic bounds with a
# type-appropriate placeholder so the plan can be built (never run) and its
# identifiers checked. `{ period => 'this_year' }` and `now` are resolved to real
# instants by the matcher; the probe only needs a value the engine accepts.
sub _data_plan_rule_placeholders {
	my ($value, $slots, $path) = @_;
	$path ||= '';
	if (ref $value eq 'ARRAY') {
		return [ map { &_data_plan_rule_placeholders($_, $slots, $path) } @{$value} ];
	}
	if (ref $value eq 'HASH') {
		my $slot = &_data_plan_rule_slot_ref($value, $slots);
		if (defined $slot) {
			my $type = $slots->{$slot}{'type'} // 'string';
			return 0 + 0 if $type eq 'number';
			# A date/period slot is replaced by a date the engine accepts.
			return '2026-01-01' if $type eq 'date';
			return 'this_year' if $type eq 'period';
			return '__slot__';
		}
		my @keys = sort keys %{$value};
		if (@keys == 1 && $keys[0] eq 'period' && $DATA_PLAN_RULE_PERIOD{ $value->{'period'} // '' }) {
			return '2026-01-01';
		}
		my %copy;
		for my $key (keys %{$value}) {
			$copy{$key} = &_data_plan_rule_placeholders($value->{$key}, $slots, $path . '/' . $key);
		}
		return \%copy;
	}
	return '2026-01-01' if defined $value && !ref $value && $value eq 'now';
	return $value;
}

# Validate the typed read. The identifiers are the catalog's; the build is
# DataQuery's (never executed here). A slot used in the plan must be declared.
sub _data_plan_rule_data_check {
	my ($plan, $slots) = @_;
	return { ok => 0, error => 'missing_data_plan' } unless ref $plan eq 'HASH';
	my $used = &_data_plan_rule_slots_used($plan, $slots);
	return $used unless $used->{'ok'};
	my $table = $plan->{'table'};
	return { ok => 0, error => 'bad_data_table' }
		unless defined $table && !ref $table && length $table;
	my $spec = &subs::data_catalog_table($table);
	return { ok => 0, error => "unknown_table:$table" } unless $spec;
	my $metric = lc($plan->{'metric'} // '');
	return { ok => 0, error => 'bad_data_metric' } unless $DATA_PLAN_RULE_METRIC{$metric};
	my $probe = &_data_plan_rule_placeholders($plan, $slots);
	$probe->{'metric'} = $metric;
	my $built = eval { &subs::data_query_sql($probe) };
	return { ok => 0, error => 'data_build_failed' } unless ref $built eq 'HASH';
	return { ok => 0, error => 'data_build_failed: ' . ($built->{'error'} // 'unknown') }
		unless $built->{'ok'};
	# The probe is what the engine checked; the rule keeps the caller's own
	# references so the matcher can resolve `{ slot => ... }` and `{ period =>
	# ... }` later. Storing the probe would erase both.
	my %stored = %{$plan};
	$stored{'metric'} = $metric;
	return { ok => 1, plan => \%stored };
}

sub _data_plan_rule_action_check {
	my ($action, $slots) = @_;
	return { ok => 0, error => 'missing_action' } unless ref $action eq 'HASH';
	for my $key (sort keys %{$action}) {
		return { ok => 0, error => "unknown_action_key:$key" }
			unless $key eq 'action' || $key eq 'mode' || $key eq 'period' || $key eq 'vendor';
	}
	my $name = $action->{'action'} // '';
	return { ok => 0, error => 'bad_action' } unless $name eq 'money';
	my $mode = $action->{'mode'} // '';
	return { ok => 0, error => 'bad_action_mode' } unless $DATA_PLAN_RULE_MONEY_MODE{$mode};
	my $period = $action->{'period'} // '';
	return { ok => 0, error => 'bad_action_period' }
		unless defined $period && !ref $period && $DATA_PLAN_RULE_PERIOD{$period};
	my %clean = (action => 'money', mode => $mode, period => $period);
	my $vendor = $action->{'vendor'};
	if (defined $vendor) {
		my $slot = &_data_plan_rule_slot_ref($vendor, $slots);
		if (defined $slot) {
			$clean{'vendor'} = { slot => $slot };
		}
		elsif (!ref $vendor && &_data_plan_rule_text_ok($vendor, 200) && length $vendor) {
			$clean{'vendor'} = $vendor;
		}
		else {
			return { ok => 0, error => 'bad_action_vendor' };
		}
	}
	return { ok => 1, action => \%clean };
}

# Every slot referenced by a plan/action must be declared in pattern.slots.
sub _data_plan_rule_slots_used {
	my ($value, $slots, $seen) = @_;
	$seen ||= {};
	if (ref $value eq 'ARRAY') {
		for my $item (@{$value}) {
			my $bad = &_data_plan_rule_slots_used($item, $slots, $seen);
			return $bad unless $bad->{'ok'};
		}
		return { ok => 1 };
	}
	if (ref $value eq 'HASH') {
		if (exists $value->{'slot'}) {
			my $name = $value->{'slot'};
			return { ok => 0, error => 'undeclared_slot' }
				unless defined $name && !ref $name && $slots->{$name};
			$seen->{$name} = 1;
			return { ok => 1 };
		}
		for my $key (keys %{$value}) {
			my $bad = &_data_plan_rule_slots_used($value->{$key}, $slots, $seen);
			return $bad unless $bad->{'ok'};
		}
	}
	return { ok => 1 };
}

# --- the live list -----------------------------------------------------------

# The approved rules. The synced setting is the live list; a merged agent_tools
# row whose settings pull has not arrived is read too (the same rule the bindings
# follow), so a plan approved on one machine answers on the next. Expired and
# disabled rules are skipped; a drifted hash is skipped rather than trusted.
sub data_plan_rules_active {
	my (%opts) = @_;
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my @rules;
	my %seen;
	my $raw = eval {
		&subs::setting_grabber({ app => '__president', setting => 'data_plan_rules', device => 'all' })
	};
	my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	for my $entry (@{$list}) {
		next unless ref $entry eq 'HASH';
		my $live = &_data_plan_rule_live($entry, $now, $opts{'include_expired'});
		next unless $live;
		$seen{ $live->{'name'} } = 1;
		push @rules, $live;
	}
	my $rows = eval { &subs::db_select('agent_tools', undef, { kind => 'plan', status => 'merged' }) };
	my $all = eval { $rows ? $rows->hashes : [] } || [];
	for my $row (@{$all}) {
		next unless ref $row eq 'HASH';
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $spec = eval { decode_json($row->{'spec'} // '') };
		next unless ref $spec eq 'HASH';
		next if $seen{ $spec->{'name'} // '' }++;
		my $live = &_data_plan_rule_live($spec, $now, $opts{'include_expired'});
		push @rules, $live if $live;
	}
	@rules = sort {
		($b->{'priority'} // 0) <=> ($a->{'priority'} // 0)
			|| ($a->{'name'} // '') cmp ($b->{'name'} // '')
	} @rules;
	splice @rules, $DATA_PLAN_RULE_CAP if @rules > $DATA_PLAN_RULE_CAP;
	return \@rules;
}

# One entry, cleaned and checked. undef when it is not a usable rule (bad shape,
# disabled, expired, or a stored hash that no longer matches its spec).
sub _data_plan_rule_live {
	my ($entry, $now, $include_expired) = @_;
	return undef if $entry->{'disabled'};
	my $stored_hash = $entry->{'spec_hash'};
	my %rule = %{$entry};
	delete $rule{'spec_hash'};
	my $valid = &data_plan_rule_validate(\%rule);
	return undef unless $valid->{'ok'};
	my $spec = $valid->{'spec'};
	return undef if defined $stored_hash && length $stored_hash
		&& $stored_hash ne $valid->{'hash'};
	if (!$include_expired && defined $spec->{'review_after'} && $spec->{'review_after'} < $now) {
		return undef;
	}
	return $spec;
}

# --- matcher / planner / formatter ------------------------------------------

sub _data_plan_rule_now {
	my $now = eval { &subs::rightNow() };
	return (defined $now && $now =~ /^\d+$/) ? $now : time * 1000;
}

# A phrase stands on its own: "year" does not fire inside "yearly".
sub _data_plan_rule_match_text {
	my ($text, $phrase) = @_;
	return 0 unless defined $text && defined $phrase && length $phrase;
	return $text =~ /(?<![a-z0-9])\Q$phrase\E(?![a-z0-9])/ ? 1 : 0;
}

# Remove the phrases the question actually used, longest first, then drop a
# dangling connector so "last 12 months" does not leave an "in the" that the
# vendor reader takes for a second preposition. This mirrors money_spend_plan.
sub _data_plan_rule_strip {
	my ($text, @phrases) = @_;
	return '' unless defined $text && length $text;
	my %seen;
	my @long = sort { length($b) <=> length($a) || $a cmp $b }
		grep { defined $_ && length $_ && !$seen{$_}++ } @phrases;
	for my $phrase (@long) {
		$text =~ s/(?<![a-z0-9])\Q$phrase\E(?![a-z0-9])/ /g;
	}
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	1 while $text =~ s/\s+(?:in|the|over|of|for)\s*$//;
	return $text;
}

# The period the question names, as the help planner reads it. Falls back to
# the closed local table when perl/help.pl is not loaded.
sub _data_plan_rule_period {
	my ($norm, $question) = @_;
	my $period = eval { &help::_data_plan_period($norm, $question) };
	if (ref $period eq 'HASH' && defined $period->{'name'} && length $period->{'name'}) {
		return { name => $period->{'name'}, phrase => $period->{'phrase'} // '' };
	}
	my @hit = grep { &_data_plan_rule_match_text($norm, $_) } keys %DATA_PLAN_RULE_PERIOD_PHRASE;
	return undef unless @hit;
	my $name;
	my @trailing = grep { $DATA_PLAN_RULE_PERIOD_PHRASE{$_} eq 'trailing_year' } @hit;
	if (@trailing) {
		$name = 'trailing_year';
		@hit = @trailing;
	}
	my ($phrase) = sort { length($b) <=> length($a) || $a cmp $b } @hit;
	$name //= $DATA_PLAN_RULE_PERIOD_PHRASE{$phrase};
	return { name => $name, phrase => $phrase };
}

# A quoted span in the raw question, if any.
sub _data_plan_rule_quoted {
	my ($question) = @_;
	return undef unless defined $question && length $question;
	for my $pattern (
		'"([^"]{1,200})"',
		"'([^']{1,200})'",
		"\x{201c}([^\x{201d}]{1,200})\x{201d}",
		"\x{2018}([^\x{2019}]{1,200})\x{2019}",
	) {
		next unless $question =~ /$pattern/;
		my $value = $1;
		$value =~ s/^\s+|\s+$//g;
		return length $value ? $value : undef;
	}
	return undef;
}

# The app the residual text names. The help planner's own resolver is the
# authority; a single-token residual gets one direct try first.
sub _data_plan_rule_app {
	my ($text, %opts) = @_;
	return undef unless defined $text && length $text;
	my $app = eval { &help::_data_plan_app_from_text($text) };
	return $app if defined $app && length $app;
	if ($text =~ /^[a-z0-9'_-]+$/) {
		my $one = eval { &help::_data_plan_app_resolve($text) };
		return $one if defined $one && length $one;
	}
	my $window = $opts{'app'} // $opts{'window_app'};
	if (defined $window && length $window
		&& (&_data_plan_rule_match_text($text, 'this app')
			|| &_data_plan_rule_match_text($text, 'here'))) {
		return $window;
	}
	return undef;
}

# The vendor cleanup money_spend_plan uses: articles and totals words dropped,
# a second preposition means the vendor is not one clear name.
sub _data_plan_rule_vendor_clean {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my $v = $text;
	$v =~ s/\b(?:the|my|our|a|an)\b//g;
	$v =~ s/\b(?:total|altogether|all together|overall|in total|so far)\b//g;
	$v =~ s/\s+(?:please|now|right now)$//;
	$v =~ s/\s+/ /g;
	$v =~ s/^\s+|\s+$//g;
	return undef if $v =~ /\b(?:on|at|for|from|in)\b/;
	my @words = grep { length } split /\s+/, $v;
	my %junk = map { $_ => 1 } qw(this that these those it all everything anything stuff things);
	@words = grep { !$junk{$_} } @words;
	$v = join(' ', @words);
	return length $v ? $v : undef;
}

# The text after a closed word, trimmed of stop words at both ends.
sub _data_plan_rule_after {
	my ($text, $word) = @_;
	return undef unless defined $text && defined $word && length $word;
	$word = &_data_plan_rule_normalize_text($word);
	return undef unless length $word;
	my ($tail) = $text =~ /(?<![a-z0-9])\Q$word\E(?![a-z0-9])(.*)$/;
	return undef unless defined $tail;
	my @tokens = split ' ', $tail;
	splice(@tokens, 0, 1) while @tokens && $DATA_PLAN_RULE_STOP{$tokens[0]};
	pop @tokens while @tokens && $DATA_PLAN_RULE_STOP{$tokens[-1]};
	return undef unless @tokens;
	return join(' ', @tokens);
}

# One slot's value, or undef. A required slot that is undef makes its rule
# ineligible; `_data_plan_rule_evaluate` decides that.
sub _data_plan_rule_slot_value {
	my ($name, $spec, $norm, $question, $matched, %opts) = @_;
	my $from = $spec->{'from'} // 'quoted';
	my $value;
	if ($from eq 'quoted') {
		$value = &_data_plan_rule_quoted($question);
	}
	elsif ($from eq 'app') {
		my $residual = &_data_plan_rule_strip($norm, @{$matched});
		$value = &_data_plan_rule_app($residual, %opts);
	}
	elsif ($from eq 'period') {
		my $period = &_data_plan_rule_period($norm, $question);
		$value = $period->{'name'} if $period;
	}
	elsif ($from eq 'vendor') {
		my $residual = &_data_plan_rule_strip($norm, @{$matched});
		if ($residual =~ /(?<![a-z0-9])(?:on|at|for|from)\s+(.+)$/) {
			$value = &_data_plan_rule_vendor_clean($1);
		}
	}
	elsif ($from =~ /^after:(.+)$/) {
		my $word = $1;
		my $residual = &_data_plan_rule_strip($norm, @{$matched});
		$value = &_data_plan_rule_after($residual, $word);
		$value = &_data_plan_rule_vendor_clean($value)
			if defined $value && $name eq 'vendor';
	}
	return undef unless defined $value;
	my $type = $spec->{'type'} // 'string';
	if ($type eq 'number') {
		return undef unless $value =~ /(-?\d+(?:\.\d+)?)/;
		$value = 0 + $1;
	}
	return $value;
}

# Score a rule against the normalized question and extract its slots. Returns
# { specificity, slots } when it matches, undef otherwise. `none` vetoes; a
# required slot that cannot be extracted makes the rule ineligible.
sub _data_plan_rule_evaluate {
	my ($rule, $norm, $question, %opts) = @_;
	return undef unless ref $rule eq 'HASH';
	my $pattern = $rule->{'pattern'};
	return undef unless ref $pattern eq 'HASH';
	my @matched;
	my $specificity = 0;
	for my $phrase ( @{ $pattern->{'all'} || [] } ) {
		return undef unless &_data_plan_rule_match_text($norm, $phrase);
		push @matched, $phrase;
		$specificity++;
	}
	my $any = $pattern->{'any'} || [];
	if (@{$any}) {
		my $hit = 0;
		for my $phrase ( @{$any} ) {
			next unless &_data_plan_rule_match_text($norm, $phrase);
			push @matched, $phrase;
			$specificity++;
			$hit = 1;
		}
		return undef unless $hit;
	}
	for my $phrase ( @{ $pattern->{'none'} || [] } ) {
		return undef if &_data_plan_rule_match_text($norm, $phrase);
	}
	# The question's period words are the person's own; strip them too so a
	# vendor or app slot does not inherit "in the".
	my $period = &_data_plan_rule_period($norm, $question);
	push @matched, $period->{'phrase'}
		if $period && defined $period->{'phrase'} && length $period->{'phrase'};
	my $slots_spec = $pattern->{'slots'} || {};
	my %values;
	for my $name ( sort keys %{$slots_spec} ) {
		my $spec = $slots_spec->{$name};
		next unless ref $spec eq 'HASH';
		my $value = &_data_plan_rule_slot_value($name, $spec, $norm, $question, \@matched, %opts);
		if (defined $value && length "$value") {
			$values{$name} = $value;
		}
		elsif ($spec->{'required'}) {
			return undef;
		}
	}
	return { specificity => $specificity, slots => \%values };
}

# The live list, cached by the raw setting. A hit returns without touching the
# table, so a turn that asks twice (money, then data) pays one read at most; the
# entry expires after 30s so a merged row whose settings pull is held still
# arrives without a restart. The cache holds only the reader's answer.
sub _data_plan_rules_cached {
	my (%opts) = @_;
	my $raw = eval {
		&subs::setting_grabber({ app => '__president', setting => 'data_plan_rules', device => 'all' })
	};
	$raw = '' unless defined $raw;
	my $key = join("\0", $opts{'include_expired'} ? '1' : '0', $raw);
	my $hit = $DATA_PLAN_RULE_CACHE{$key};
	return $hit->{'rules'} if ref $hit eq 'HASH'
		&& ($hit->{'at'} // 0) > 0 && (time - $hit->{'at'}) < 30;
	my $rules = &data_plan_rules_active(%opts);
	%DATA_PLAN_RULE_CACHE = () if keys %DATA_PLAN_RULE_CACHE >= $DATA_PLAN_RULE_CACHE_MAX;
	$DATA_PLAN_RULE_CACHE{$key} = { at => time, rules => $rules };
	return $rules;
}

# Match a normalized question against the live rules. Returns:
#   { rule => <spec>, specificity => N, priority => P }  on a single winner
#   { conflict => [ <spec>, ... ] }                      when two rules tie
#   undef                                                when nothing matches
# Specificity is the number of `all` + `any` hits; `none` vetoes. A rule beats a
# hard-coded built-in only when its specificity or priority is higher; the
# planner decides that ordering. `%opts` carries `app`, `surface`, `window_app`.
sub data_plan_rule_match {
	my ($question, %opts) = @_;
	return undef unless defined $question && length "$question";
	my $norm = &_data_plan_rule_normalize_text($question);
	return undef unless length $norm;
	my $now = &_data_plan_rule_now();
	my $rules = &_data_plan_rules_cached(%opts);
	$rules = [] unless ref $rules eq 'ARRAY';
	my @cand;
	for my $rule ( @{$rules} ) {
		next unless ref $rule eq 'HASH';
		next if defined $rule->{'review_after'} && $rule->{'review_after'} =~ /^\d+$/
			&& $rule->{'review_after'} < $now;
		my $eval = &_data_plan_rule_evaluate($rule, $norm, $question, %opts);
		next unless $eval;
		push @cand, {
			rule        => $rule,
			specificity => 0 + $eval->{'specificity'},
			priority    => 0 + ($rule->{'priority'} // 0),
			confidence  => 0 + ($rule->{'confidence'} // 0),
			name        => $rule->{'name'} // '',
		};
	}
	return undef unless @cand;
	@cand = sort {
		$b->{'specificity'} <=> $a->{'specificity'}
			|| $b->{'priority'} <=> $a->{'priority'}
			|| $b->{'confidence'} <=> $a->{'confidence'}
			|| $a->{'name'} cmp $b->{'name'}
	} @cand;
	my $top = $cand[0];
	my @tie = grep {
		$_->{'specificity'} == $top->{'specificity'}
			&& $_->{'priority'} == $top->{'priority'}
			&& $_->{'confidence'} == $top->{'confidence'}
	} @cand;
	return { conflict => [ map { $_->{'rule'} } @tie ] } if @tie > 1;
	return {
		rule        => $top->{'rule'},
		specificity => 0 + $top->{'specificity'},
		priority    => 0 + $top->{'priority'},
	};
}

# Deep-copy a plan/action value, replacing { slot => 'name' } with the extracted
# value. A missing slot sets $$missing and leaves a partial copy the caller
# discards.
sub _data_plan_rule_resolve_slots {
	my ($value, $values, $missing) = @_;
	if (ref $value eq 'ARRAY') {
		return [ map { &_data_plan_rule_resolve_slots($_, $values, $missing) } @{$value} ];
	}
	if (ref $value eq 'HASH') {
		my @keys = sort keys %{$value};
		if (@keys == 1 && $keys[0] eq 'slot') {
			my $name = $value->{'slot'};
			my $found = $values->{$name};
			unless (defined $found && length "$found") {
				$$missing = 1;
				return undef;
			}
			return $found;
		}
		my %copy;
		for my $key (@keys) {
			$copy{$key} = &_data_plan_rule_resolve_slots($value->{$key}, $values, $missing);
		}
		return \%copy;
	}
	return $value;
}

# The bounds a named period covers: the help planner is the authority; when it
# is absent a running window ends at now and begins a year back.
sub _data_plan_rule_period_range_named {
	my ($name) = @_;
	return undef unless defined $name && length $name;
	my $now = &_data_plan_rule_now();
	my ($begin, $end) = eval { &help::_data_plan_period_range($name) };
	# since_christmas is an anchor, not a calendar unit; the help planner's
	# period_dates is the reader for it (and for a since_date).
	if (!defined $begin || !defined $end) {
		($begin, $end) = eval { &help::_data_plan_period_dates({ name => $name }) };
	}
	if (!defined $begin || !defined $end) {
		($begin, $end) = ($now - 365 * 86400000, $now) if $name eq 'trailing_year';
		($begin, $end) = ($now, $now) unless defined $begin && defined $end;
	}
	return [ $begin, $end ];
}

# Turn `{ period => 'this_year' }`, `now`, or a period phrase a model wrote as
# the bound (`this year`, `last christmas`) into epoch-ms bounds. The help
# planner is the authority; a literal ISO date or epoch passes through.
sub _data_plan_rule_resolve_range {
	my ($range) = @_;
	return undef unless ref $range eq 'HASH';
	my $now = &_data_plan_rule_now();
	for my $side (qw(from to)) {
		next unless exists $range->{$side};
		my $value = $range->{$side};
		if (defined $value && !ref $value && $value eq 'now') {
			$range->{$side} = $now;
			next;
		}
		if (defined $value && !ref $value && length $value && $value !~ /^\d{10,}$/) {
			my $bounds = &_data_plan_rule_period_bounds($value);
			if ($bounds) {
				$range->{$side} = $bounds->[ $side eq 'from' ? 0 : 1 ];
				next;
			}
		}
		next unless ref $value eq 'HASH' && exists $value->{'period'};
		my $bounds = &_data_plan_rule_period_range_named($value->{'period'} // '');
		$range->{$side} = $bounds ? $bounds->[ $side eq 'from' ? 0 : 1 ] : $now;
	}
	return $range;
}

# A period phrase a person or model wrote in a range, resolved through the same
# phrase table the planner uses. undef when the text names no period.
sub _data_plan_rule_period_bounds {
	my ($text) = @_;
	return undef unless defined $text && !ref $text && length $text;
	my $norm = &_data_plan_rule_normalize_text($text);
	return undef unless length $norm;
	my $period = eval { &help::_data_plan_period($norm, $text) };
	return undef unless ref $period eq 'HASH' && length($period->{'name'} // '');
	return &_data_plan_rule_period_range_named($period->{'name'});
}

sub _data_plan_rule_deep_copy {
	my ($value) = @_;
	if (ref $value eq 'ARRAY') {
		return [ map { &_data_plan_rule_deep_copy($_) } @{$value} ];
	}
	if (ref $value eq 'HASH') {
		my %copy;
		$copy{$_} = &_data_plan_rule_deep_copy($value->{$_}) for keys %{$value};
		return \%copy;
	}
	return $value;
}

# Normalize the symbolic bounds a model may hand the `data` action. The rule
# planner already resolves its own; this is the same reader for a raw plan, so
# a model that writes `to: "now"` or `from: "this year"` answers instead of
# failing `appointments.timestamp is not an epoch time or date`. The caller's
# plan is never mutated.
sub data_plan_resolve_bounds {
	my ($plan) = @_;
	return undef unless ref $plan eq 'HASH';
	my $copy = &_data_plan_rule_deep_copy($plan);
	&_data_plan_rule_resolve_range($copy->{'range'})
		if ref $copy->{'range'} eq 'HASH';
	return $copy;
}

# The planner entry point: match a rule, resolve its slots and return the same
# shape a built-in returns (a data plan with confidence, or an action). undef
# when no rule applies. `rule` names the rule so the turn ledger can count a
# hit without a second write.
sub data_plan_rule_plan {
	my ($question, %opts) = @_;
	my $match = &data_plan_rule_match($question, %opts);
	return undef unless ref $match eq 'HASH' && ref $match->{'rule'} eq 'HASH';
	my $rule = $match->{'rule'};
	my $norm = &_data_plan_rule_normalize_text($question);
	my $eval = &_data_plan_rule_evaluate($rule, $norm, $question, %opts);
	return undef unless $eval;
	my $values = $eval->{'slots'} || {};
	my $confidence = 0 + ($rule->{'confidence'} // 0.9);
	my $name = $rule->{'name'} // '';
	if (($rule->{'kind'} // '') eq 'data') {
		my $missing = 0;
		my $resolved = &_data_plan_rule_resolve_slots($rule->{'data'}, $values, \$missing);
		return undef if $missing || ref $resolved ne 'HASH';
		if (ref $resolved->{'range'} eq 'HASH') {
			$resolved->{'range'} = &_data_plan_rule_resolve_range($resolved->{'range'});
			return undef unless ref $resolved->{'range'} eq 'HASH';
		}
		return { plan => $resolved, confidence => $confidence, rule => $name };
	}
	if (($rule->{'kind'} // '') eq 'action' && ref $rule->{'action'} eq 'HASH') {
		my $action = $rule->{'action'};
		my %params = (
			mode   => $action->{'mode'},
			period => $action->{'period'},
		);
		my $vendor = $action->{'vendor'};
		if (ref $vendor eq 'HASH' && exists $vendor->{'slot'}) {
			my $value = $values->{ $vendor->{'slot'} };
			return undef unless defined $value && length "$value";
			$params{'vendor'} = $value;
		}
		elsif (defined $vendor && !ref $vendor && length $vendor) {
			$params{'vendor'} = $vendor;
		}
		return { action => 'money', params => \%params, confidence => $confidence, rule => $name };
	}
	return undef;
}

# Rules whose review date is within $days (default 14) or already past. The
# live reader skips an expired rule, so this asks for expired entries too: it is
# the panel's and the audit's review prompt.
sub data_plan_rules_review {
	my ($days) = @_;
	$days = 14 unless defined $days && !ref $days && $days =~ /^\d+$/;
	my $now = &_data_plan_rule_now();
	my $until = $now + $days * 86400000;
	my $rules = &data_plan_rules_active(include_expired => 1);
	my @out;
	for my $rule ( @{ ref $rules eq 'ARRAY' ? $rules : [] } ) {
		next unless ref $rule eq 'HASH';
		my $after = $rule->{'review_after'};
		next unless defined $after && $after =~ /^\d+$/ && $after <= $until;
		push @out, {
			name         => $rule->{'name'} // '',
			review_after => 0 + $after,
			expired      => $after < $now ? 1 : 0,
		};
	}
	@out = sort { $a->{'review_after'} <=> $b->{'review_after'} } @out;
	return \@out;
}

# A person's thumbs-down on a turn is evidence for a new plan rule when the
# deterministic planner can already read the question: the plan is the house's
# own safe answer (no model, no SQL), and the rule pins this phrasing so the
# next turn stays out of the model. The Guide files it as proposed; a person
# still approves and merges it. A deterministic-path turn or an already-matching
# rule is a miss/quality problem, not a missing rule, and is left to the audit.
sub data_plan_propose_from_turn {
	my ($uuid) = @_;
	return { ok => 0, error => 'no_turn' } unless defined $uuid && length $uuid;
	my $res = eval { &subs::db_select('guide_turn', undef, { uuid => $uuid }) };
	my $rows = eval { $res ? $res->hashes : [] } || [];
	my ($turn) = grep { ref $_ eq 'HASH' } @{$rows};
	return { ok => 0, error => 'not_found' } unless $turn;
	my $question = $turn->{'question'} // '';
	return { ok => 0, error => 'no_question' } unless length $question;
	my $path = lc($turn->{'path'} // '');
	return { ok => 0, error => 'already_planned' }
		if $path =~ /^(?:data|fast|intent|cache)$/;
	my $norm = &_data_plan_rule_normalize_text($question);
	return { ok => 0, error => 'bad_question' }
		unless length $norm && length($norm) <= 200 && length($question) <= 200;
	my $match = eval { &data_plan_rule_match($question) };
	return { ok => 0, error => 'rule_exists' }
		if ref $match eq 'HASH'
			&& (ref $match->{'rule'} eq 'HASH' || ref $match->{'conflict'} eq 'ARRAY');

	my ($kind, $data, $action, $format, $expect);
	my $planned = eval { &help::data_plan_question($question) };
	if (ref $planned eq 'HASH' && ref $planned->{'plan'} eq 'HASH') {
		$kind = 'data';
		$data = { %{ $planned->{'plan'} } };
		my $metric = $data->{'metric'} // '';
		$format = $metric eq 'count' ? 'count'
			: $metric eq 'duration' ? 'duration' : 'rows';
		$expect = { table => $data->{'table'} // '', metric => $metric };
	}
	else {
		my $money = eval { &help::money_spend_plan($question) };
		if (ref $money eq 'HASH' && ($money->{'action'} // '') eq 'money') {
			my $p = ref $money->{'params'} eq 'HASH' ? $money->{'params'} : {};
			$kind = 'action';
			$action = {
				action => 'money',
				mode   => $p->{'mode'} // 'spend',
				period => $p->{'period'} // '',
				(defined $p->{'vendor'} && length $p->{'vendor'} ? (vendor => $p->{'vendor'}) : ()),
			};
			return { ok => 0, error => 'bad_action' }
				unless $DATA_PLAN_RULE_PERIOD{ $action->{'period'} // '' };
			$format = 'money_speech';
			$expect = { action => 'money', period => $action->{'period'} };
		}
	}
	return { ok => 0, error => 'no_plan' } unless defined $kind;

	my $name = 'learned_' . substr(&data_plan_rule_hash({
		question => $norm, kind => $kind, data => $data, action => $action,
	}), 0, 8);
	my %rule = (
		name       => $name,
		words      => [ $question ],
		pattern    => { all => [ $norm ] },
		kind       => $kind,
		($kind eq 'data' ? (data => $data) : (action => $action)),
		format     => $format,
		examples   => [ { question => $question, expect => $expect } ],
		priority   => 80,
		confidence => 0.9,
		read_only  => 1,
		review_after => &_data_plan_rule_now() + 30 * 86400000,
		source     => 'thumbs',
		requested_turn => $uuid,
		notes      => "learned from a thumbs-down on turn $uuid; review after 30 days",
	);
	my $created = eval { &subs::agent_tool_create({ requested_by => 'guide', kind => 'plan', spec => \%rule }) };
	return { ok => 0, error => 'create_failed' } unless ref $created eq 'HASH';
	return { ok => 1, name => $name, skipped => 'exists' }
		if !$created->{'ok'} && ($created->{'error'} // '') eq 'name_taken';
	return { ok => 0, error => $created->{'error'} // 'create_failed' } unless $created->{'ok'};
	return { ok => 1, name => $name, uuid => $created->{'uuid'} };
}

# Format a resolved value for speech. Returns { say => <text>, final => 1 } or
# undef for an unknown format. A duration is milliseconds, the unit a DataQuery
# duration plan returns; a date/time is epoch milliseconds.
sub data_plan_format {
	my ($format, $value, %opts) = @_;
	return undef unless defined $format && !ref $format && length $format;
	if ($format eq 'count') {
		my $text = (defined $value && !ref $value && length "$value") ? "$value" : '0';
		return { say => $text, final => 1 };
	}
	if ($format eq 'duration') {
		return undef unless defined $value && !ref $value && $value =~ /^-?\d+(?:\.\d+)?$/;
		my $text = eval { &subs::duration_sayer($value / 1000) };
		if (!defined $text || !length "$text") {
			my $secs = int(abs($value) / 1000);
			my $h = int($secs / 3600);
			my $m = int(($secs % 3600) / 60);
			$text = ($value < 0 ? '-' : '') . $h . 'h ' . $m . 'm';
		}
		return { say => "$text", final => 1 };
	}
	if ($format eq 'date') {
		return undef unless defined $value && !ref $value && length $value;
		my $text;
		if ($value =~ /^\d{10,}$/) {
			$text = eval { &help::_data_plan_date($value) };
			unless (defined $text && length $text) {
				my $zone = eval { &subs::clock_zone_house() } // 'America/New_York';
				$text = eval { &subs::clock_zone_text($value, $zone, '%Y-%m-%d') };
			}
		}
		else {
			$text = "$value";
		}
		return undef unless defined $text && length $text;
		return { say => $text, final => 1 };
	}
	if ($format eq 'time_of_day') {
		return undef unless defined $value && !ref $value && length $value;
		my $text;
		if ($value =~ /^\d{10,}$/) {
			my $zone = eval { &subs::clock_zone_house() } // 'America/New_York';
			$text = eval { &subs::clock_zone_text($value, $zone, '%I:%M %p') };
			$text =~ s/^0// if defined $text;
		}
		else {
			$text = "$value";
		}
		return undef unless defined $text && length $text;
		return { say => $text, final => 1 };
	}
	if ($format eq 'money_speech') {
		return undef unless defined $value && !ref $value && $value =~ /^-?\d+(?:\.\d+)?$/;
		my $n = 0 + $value;
		my $sign = $n < 0 ? '-' : '';
		$n = abs($n);
		my $whole = int($n);
		my $cents = int(($n - $whole) * 100 + 0.5);
		if ($cents >= 100) {
			$whole++;
			$cents -= 100;
		}
		$whole =~ s/(\d)(?=(\d{3})+$)/$1,/g;
		return { say => $sign . '$' . $whole . '.' . sprintf('%02d', $cents), final => 1 };
	}
	if ($format eq 'rows') {
		my @take = ref $value eq 'ARRAY' ? @{$value} : (defined $value && !ref $value ? $value : ());
		return undef unless @take;
		@take = @take[ 0 .. 4 ] if @take > 5;
		my @lines;
		for my $row (@take) {
			next unless defined $row;
			if (ref $row eq 'HASH') {
				push @lines, join(' ', map { defined $row->{$_} ? $row->{$_} : '' } sort keys %{$row});
			}
			elsif (ref $row eq 'ARRAY') {
				push @lines, join(' ', map { defined $_ ? $_ : '' } @{$row});
			}
			else {
				push @lines, "$row";
			}
		}
		return undef unless @lines;
		return { say => join(', ', @lines), final => 1 };
	}
	return undef;
}

1;
