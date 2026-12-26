#!/usr/bin/perl

# scripts/stage_logic.pl
#
# A bounded, dev-only specification of Stage's mode/level resolver, written for
# the house's shared Datalog engine (lib/JawnOS/Domain/Datalog.pm) instead of a
# private parser and evaluator. It is a proof tool, not a runtime: nothing in
# JawnOS loads it, and no SWI-Prolog is required. `--check` proves the
# specification against lib/JawnOS/Stage/Mode.pm; `--explain` prints a
# derivation.
#
# The engine's only arithmetic is `within`, so - the HealthLogic pattern - the
# numbers stay in Perl. The driver injects the base+offset sum and the cap/min
# results the case needs as ground facts; the program relates them and encodes
# the layer precedence (safety/policy > context > content > room/base).
#
# The vocabulary is not restated here: facts are generated from
# JawnOS::Stage::Mode::stage_mode_definitions and its declared role map, so a
# new tone key is one edit in Mode.pm and appears here automatically. A role
# the spec cannot model fails closed.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Scalar::Util qw(looks_like_number);
use JawnOS::Stage::Mode ();
use JawnOS::Domain::Datalog ();

my $DEFAULT_BUDGET = 20_000;

# Roles the evaluator can express. `layer` selects precedence, `volume` is the
# room base, `offset` an additive content offset, `cap` a context ceiling and
# `tone` a value copied to the device. A new role must be modelled here (and in
# the rules below) before any mode can use it.
my %MODELLED_ROLE = map { $_ => 1 } qw(layer volume offset cap tone);

sub main {
	my @argv = @_;
	my $budget = $DEFAULT_BUDGET;
	my $check = 0;
	my $explain;
	while (@argv) {
		my $arg = shift @argv;
		if ($arg eq '--check')   { $check = 1; next }
		if ($arg eq '--explain') { $explain = shift @argv; next }
		if ($arg eq '--budget')  { $budget = shift @argv; next }
		if ($arg eq '--help' || $arg eq '-h') { usage(); return 0 }
		print STDERR "stage_logic: unknown argument '$arg'\n";
		usage();
		return 2;
	}
	return run_check($budget) if $check;
	return run_explain($explain, $budget) if defined $explain;
	usage();
	return 2;
}

sub usage {
	print STDERR <<'END';
usage: perl scripts/stage_logic.pl --check [--budget N]
       perl scripts/stage_logic.pl --explain CASE [--budget N]

  --check       run the golden cases and compare with JawnOS::Stage::Mode
  --explain     print the derivation for one case (see --check output)
END
	return;
}

# ---------------------------------------------------------------------------
# The specification. These are rules over generated ground facts; every number
# (base, offset, sum, cap, device ceiling) is computed in Perl and injected as
# a fact, so the engine only relates and compares them.
# ---------------------------------------------------------------------------
my $RULES = <<'END';
; Stage mode/level specification. Ground vocabulary and per-case number facts
; are generated below; the rules encode validation, the policy gate and the
; layer precedence.

; ---- the house levels (not mode-definition keys; a fixed level set) -------
(fact (house_level passive))
(fact (house_level sound))
(fact (house_level quiet))
(fact (house_level mute))
(fact (house_level silence))

; ---- inputs, defaults and the name the request is known by -----------------
(rule (scene ?s) (scene_in ?s))
(rule (scene movie) (not (scene_in ?s)))
(rule (house ?l) (house_in ?l))
(rule (house sound) (not (house_in ?l)))
(rule (requested ?r) (requested_in ?r))
(rule (effective_mode ?r) (requested ?r))
(rule (effective_mode ?s) (not (requested ?r)) (scene ?s))

; ---- validate the closed vocabulary before applying anything --------------
(rule (error unknown_mode ?s) (scene ?s) (not (mode ?s)))
(rule (error not_room_mode ?s) (scene ?s) (mode ?s) (layer ?s ?l) (ne ?l room))
(rule (error unknown_mode ?r) (requested ?r) (not (mode ?r)))
(rule (error not_content_mode ?r) (requested ?r) (mode ?r) (layer ?r ?l)
  (ne ?l content) (ne ?l picture))
(rule (error unknown_house ?l) (house ?l) (not (house_level ?l)))

