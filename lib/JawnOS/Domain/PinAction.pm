package subs;

# PinAction: a pin's natural-language prompt is compiled once at save time into
# a stored Guide action, then run deterministically on press. A physical press is
# the confirmation: the compiled action was reviewed when the pin was saved, so
# no second confirmation is asked at press time.
#
# pin_prompt_compile never writes the DB and never invents an action. The two
# families a house pin actually uses - volume and the music transport - are read
# here as data, so a pin works with no model. The Guide's own deterministic
# rules follow, and the model compile is deliberately left to a later slice
# (see the TODO below).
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

	# TODO: a model compile belongs where a prompt is already turned into a single
	# JSON action — lib/JawnOS/Manager/Part28.pm:715 (evaluation_model_call_role
	# over help::actions_prompt, parsed by subs::json_from_model). It is not reused
	# here because it needs a selected model and the shared verb gate; a bad save
	# would otherwise store an action nobody reviewed. Refuse instead.
	return { ok => 0, error => 'not_understood' };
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
