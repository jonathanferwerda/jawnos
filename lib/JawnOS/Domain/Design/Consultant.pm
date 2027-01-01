#!/usr/bin/env perl
package subs;

# Design slice 9: the Design consultant. The AI is a consultant, not a writer:
# it is given the structured design document (entities, parameters, derived
# analyses, rule findings and parts) - never a screenshot - and answers with a
# plan of undoable design operations. Every operation is validated against the
# kernel on a copy of the document before anything changes; the person plays
# the validated operations back one at a time on the undo stack. A derived
# value can never be written by the consultant: only the analysis that
# computes it may write it. Scenarios are proposed as variants and compared
# with the kernel's variant delta. Safety-critical values carry a
# verify-with-a-professional warning, and every response repeats the privacy
# rule: photos/PDFs leave the machine only to the configured model role.
#
# The model role is the house role config: 'design_assistant' when set, else
# the Guide's 'help_assistant' role (subs::ai_chat_role / ai_role_models).
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;

my @CONSULTANT_OPS = qw(
	set_parameter run_analysis recompute_analysis add_entity edit_entity
	delete_entity propose_scenario compare_scenario run_rules propose_part
);
my @CONSULTANT_FORBIDDEN = qw(write_derived set_derived set_output edit_derived derive_value);
my $MAX_OPS = 40;
my $MAX_TEXT = 2000;
my $SAFETY_NOTE = 'Safety-critical values (structural spans and loads, electrical current and voltage, battery, heating, seams under load) must be verified by a qualified professional; the consultant proposes edits only and never writes a derived value.';
my $PRIVACY_NOTE = 'The context is the structured design document (entities, parameters, analyses, rules, parts), never a screenshot; a photo or PDF leaves this machine only to the configured model role, as Marker AI does.';

sub _c_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