; ---- safety/policy is the highest layer; first match wins -----------------
(rule (stop blocked safety silence silence_context) (context silence))
(rule (stop blocked safety house_level house_silence)
  (not (context silence)) (house silence))
(rule (stop blocked safety house_level house_mute)
  (not (context silence)) (not (house silence)) (house mute))
(rule (stop blocked safety alarm_active alarm_blocked)
  (not (context silence)) (not (house silence)) (not (house mute))
  (context alarm))
(rule (stop deferred policy call_active call_deferred)
  (not (context silence)) (not (house silence)) (not (house mute))
  (not (context alarm)) (context call))

; ---- context cap: a cap, never a floor -------------------------------------
(rule (capped ?s) (summed ?s) (not (night_on)))
(rule (capped ?s) (night_on) (summed ?s) (not (night_cap ?c)))
(rule (capped ?c) (night_on) (night_cap ?c) (summed ?s) (lt ?c ?s))
(rule (capped ?s) (night_on) (night_cap ?c) (summed ?s) (ge ?s ?c))

; ---- device ceiling and the final level -----------------------------------
(rule (final ?m) (capped ?v) (device_cap ?m) (gt ?v ?m)
  (not (stop ?a ?b ?c ?d)) (not (error ?e ?f)))
(rule (final ?v) (capped ?v) (device_cap ?m) (le ?v ?m)
  (not (stop ?a ?b ?c ?d)) (not (error ?e ?f)))

; ---- derivation steps, so the trace and --explain share one model ---------
(rule (trace_base ?v) (base_val ?v))
(rule (trace_content ?r ?o ?s) (requested ?r) (offset_val ?r ?o) (summed ?s))
(rule (trace_night_changed ?c)
  (night_on) (night_cap ?c) (summed ?s) (capped ?c) (lt ?c ?s))
(rule (trace_night_same ?c ?v)
  (night_on) (night_cap ?c) (summed ?v) (capped ?v) (le ?v ?c))
(rule (trace_device ?m) (capped ?v) (device_cap ?m) (gt ?v ?m))
END

# ---------------------------------------------------------------------------
# Fact generation. Values are atoms or canonical numbers; a name that cannot be
# written as an atom fails closed rather than being silently skipped.
# ---------------------------------------------------------------------------
sub _atom {
	my ($value) = @_;
	die "stage_logic: missing term\n" unless defined $value && !ref $value;
	return (0 + $value) if $value =~ /^-?\d+(?:\.\d+)?$/;
	die "stage_logic: cannot represent '$value' as a term\n"
		unless $value =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
	return "$value";
}

sub _fact_line {
	my ($pred, @args) = @_;
	return '(fact (' . $pred . join('', map { ' ' . _atom($_) } @args) . '))';
}

# The mode catalogue the resolver itself builds: compiled definitions plus the
# valid stored entries. Same public catalogue, so a stored mode the resolver
# ignores is absent here too.
sub _catalogue {
	my ($definitions) = @_;
	my ($modes) = JawnOS::Stage::Mode::stage_mode_catalogue($definitions);
	return $modes || {};
}

# One fact per declared key, chosen by the role map. This is the one place the
# spec learns the vocabulary; it never names a key.
sub _vocabulary_facts {
	my ($modes) = @_;
	my @lines;
	for my $name (sort keys %{ $modes || {} }) {
		my $definition = $modes->{$name};
		push @lines, _fact_line('mode', $name);
		for my $key (sort keys %{ $definition }) {
			my $role = JawnOS::Stage::Mode::stage_mode_key_role($key);
			die "stage_logic: key '$key' has no declared role\n" unless defined $role;
			die "stage_logic: key '$key' has role '$role', which the spec cannot model;"
				. " add it to the role map and these rules\n" unless $MODELLED_ROLE{$role};
			my $value = $definition->{$key};
			my $pred = $role eq 'offset' ? 'offset'
				: $role eq 'volume' ? 'volume'
				: $role eq 'cap'    ? 'cap' : $role;  # layer, tone keep their names
			push @lines, _fact_line($pred, $name, $key, $value) if $role eq 'tone';
			push @lines, _fact_line($pred, $name, $value)      unless $role eq 'tone';
		}
	}
	return @lines;
}

