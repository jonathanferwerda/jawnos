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
	return { ok => 1, plan => $probe };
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

# --- matcher / planner / formatter (filled by the registry change) -----------

# Match a normalized question against the live rules. Returns:
#   { rule => <spec>, specificity => N, priority => P }  on a single winner
#   { conflict => [ <spec>, ... ] }                      when two rules tie
#   undef                                                when nothing matches
# Specificity is the number of `all` + `any` hits; `none` vetoes. A rule beats a
# hard-coded built-in only when its specificity or priority is higher; the
# planner decides that ordering. `%opts` carries `app`, `surface`, `window_app`.
sub data_plan_rule_match {
	my ($question, %opts) = @_;
	# Implemented with the planner half; the scaffold returns no match so the
	# tree stays safe while the registry lands.
	return undef;
}

# The planner entry point: match a rule, resolve its slots and return the same
# shape a built-in returns (a data plan with confidence, or an action plus a
# final `say`). undef when no rule applies.
sub data_plan_rule_plan {
	my ($question, %opts) = @_;
	return undef;
}

# Format a resolved value for speech. Returns { say => <text>, final => 1 } or
# undef for an unknown format.
sub data_plan_format {
	my ($format, $value, %opts) = @_;
	return undef;
}

1;