# A consultant-created entity's provenance follows the same evidence rule as a
# part (Parts.pm design_part_provenance_validate): a datasheet value needs a
# quote, a source and a page; a measured value needs a source; guessed may
# never claim datasheet. Anything short of the evidence is kept as guessed.
sub _c_clean_provenance {
	my ($prov) = @_;
	$prov = {} unless ref $prov eq 'HASH';
	my $clean = _c_deep($prov);
	my $fix = sub {
		my ($p) = @_;
		return unless ref $p eq 'HASH';
		my $kind = lc(_c_trim($p->{'kind'} // 'guessed'));
		my $source = _c_trim($p->{'source'} // '');
		my $quote = _c_trim($p->{'quote'} // '');
		my $page = _c_trim($p->{'page'} // '');
		if ($kind eq 'datasheet' && !(length $source && length $quote && length $page)) { $kind = 'guessed'; }
		elsif ($kind eq 'measured' && !length $source) { $kind = 'guessed'; }
		elsif ($kind ne 'datasheet' && $kind ne 'measured') { $kind = 'guessed'; }
		$p->{'kind'} = $kind;
		$p->{'source'} = 'consultant' unless length $source;
		if ($kind eq 'guessed') { delete $p->{'quote'}; delete $p->{'page'}; }
	};
	if (defined $clean->{'kind'} && !ref $clean->{'kind'}) { $fix->($clean); }
	else {
		foreach my $field (keys %{$clean}) { $fix->($clean->{$field}) if ref $clean->{$field} eq 'HASH'; }
		$fix->($clean) unless scalar keys %{$clean};
	}
	return $clean;
}

sub _c_deep {
	my ($v) = @_;
	return $v unless ref $v;
	if (ref $v eq 'HASH') { return { map { $_ => _c_deep($v->{$_}) } keys %{$v} }; }
	if (ref $v eq 'ARRAY') { return [ map { _c_deep($_) } @{$v} ]; }
	return $v;
}

sub _c_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	return 0 + $v if $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return undef;
}

sub _c_role_model {
	my $role = 'design_assistant';
	my ($primary) = eval { &subs::ai_role_models($role) };
	if (!defined $primary || !length $primary) {
		$role = 'help_assistant';
		($primary) = eval { &subs::ai_role_models($role) };
	}
	return ($role, defined $primary ? "$primary" : '');
}

sub _c_needs_verify {
	my ($opname, $raw) = @_;
	my $text = lc($opname . ' ' . join(' ', map { ref $raw->{$_} ? '' : "$raw->{$_}" } keys %{ ref $raw eq 'HASH' ? $raw : {} }));
	return 1 if $text =~ /wall|load|span|header|beam|volt|amp|current|wire|fuse|thermal|heat|battery|structural|seam/;
	return 0;
}

sub design_consultant_tools {
	return {
		ok => 1,
		ops => [ @CONSULTANT_OPS ],
		forbidden => [ @CONSULTANT_FORBIDDEN ],
		max_ops => $MAX_OPS,
		safety => $SAFETY_NOTE,
		privacy => $PRIVACY_NOTE,
		schemas => {
			set_parameter => { fields => 'name, value or expr, unit' },
			run_analysis => { fields => 'id, primitive, input_exprs, title' },
			recompute_analysis => { fields => 'id' },
			add_entity => { fields => 'type, id, props, relations, provenance' },
			edit_entity => { fields => 'id, props' },
			delete_entity => { fields => 'id' },
			propose_scenario => { fields => 'name, note, overrides (param, value or expr, unit)' },
			compare_scenario => { fields => 'a, b' },
			run_rules => { fields => 'none' },
			propose_part => { fields => 'candidate (fields, provenance, source)' },
		},
	};
}

sub _c_props_summary {
	my ($props, $depth) = @_;
	$depth = 0 unless defined $depth;
	return undef unless ref $props eq 'HASH';
	my %out;
	my $n = 0;
	foreach my $k (sort keys %{$props}) {
		last if $n++ >= 20;
		my $v = $props->{$k};
		if (ref $v eq 'HASH') { $out{$k} = _c_props_summary($v, $depth + 1) if $depth < 2; }
		elsif (ref $v eq 'ARRAY') { $out{$k} = scalar @{$v} . ' items'; }
		else {
			my $s = defined $v ? "$v" : '';
			$s = substr($s, 0, 120) . '...' if length($s) > 120;
			$out{$k} = $s;
		}
	}
	return \%out;
}

# The structured context handed to the consultant: the design document's
# entities (summarised), evaluated parameters, derived analyses with their
# outputs and staleness, the latest rule findings and any part records.
sub design_consultant_context {
	my ($doc, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $unit = ref $doc->{'units'} eq 'HASH' ? ($doc->{'units'}{'display'} // 'cm') : 'cm';
	my @entities;
	my $elist = ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [];
	foreach my $e (@{$elist}) {
		last if scalar @entities >= 80;
		next unless ref $e eq 'HASH';
		push @entities, {
			id => ($e->{'id'} // ''),
			type => ($e->{'type'} // ''),
			props => _c_props_summary(ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {}),
			( ref $e->{'provenance'} eq 'HASH' ? ( provenance => _c_props_summary($e->{'provenance'}) ) : () ),
		};
	}
	my $pe = eval { &subs::design_params_eval($doc) } || { params => {} };
	my %params;
	foreach my $name (sort keys %{ $pe->{'params'} || {} }) {
		my $q = $pe->{'params'}{$name};
		next unless ref $q eq 'HASH';
		$params{$name} = $q->{'display'};
	}
	my %analyses;
	my $derived = ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	foreach my $id (sort keys %{$derived}) {
		my $rec = $derived->{$id};
		next unless ref $rec eq 'HASH';
		my %out;
		foreach my $k (sort keys %{ $rec->{'outputs'} || {} }) {
			my $o = $rec->{'outputs'}{$k};
			$out{$k} = ref $o eq 'HASH' ? ($o->{'display'} // '') : '';
		}
		$analyses{$id} = {
			primitive => ($rec->{'primitive'} // ''),
			title => ($rec->{'title'} // ''),
			stale => ($rec->{'stale'} ? 1 : 0),
			outputs => \%out,
			( defined $rec->{'stale_reason'} ? ( stale_reason => $rec->{'stale_reason'} ) : () ),
		};
	}
	my $rules = ref $doc->{'rules_run'} eq 'HASH' ? $doc->{'rules_run'} : {};
	my @rule_rows;
	foreach my $r (@{ $rules->{'results'} || [] }) {
		next unless ref $r eq 'HASH';
		push @rule_rows, { id => ($r->{'id'} // ''), passed => ($r->{'passed'} ? 1 : 0), skipped => ($r->{'skipped'} ? 1 : 0), messages => [ @{ $r->{'messages'} || [] } ] };
	}
	my @parts;
	foreach my $p (@{ ref $doc->{'parts'} eq 'ARRAY' ? $doc->{'parts'} : [] }) {
		last if scalar @parts >= 30;
		next unless ref $p eq 'HASH';
		push @parts, { id => ($p->{'id'} // ''), name => ($p->{'name'} // $p->{'description'} // ''), category => ($p->{'category'} // '') };
	}
	my $selected = ref $opt{'selected'} eq 'ARRAY' ? [ @{ $opt{'selected'} } ] : [];
	my %want;
	foreach my $sid (@{$selected}) { $want{"$sid"} = 1; }
	my @selected_entities;
	foreach my $e (@entities) { push @selected_entities, $e if $want{$e->{'id'}}; }
	my %context = (
		name => ($doc->{'name'} // ''),
		pack => ($doc->{'pack'} // ''),
		units => $unit,
		entity_count => scalar @{$elist},
		entities => \@entities,
		params => \%params,
		analyses => \%analyses,
		rules => { summary => $rules->{'summary'}, failed => [ grep { !$_->{'passed'} && !$_->{'skipped'} } @rule_rows ] },
		parts => \@parts,
		selected => \@selected_entities,
		has_part_candidates => (ref $doc->{'part_candidates'} eq 'ARRAY' && scalar @{ $doc->{'part_candidates'} } ? 1 : 0),
	);
	my $json = '';
	require JSON::PP;
	$json = eval { JSON::PP->new->canonical->encode(\%context) } || '{}';
	$json = substr($json, 0, 9000) . '...(truncated)' if length($json) > 9000;
	return { ok => 1, context => \%context, text => $json, safety => $SAFETY_NOTE, privacy => $PRIVACY_NOTE };
}

sub _c_find_entity {
	my ($doc, $id) = @_;
	if (ref $doc->{'entities'} eq 'ARRAY') {
		my $n = scalar @{ $doc->{'entities'} };
		for my $i (0 .. $n - 1) {
			my $e = $doc->{'entities'}[$i];
			return ($i, $e) if ref $e eq 'HASH' && defined $e->{'id'} && "$e->{'id'}" eq "$id";
		}
	}
	return (-1, undef);
}

sub _c_next_entity_id {
	my ($doc, $type) = @_;
	my $t = lc(defined $type && !ref $type ? "$type" : 'e');
	$t = 'e' unless $t =~ /\A[a-z][a-z0-9_]{0,10}\z/;
	my %used;
	foreach my $e (@{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] }) {
		$used{"$e->{'id'}"} = 1 if ref $e eq 'HASH' && defined $e->{'id'};
	}
	my $n = 1;
	while ($used{"$t$n"}) { $n++; }
	return "$t$n";
}

# Apply one validated operation to the document (mutating it) and answer what
# happened. Called on a copy during validation and on the real document when
# the person plays the operation back.
sub _c_apply_one {
	my ($doc, $opname, $raw, %opt) = @_;
	$raw = {} unless ref $raw eq 'HASH';
	if ($opname eq 'set_parameter') {
		my $name = _c_trim($raw->{'name'});
		return { ok => 0, error => 'bad_param_name', message => 'set_parameter needs a parameter name' } unless length $name;
		my %args;
		if (defined $raw->{'expr'} && !ref $raw->{'expr'} && length _c_trim($raw->{'expr'})) {
			$args{'expr'} = _c_trim($raw->{'expr'});
		}
		elsif (defined $raw->{'value'}) {
			my $v = _c_num($raw->{'value'});
			$args{'value'} = defined $v ? $v : _c_trim($raw->{'value'});
		}
		else {
			return { ok => 0, error => 'missing_value', message => "set_parameter '$name' needs a value or an expression" };
		}
		$args{'unit'} = _c_trim($raw->{'unit'}) if defined $raw->{'unit'} && length _c_trim($raw->{'unit'});
		my $res = eval { &subs::design_param_set($doc, $name, %args) };
		return { ok => 0, error => ($@ ? 'kernel_error' : $res->{'error'}), message => ($@ || $res->{'message'} || 'could not set the parameter') }
			unless ref $res eq 'HASH' && $res->{'ok'};
		my %op = ( op => 'set_parameter', name => $name );
		$op{'expr'} = $args{'expr'} if defined $args{'expr'};
		$op{'value'} = $args{'value'} if defined $args{'value'};
		$op{'unit'} = $args{'unit'} if defined $args{'unit'};
		return { ok => 1, op => \%op, summary => "set parameter $name = " . ($res->{'param'}{'display'} // '') };
	}
	if ($opname eq 'run_analysis') {
		my $id = _c_trim($raw->{'id'});
		my $primitive = _c_trim($raw->{'primitive'});
		return { ok => 0, error => 'bad_analysis_id', message => 'run_analysis needs an analysis id' } unless length $id;
		return { ok => 0, error => 'missing_primitive', message => 'run_analysis needs a primitive' } unless length $primitive;
		my $exprs = ref $raw->{'input_exprs'} eq 'HASH' ? $raw->{'input_exprs'} : {};
		my %opt2;
		$opt2{'title'} = _c_trim($raw->{'title'}) if defined $raw->{'title'} && length _c_trim($raw->{'title'});
		my $res = eval { &subs::design_analysis_record($doc, $id, $primitive, $exprs, %opt2) };
		return { ok => 0, error => ($@ ? 'kernel_error' : $res->{'error'}), message => ($@ || $res->{'message'} || 'could not run the analysis') }
			unless ref $res eq 'HASH' && $res->{'ok'};
		my %op = ( op => 'run_analysis', id => $id, primitive => $primitive, input_exprs => _c_deep($exprs) );
		$op{'title'} = $opt2{'title'} if defined $opt2{'title'};
		return { ok => 1, op => \%op, summary => "run $primitive as '$id'" };
	}
	if ($opname eq 'recompute_analysis') {
		my $id = _c_trim($raw->{'id'});
		return { ok => 0, error => 'bad_analysis_id', message => 'recompute_analysis needs an analysis id' } unless length $id;
		my $res = eval { &subs::design_analysis_recompute($doc, $id) };
		return { ok => 0, error => ($@ ? 'kernel_error' : $res->{'error'}), message => ($@ || $res->{'message'} || 'could not recompute the analysis') }
			unless ref $res eq 'HASH' && $res->{'ok'};
		return { ok => 1, op => { op => 'recompute_analysis', id => $id }, summary => "recompute analysis '$id'" };
	}
	if ($opname eq 'add_entity') {
		my $type = _c_trim($raw->{'type'});
		return { ok => 0, error => 'bad_entity_type', message => 'add_entity needs a type' } unless length $type;
		$type = lc $type;
		$type =~ s/[^a-z0-9_]//g;
		return { ok => 0, error => 'bad_entity_type', message => 'add_entity type must be a short slug' } unless $type =~ /\A[a-z][a-z0-9_]{0,30}\z/;
		$doc->{'entities'} = [] unless ref $doc->{'entities'} eq 'ARRAY';
		my $id = _c_trim($raw->{'id'});
		if (length $id) {
			my ($found_idx, $found_e) = _c_find_entity($doc, $id);
			return { ok => 0, error => 'duplicate_entity', message => "an entity '$id' already exists" } if defined $found_e;
		}
		else { $id = _c_next_entity_id($doc, $type); }
		$id =~ s/[^A-Za-z0-9_]//g;
		$id = substr($id, 0, 40);
		return { ok => 0, error => 'bad_entity_id', message => 'add_entity id must be letters, digits or _' } unless length $id;
		my $props = ref $raw->{'props'} eq 'HASH' ? _c_deep($raw->{'props'}) : {};
		my $relations = ref $raw->{'relations'} eq 'ARRAY' ? _c_deep($raw->{'relations'}) : [];
		my $prov = ref $raw->{'provenance'} eq 'HASH' ? _c_clean_provenance($raw->{'provenance'}) : _c_clean_provenance({ kind => 'guessed', source => 'consultant' });
		my $entity = { type => $type, id => $id, props => $props, relations => $relations, provenance => $prov };
		push @{ $doc->{'entities'} }, $entity;
		my %op = ( op => 'add_entity', type => $type, id => $id, props => $props );
		$op{'relations'} = $relations if @{$relations};
		$op{'provenance'} = $prov;
		return { ok => 1, op => \%op, summary => "add $type '$id'" };
	}
	if ($opname eq 'edit_entity') {
		my $id = _c_trim($raw->{'id'});
		return { ok => 0, error => 'bad_entity_id', message => 'edit_entity needs an entity id' } unless length $id;
		my ($idx, $entity) = _c_find_entity($doc, $id);
		return { ok => 0, error => 'entity_not_found', message => "no entity '$id'" } unless defined $entity;
		my $patch = ref $raw->{'props'} eq 'HASH' ? _c_deep($raw->{'props'}) : {};
		return { ok => 0, error => 'empty_edit', message => "edit_entity '$id' needs props to change" } unless scalar keys %{$patch};
		$entity->{'props'} = {} unless ref $entity->{'props'} eq 'HASH';
		foreach my $k (keys %{$patch}) {
			$entity->{'props'}{$k} = $patch->{$k};
		}
		return { ok => 1, op => { op => 'edit_entity', id => $id, props => $patch }, summary => "edit entity '$id'" };
	}
	if ($opname eq 'delete_entity') {
		my $id = _c_trim($raw->{'id'});
		return { ok => 0, error => 'bad_entity_id', message => 'delete_entity needs an entity id' } unless length $id;
		my ($idx, $entity) = _c_find_entity($doc, $id);
		return { ok => 0, error => 'entity_not_found', message => "no entity '$id'" } unless defined $entity;
		splice @{ $doc->{'entities'} }, $idx, 1;
		return { ok => 1, op => { op => 'delete_entity', id => $id }, summary => "delete entity '$id'" };
	}
	if ($opname eq 'propose_scenario') {
		my $name = _c_trim($raw->{'name'});
		return { ok => 0, error => 'bad_scenario_name', message => 'propose_scenario needs a short name' } unless length $name;
		my %opt2;
		$opt2{'note'} = _c_trim($raw->{'note'}) if defined $raw->{'note'} && length _c_trim($raw->{'note'});
		my $cloned = eval { &subs::design_variant_clone($doc, $name, %opt2) };
		return { ok => 0, error => ($@ ? 'kernel_error' : $cloned->{'error'}), message => ($@ || $cloned->{'message'} || 'could not clone the scenario') }
			unless ref $cloned eq 'HASH' && $cloned->{'ok'};
		my @overrides;
		if (ref $raw->{'overrides'} eq 'ARRAY') {
			foreach my $ov (@{ $raw->{'overrides'} }) {
				next unless ref $ov eq 'HASH';
				push @overrides, _c_deep($ov);
			}
		}
		elsif (ref $raw->{'params'} eq 'HASH') {
			foreach my $k (sort keys %{ $raw->{'params'} }) {
				my $v = $raw->{'params'}{$k};
				my %ov = ( param => $k );
				if (ref $v eq 'HASH') { $ov{$_} = _c_deep($v->{$_}) for grep { defined } qw(value unit expr); }
				else { $ov{'value'} = _c_deep($v); }
				push @overrides, \%ov;
			}
		}
		foreach my $ov (@overrides) {
			my $pname = _c_trim($ov->{'param'} // $ov->{'name'});
			return { ok => 0, error => 'bad_param_name', message => 'a scenario override needs a parameter name' } unless length $pname;
			my %args;
			if (defined $ov->{'expr'} && !ref $ov->{'expr'} && length _c_trim($ov->{'expr'})) { $args{'expr'} = _c_trim($ov->{'expr'}); }
			elsif (defined $ov->{'value'}) { my $v = _c_num($ov->{'value'}); $args{'value'} = defined $v ? $v : $ov->{'value'}; }
			$args{'unit'} = _c_trim($ov->{'unit'}) if defined $ov->{'unit'} && length _c_trim($ov->{'unit'});
			my $sv = eval { &subs::design_variant_set($doc, $name, $pname, %args) };
			return { ok => 0, error => ($@ ? 'kernel_error' : $sv->{'error'}), message => ($@ || $sv->{'message'} || "could not set scenario parameter '$pname'") }
				unless ref $sv eq 'HASH' && $sv->{'ok'};
		}
		return { ok => 1, op => { op => 'propose_scenario', name => $name, overrides => \@overrides, ( defined $opt2{'note'} ? ( note => $opt2{'note'} ) : () ) },
			summary => 'propose scenario ' . $name . ( @overrides ? ' (' . scalar(@overrides) . ' override(s))' : '' ) };
	}
	if ($opname eq 'compare_scenario') {
		my $a = _c_trim($raw->{'a'});
		my $b = _c_trim($raw->{'b'});
		$a = 'base' unless length $a;
		$b = '' unless length $b;
		my $cmp = eval { &subs::design_variant_compare($doc, $a, ($b || undef)) };
		return { ok => 0, error => ($@ ? 'kernel_error' : $cmp->{'error'}), message => ($@ || $cmp->{'message'} || 'could not compare the scenario') }
			unless ref $cmp eq 'HASH' && $cmp->{'ok'};
		my @rows;
		foreach my $r (@{ $cmp->{'rows'} || [] }) {
			last if scalar @rows >= 20;
			push @rows, { id => $r->{'id'}, output => $r->{'output'}, a => $r->{'a'}{'display'}, b => $r->{'b'}{'display'}, delta => $r->{'delta'}{'display'}, percent => $r->{'percent'} };
		}
		return { ok => 1, op => { op => 'compare_scenario', a => $cmp->{'a'}, b => $cmp->{'b'} }, result => { a => $cmp->{'a'}, b => $cmp->{'b'}, rows => \@rows }, summary => "compare $cmp->{'a'} with $cmp->{'b'}" };
	}
	if ($opname eq 'run_rules') {
		my $res = eval { &subs::design_rules_run($doc) };
		return { ok => 0, error => ($@ ? 'kernel_error' : 'rules_failed'), message => ($@ || 'could not run the rules') }
			unless ref $res eq 'HASH' && $res->{'ok'};
		return { ok => 1, op => { op => 'run_rules' }, result => { summary => $res->{'summary'}, failed => [ grep { !$_->{'passed'} && !$_->{'skipped'} } @{ $res->{'results'} || [] } ] }, summary => 'run rules' };
	}
	if ($opname eq 'propose_part') {
		my $cand = ref $raw->{'candidate'} eq 'HASH' ? _c_deep($raw->{'candidate'}) : {};
		$cand->{'fields'} = ref $cand->{'fields'} eq 'HASH' ? $cand->{'fields'} : {};
		$cand->{'provenance'} = ref $cand->{'provenance'} eq 'HASH' ? $cand->{'provenance'} : {};
		return { ok => 0, error => 'empty_candidate', message => 'propose_part needs candidate fields' } unless scalar keys %{ $cand->{'fields'} };
		if ($_subs_provides->('design_part_candidate_validate')) {
			my $res = eval { &subs::design_part_candidate_validate($cand) };
			if (ref $res eq 'HASH') {
				return { ok => 0, error => ($res->{'error'} // 'invalid_candidate'), message => ($res->{'message'} // 'the candidate part was refused') } unless $res->{'ok'};
				$cand = $res->{'candidate'} if ref $res->{'candidate'} eq 'HASH';
			}
		}
		$doc->{'part_candidates'} = [] unless ref $doc->{'part_candidates'} eq 'ARRAY';
		return { ok => 0, error => 'too_many_candidates', message => 'the design already holds the maximum number of part candidates' } if scalar @{ $doc->{'part_candidates'} } >= 20;
		push @{ $doc->{'part_candidates'} }, $cand;
		return { ok => 1, op => { op => 'propose_part', candidate => $cand }, result => { candidate => $cand, review => 1 }, summary => 'propose a part candidate for review' };
	}
	return { ok => 0, error => 'unknown_op', message => "unknown consultant op '$opname'" };
}

# Validate a plan of operations against a copy of the document. Returns the
# cleaned ops, per-op errors and warnings; nothing in the document changes.
sub design_consultant_plan_validate {
	my ($doc, $plan, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $raw_ops;
	if (ref $plan eq 'ARRAY') { $raw_ops = $plan; }
	elsif (ref $plan eq 'HASH' && ref $plan->{'ops'} eq 'ARRAY') { $raw_ops = $plan->{'ops'}; }
	else {
		return { ok => 0, error => 'bad_plan', message => 'a plan is a JSON object with an "ops" list', ops => [], errors => [ { index => 0, error => 'bad_plan', message => 'a plan is a JSON object with an "ops" list' } ], warnings => [] };
	}
	my %known = map { $_ => 1 } @CONSULTANT_OPS;
	my %forbid = map { $_ => 1 } @CONSULTANT_FORBIDDEN;
	my $work = _c_deep($doc);
	my (@ops, @errors, @warnings);
	my $n = 0;
	foreach my $raw (@{$raw_ops}) {
		$n++;
		last if scalar @ops >= $MAX_OPS;
		if (ref $raw ne 'HASH') {
			push @errors, { index => $n, error => 'bad_op', message => 'operation is not an object' };
			next;
		}
		my $opname = lc(_c_trim($raw->{'op'} // $raw->{'type'} // ''));
		if ($forbid{$opname}) {
			push @errors, { index => $n, op => $opname, error => 'derived_value_forbidden', message => 'the consultant never writes a derived value; run or recompute the analysis that computes it' };
			next;
		}
		if (!$known{$opname}) {
			push @errors, { index => $n, op => $opname, error => 'unknown_op', message => "unknown consultant op '$opname'" };
			next;
		}
		my $res = eval { _c_apply_one($work, $opname, $raw, %opt) };
		if ($@ || ref $res ne 'HASH') {
			push @errors, { index => $n, op => $opname, error => 'kernel_error', message => ($@ ? "the operation raised: $@ - check its fields and try again" : "operation $n ($opname) did not answer; check its fields and try again") };
			next;
		}
		if (!$res->{'ok'}) {
			push @errors, { index => $n, op => $opname, error => ($res->{'error'} // 'invalid_op'), message => ($res->{'message'} // 'invalid operation') };
			next;
		}
		my $verify = _c_needs_verify($opname, $raw);
		push @warnings, "operation $n ($opname): verify safety-critical values with a qualified professional" if $verify;
		my %entry = ( %{ $res->{'op'} }, index => $n, summary => ($res->{'summary'} // $opname), verify => ($verify ? 1 : 0) );
		$entry{'result'} = $res->{'result'} if ref $res->{'result'} eq 'HASH' && $opname =~ /\A(?:compare_scenario|run_rules|propose_part)\z/;
		push @ops, \%entry;
	}
	push @warnings, $SAFETY_NOTE if @ops;
	my $too_many = scalar @{$raw_ops} > $MAX_OPS;
	push @errors, { index => $MAX_OPS + 1, error => 'too_many_ops', message => "a plan may carry at most $MAX_OPS operations" } if $too_many;
	return {
		ok => (scalar @errors ? 0 : 1),
		ops => \@ops,
		errors => \@errors,
		warnings => \@warnings,
		count => scalar @ops,
		safety => $SAFETY_NOTE,
	};
}

# Apply one validated operation to the document (mutating it). Refuses a
# derived-value write outright and any invalid operation.
sub design_consultant_apply_op {
	my ($doc, $op, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	return { ok => 0, error => 'bad_op', message => 'an operation is an object' } unless ref $op eq 'HASH';
	my $opname = lc(_c_trim($op->{'op'} // $op->{'type'} // ''));
	my %forbid = map { $_ => 1 } @CONSULTANT_FORBIDDEN;
	if ($forbid{$opname}) {
		return { ok => 0, error => 'derived_value_forbidden', message => 'the consultant never writes a derived value; run or recompute the analysis that computes it', document => $doc };
	}
	my $val = design_consultant_plan_validate($doc, [ { %{$op}, op => $opname } ], %opt);
	return { ok => 0, error => ($val->{'errors'}[0]{'error'} // 'invalid_op'), message => ($val->{'errors'}[0]{'message'} // 'invalid operation'), errors => $val->{'errors'}, document => $doc }
		unless $val->{'ok'};
	my $clean = $val->{'ops'}[0];
	my $res = eval { _c_apply_one($doc, $opname, $clean, %opt) };
	if ($@ || ref $res ne 'HASH' || !$res->{'ok'}) {
		return { ok => 0, error => ($res->{'error'} // 'apply_failed'), message => ($@ || $res->{'message'} || 'the operation could not be applied'), document => $doc };
	}
	return {
		ok => 1,
		op => $res->{'op'},
		summary => $res->{'summary'},
		( ref $res->{'result'} eq 'HASH' ? ( result => $res->{'result'} ) : () ),
		warnings => $val->{'warnings'},
		verify => ($clean->{'verify'} ? 1 : 0),
		document => $doc,
	};
}

# Pull a JSON plan object out of the model's reply (code fences and prose are
# tolerated). Returns ($plan, undef) or (undef, error).
sub design_consultant_parse_reply {
	my ($text) = @_;
	return (undef, 'the model returned no text') unless defined $text && !ref $text && length $text;
	my $s = "$text";
	$s =~ s/\r//g;
	$s =~ s/\A\s+|\s+\z//g;
	$s =~ s/\A```[a-zA-Z]*\s*//;
	$s =~ s/\s*```\z//;
	require JSON::PP;
	my $decoded = eval { JSON::PP->new->utf8->decode($s) };
	if (ref $decoded eq 'HASH' || ref $decoded eq 'ARRAY') { return ($decoded, undef); }
	my $start = index($s, '{');
	my $end = rindex($s, '}');
	if ($start >= 0 && $end > $start) {
		my $slice = substr($s, $start, $end - $start + 1);
		my $d2 = eval { JSON::PP->new->utf8->decode($slice) };
		return ($d2, undef) if ref $d2 eq 'HASH' || ref $d2 eq 'ARRAY';
	}
	return (undef, 'the model reply did not contain a JSON plan');
}

# Ask the consultant a question about the design. The reply is parsed into a
# plan and validated; the operations are never applied here. %opt may supply a
# mock_reply (tests/mock model) or a caller coderef receiving ($role, $messages,
# $thinking) and returning ($text, $err) - otherwise subs::ai_chat_role runs.
sub design_consultant_ask {
	my ($doc, $question, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $q = _c_trim($question);
	return { ok => 0, error => 'no_question', message => 'ask the consultant a question' } unless length $q;
	$q = substr($q, 0, $MAX_TEXT);
	my ($role, $model) = _c_role_model();
	my $ctx = design_consultant_context($doc, selected => ($opt{'selected'} || []));
	my $tools = design_consultant_tools();
	my $system = "You are the Design consultant inside JawnOS. You read the structured design (entities, parameters, derived analyses, rules, parts) and answer by proposing a JSON plan of design operations for the person to review and play back one at a time. Never write a derived value: a derived value is written only by running or recomputing the analysis that computes it. Valid ops: " . join(', ', @{ $tools->{'ops'} }) . ". Forbidden ops: " . join(', ', @{ $tools->{'forbidden'} }) . ". Answer ONLY with a JSON object like {\"ops\":[{\"op\":\"set_parameter\",\"name\":\"wall_t\",\"value\":12,\"unit\":\"cm\"}],\"explanation\":\"...\"}. Ask for more information if the design lacks a value; unknown values stay unknown, never guessed as datasheet. Safety-critical values need a qualified professional. Context: " . $ctx->{'text'};
	my @messages = (
		{ role => 'system', content => $system },
		{ role => 'user', content => $q },
	);
	my ($reply, $err);
	if (defined $opt{'mock_reply'}) {
		$reply = $opt{'mock_reply'};
		$err = $opt{'mock_error'};
		$model = defined $opt{'model'} && length "$opt{'model'}" ? "$opt{'model'}" : 'mock-consultant';
	}
	elsif (ref $opt{'caller'} eq 'CODE') {
		($reply, $err) = eval { $opt{'caller'}->($role, \@messages, '') };
		$err = "$@" if $@ && !$err;
	}
	else {
		($reply, $err) = eval { &subs::ai_chat_role($role, \@messages, '', {}) };
		$err = "$@" if $@ && !$err;
	}
	if ($err || !defined $reply) {
		return { ok => 0, error => 'model_unavailable', message => ($err || 'the model role returned nothing'), role => $role, model => $model, privacy => $PRIVACY_NOTE };
	}
	my ($plan, $perr) = design_consultant_parse_reply($reply);
	if ($perr || !defined $plan) {
		return { ok => 0, error => 'bad_model_reply', message => ($perr || 'no JSON plan in the reply'), reply => "$reply", role => $role, model => $model, privacy => $PRIVACY_NOTE };
	}
	my $val = design_consultant_plan_validate($doc, $plan, %opt);
	return {
		ok => ($val->{'ok'} ? 1 : 0),
		reply => "$reply",
		explanation => (ref $plan eq 'HASH' && defined $plan->{'explanation'} && !ref $plan->{'explanation'} ? "$plan->{'explanation'}" : undef),
		plan => $val,
		role => $role,
		model => $model,
		applied => 0,
		safety => $SAFETY_NOTE,
		privacy => $PRIVACY_NOTE,
		( $val->{'ok'} ? () : ( error => 'plan_refused', message => join('; ', map { $_->{'message'} } @{ $val->{'errors'} || [] }) ) ),
	};
}

# One dispatcher for POST /manager/design/consultant: op => tools | context |
# plan | ask | apply. doc from req.document or the session's shared record.
sub design_consultant_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc(_c_trim($req->{'op'} // 'tools'));
	$op = 'tools' unless length $op;
	if ($op eq 'tools') {
		my ($role, $model) = _c_role_model();
		my $t = design_consultant_tools();
		$t->{'role'} = $role;
		$t->{'model'} = $model;
		return $t;
	}
	my $session = defined $req->{'session'} && !ref $req->{'session'} ? "$req->{'session'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,80}\z/;
	my %opt;
	$opt{'selected'} = $req->{'selected'} if ref $req->{'selected'} eq 'ARRAY';
	my $doc;
	if (ref $req->{'document'} eq 'HASH') { $doc = $req->{'document'}; }
	elsif (length $session) {
		my $loaded = eval { &subs::design_load($session) };
		$doc = ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH' ? $loaded->{'document'} : undef;
	}
	return { ok => 0, error => 'no_document', message => 'a session uuid or a design document is required' } unless ref $doc eq 'HASH';
	if ($op eq 'context') {
		my $ctx = design_consultant_context($doc, %opt);
		$ctx->{'tools'} = design_consultant_tools();
		$ctx->{'document'} = $doc;
		return $ctx;
	}
	if ($op eq 'plan') {
		my $val = design_consultant_plan_validate($doc, $req->{'plan'}, %opt);
		$val->{'document'} = $doc;
		return $val;
	}
	if ($op eq 'ask') {
		my $question = defined $req->{'question'} && !ref $req->{'question'} ? $req->{'question'} : $req->{'prompt'};
		my %aopt = %opt;
		$aopt{'mock_reply'} = $req->{'mock_reply'} if exists $req->{'mock_reply'};
		$aopt{'model'} = $req->{'model'} if defined $req->{'model'} && !ref $req->{'model'};
		my $res = eval { design_consultant_ask($doc, $question, %aopt) };
		$res = { ok => 0, error => 'consultant_failed', message => "$@" } if $@ || ref $res ne 'HASH';
		$res->{'document'} = $doc;
		return $res;
	}
	if ($op eq 'apply') {
		my $operation = ref $req->{'operation'} eq 'HASH' ? $req->{'operation'} : $req;
		my $res = eval { design_consultant_apply_op($doc, $operation, %opt) };
		$res = { ok => 0, error => 'apply_failed', message => "$@" } if $@ || ref $res ne 'HASH';
		$res->{'document'} = $doc;
		if (length $session && ref $res eq 'HASH' && $res->{'ok'}) {
			my $saved = eval { &subs::design_save($session, $doc) };
			$res->{'document'} = $saved->{'document'} if ref $saved eq 'HASH' && ref $saved->{'document'} eq 'HASH';
		}
		return $res;
	}
	return { ok => 0, error => 'unknown_op', message => "unknown consultant op '$op' (tools, context, plan, ask, apply)" };
}

1;