# Turn one golden-case input into the ground facts the rules read. Arithmetic
# and validation happen here; the program only relates the results.
sub _case_facts {
	my ($input, $modes) = @_;
	$input = {} unless ref $input eq 'HASH';
	$modes ||= {};
	my @facts;

	my $scene = defined $input->{'scene'} && length $input->{'scene'}
		? "$input->{'scene'}" : 'movie';
	my $requested = defined $input->{'requested'} && length $input->{'requested'}
		? "$input->{'requested'}" : undef;
	my $house = defined $input->{'house'} && length $input->{'house'}
		? "$input->{'house'}" : 'sound';

	push @facts, [ 'scene_in', $scene ];
	push @facts, [ 'house_in', $house ] if defined $input->{'house'};
	push @facts, [ 'requested_in', $requested ] if defined $requested;

	my %context = map { $_ => 1 } @{ $input->{'context'} || [] };
	my %context_atom = (
		'late_night'  => 'night',
		'call_active' => 'call',
		'silence'     => 'silence',
		'alarm_active'=> 'alarm',
		'guests'      => 'guests',
		'padlock_locked' => 'padlock',
	);
	push @facts, [ 'context', $context_atom{$_} // $_ ] for sort keys %context;
	push @facts, [ 'night_on' ] if $context{'late_night'};
	push @facts, [ 'padlock' ]  if $context{'padlock_locked'};

	# The room/base floor. An invalid or absent room mode leaves the base
	# undefined; the validation rules above then name the real error.
	my $scene_def = $modes->{$scene};
	my $scene_room = $scene_def && ($scene_def->{'layer'} // '') eq 'room';
	my $base;
	if (defined $input->{'base_volume'}) {
		if (looks_like_number($input->{'base_volume'})) {
			$base = 0 + $input->{'base_volume'};
		}
		else {
			push @facts, [ 'error', 'base_volume_bad', 'base_volume' ];
		}
	}
	elsif ($scene_room) {
		$base = $scene_def->{'volume'};
		push @facts, [ 'error', 'no_base', $scene ]
			unless defined $base && looks_like_number($base);
	}
	push @facts, [ 'base_val', 0 + $base ] if defined $base;

	# The content offset. Only a known requested mode contributes one.
	my $offset = 0;
	if (defined $requested) {
		my $request_def = $modes->{$requested};
		$offset = $request_def->{'volume_offset'} // 0
			if $request_def && looks_like_number($request_def->{'volume_offset'} // 0);
	}
	push @facts, [ 'offset_val', defined $requested ? $requested : 'zero', 0 + $offset ];
	push @facts, [ 'summed', 0 + $base + $offset ] if defined $base;

	# The context cap. The engine cannot add or min, so the ceiling is a fact.
	if ($context{'late_night'}) {
		my $night = $modes->{'night'};
		if ($night && ($night->{'layer'} // '') eq 'context'
			&& defined $night->{'max_volume'} && looks_like_number($night->{'max_volume'})) {
			push @facts, [ 'night_cap', 0 + $night->{'max_volume'} ];
		}
	}

	# The device ceiling. It is always present as a fact; the final rules
	# compare it with the capped level.
	if (defined $input->{'device_max'}) {
		if (looks_like_number($input->{'device_max'})) {
			push @facts, [ 'device_cap', 0 + $input->{'device_max'} ];
		}
		else {
			push @facts, [ 'error', 'device_max_bad', 'device_max' ];
		}
	}
	else {
		push @facts, [ 'device_cap', 100 ];
	}

	return \@facts;
}

# ---------------------------------------------------------------------------
# Golden cases. Inputs use the resolver's own names for context keys.
# ---------------------------------------------------------------------------
my @CASES = (
	{ 'name' => 'default movie 30',       'input' => {} },
	{ 'name' => 'movie+action 38',        'input' => { 'requested' => 'action' } },
	{ 'name' => 'movie+action+night 25',  'input' => { 'requested' => 'action', 'context' => ['late_night'] } },
	{ 'name' => 'party+night 25',         'input' => { 'scene' => 'party', 'context' => ['late_night'] } },
	{ 'name' => 'dialogue 34',            'input' => { 'requested' => 'dialogue' } },
	{ 'name' => 'cinema picture',          'input' => { 'requested' => 'cinema' } },
	{ 'name' => 'sports picture',          'input' => { 'requested' => 'sports' } },
	{ 'name' => 'game picture',            'input' => { 'requested' => 'game' } },
	{ 'name' => 'silence blocked',        'input' => { 'requested' => 'action', 'context' => ['silence'] } },
	{ 'name' => 'mute blocked',           'input' => { 'house' => 'mute' } },
	{ 'name' => 'call deferred',          'input' => { 'requested' => 'action', 'context' => ['call_active'] } },
	{ 'name' => 'unknown mode error',     'input' => { 'scene' => 'disco' } },
	{ 'name' => 'device cap 35',          'input' => { 'requested' => 'action', 'device_max' => 35 } },
	{ 'name' => 'base override',          'input' => { 'requested' => 'action', 'base_volume' => 22 } },
);

my %ERROR_TEXT = (
	'unknown_mode'    => sub { return "unknown mode '$_[0]'" },
	'not_room_mode'   => sub { return "mode '$_[0]' is not a room mode" },
	'not_content_mode'=> sub { return "mode '$_[0]' is not a content or picture mode" },
	'unknown_house'   => sub { return "unknown house level '$_[0]'" },
	'base_volume_bad' => sub { return 'base_volume must be a number' },
	'device_max_bad'  => sub { return 'device_max must be a number' },
	'no_base'         => sub { return "mode '$_[0]' has no base volume" },
);

my %STOP_TEXT = (
	'silence_context' => 'house silenced; blocked',
	'house_silence'   => 'house level silence; blocked',
	'house_mute'      => 'house level mute; media blocked',
	'alarm_blocked'   => 'alarm active; media blocked',
	'call_deferred'   => 'call active; deferred',
);

sub _fact_text {
	my ($term) = @_;
	return '' unless ref $term eq 'ARRAY';
	return ($term->[0] // '') . '(' . join(',', @{$term}[ 1 .. $#$term ]) . ')';
}

sub _resolve {
	my ($input, $budget, $definitions) = @_;
	my $modes = _catalogue($definitions);
	my $source = $RULES . "\n" . join("\n", _vocabulary_facts($modes)) . "\n";
	my $program = subs::datalog_read($source);
	return { ok => 0, error => 'read_error', detail => $program->{detail}, source_error => $program->{error} }
		unless $program->{ok};
	my $edb = _case_facts($input, $modes);
	my $eval = subs::datalog_eval($program, $edb, { max_steps => $budget });
	return { ok => 0, error => $eval->{error} // 'datalog_error', detail => $eval->{detail} }
		unless $eval->{ok};
	return { eval => $eval, program => $program, edb => $edb };
}

sub _outcome {
	my ($run) = @_;
	my $by = $run->{'eval'}{'by_pred'} || {};
	my ($mode) = map { $_->[1] } @{ $by->{'effective_mode'} || [] };
	my @errors = sort {
		"$a->[1]" cmp "$b->[1]" || "$a->[2]" cmp "$b->[2]"
	} @{ $by->{'error'} || [] };
	my @stops = @{ $by->{'stop'} || [] };
	my @finals = @{ $by->{'final'} || [] };

	my %out = (
		ok => 1, mode => $mode, volume => undef,
		blocked => 0, deferred => 0, error => undef,
		layer => undef, source => undef, trace => '', key => undef,
		tone_keys => [ sort map { $_->[2] } @{ $by->{'tone'} || [] } ],
	);

	if (@errors) {
		my ($kind, $detail) = @{ $errors[0] }[ 1, 2 ];
		my $text = $ERROR_TEXT{$kind} ? $ERROR_TEXT{$kind}->($detail) : "$kind '$detail'";
		@out{'ok', 'error', 'trace'} = (0, $text, $text);
		$out{'key'} = $errors[0];
	}
	elsif (@stops) {
		my ($status, $layer, $source, $code) = @{ $stops[0] }[ 1 .. 4 ];
		my $text = $STOP_TEXT{$code} // $code;
		$out{'blocked'}  = $status eq 'blocked'  ? 1 : 0;
		$out{'deferred'} = $status eq 'deferred' ? 1 : 0;
		@out{'layer', 'source', 'trace'} = ($layer, $source, $text);
		$out{'key'} = $stops[0];
	}
	elsif (@finals) {
		$out{'volume'} = $finals[0][1];
		$out{'trace'} = _render_trace($by);
		$out{'key'} = $finals[0];
	}
	else {
		@out{'ok', 'error', 'trace'} = (0, 'no derivation', 'no derivation');
	}
	return \%out;
}

sub _render_trace {
	my ($by) = @_;
	my @trace;
	push @trace, 'padlock locked; media unaffected' if @{ $by->{'padlock'} || [] };
	my ($base) = map { $_->[1] } @{ $by->{'trace_base'} || [] };
	my ($content) = @{ $by->{'trace_content'} || [] };
	if ($content && defined $base) {
		push @trace, "base $base + $content->[1] $content->[2] = $content->[3]";
	}
	elsif (defined $base) {
		push @trace, "base $base";
	}
	my ($changed) = map { $_->[1] } @{ $by->{'trace_night_changed'} || [] };
	my ($same) = @{ $by->{'trace_night_same'} || [] };
	if (defined $changed) {
		push @trace, "night cap $changed => $changed";
	}
	elsif ($same) {
		push @trace, "night cap $same->[1] (no change) => $same->[2]";
	}
	my ($device) = map { $_->[1] } @{ $by->{'trace_device'} || [] };
	push @trace, "device cap $device => $device" if defined $device;
	return join('; ', @trace);
}

# A callable seam for the risk test: resolve one input through the spec only.
sub stage_logic_outcome {
	my ($input, $budget, $definitions) = @_;
	my $run = _resolve($input, $budget, $definitions);
	return { ok => 0, error => $run->{error}, trace => $run->{error} }
		unless $run->{'eval'};
	return _outcome($run);
}

sub resolver_options {
	my ($input) = @_;
	my %opts;
	$opts{'scene_mode'}   = $input->{'scene'}        if defined $input->{'scene'};
	$opts{'requested'}    = $input->{'requested'}    if defined $input->{'requested'};
	$opts{'house_level'}  = $input->{'house'}        if defined $input->{'house'};
	$opts{'base_volume'}  = $input->{'base_volume'}  if defined $input->{'base_volume'};
	$opts{'device_max'}   = $input->{'device_max'}   if defined $input->{'device_max'};
	$opts{'definitions'}  = $input->{'definitions'}  if ref $input->{'definitions'} eq 'HASH';
	my %context;
	$context{$_} = 1 for @{ $input->{'context'} || [] };
	$opts{'context'} = \%context;
	return \%opts;
}

sub compare {
	my ($resolver, $logic) = @_;
	my @diff;
	my $r_ok = $resolver->{'ok'} ? 1 : 0;
	my $l_ok = $logic->{'ok'}    ? 1 : 0;
	push @diff, "ok: resolver=$r_ok logic=$l_ok" if $r_ok != $l_ok;

	my $r_mode = defined $resolver->{'mode'} ? "$resolver->{'mode'}" : '<undef>';
	my $l_mode = defined $logic->{'mode'}    ? "$logic->{'mode'}"    : '<undef>';
	push @diff, "mode: resolver=$r_mode logic=$l_mode" if $r_mode ne $l_mode;

	my ($rv, $lv) = ($resolver->{'volume'}, $logic->{'volume'});
	if (defined $rv != defined $lv) {
		push @diff, 'volume: resolver=' . (defined $rv ? $rv : '<undef>')
			. ' logic=' . (defined $lv ? $lv : '<undef>');
	}
	elsif (defined $rv && $rv != $lv) {
		push @diff, "volume: resolver=$rv logic=$lv";
	}

	for my $flag (qw(blocked deferred)) {
		my $r = $resolver->{$flag} ? 1 : 0;
		my $l = $logic->{$flag}    ? 1 : 0;
		push @diff, "$flag: resolver=$r logic=$l" if $r != $l;
	}

	my $r_error = defined $resolver->{'error'} ? "$resolver->{'error'}" : '';
	my $l_error = defined $logic->{'error'}    ? "$logic->{'error'}"    : '';
	push @diff, "error: resolver=[$r_error] logic=[$l_error]" if $r_error ne $l_error;

	if ($resolver->{'blocked'} || $resolver->{'deferred'}) {
		my $reason = $resolver->{'reasons'}[0] || {};
		my $r_layer  = $reason->{'layer'}  // '';
		my $r_source = $reason->{'source'} // '';
		my $l_layer  = $logic->{'layer'}    // '';
		my $l_source = $logic->{'source'}   // '';
		push @diff, "layer: resolver=$r_layer logic=$l_layer"
			if $r_layer ne $l_layer;
		push @diff, "source: resolver=$r_source logic=$l_source"
			if $r_source ne $l_source;
	}

	my $r_trace = join('; ', @{ $resolver->{'trace'} || [] });
	my $l_trace = defined $logic->{'trace'} ? $logic->{'trace'} : '';
	push @diff, "trace: resolver=[$r_trace] logic=[$l_trace]"
		if $r_trace ne $l_trace;

	return @diff;
}

sub summarize {
	my ($logic) = @_;
	return "blocked ($logic->{'source'})"  if $logic->{'blocked'};
	return "deferred ($logic->{'source'})" if $logic->{'deferred'};
	return "error $logic->{'error'}"        unless $logic->{'ok'};
	return "mode=$logic->{'mode'} volume=$logic->{'volume'} trace=[$logic->{'trace'}]";
}

sub run_check {
	my ($budget) = @_;
	my $failures = 0;
	for my $case (@CASES) {
		my $resolver = JawnOS::Stage::Mode::stage_mode_resolve(
			resolver_options($case->{'input'})
		);
		my $run = _resolve($case->{'input'}, $budget, $case->{'input'}{'definitions'});
		my $logic = $run->{'eval'} ? _outcome($run) : $run;
		my @diff = compare($resolver, $logic);
		if (@diff) {
			print "FAIL $case->{'name'}\n";
			print "  $_\n" for @diff;
			$failures++;
		}
		else {
			printf "ok   %-22s %s\n", $case->{'name'}, summarize($logic);
		}
	}
	if ($failures) {
		print "\n$failures of " . scalar(@CASES)
			. " case(s) disagree with JawnOS::Stage::Mode\n";
		return 1;
	}
	print "\nall " . scalar(@CASES)
		. " cases agree with JawnOS::Stage::Mode\n";
	return 0;
}

sub _render_proof {
	my ($run, $goal, $budget) = @_;
	my $proof = subs::datalog_explain($run->{'program'}, $run->{'edb'}, $goal, { max_steps => $budget });
	if (!$proof->{ok} || !$proof->{proved}) {
		print "  (no proof)\n";
		return;
	}
	for my $step ( @{ $proof->{'proof'} || [] } ) {
		my $head = _fact_text($step->{'head'});
		my @body = map { _fact_text($_) } @{ $step->{'body'} || [] };
		print "  $head <= " . join(', ', @body) . "\n";
	}
	return;
}

sub run_explain {
	my ($name, $budget) = @_;
	my ($case) = grep {
		defined $name
			&& ($_->{'name'} eq $name || index($_->{'name'}, $name) >= 0)
	} @CASES;
	if (!$case) {
		print STDERR "stage_logic: no case matching '" . ($name // '') . "'\n";
		print STDERR 'cases: ' . join(', ', map { $_->{'name'} } @CASES) . "\n";
		return 2;
	}

	my $run = _resolve($case->{'input'}, $budget, $case->{'input'}{'definitions'});
	if (!$run->{'eval'}) {
		print STDERR 'stage_logic: ' . ($run->{error} // 'error')
			. (defined $run->{detail} ? " ($run->{detail})" : '') . "\n";
		return 2;
	}
	my $logic = _outcome($run);
	print "case: $case->{'name'}\n";
	print 'input: ',
		(@{ $run->{'edb'} } ? join(', ', map { _fact_text($_) } @{ $run->{'edb'} }) : '(defaults only)'),
		"\n";
	print 'outcome: ', summarize($logic), "\n\n";
	print "derivation:\n";
	if (defined $logic->{'key'}) {
		_render_proof($run, $logic->{'key'}, $budget);
	}
	else {
		print "  (no derivation)\n";
	}
	return 0;
}

exit main(@ARGV) unless caller;
