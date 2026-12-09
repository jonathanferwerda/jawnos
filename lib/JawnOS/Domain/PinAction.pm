package subs;

# PinAction: a pin's natural-language prompt is compiled once at save time into
# a stored Guide action, then run deterministically on press. A physical press is
# the confirmation: the compiled action was reviewed when the pin was saved, so
# no second confirmation is asked at press time.
#
# pin_prompt_compile never writes the DB and never invents an action. The two
# families a house pin actually uses - volume and the music transport - are read
# here as data, so a pin works with no model. The Guide's deterministic rules
# follow. Only when neither matches does the model propose one action, which is
# checked against the same closed registry before it is stored.
use strict;
use warnings;

# The device words a volume sentence may name, singular and plural. Target.pm
# owns the full roster grammar; this only decides whether a trailing phrase is a
# target at all, so a number ("to 50") is never mistaken for a machine.
my @TARGET_TYPES = qw(hmmm printer watch teletype computer router mobile server client controller microcontroller);
my %TARGET_WORD = map { $_ => $_ }
	@TARGET_TYPES,
	(map { ($_ . 's' => $_) } @TARGET_TYPES),
	(computers => 'computer', mobiles => 'mobile', servers => 'server',
	 watches => 'watch', teletypes => 'teletype', routers => 'router',
	 controllers => 'controller', microcontrollers => 'microcontroller',
	 clients => 'client', printers => 'printer', hmmms => 'hmmm');

# ($prompt, %opts) -> { ok, action, program, source, error, detail }
# A deterministic hit is { ok => 1, action => { action => $verb, %params },
# source => 'builtin'|'rule'|'fast' }. An empty prompt is 'empty'; one no rule
# knows is 'not_understood' (never a guessed action).
sub pin_prompt_compile {
	my ($prompt, @opts) = @_;
	my %opts = @opts;
	my $text = defined $prompt ? "$prompt" : '';
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'empty' } unless length $text;

	my $builtin = &_pin_prompt_builtin($text, \%opts);
	return $builtin if ref $builtin eq 'HASH';

	# Deterministic next, no model. `guide_turn_action_rule` is the clear-intent
	# rule; `guide_turn_action_fast` is the learned defaulted-read path. Both
	# answer { action, params }, and the stored form flattens params beside the
	# verb so a press runs exactly what was reviewed.
	my $compiled = eval { &subs::guide_turn_action_rule({ %opts, question => $text }) };
	if (ref $compiled eq 'HASH' && ($compiled->{'action'} // '') ne '') {
		my %params = ref $compiled->{'params'} eq 'HASH' ? %{ $compiled->{'params'} } : ();
		return {
			ok     => 1,
			action => { action => $compiled->{'action'}, %params },
			source => 'rule',
		};
	}
	$compiled = eval { &subs::guide_turn_action_fast({ %opts, question => $text }) };
	if (ref $compiled eq 'HASH' && ($compiled->{'action'} // '') ne '') {
		my %params = ref $compiled->{'params'} eq 'HASH' ? %{ $compiled->{'params'} } : ();
		return {
			ok     => 1,
			action => { action => $compiled->{'action'}, %params },
			source => 'fast',
		};
	}

	# Last, the model. A pin has no screen, so it is offered the declared guide
	# tools that can run requestless plus the pin's app actions; the answer is
	# checked against the same closed registry the executor uses. A model is not
	# a way to smuggle a verb nobody declared.
	my $model = &_pin_prompt_model($text, \%opts);
	return $model if $model->{'ok'};
	my $why = $model->{'detail'} // '';
	return {
		ok => 0,
		error => ($why eq 'no_model' ? 'no_model' : 'not_understood'),
		detail => $why,
	};
}

# The two shapes a pin is actually pointed at. Both compile to a declared app
# action, never a shell command and never a measurement row.
# The model fallback. This is the only path that spends a model call, and it
# runs at save time, never on a press. The model is offered the requestless
# guide tools and the pin's app actions; the answer is validated before it can
# be stored.
sub _pin_prompt_model {
	my ($text, $opts) = @_;
	my $model = exists $opts->{'model'}
		? ($opts->{'model'} // '')
		: eval { &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }) };
	my $call = $opts->{'model_call'};
	return { detail => 'no_model' } unless ref $call eq 'CODE' || length $model;

	# The app the pin is attached to and the app the sentence names are both
	# worth offering; a pin whose sentence names another app must be able to
	# reach it. With neither, the two families a pin drives most often are the
	# fallback, so "make it quieter" still has an action.
	my $pin_app = $opts->{'app'} // '';
	my $scope = eval { &subs::voice_funnel_resolve($text, $model, '') };
	my $said_app = ($scope && ref $scope eq 'HASH' && $scope->{'ok'}) ? ($scope->{'app'} // '') : '';
	my (@apps, %seen_app);
	foreach my $candidate ($pin_app, $said_app) {
		next unless defined $candidate && length $candidate;
		next if $seen_app{lc $candidate}++;
		push @apps, $candidate;
	}
	push @apps, qw(sound music) unless @apps;
	%seen_app = ();
	my @unique;
	foreach my $a (@apps) {
		next if $seen_app{lc $a}++;
		push @unique, $a;
	}
	@apps = @unique;
	my %allowed_app = map { $_ => 1 } @apps;

	# The meta verbs need a screen, a conversation or a live read of the house;
	# the appointment verbs are browser-side plans, not server executions. A pin
	# can run only the verbs the executor really runs with no screen attached.
	my %guide_ok = map { $_ => 1 } qw(find open_app close_app say play_music program);
	my %only = map { $_->{'name'} => 1 }
		grep { !$_->{'planned'} && $guide_ok{$_->{'name'}} } @gb::guide_tools;

	# Only the actions this machine may run are offered, so the model is not
	# invited to choose one the executor would refuse.
	my $here = eval { &subs::device_setter() } || '';
	my $allow = sub {
		my ($entry) = @_;
		return &subs::target_device_applies($here, $entry->{'applies'});
	};

	my $system = &help::actions_prompt(\%only, 0, '', 0, 'guide', $apps[0]) . "\n";
	my $briefing = ($scope && ref $scope eq 'HASH' && $scope->{'ok'} && length($scope->{'briefing'} // ''))
		? $scope->{'briefing'} : '';
	$system .= $briefing . "\n" if length $briefing;
	my $listed = 0;
	foreach my $app (@apps) {
		my $acts = &help::app_action_lines($app, $allow);
		next unless length $acts;
		$system .= $acts;
		my $contract = &help::capability_lines($app, $allow);
		$system .= $contract if length $contract;
		$listed++;
	}
	$system .= 'Use only a listed "do" and its parameter names in "params".' . "\n" if $listed;
	$system .= 'Only actions that run on this machine are listed; leave out an action this machine cannot run.' . "\n";
	$system .= 'The person is writing the prompt for a physical pin in the house. Reply with one action the house can run with no screen attached. Do not use page, request_tool, capabilities, data, remember_rule, forget_rule or close_windows.' . "\n";
	my $user = 'USER: ' . $text . "\n\nReply with the single JSON action.";

	my $out;
	if (ref $call eq 'CODE') {
		$out = eval { $call->($system, $user, $model) };
		return { detail => 'model_error' } if $@;
	}
	else {
		($out) = &subs::evaluation_model_call_role(
			'help_assistant', $system, $user,
			&subs::ai_role_thinking_effective('help_assistant'), { json => 1 });
	}
	my $action = ref $out eq 'HASH' ? $out : ($out ? &subs::json_from_model($out) : undef);
	return { detail => 'model_empty' } unless ref $action eq 'HASH';

	# The reviewed action is what runs; the press adds the confirmation itself.
	delete $action->{'confirmed'};
	delete $action->{'unlock'};
	my $bad = &_pin_action_valid($action, $apps[0], \%allowed_app);
	return { detail => $bad } if length $bad;

	return { ok => 1, action => $action, source => 'model', model => $model };
}

# The closed check: one action, or a flat program of them, naming only a
# declared guide tool or a declared app action with its own parameter names.
# Returns '' when it is safe to store, or the reason it is not.
sub _pin_action_valid {
	my ($action, $app, $allowed_apps) = @_;
	my $verb = defined $action->{'action'} ? "$action->{'action'}" : '';
	return 'missing_action' unless length $verb;
	my %deny = map { $_ => 1 } qw(page request_tool remember_rule forget_rule close_windows capabilities consult_coding data);
	return 'verb_not_allowed:' . $verb if $deny{$verb};

	if ($verb eq 'app') {
		my $a = &subs::unformat_name($action->{'app'} // '');
		my $do = lc($action->{'do'} // '');
		return 'missing_app_action' unless length $a && length $do;
		my $entry = eval { &help::app_action_find($a, $do) };
		return 'unknown_app_action:' . $a . '/' . $do unless $entry;
		# The model may name only an app whose actions it was offered; a
		# hallucinated app must not reach the registry by name.
		if (ref $allowed_apps eq 'HASH' && !$allowed_apps->{$a}) {
			return 'app_not_offered:' . $a;
		}
		my $given = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {};
		my %allowed = map { $_ => 1 } keys %{ $entry->{'params'} || {} };
		foreach my $k (sort keys %{$given}) {
			return 'unknown_param:' . $k unless $allowed{$k};
			return 'structured_param:' . $k if ref $given->{$k};
		}
		foreach my $k (sort keys %{ $entry->{'required'} || {} }) {
			return 'missing_param:' . $k unless length($given->{$k} // '');
		}
		# `applies` names the machines that run the action. A named target is
		# checked against it; with no target the action runs here.
		if (ref $entry->{'applies'} eq 'ARRAY' && @{$entry->{'applies'}}) {
			my $target = defined $given->{'target'} ? $given->{'target'}
				: defined $given->{'machine'} ? $given->{'machine'} : '';
			if (length $target && !ref $target) {
				my $res = eval { &subs::target_resolve($target) };
				if (ref $res eq 'HASH' && $res->{'ok'} && @{ $res->{'targets'} || [] }) {
					my $ok = grep {
						ref $_ eq 'HASH' && &subs::target_device_applies($_->{'device'}, $entry->{'applies'})
					} @{ $res->{'targets'} };
					return 'not_applicable' unless $ok;
				}
			}
			elsif (!&subs::target_device_applies(&subs::device_setter(), $entry->{'applies'})) {
				return 'not_applicable';
			}
		}
		return '';
	}

	if ($verb eq 'program') {
		my $steps = ref $action->{'steps'} eq 'ARRAY' ? $action->{'steps'} : [];
		return 'empty_program' unless @$steps;
		return 'program_too_long' if @$steps > 8;
		my $i = 0;
		foreach my $step ( @$steps ) {
			$i++;
			return 'program_step:' . $i unless ref $step eq 'HASH';
			return 'program_step:' . $i . ':nested' if (($step->{'action'} // '') eq 'program');
			my $bad = &_pin_action_valid($step, $app, $allowed_apps);
			return 'program_step:' . $i . ':' . $bad if length $bad;
		}
		return '';
	}

	my %known = map { $_ => 1 } qw(program app say find open_app close_app play_music money);
	my $learned = eval { &help::learned_verbs() } || [];
	$known{ $_->{'name'} } = 1 for @{$learned};
	my $definitions = eval { &help::definition_verb_names('guide') } || [];
	$known{$_} = 1 for @{$definitions};
	return '' if $known{$verb};
	return 'unknown_verb:' . $verb;
}

# The two shapes a pin is actually pointed at. Both compile to a declared app
# action, never a shell command and never a measurement row.
sub _pin_prompt_builtin {
	my ($text, $opts) = @_;
	my $low = lc $text;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;

	if (my $vol = &_pin_volume_action($low, $opts)) {
		return $vol;
	}
	if (my $transport = &_pin_transport_action($low, $opts)) {
		return $transport;
	}
	return undef;
}

# "volume down 10% on all computer devices", "turn up the sound", "set the
# volume to 40". The amount is a delta when a direction word is present and an
# absolute level when the sentence says "to". The target is resolved once so a
# pin cannot store a machine the roster does not know.
sub _pin_volume_action {
	my ($low, $opts) = @_;
	return undef unless $low =~ /\b(?:volume|vol|sound)\b/;
	return undef unless $low =~ /\b(?:up|down|raise|lower|increase|decrease|louder|quieter|set|to|by)\b/
		|| $low =~ /\bvol(?:ume)?\s*[+-]?\s*\d+/
		|| $low =~ /\{\s*value\s*\}/;

	my $dir = '';
	$dir = 'down' if $low =~ /\b(?:down|lower|decrease|quieter)\b/;
	$dir = 'up'   if !$dir && $low =~ /\b(?:up|raise|increase|louder)\b/;

	my $amount;
	# A pot's prompt names the position, not a number: the editor's calibration
	# fills {value} at press time, so the same compiled action follows the knob.
	if ($low =~ /\{\s*value\s*\}/) {
		$amount = { volume => '{value}' };
	}
	elsif ($low =~ /\b(?:to|at)\s*(\d+)\s*%?/) {
		$amount = { volume => $1 };
	}
	elsif ($low =~ /\b(?:by|down|up)\s*(\d+)\s*%?/ || $low =~ /\b(\d+)\s*%/) {
		my $n = $1;
		$dir = 'down' unless $dir || $low =~ /\b(?:up|raise|increase|louder)\b/;
		$amount = { delta => ($dir eq 'up' ? 1 : -1) * $n };
	}
	elsif ($dir) {
		$amount = { delta => ($dir eq 'up' ? 1 : -1) * 10 };
	}
	return undef unless $amount;

	my ($spec, $canon) = &_pin_target_spec($low, $opts);
	return { ok => 0, error => 'unknown_target', detail => $canon }
		unless $spec;

	my %params = (%{$amount}, target => $canon);
	return {
		ok     => 1,
		action => { action => 'app', app => 'sound', do => 'set_volume', params => \%params },
		source => 'builtin',
	};
}

# "play", "pause", "next", "rewind 30", "fast forward", "play on the laptop".
# A bare control is the transport; a play that names something to play is left
# to the Guide, because this must not swallow a search as a resume.
sub _pin_transport_action {
	my ($low, $opts) = @_;
	return undef unless $low =~ /^(?:please\s+)?(play|resume|unpause|pause|stop|next|skip|previous|prev|back|rewind|rew|fast[ -]?forward|ff|seek)\b/;
	my $word = $1;
	my $rest = $low;
	$rest =~ s/^(?:please\s+)?\Q$word\E\b//;
	$rest =~ s/^\s+|\s+$//g;

	my %params;
	if ($word =~ /^(?:play|resume|unpause)$/) {
		return undef if length $rest && $rest !~ /^(?:music|something|it|that|now|again|please)$/
			&& $rest !~ /^on\s+(?:the\s+)?\S/;
		$params{'action'} = 'play';
	}
	elsif ($word eq 'pause') { $params{'action'} = 'pause'; }
	elsif ($word eq 'stop')  { $params{'action'} = 'stop'; }
	elsif ($word =~ /^(?:next|skip)$/) { $params{'action'} = 'next'; }
	elsif ($word =~ /^(?:previous|prev|back)$/) { $params{'action'} = 'previous'; }
	else {
		my $n = $rest =~ /(-?\d+)/ ? $1 : 10;
		my $sign = $word =~ /^(?:rewind|rew)$/ ? -1 : 1;
		$params{'action'} = 'seek_delta';
		$params{'delta'} = $sign * abs($n);
	}

	if ($rest =~ /\bon\s+(?:the\s+)?(.+)$/) {
		my ($spec, $canon) = &_pin_target_spec('on ' . $1, $opts);
		return { ok => 0, error => 'unknown_target', detail => $canon } unless $spec;
		$params{'machine'} = $canon if defined $canon && $canon ne 'self' && $canon ne 'all';
	}

	return {
		ok     => 1,
		action => { action => 'app', app => 'music', do => 'transport', params => \%params },
		source => 'builtin',
	};
}

# Return ($spec, $canonical) when the sentence names a target, else
# ({scope=>'all'}, 'all') as the house default, or (undef, $why) when it names
# something the roster does not know.
sub _pin_target_spec {
	my ($low, $opts) = @_;
	my $spec;
	if ($low =~ /\b(?:whole house|everywhere)\b/) {
		$spec = { scope => 'all' };
	}
	elsif ($low =~ /\b(?:on|for|to)\s+(?:all\s+)?(?:the\s+)?([a-z]+)\s+(?:devices?|machines?)\b/) {
		# "all computer devices" is a type, not the whole house: the device
		# word narrows the set before "all" is read.
		my $word = $1;
		$spec = { scope => 'type', type => $TARGET_WORD{$word} }
			if $TARGET_WORD{$word};
	}
	elsif ($low =~ /\b(?:on|for|to)\s+(?:all|every)\b/) {
		$spec = { scope => 'all' };
	}
	elsif ($low =~ /\b(?:on|for|to)\s+(?:the\s+)?([a-z][a-z0-9 '\-]{0,40}?)\s*$/) {
		my $word = $1;
		$word =~ s/\s+$//;
		if ($TARGET_WORD{$word}) {
			$spec = { scope => 'type', type => $TARGET_WORD{$word} };
		}
		elsif ($word =~ /^(?:me|self|this)$/) {
			$spec = { scope => 'self' };
		}
		elsif ($word =~ /[a-z]/i) {
			$spec = { scope => 'machine', name => $word };
		}
	}
	# A sentence that names no target is the house, matching the old
	# every-machine command the pin used to run.
	$spec ||= { scope => 'all' };

	my $res = eval {
		&subs::target_resolve($spec, $opts->{'rows'} ? (rows => $opts->{'rows'}) : ());
	};
	my $fallback = ($spec->{'scope'} eq 'all') ? 'all'
		: ($spec->{'scope'} eq 'self') ? 'self'
		: ($spec->{'scope'} eq 'type') ? $spec->{'type'}
		: $spec->{'name'};
	return ($spec, $fallback) unless ref $res eq 'HASH';
	return (undef, ($res->{'error'} || 'unknown_target')) unless $res->{'ok'};

	if (($res->{'scope'} // '') eq 'type') {
		return ($spec, $res->{'type'} || $fallback);
	}
	if (($res->{'scope'} // '') eq 'machine') {
		my ($first) = @{ $res->{'targets'} || [] };
		# The transport route resolves a machine by words, and its matcher reads
		# hostname/fqdn, not the signatorial. The hostname is the form every
		# caller accepts.
		my $canon = ref $first eq 'HASH'
			? ($first->{'hostname'} || $first->{'signatorial'} || '')
			: '';
		return ($spec, $canon || $fallback);
	}
	return ($spec, $res->{'scope'} eq 'self' ? 'self' : 'all');
}

# --- filling a compiled action with the press's live values -----------------
#
# A compiled action can carry placeholders so a pot press supplies the position
# it was turned to: `set_volume` to `{value}`. Only the three known tokens are
# replaced; unknown braces, non-string values and code refs are left alone, and
# the input is never mutated. The walk is bounded so a malformed blob cannot
# recurse forever.
my $pin_action_fill_walk;
$pin_action_fill_walk = sub {
	my ($node, $tokens, $depth) = @_;
	return $node if $depth > 8;
	if (ref $node eq 'HASH') {
		my %copy;
		$copy{$_} = $pin_action_fill_walk->($node->{$_}, $tokens, $depth + 1)
			for keys %$node;
		return \%copy;
	}
	if (ref $node eq 'ARRAY') {
		return [ map { $pin_action_fill_walk->($_, $tokens, $depth + 1) } @$node ];
	}
	return $node if ref $node || !defined $node;
	return $node unless "$node" =~ /\{(?:value|delta|state)\}/;
	my $text = "$node";
	$text =~ s/\{(value|delta|state)\}/exists $tokens->{$1} ? $tokens->{$1} : "{$1}"/ge;
	return $text;
};

# ($action, $vars) -> a copy of the action with {value}, {delta} and {state}
# substituted from $vars. Strings are matched whole or inside a longer string.
sub pin_action_fill {
	my ($action, $vars) = @_;
	return $action unless ref $action eq 'HASH';
	$vars = {} unless ref $vars eq 'HASH';

	my %tokens;
	for my $key (qw(value delta state)) {
		next unless exists $vars->{$key} && defined $vars->{$key} && !ref $vars->{$key};
		$tokens{$key} = "$vars->{$key}";
	}
	return $pin_action_fill_walk->($action, \%tokens, 0);
}

# ($c, $action, %opts) -> { ok, speech, result }
# `$c` may be absent: a press has no browser request behind it, so build the
# controller the executor expects. The action's own route writes anything that
# should be recorded; this only runs the action and opens the Guide turn.
sub pin_action_run {
	my ($c, $action, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$action = {} unless ref $action eq 'HASH';
	my $verb = defined $action->{'action'} ? "$action->{'action'}" : '';
	return { ok => 0, speech => 'Nothing to run.', result => undef }
		unless length $verb;

	$c = &subs::controller_builder() unless $c;

	# A physical press is the confirmation, but the executor reads that flag on
	# the ACTION (`app_action_execute`), not on its options. Copy it in so a write
	# does not stage a "yes" card the person cannot answer from the pin.
	my %run = %{$action};
	$run{'confirmed'} = 1;

	my $result = eval {
		&Manager::guide_verb_execute($c, \%run, {
			embedded => 1,
			device   => $opts->{'device'},
			surface  => 'embedded',
		});
	};
	my $error = $@;
	$error = undef unless defined $error && length $error;
	$error =~ s/\s+/ /g if defined $error;

	my $speech = '';
	my $ok;
	if (defined $error) {
		$ok = 0;
	}
	elsif (ref $result eq 'HASH') {
		$ok = exists $result->{'ok'} ? ($result->{'ok'} ? 1 : 0) : 1;
		$speech = defined $result->{'speech'} ? "$result->{'speech'}" : '';
	}
	else {
		$ok = 1;
		$speech = defined $result ? "$result" : '';
	}
	$speech =~ s/^\s+|\s+$//g;
	$speech = 'Done.' unless length $speech;

	# Record the press as a Guide turn on the embedded surface. It writes, so a
	# failure there must not turn a run action into a failed press.
	eval {
		&subs::guide_turn_open({
			surface     => 'embedded',
			device      => $opts->{'device'},
			question    => $opts->{'prompt'},
			action      => $verb,
			action_args => $action,
			action_ok   => $ok,
			answer      => $speech,
			outcome     => $ok ? 'ran' : 'failed',
			error       => $error,
		});
	};

	return { ok => $ok ? 1 : 0, speech => $speech, result => $result };
}

1;
