package subs;

# Agent tools: the holding table for a capability the Guide asked for. The Guide
# may name an ability it does not have; it may not create one. A `binding` is a
# closed JSON spec that maps words to an action the executor already declares, and
# a person activates it by appending it to the synced __president/agent_bindings
# setting. A `definition` is a jawncode source that compiles to a closed
# capability record; its source and canonical compiled bundle are stored as data
# and a person approves and merges it into __president/agent_definitions. A
# `patch` is whole files plus a test, built by the Coding agent in a sandbox and
# reviewed by a person. Rows here are inert data: nothing is eval'd.
#
# Status moves are actor-checked. The actor is an argument, never a route param.
# The panel passes 'person'; the Guide and the Coding agent pass their own names.
use strict;
use warnings;
no warnings 'once';
use utf8;

use Cwd ();
use Digest::SHA qw(sha256_hex);
use File::Basename ();
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

# The repo this tree's tools describe. __FILE__ is <repo>/lib/JawnOS/Domain/
# AgentTools.pm, so four parents up is the root. Cwd::abs_path follows a
# symlinked load (the test sandbox) back to the real tree.
sub _agent_tool_repo {
	my $file = Cwd::abs_path(__FILE__) // __FILE__;
	my $root = File::Basename::dirname(
		File::Basename::dirname(
			File::Basename::dirname(
				File::Basename::dirname($file))));
	return $root;
}

sub _agent_tool_rows {
	my ($table, $params) = @_;
	my $q = eval { &subs::db_select($table, undef, ($params || {})) };
	return [] unless $q;
	my $rows = eval { $q->hashes } || [];
	return [ grep { ref $_ eq 'HASH' } @{ $rows } ];
}

sub _agent_tool_name_taken {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	return scalar @{ &_agent_tool_rows('agent_tools', { name => $name }) } ? 1 : 0;
}

# One printable line: no control characters, and bounded when a bound is given.
sub _agent_tool_line_ok {
	my ($text, $max) = @_;
	return 0 unless defined $text && !ref $text;
	return 0 if $text =~ /[\x00-\x1f\x7f]/;
	return 0 if defined $max && length($text) > $max;
	return 1;
}

sub _agent_tool_request_note {
	my ($req) = @_;
	my %meta;
	$meta{'effect'} = $req->{'effect'} if defined $req->{'effect'};
	$meta{'why'} = $req->{'why'} if defined $req->{'why'};
	return JSON::PP->new->canonical->encode(\%meta) if keys %meta;
	return $req->{'note'} // '';
}

sub _agent_tool_head {
	my $repo = &_agent_tool_repo();
	my $head = `git -C "$repo" rev-parse HEAD 2>/dev/null`;
	$head = '' unless defined $head;
	$head =~ s/\s+$//;
	return $head;
}

sub _agent_tool_local_name {
	my $host = eval { &subs::machine_hostname() } // '';
	return $host if length $host;
	my $sign = eval { &subs::signatorial_designer() } // '';
	return $sign if length $sign;
	return eval { &subs::device_setter() } // '';
}

# True when $device names this machine by hostname, signatorial, device kind, or
# the name on its own remote_machines row.
sub _agent_tool_is_this_machine {
	my ($device) = @_;
	return 0 unless defined $device && length $device;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sign = eval { &subs::signatorial_designer() } // '';
	my $kind = eval { &subs::device_setter() } // '';
	return 1 if (length $host && $device eq $host)
		|| (length $sign && $device eq $sign)
		|| (length $kind && $device eq $kind);
	foreach my $rm ( @{ &_agent_tool_rows('remote_machines', {}) } ) {
		my $self = (length $host && ($rm->{'hostname'} // '') eq $host)
			|| (length $sign && ($rm->{'signatorial'} // '') eq $sign);
		next unless $self;
		return 1 if $device eq ($rm->{'name'} // '')
			|| $device eq ($rm->{'hostname'} // '')
			|| $device eq ($rm->{'signatorial'} // '')
			|| $device eq ($rm->{'device'} // '');
	}
	return 0;
}

# The kinds of request the holding table accepts.
sub agent_tool_kinds {
	return qw(binding definition gesture patch plan);
}

# The statuses a row may hold. `terminal` is the absence of a move, not a status.
sub agent_tool_statuses {
	return qw(proposed building built tested approved quarantined merged rejected);
}

# Canonical JSON (sorted keys, no whitespace) -> lowercase hex SHA-256. Both the
# reviewer's pin and the stored spec use this, so drift is a plain string compare.
sub agent_tool_hash {
	my ($data) = @_;
	$data = {} unless defined $data;
	return sha256_hex(JSON::PP->new->canonical->encode($data));
}

# A bounded, self-invalidating cache for the three active lists. Each list is
# derived from one synced setting plus the merged rows that back it, and a warm
# request reads the same setting several times (the prompt, the Guide's
# allow-list, a by-name lookup). The key is the setting name plus a SHA-256 of
# its raw value, so a changed setting is a miss without an explicit
# invalidation. The write paths below clear the whole cache, which covers a
# write that stores the same value and a merged DB fallback row that changed
# without the setting moving. A caller treats the returned arrayref as
# read-only; nothing here hands out a copy.
our %agent_tool_active_cache;   # key => { list => arrayref, age => n }
our $AGENT_TOOL_ACTIVE_CACHE_MAX = 8;
my $agent_tool_active_cache_age = 0;

sub _agent_tool_active_key {
	my ($setting, $raw) = @_;
	$raw = '' unless defined $raw && !ref $raw;
	return $setting . ':' . sha256_hex($raw);
}

sub _agent_tool_active_cache_get {
	my ($key) = @_;
	return undef unless defined $key && exists $agent_tool_active_cache{$key};
	return $agent_tool_active_cache{$key}{'list'};
}

sub _agent_tool_active_cache_put {
	my ($key, $list) = @_;
	return $list unless defined $key;
	if (!exists $agent_tool_active_cache{$key}
		&& scalar(keys %agent_tool_active_cache) >= $AGENT_TOOL_ACTIVE_CACHE_MAX) {
		my ($oldest) = sort {
			$agent_tool_active_cache{$a}{'age'} <=> $agent_tool_active_cache{$b}{'age'}
		} keys %agent_tool_active_cache;
		delete $agent_tool_active_cache{$oldest} if defined $oldest;
	}
	$agent_tool_active_cache{$key} = { list => $list, age => ++$agent_tool_active_cache_age };
	return $list;
}

sub agent_tool_active_cache_clear {
	%agent_tool_active_cache = ();
	return 1;
}

# A binding is one closed primitive with declared arguments. Returns the clean,
# canonical spec and its hash; refuses anything the executor would not accept.
sub agent_tool_binding_validate {
	my ($spec) = @_;
	return { ok => 0, error => 'spec_not_object' } unless ref $spec eq 'HASH';
	my $name = $spec->{'name'} // '';
	return { ok => 0, error => 'bad_name' } unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	return { ok => 0, error => 'name_taken' } if &_agent_tool_name_taken($name);
	my $words = $spec->{'words'} // '';
	return { ok => 0, error => 'bad_words' } unless &_agent_tool_line_ok($words, 200);
	my $desc = $spec->{'desc'} // '';
	return { ok => 0, error => 'bad_desc' } unless &_agent_tool_line_ok($desc, 300);
	my $speech = $spec->{'speech'} // '';
	return { ok => 0, error => 'bad_speech' } unless &_agent_tool_line_ok($speech, 300);
	my $primitive = $spec->{'primitive'} // '';
	my %allowed = map { $_ => 1 } qw(say open_app find play_music app);
	return { ok => 0, error => 'bad_primitive' } unless $allowed{$primitive};
	my $params = ref $spec->{'params'} eq 'HASH' ? $spec->{'params'} : {};
	my $args = ref $spec->{'args'} eq 'HASH' ? $spec->{'args'} : {};
	foreach my $key (keys %{$params}) {
		return { ok => 0, error => 'bad_param_name' } unless &_agent_tool_line_ok($key, 500);
		return { ok => 0, error => 'bad_param_value' } unless &_agent_tool_line_ok($params->{$key}, 500);
	}
	foreach my $key (keys %{$args}) {
		return { ok => 0, error => 'bad_arg_name' } unless &_agent_tool_line_ok($key, 500);
		return { ok => 0, error => 'bad_arg_value' } unless &_agent_tool_line_ok($args->{$key}, 500);
	}
	if ($primitive eq 'say') {
		return { ok => 0, error => 'say_needs_text' } unless defined $params->{'text'} && length $params->{'text'};
	}
	elsif ($primitive eq 'open_app') {
		return { ok => 0, error => 'open_app_needs_app' } unless defined $params->{'app'} && length $params->{'app'};
	}
	elsif ($primitive eq 'find') {
		my $query = defined $params->{'query'} && length $params->{'query'} ? $params->{'query'} : $args->{'query'};
		return { ok => 0, error => 'find_needs_query' } unless defined $query && length $query;
	}
	elsif ($primitive eq 'play_music') {
		my $query = defined $params->{'query'} && length $params->{'query'} ? $params->{'query'} : $args->{'query'};
		return { ok => 0, error => 'play_music_needs_query' } unless defined $query && length $query;
	}
	elsif ($primitive eq 'app') {
		my $app = $params->{'app'} // '';
		my $do = $params->{'do'} // '';
		return { ok => 0, error => 'app_needs_app_and_do' } unless length $app && length $do;
		return { ok => 0, error => 'unlock_not_allowed' } if $do eq 'unlock' || $app eq 'unlock';
		unless (defined &help::app_action_find) {
			my $repo = &_agent_tool_repo();
			eval { require "$repo/perl/help.pl"; 1 };
		}
		my $action = eval { &help::app_action_find($app, $do) };
		return { ok => 0, error => 'unknown_action' } unless $action;
		my $declared = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {};
		foreach my $key (keys %{$args}) {
			return { ok => 0, error => 'unknown_arg' } unless exists $declared->{$key};
		}
	}
	my %clean = (name => $name, primitive => $primitive);
	$clean{'words'} = $words if length $words;
	$clean{'desc'} = $desc if length $desc;
	$clean{'speech'} = $speech if length $speech;
	$clean{'params'} = { %{$params} } if keys %{$params};
	$clean{'args'} = { %{$args} } if keys %{$args};
	my $hash = &agent_tool_hash(\%clean);
	return { ok => 1, spec => \%clean, hash => $hash };
}

# The per-action rules shared by a single-action gesture and each step of a
# multi-step one: a closed page verb and its anchor, key, value and expect. It
# returns the cleaned action or the same error the single-action path always used,
# so the two paths cannot drift. A slot reference is checked against the caller's
# declarations.
sub _agent_tool_gesture_action {
	my ($action, $slot_specs) = @_;
	$slot_specs = {} unless ref $slot_specs eq 'HASH';
	return { ok => 0, error => 'action_not_object' } unless ref $action eq 'HASH';
	my $do = $action->{'do'} // '';
	$do = '' if ref $do;
	my %do_allowed = map { $_ => 1 }
		qw(press click key fill type select focus hover scroll);
	return { ok => 0, error => 'bad_do' } unless $do_allowed{$do};

	my $target = defined $action->{'target'} && !ref $action->{'target'}
		? $action->{'target'} : '';
	$target =~ s/^\s+|\s+$//g;
	if (length $target) {
		return { ok => 0, error => 'bad_target' } unless &_agent_tool_line_ok($target, 200);
		# An anchor, never a selector: refuse the selector prefixes and the
		# characters that would make the value one.
		return { ok => 0, error => 'bad_target' }
			if $target =~ /^[#.\[>]/ || $target =~ /[{}()*~^$|=<>]/;
	}

	my $key = defined $action->{'key'} && !ref $action->{'key'}
		? $action->{'key'} : '';
	$key =~ s/^\s+|\s+$//g;
	if ($do eq 'key') {
		return { ok => 0, error => 'key_needs_key' }
			unless length $key && &_agent_tool_line_ok($key, 100);
	}

	my @mods;
	if (defined $action->{'mods'}) {
		return { ok => 0, error => 'bad_mods' } unless ref $action->{'mods'} eq 'ARRAY';
		my %seen;
		foreach my $mod ( @{ $action->{'mods'} } ) {
			return { ok => 0, error => 'bad_mods' }
				unless defined $mod && !ref $mod && $mod =~ /^(?:shift|ctrl|alt|meta)$/;
			return { ok => 0, error => 'bad_mods' } if $seen{$mod}++;
			push @mods, $mod;
		}
	}

	my $scope = $action->{'scope'};
	if (defined $scope) {
		return { ok => 0, error => 'bad_scope' } if ref $scope;
		if (length $scope) {
			return { ok => 0, error => 'bad_scope' }
				unless $scope eq 'window' || $scope eq 'document';
		}
		else {
			$scope = undef;
		}
	}
	else {
		$scope = undef;
	}

	my $value = $action->{'value'};
	if ($do =~ /^(?:fill|type|select)$/) {
		return { ok => 0, error => 'value_needed' } unless defined $value;
		if (ref $value eq 'HASH') {
			my @keys = keys %{$value};
			return { ok => 0, error => 'bad_value' }
				unless scalar(@keys) == 1 && $keys[0] eq 'slot';
			my $slot = $value->{'slot'};
			return { ok => 0, error => 'bad_slot' }
				unless defined $slot && !ref $slot && $slot_specs->{$slot};
			$value = { slot => $slot };
		}
		elsif (ref $value) {
			return { ok => 0, error => 'bad_value' };
		}
		else {
			return { ok => 0, error => 'bad_value' } unless &_agent_tool_line_ok($value, 500);
		}
	}
	else {
		$value = undef;
	}

	if ($do =~ /^(?:press|click|focus|hover|scroll)$/) {
		return { ok => 0, error => 'target_needed' } unless length $target;
	}

	my $expect = $action->{'expect'};
	$expect = {} unless defined $expect;
	return { ok => 0, error => 'bad_expect' } unless ref $expect eq 'HASH';
	return { ok => 0, error => 'bad_expect' } if scalar(keys %{$expect}) > 10;
	my %expect_allowed = map { $_ => 1 }
		qw(target attr equals not_equals text contains class exists value);
	my %clean_expect;
	foreach my $ekey (sort keys %{$expect}) {
		return { ok => 0, error => 'bad_expect' } unless $expect_allowed{$ekey};
		my $eval = $expect->{$ekey};
		# A range is checked against a slot too: `value` and `equals` may name a
		# declared slot. Every other expectation key stays scalar.
		if (($ekey eq 'value' || $ekey eq 'equals') && ref $eval eq 'HASH') {
			my @keys = keys %{$eval};
			return { ok => 0, error => 'bad_expect' }
				unless scalar(@keys) == 1 && $keys[0] eq 'slot';
			my $slot = $eval->{'slot'};
			return { ok => 0, error => 'bad_slot' }
				unless defined $slot && !ref $slot && $slot_specs->{$slot};
			$clean_expect{$ekey} = { slot => $slot };
			next;
		}
		return { ok => 0, error => 'bad_expect' } unless defined $eval && !ref $eval;
		$clean_expect{$ekey} = $eval;
	}

	my %clean_action = (do => $do);
	$clean_action{'target'} = $target if length $target;
	if ($do eq 'key') {
		$clean_action{'key'} = $key;
		$clean_action{'mods'} = [@mods] if @mods;
		$clean_action{'scope'} = $scope if defined $scope;
	}
	$clean_action{'value'} = $value if defined $value;
	$clean_action{'expect'} = \%clean_expect if keys %clean_expect;
	return { ok => 1, action => \%clean_action };
}

# A gesture is one screen control the Guide learned to operate: a closed action
# (`press`, `key`, `select`, ...) against an anchor in an app's window. It may also
# be a multi-step task (`steps`), a short sequence replayed in order. It is data,
# never code, and it is only stored here until a person approves and merges it
# into the synced __president/agent_gestures setting.
sub agent_tool_gesture_validate {
	my ($spec) = @_;
	return { ok => 0, error => 'spec_not_object' } unless ref $spec eq 'HASH';
	my $name = $spec->{'name'} // '';
	$name = '' if ref $name;
	return { ok => 0, error => 'bad_name' } unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	return { ok => 0, error => 'name_taken' } if &_agent_tool_name_taken($name);

	my $app = $spec->{'app'};
	$app = '' if ref $app;
	return { ok => 0, error => 'bad_app' }
		unless &_agent_tool_line_ok($app, 100) && length $app;
	$app =~ s/^\s+|\s+$//g;
	# The page agent finds a gesture's window by its app key, so clean the text
	# with format_name when it is loaded and keep the key's lowercase shape.
	if (defined &subs::format_name) {
		my $formatted = eval { &subs::format_name($app) };
		$app = $formatted if defined $formatted && !ref $formatted && length $formatted;
	}
	$app = &subs::unformat_name($app) if defined &subs::unformat_name;
	return { ok => 0, error => 'bad_app' } unless &_agent_tool_line_ok($app, 100) && length $app;

	# A gesture may take named values so one learned control can be reused with a
	# number or text. A slot is a type plus, for a number, an optional range; the
	# action or expectation substitutes it by name. Keep the cleaned declarations
	# so a slot reference can be checked against them below.
	my $has_slots = defined $spec->{'slots'};
	my %slot_specs;
	if ($has_slots) {
		my $slots = $spec->{'slots'};
		return { ok => 0, error => 'bad_slots' } unless ref $slots eq 'HASH';
		return { ok => 0, error => 'bad_slots' } if scalar(keys %{$slots}) > 8;
		foreach my $slot_name (sort keys %{$slots}) {
			return { ok => 0, error => 'bad_slots' }
				unless $slot_name =~ /^[a-z][a-z0-9_]{1,30}$/;
			my $def = $slots->{$slot_name};
			my $type = 'string';
			my %clean_slot;
			if (ref $def eq 'HASH') {
				foreach my $dk (keys %{$def}) {
					return { ok => 0, error => 'bad_slots' }
						unless $dk eq 'type' || $dk eq 'min' || $dk eq 'max';
				}
				if (defined $def->{'type'}) {
					return { ok => 0, error => 'bad_slots' } if ref $def->{'type'};
					$type = $def->{'type'};
				}
				$clean_slot{'type'} = $type;
				foreach my $bound (qw(min max)) {
					next unless exists $def->{$bound};
					my $edge = $def->{$bound};
					return { ok => 0, error => 'bad_slots' }
						unless $type eq 'number' && defined $edge && !ref $edge
							&& $edge =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?$/;
					$clean_slot{$bound} = 0 + $edge;
				}
			}
			elsif (defined $def && !ref $def) {
				$type = $def;
				$clean_slot{'type'} = $type;
			}
			else {
				return { ok => 0, error => 'bad_slots' };
			}
			return { ok => 0, error => 'bad_slots' }
				unless $type eq 'string' || $type eq 'number';
			$slot_specs{$slot_name} = \%clean_slot;
		}
	}

	# Exactly one of a single action or a multi-step task. Both, or neither, is
	# refused: a gesture is either one screen control or a short sequence of them.
	my $has_action = defined $spec->{'action'};
	my $has_steps = defined $spec->{'steps'};
	return { ok => 0, error => 'bad_steps' } if $has_action && $has_steps;
	return { ok => 0, error => 'bad_steps' } unless $has_action || $has_steps;

	my ($clean_action, $clean_steps);
	if ($has_steps) {
		my $steps = $spec->{'steps'};
		return { ok => 0, error => 'bad_steps' } unless ref $steps eq 'ARRAY';
		return { ok => 0, error => 'bad_steps' }
			unless @{$steps} >= 1 && @{$steps} <= 20;
		my @cleaned;
		foreach my $step ( @{$steps} ) {
			my $check = &_agent_tool_gesture_action($step, \%slot_specs);
			return { ok => 0, error => $check->{'error'} } unless $check->{'ok'};
			push @cleaned, $check->{'action'};
		}
		$clean_steps = \@cleaned;
	}
	else {
		my $check = &_agent_tool_gesture_action($spec->{'action'}, \%slot_specs);
		return { ok => 0, error => $check->{'error'} } unless $check->{'ok'};
		$clean_action = $check->{'action'};
	}

	my @surfaces;
	if (defined $spec->{'surfaces'}) {
		return { ok => 0, error => 'bad_surfaces' } unless ref $spec->{'surfaces'} eq 'ARRAY';
		my %saw;
		foreach my $surface ( @{ $spec->{'surfaces'} } ) {
			return { ok => 0, error => 'bad_surfaces' }
				unless defined $surface && !ref $surface
					&& $surface =~ /^(?:guide|associate|voice|peer|script)$/;
			next if $saw{$surface}++;
			push @surfaces, $surface;
		}
		return { ok => 0, error => 'bad_surfaces' } unless @surfaces;
	}
	else {
		@surfaces = qw(guide associate voice);
	}

	my $risk = $spec->{'risk'};
	$risk = 'low' unless defined $risk;
	return { ok => 0, error => 'bad_risk' } if ref $risk;
	return { ok => 0, error => 'bad_risk' } unless $risk eq 'low' || $risk eq 'high';

	my $words = $spec->{'words'} // '';
	$words = '' if ref $words;
	return { ok => 0, error => 'bad_words' } unless &_agent_tool_line_ok($words, 200);
	my $desc = $spec->{'desc'} // '';
	$desc = '' if ref $desc;
	return { ok => 0, error => 'bad_desc' } unless &_agent_tool_line_ok($desc, 300);
	my $speech = $spec->{'speech'} // '';
	$speech = '' if ref $speech;
	return { ok => 0, error => 'bad_speech' } unless &_agent_tool_line_ok($speech, 300);

	my %clean = (
		name => $name,
		app => $app,
		($has_steps ? (steps => $clean_steps) : (action => $clean_action)),
		words => $words,
		desc => $desc,
		surfaces => \@surfaces,
		risk => $risk,
	);
	$clean{'speech'} = $speech if length $speech;
	$clean{'slots'} = { %slot_specs } if $has_slots;
	my $hash = &agent_tool_hash(\%clean);
	return { ok => 1, spec => \%clean, hash => $hash };
}

# The shared naming rule for a learned gesture: the app plus the meaningful words
# of the question, at most four, or the action's verb and anchor when the question
# is all stop words. Sanitized to a valid name stem. Used by the one-action
# proposal and the multi-step training task so their names cannot drift.
sub _agent_tool_gesture_name_base {
	my ($app, $question, $action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my %stop = map { $_ => 1 } qw(
		the a an and or of to for in on at by with my your our me i you it is
		are was were be been do does did can could would should will shall may
		might must have has had not no yes this that these those from as if then
		than so but what which who whom how when where why all any some more most
		very just about over under into out off again also only own same too
		please go
	);
	my $norm = lc $question;
	$norm =~ s/[^a-z0-9]+/ /g;
	my @tokens = grep { length $_ && !$stop{$_} } split ' ', $norm;
	@tokens = @tokens[0 .. 3] if @tokens > 4;
	unless (@tokens) {
		my $do = $action->{'do'} // '';
		$do = '' if ref $do;
		push @tokens, lc $do;
		my $target = defined $action->{'target'} && !ref $action->{'target'}
			? $action->{'target'} : '';
		$target =~ s/^\s+|\s+$//g;
		my $key = defined $action->{'key'} && !ref $action->{'key'}
			? $action->{'key'} : '';
		$key =~ s/^\s+|\s+$//g;
		my $anchor = lc(length $target ? $target : $key);
		$anchor =~ s/[^a-z0-9]+/ /g;
		push @tokens, grep { length $_ } split ' ', $anchor;
		splice @tokens, 4 if @tokens > 4;
	}
	my $base = join('_', lc($app), @tokens);
	$base =~ s/[^a-z0-9]+/_/g;
	$base =~ s/^_+|_+$//g;
	$base = 'gesture' unless length $base;
	$base = 'g_' . $base unless $base =~ /^[a-z]/;
	$base = substr($base, 0, 40);
	$base =~ s/_+$//g;
	$base = 'gesture' if length($base) < 2;
	return $base;
}

# Pick a free gesture name: the base, or base_2 .. base_9 when it is taken. A name
# is taken when agent_tool_list carries it or the validator refuses the candidate
# for name_taken. Returns undef when all are taken. The base spec is probed with
# each candidate so the validator decides, not a second copy of its rules.
sub _agent_tool_gesture_pick_name {
	my ($base, $base_spec) = @_;
	$base_spec = {} unless ref $base_spec eq 'HASH';
	my $taken = sub {
		my ($candidate) = @_;
		my $probe = &agent_tool_gesture_validate({ %{$base_spec}, name => $candidate });
		return 1 if ($probe->{'error'} // '') eq 'name_taken';
		foreach my $row ( @{ &agent_tool_list({ kind => 'gesture', limit => 200 }) } ) {
			return 1 if ($row->{'name'} // '') eq $candidate;
		}
		return 0;
	};
	return $base unless $taken->($base);
	for my $n (2 .. 9) {
		my $suffix = '_' . $n;
		my $stem = length($base) + length($suffix) > 40
			? substr($base, 0, 40 - length($suffix)) : $base;
		$stem =~ s/_+$//g;
		$stem = 'g' unless length $stem;
		my $candidate = $stem . $suffix;
		return $candidate unless $taken->($candidate);
	}
	return undef;
}

# A browser thumbs-up on a Guide turn whose action was a page press/key/select/
# focus/hover/scroll proposes the gesture without the person saying "remember".
# Only a closed page action can qualify; a fill/type/read/describe is a one-off.
# The gesture is proposed and inert until a person approves and merges it.
sub agent_tool_gesture_propose {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';

	my $action = $req->{'action'};
	return { ok => 0, error => 'not_a_gesture' } unless ref $action eq 'HASH';
	my $do = $action->{'do'} // '';
	$do = '' if ref $do;
	$do = lc $do;
	my %do_allowed = map { $_ => 1 }
		qw(press click key select focus hover scroll);
	return { ok => 0, error => 'not_a_gesture' } unless $do_allowed{$do};

	my $app = &agent_tool_gesture_app_key($req->{'app'});
	return { ok => 0, error => 'not_a_gesture' } unless length $app;

	my $target = defined $action->{'target'} && !ref $action->{'target'}
		? $action->{'target'} : '';
	$target =~ s/^\s+|\s+$//g;
	my $key = defined $action->{'key'} && !ref $action->{'key'}
		? $action->{'key'} : '';
	$key =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'not_a_gesture' }
		unless length $target || length $key;

	# Copy only the closed page-action keys. `app`, `gesture`, `device_uuid`,
	# `confirmed` and anything else the browser sent stay out of the gesture.
	my %clean_action = (do => $do);
	$clean_action{'target'} = $target if length $target;
	$clean_action{'key'} = $key if length $key;
	$clean_action{'mods'} = [ @{ $action->{'mods'} } ]
		if ref $action->{'mods'} eq 'ARRAY';
	$clean_action{'scope'} = $action->{'scope'}
		if defined $action->{'scope'} && !ref $action->{'scope'};
	$clean_action{'value'} = $action->{'value'}
		if defined $action->{'value'} && !ref $action->{'value'};
	$clean_action{'expect'} = { %{ $action->{'expect'} } }
		if ref $action->{'expect'} eq 'HASH';

	my $raw_question = $req->{'question'};
	$raw_question = '' if ref $raw_question;
	my $question = &_agent_tool_clip($raw_question, 200);

	my $base = &_agent_tool_gesture_name_base($app, $question, $action);

	my $desc = length $raw_question
		? &_agent_tool_clip($raw_question, 300)
		: "the $do control in $app";
	my %base_spec = (
		app => $app,
		action => \%clean_action,
		words => $question,
		desc => $desc,
		speech => 'Done.',
		surfaces => [qw(guide associate voice)],
		risk => 'low',
	);

	my $name = &_agent_tool_gesture_pick_name($base, \%base_spec);
	return { ok => 0, error => 'name_taken' } unless defined $name;

	my %spec = (%base_spec, name => $name);
	my $valid = &agent_tool_gesture_validate(\%spec);
	return { ok => 0, error => $valid->{'error'} } unless $valid->{'ok'};
	my $clean_spec = $valid->{'spec'};

	# The same action in the same app, already proposed/approved/merged, is not
	# proposed again; the person sees the existing gesture's name instead.
	my $clean_app = $clean_spec->{'app'} // '';
	my $action_hash = &agent_tool_hash($clean_spec->{'action'});
	foreach my $row ( @{ &agent_tool_list({ kind => 'gesture', limit => 200 }) } ) {
		my $status = $row->{'status'} // '';
		next unless $status =~ /^(?:proposed|merged|approved)$/;
		my $stored = $row->{'spec'};
		next unless ref $stored eq 'HASH';
		next unless ($stored->{'app'} // '') eq $clean_app;
		next unless ref $stored->{'action'} eq 'HASH';
		next unless &agent_tool_hash($stored->{'action'}) eq $action_hash;
		return {
			ok => 0,
			error => 'already_noted',
			existing => ($row->{'name'} // ''),
		};
	}

	my $created = &agent_tool_create({
		requested_by => ($req->{'requested_by'} // 'guide'),
		kind => 'gesture',
		spec => $clean_spec,
		name => $name,
	});
	return { ok => 0, error => $created->{'error'} } unless $created->{'ok'};
	return { ok => 1, name => $name, uuid => $created->{'uuid'} };
}

# A gesture is scoped to one window. A built-in app - one in the start menu's
# app list, gb::known_appts - keeps its own name. Appointment windows share the
# window chrome but not always their behaviour, so they are keyed by part of
# speech (the settings `pos`): `appointment_service` covers every service
# appointment, and a product or idea appointment is a different scope. A window
# with no pos is the bare `appointment`, which matches any appointment window.
# Returns '' for an empty name.
sub _agent_tool_gesture_pos {
	my ($pos) = @_;
	$pos = '' if ref $pos;
	$pos =~ s/^\s+|\s+$//g;
	$pos = lc $pos;
	$pos =~ s/[^a-z0-9]+/_/g;
	$pos =~ s/^_+|_+$//g;
	return substr($pos, 0, 30);
}

sub _agent_tool_gesture_app_pos {
	my ($app) = @_;
	return '' unless defined $app && length $app;
	return '' unless defined &subs::setting_grabber;
	my $pos = eval { &subs::setting_grabber({ app => $app, setting => 'pos' }) };
	return '' if ref $pos;
	return &_agent_tool_gesture_pos($pos);
}

sub agent_tool_gesture_app_key {
	my ($app) = @_;
	$app = '' if ref $app;
	$app =~ s/^\s+|\s+$//g;
	return '' unless length $app;
	$app = &subs::unformat_name($app) if defined &subs::unformat_name;
	$app = '' if ref $app;
	$app =~ s/^\s+|\s+$//g;
	return '' unless length $app;
	return 'appointment' if $app eq 'appointment';
	if ($app =~ /^appointment_(.+)$/) {
		my $pos = &_agent_tool_gesture_pos($1);
		return length $pos ? 'appointment_' . $pos : 'appointment';
	}
	my $known = $gb::known_appts;
	# With no registry loaded, trust the name: guessing `appointment` would scope
	# a real app's control to every appointment window.
	return $app unless ref $known eq 'HASH';
	return $app if $known->{$app};
	my $pos = &_agent_tool_gesture_app_pos($app);
	return length $pos ? 'appointment_' . $pos : 'appointment';
}

# Does a gesture scoped to $gapp belong on a turn scoped to $scope? An unscoped
# turn matches anything; an appointment gesture matches the same part of speech,
# or any appointment window when one side has no pos; a built-in app matches only
# itself.
sub agent_tool_gesture_app_matches {
	my ($gapp, $scope) = @_;
	my $gk = &agent_tool_gesture_app_key($gapp);
	my $sk = &agent_tool_gesture_app_key($scope);
	return 0 unless length $gk;
	return 1 unless length $sk;
	return 1 if $gk eq $sk;
	my $g_appt = ($gk eq 'appointment' || $gk =~ /^appointment_/);
	my $s_appt = ($sk eq 'appointment' || $sk =~ /^appointment_/);
	return 1 if $g_appt && $s_appt && ($gk eq 'appointment' || $sk eq 'appointment');
	return 0;
}

# A person teaching a task: a named sequence of page actions the browser replays
# in order. It is a gesture with `steps` instead of one `action`, and it is stored
# inert until a person approves and merges it. The name follows the same rule as
# the one-action proposal, with the first step as the fallback when the question is
# all stop words. The same steps in the same app are not noted twice.
sub agent_tool_gesture_train {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';

	my $app = &agent_tool_gesture_app_key($req->{'app'});
	return { ok => 0, error => 'bad_app' } unless length $app;

	my $steps = $req->{'steps'};
	return { ok => 0, error => 'bad_steps' } unless ref $steps eq 'ARRAY';
	return { ok => 0, error => 'bad_steps' }
		unless @{$steps} >= 1 && @{$steps} <= 20;
	my @raw_steps = @{$steps};
	foreach my $step (@raw_steps) {
		return { ok => 0, error => 'bad_steps' } unless ref $step eq 'HASH';
	}

	my $raw_question = $req->{'question'};
	$raw_question = '' if ref $raw_question;
	my $question = &_agent_tool_clip($raw_question, 200);

	my $desc = length $raw_question
		? &_agent_tool_clip($raw_question, 300)
		: "a task in $app";
	my %base_spec = (
		app => $app,
		steps => [ @raw_steps ],
		words => $question,
		desc => $desc,
		speech => 'Done.',
		surfaces => [qw(guide associate voice)],
		risk => 'low',
	);

	my $base = &_agent_tool_gesture_name_base($app, $question, $raw_steps[0]);
	my $name = &_agent_tool_gesture_pick_name($base, \%base_spec);
	return { ok => 0, error => 'name_taken' } unless defined $name;

	my %spec = (%base_spec, name => $name);
	my $valid = &agent_tool_gesture_validate(\%spec);
	return { ok => 0, error => $valid->{'error'} } unless $valid->{'ok'};
	my $clean_spec = $valid->{'spec'};

	# The same steps in the same app, already proposed/approved/merged, is not
	# noted again; the person sees the existing task's name instead.
	my $clean_app = $clean_spec->{'app'} // '';
	my $steps_hash = &agent_tool_hash($clean_spec->{'steps'});
	foreach my $row ( @{ &agent_tool_list({ kind => 'gesture', limit => 200 }) } ) {
		my $status = $row->{'status'} // '';
		next unless $status =~ /^(?:proposed|merged|approved)$/;
		my $stored = $row->{'spec'};
		next unless ref $stored eq 'HASH';
		next unless ($stored->{'app'} // '') eq $clean_app;
		next unless ref $stored->{'steps'} eq 'ARRAY';
		next unless &agent_tool_hash($stored->{'steps'}) eq $steps_hash;
		return {
			ok => 0,
			error => 'already_noted',
			existing => ($row->{'name'} // ''),
		};
	}

	my $created = &agent_tool_create({
		requested_by => ($req->{'requested_by'} // 'guide'),
		kind => 'gesture',
		spec => $clean_spec,
		name => $name,
	});
	return { ok => 0, error => $created->{'error'} } unless $created->{'ok'};
	return { ok => 1, name => $name, uuid => $created->{'uuid'} };
}

# help.pl owns the app-action registry and the learned verbs. Load it before a
# definition asks it a question, the same way the binding validator does.
sub _agent_tool_ensure_help {
	return if defined &help::app_action_find;
	my $repo = &_agent_tool_repo();
	eval { require "$repo/perl/help.pl"; 1 };
}

# A built-in Guide tool: the registry gb/03 declares. This is the cheap check the
# source builder uses, so it never reads settings or the database.
sub _agent_tool_builtin_tool {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	foreach my $t (@gb::guide_tools) {
		return 1 if ref $t eq 'HASH' && ($t->{'name'} // '') eq $name;
	}
	return 0;
}

# A live Guide verb: a built-in tool, a learned verb, or an approved binding.
# The `tool` primitive in a definition may call only one of these.
sub _agent_tool_guide_tool_live {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	return 1 if &_agent_tool_builtin_tool($name);
	&_agent_tool_ensure_help();
	foreach my $v ( @{ (eval { &help::learned_verbs() } || []) } ) {
		return 1 if ref $v eq 'HASH' && ($v->{'name'} // '') eq $name;
	}
	foreach my $b ( @{ (eval { &subs::agent_tool_active_bindings() } || []) } ) {
		return 1 if ref $b eq 'HASH' && ($b->{'name'} // '') eq $name;
	}
	return 0;
}

# The compiler's tool_kind callback. A name that is not live returns undef, which
# is how the definition validator refuses it; a live tool is a read when the
# Guide's own read-verb set names it and a write otherwise.
sub _agent_tool_guide_tool_kind {
	my ($name) = @_;
	return undef unless &_agent_tool_guide_tool_live($name);
	eval { require JawnOS::Domain::Ai; 1 };
	return $subs::VOICE_READ_VERB{$name} ? 'read' : 'write';
}

# The name a compiled bundle carries at its top: the program, or the single
# capability.
sub _agent_tool_definition_name {
	my ($compiled) = @_;
	return '' unless ref $compiled eq 'HASH';
	my $rec = ($compiled->{'kind'} // '') eq 'program'
		? $compiled->{'program'}
		: $compiled->{'capability'};
	return ref $rec eq 'HASH' ? ($rec->{'name'} // '') : '';
}

# The app a definition drives, when one of its bodies calls an app action.
sub _agent_tool_definition_app {
	my ($compiled) = @_;
	return '' unless ref $compiled eq 'HASH';
	my @caps = ($compiled->{'kind'} // '') eq 'program'
		? @{ $compiled->{'capabilities'} || [] }
		: ($compiled->{'capability'});
	foreach my $cap (@caps) {
		next unless ref $cap eq 'HASH';
		foreach my $p ( @{ $cap->{'body'} || [] } ) {
			return $p->{'app'}
				if ref $p eq 'HASH' && ($p->{'prim'} // '') eq 'app' && length($p->{'app'} // '');
		}
	}
	return '';
}

# One printable line, bounded. Used for the words/desc columns, not the source.
sub _agent_tool_clip {
	my ($text, $max) = @_;
	$text = '' unless defined $text && !ref $text;
	$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text = substr($text, 0, $max) if defined $max && length($text) > $max;
	return $text;
}

# Build the jawncode source a Guide request asks the compiler to judge. An
# explicit source is taken verbatim (the Guide's authoring form). Otherwise an
# app + do becomes one `app` term, and a lone app or do that names a built-in
# Guide tool becomes one `tool` term. The source is only a candidate: it is not
# trusted until agent_tool_definition_validate compiles it.
sub agent_tool_definition_source {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $given = $req->{'source'} // $req->{'definition'} // '';
	return $given if defined $given && !ref $given && length $given;
	my $app = $req->{'app'} // '';
	my $do = $req->{'do'} // '';
	$app = '' if ref $app;
	$do = '' if ref $do;
	my $params = ref $req->{'params'} eq 'HASH' ? $req->{'params'} : {};
	my $sym = &subs::_cap_lang_sym($req->{'name'} // '');
	unless ($sym =~ /^[a-z][a-z0-9_]{1,40}$/) {
		my $base = (length $app && length $do) ? $app . '_' . $do
			: length($app) ? $app : $do;
		$sym = length $base ? &subs::_cap_lang_sym($base) : '';
	}
	return '' unless $sym =~ /^[a-z][a-z0-9_]{1,40}$/;
	my @args;
	foreach my $k (sort keys %{$params}) {
		next unless defined $k && length $k;
		next if $k =~ /^(?:app|do|kind|source|definition|steps|name|words|desc|effect|why)$/;
		my $v = $params->{$k};
		next if ref $v || !defined $v;
		next if $v =~ /[\x00-\x1f\x7f]/;
		push @args, '(' . &subs::_cap_lang_sym($k) . ' "' . &subs::_cap_lang_quote($v) . '")';
	}
	my $words = $req->{'words'} // '';
	$words = $req->{'effect'} // '' unless defined $words && !ref $words && length $words;
	$words = $req->{'desc'} // '' unless defined $words && !ref $words && length $words;
	$words = $sym unless defined $words && !ref $words && length $words;
	$words = '' if ref $words;
	my $desc = $req->{'desc'} // $req->{'effect'} // $words;
	$desc = $words if ref $desc;
	my $body;
	if (length $app && length $do) {
		$body = '(app "' . &subs::_cap_lang_quote($app) . '" "' . &subs::_cap_lang_quote($do) . '"'
			. (@args ? ' ' . join(' ', @args) : '') . ')';
	}
	elsif (&_agent_tool_builtin_tool($app)) {
		$body = '(tool "' . &subs::_cap_lang_quote($app) . '"'
			. (@args ? ' ' . join(' ', @args) : '') . ')';
	}
	elsif (&_agent_tool_builtin_tool($do)) {
		$body = '(tool "' . &subs::_cap_lang_quote($do) . '"'
			. (@args ? ' ' . join(' ', @args) : '') . ')';
	}
	else {
		return '';
	}
	return '(define-capability (' . $sym . ")\n"
		. '  (words "' . &subs::_cap_lang_quote($words) . "\")\n"
		. '  (desc "' . &subs::_cap_lang_quote($desc) . "\")\n"
		. "  (surfaces :voice :guide :associate :script)\n"
		. '  (does ' . $body . "))\n";
}

# A learned reading is a name derived from the person's words (or the element's
# own name), lowered to a jawncode symbol. Free names get _2 .. _99 rather than
# overwriting an earlier reading.
sub _agent_tool_reading_slug {
	my ($given, $words, $target) = @_;
	my $base = (defined $given && length $given) ? $given
		: ((defined $words && length $words) ? $words : $target);
	$base = &subs::_cap_lang_sym($base);
	$base = 'read_' . $base unless $base =~ /^[a-z]/;
	$base = substr($base, 0, 40);
	$base = 'reading' if length($base) < 2;
	return $base;
}

sub agent_tool_reading_name {
	my ($base) = @_;
	my $name = &_agent_tool_reading_slug($base, '', 'reading');
	my %live = map { ($_->{'name'} // '') => 1 } @{ &agent_tool_active_definitions() };
	return $name unless &_agent_tool_name_taken($name) || $live{$name};
	for my $n (2 .. 99) {
		my $tail = '_' . $n;
		my $candidate = substr($name, 0, 40 - length($tail)) . $tail;
		return $candidate unless &_agent_tool_name_taken($candidate) || $live{$candidate};
	}
	return '';
}

# The jawncode source a learned reading compiles to: one `page` read of an element
# the app marks with data-reading (or a real id), scoped to the appointment window
# in front unless an app key is named. It is data, never code; the definition
# validator judges it like any other definition, and the executor hands it to the
# browser as a read.
sub agent_tool_reading_source {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $target = $req->{'target'} // '';
	$target = '' if ref $target;
	return '' unless length $target && &_agent_tool_line_ok($target, 200);
	my $app = $req->{'app'} // '';
	$app = '' if ref $app;
	$app = '' unless &_agent_tool_line_ok($app, 100);
	my $words = $req->{'words'} // '';
	$words = '' if ref $words;
	$words = 'read this' unless length $words;
	$words = substr($words, 0, 200);
	my $desc = $req->{'desc'} // '';
	$desc = '' if ref $desc;
	$desc = 'read ' . $target unless length $desc;
	$desc = substr($desc, 0, 300);
	my $name = $req->{'name'} // '';
	$name = '' if ref $name;
	$name = &_agent_tool_reading_slug($name, $words, $target);
	my $q = sub { return &subs::_cap_lang_quote(defined $_[0] ? "$_[0]" : '') };
	my $body = '(page "read" (target "' . $q->($target) . '")';
	$body .= ' (app "' . $q->($app) . '")' if length $app;
	return '(define-capability (' . $name . ")\n"
		. '  (words "' . $q->($words) . "\")\n"
		. '  (desc "' . $q->($desc) . "\")\n"
		. "  (effect :read)\n"
		. "  (surfaces :guide :associate :script)\n"
		. '  (does ' . $body . ")))\n";
}

# Compile and judge a definition. The compiler expands the source; this refuses
# anything the executor could not run: an app action the house does not declare,
# a tool that is not live, a primitive outside a declared surface, a source that
# is not exactly one capability (or one program with its supporting
# capabilities), and compute/run-command unless the fingerprint path is chosen.
# The stored hash is capability_lang_hash of the compiled bundle, so a reviewer's
# pin and the source compare as strings.
sub agent_tool_definition_validate {
	my ($source, %opts) = @_;
	return { ok => 0, error => 'source_required' }
		unless defined $source && !ref $source && length $source;
	return { ok => 0, error => 'source_too_large' } if length($source) > 20 * 1024;
	return { ok => 0, error => 'bad_source' } if $source =~ /\x00/;
	&_agent_tool_ensure_help();
	my $action_kind = ref $opts{'action_kind'} eq 'CODE' ? $opts{'action_kind'} : sub {
		my ($app, $do) = @_;
		my $r = eval { &help::app_action_find($app, $do) };
		return undef unless $r;
		return (($r->{'kind'} // 'read') eq 'write') ? 'write' : 'read';
	};
	my $tool_kind = ref $opts{'tool_kind'} eq 'CODE' ? $opts{'tool_kind'} : sub {
		return &_agent_tool_guide_tool_kind($_[0]);
	};
	my $compiled = eval {
		&subs::capability_lang_compile($source,
			action_kind => $action_kind, tool_kind => $tool_kind);
	};
	return { ok => 0, error => 'compile_failed', errors => [ $@ || 'compile_failed' ] }
		unless ref $compiled eq 'HASH';
	my @errors = @{ $compiled->{'errors'} || [] };
	my $caps = ref $compiled->{'capabilities'} eq 'ARRAY' ? $compiled->{'capabilities'} : [];
	my $programs = ref $compiled->{'programs'} eq 'ARRAY' ? $compiled->{'programs'} : [];
	my $bundle;
	if (@{$programs} == 1) {
		$bundle = { kind => 'program', program => $programs->[0], capabilities => $caps };
	}
	elsif (@{$programs} == 0 && @{$caps} == 1) {
		$bundle = { kind => 'capability', capability => $caps->[0] };
	}
	else {
		push @errors, 'definition_not_single';
	}
	if ($bundle) {
		my @check = ($bundle->{'kind'} // '') eq 'program'
			? @{ $bundle->{'capabilities'} || [] }
			: ($bundle->{'capability'});
		foreach my $cap (@check) {
			next unless ref $cap eq 'HASH';
			my $surfaces = ref $cap->{'surfaces'} eq 'ARRAY' ? $cap->{'surfaces'} : [];
			push @errors, 'guide_surface_required' unless grep { $_ eq 'guide' } @{$surfaces};
			foreach my $p ( @{ $cap->{'body'} || [] } ) {
				next unless ref $p eq 'HASH';
				my $prim = $p->{'prim'} // '';
				if ($prim eq 'app') {
					my $r = eval { &help::app_action_find($p->{'app'} // '', $p->{'do'} // '') };
					push @errors, 'unknown_action:' . ($p->{'app'} // '') . '/' . ($p->{'do'} // '')
						unless $r;
				}
				elsif ($prim eq 'tool') {
					my $kind = eval { $tool_kind->($p->{'tool'} // '') };
					push @errors, 'unknown_tool:' . ($p->{'tool'} // '') unless defined $kind;
				}
				elsif ($prim eq 'page') {
					# A learned reading names one marked element (or id) and reads it.
					# Only the two read verbs are admitted; a press is the page tool.
					my $do = $p->{'do'} // 'read';
					push @errors, 'bad_page_do' unless $do eq 'read' || $do eq 'describe';
					my $target = $p->{'target'} // '';
					push @errors, 'page_needs_target'
						unless defined $target && !ref $target && length $target
							&& &_agent_tool_line_ok($target, 200);
				}
				elsif ($prim =~ /^(?:compute|run_command)$/) {
					push @errors, 'fingerprint_required' unless $opts{'fingerprint'};
				}
			}
			push @errors, 'fingerprint_required'
				if $cap->{'fingerprint'} && !$opts{'fingerprint'};
		}
	}
	my %seen;
	@errors = grep { !$seen{$_}++ } @errors;
	return { ok => 0, error => $errors[0], errors => \@errors } if @errors;
	my $effect = ($bundle->{'kind'} // '') eq 'program'
		? ($bundle->{'program'}{'effect'} // 'read')
		: ($bundle->{'capability'}{'effect'} // 'read');
	my $name = &_agent_tool_definition_name($bundle);
	return { ok => 1, name => $name, source => $source, compiled => $bundle,
		hash => &subs::capability_lang_hash($bundle),
		effect => $effect, app => &_agent_tool_definition_app($bundle) };
}

# The repo-relative path a patch may write. subs::error_watch_path already refuses
# the secrets, the database files and the control characters; the guard and
# approval surface is refused on top. The volume test must be allowed to declare
# its action in perl/gb/13_voice_actions_media.pl and perl/gb/03_engines_and_tools.pl.
sub agent_tool_path_ok {
	my ($rel) = @_;
	my $abs = eval { &subs::error_watch_path($rel) };
	return 0 unless $abs;
	my $r = eval { &subs::error_watch_rel($rel) } // '';
	$r =~ s{^\./+}{};
	$r =~ s{^/+}{};
	return 0 unless length $r;
	my %exact = map { $_ => 1 } qw(
		lib/JawnOS/Domain/AgentTools.pm
		lib/JawnOS/Controller/manager_agent_tools.pm
		lib/JawnOS/Routes/manager_agent_tools.pm
		perl/gb/01_state_and_defaults.pl
		scripts/verify_change.pl
		scripts/tests_for.pl
		scripts/run_tests.pl
		scripts/land_enqueue.pl
		scripts/agent_land.pl
		config.json
	);
	return 0 if $exact{$r};
	return 0 if $r =~ m{^(?:\.git|\.secrets|\.president|database|releases|voices)(?:/|$)};
	return 0 if $r eq '.env' || $r =~ m{(?:^|/)\.env(?:$|\.)};
	return 1;
}

# Record a request. A binding is validated before it is stored; a patch must
# carry 1..10 whole files, a test inside them, allowed paths, and the size caps.
sub agent_tool_create {
	&agent_tool_active_cache_clear();
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $requested_by = $req->{'requested_by'} // '';
	return { ok => 0, error => 'bad_requester' } unless $requested_by =~ /^(?:guide|person)$/;
	my $kind = $req->{'kind'} // '';
	return { ok => 0, error => 'bad_kind' } unless grep { $_ eq $kind } agent_tool_kinds();
	if (defined $req->{'status'} && length $req->{'status'} && $req->{'status'} ne 'proposed') {
		return { ok => 0, error => 'bad_status' };
	}
	my $now = &subs::rightNow();
	my %row = (
		created_at => $now,
		updated_at => $now,
		server_time => $now,
		ost => $now,
		kind => $kind,
		status => 'proposed',
		requested_by => $requested_by,
		base_version => eval { &subs::jawn_version() } // '',
		base_commit => &_agent_tool_head(),
		note => &_agent_tool_request_note($req),
	);
	$row{'requested_turn'} = $req->{'requested_turn'} if defined $req->{'requested_turn'};
	$row{'model'} = $req->{'model'} if defined $req->{'model'};
	if ($kind eq 'binding') {
		my $spec = $req->{'spec'};
		return { ok => 0, error => 'spec_not_object' } unless ref $spec eq 'HASH';
		$spec = { %{$spec}, name => $req->{'name'} }
			if !defined $spec->{'name'} && defined $req->{'name'};
		my $valid = &agent_tool_binding_validate($spec);
		return { ok => 0, error => $valid->{'error'} } unless $valid->{'ok'};
		my $clean = $valid->{'spec'};
		$row{'name'} = $clean->{'name'};
		$row{'words'} = $clean->{'words'} // $req->{'words'} // '';
		$row{'desc'} = $clean->{'desc'} // $req->{'desc'} // '';
		$row{'spec'} = JSON::PP->new->canonical->encode($clean);
		$row{'spec_hash'} = $valid->{'hash'};
		$row{'app'} = $clean->{'params'}->{'app'}
			if ref $clean->{'params'} eq 'HASH' && defined $clean->{'params'}->{'app'};
		$row{'scope'} = $req->{'scope'} // 'house';
		$row{'device'} = $req->{'device'} // 'all';
	}
	elsif ($kind eq 'definition') {
		my $source = $req->{'source'} // $req->{'definition'} // '';
		my $valid = &agent_tool_definition_validate($source,
			fingerprint => ($req->{'fingerprint'} ? 1 : 0));
		return { ok => 0, error => $valid->{'error'} // 'bad_definition' }
			unless $valid->{'ok'};
		my $name = $valid->{'name'} // '';
		return { ok => 0, error => 'bad_name' } unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		my $asked = $req->{'name'} // '';
		return { ok => 0, error => 'name_mismatch' }
			if length($asked) && $asked ne $name;
		return { ok => 0, error => 'name_taken' } if &_agent_tool_name_taken($name);
		$row{'name'} = $name;
		my $rec = ($valid->{'compiled'}{'kind'} // '') eq 'program'
			? $valid->{'compiled'}{'program'}
			: $valid->{'compiled'}{'capability'};
		my @rec_words = ref $rec->{'words'} eq 'ARRAY' ? @{ $rec->{'words'} } : ();
		my $words = &_agent_tool_clip($req->{'words'} // '', 500);
		$words = &_agent_tool_clip(join(' ', @rec_words), 500) unless length $words;
		$row{'words'} = $words;
		my $desc = &_agent_tool_clip($req->{'desc'} // $req->{'effect'} // '', 2000);
		$desc = &_agent_tool_clip($rec->{'desc'} // '', 2000) unless length $desc;
		$row{'desc'} = $desc;
		my %spec = (
			source => $valid->{'source'},
			compiled => $valid->{'compiled'},
		);
		$spec{'fingerprint'} = 1 if $req->{'fingerprint'};
		$row{'spec'} = JSON::PP->new->canonical->encode(\%spec);
		$row{'spec_hash'} = $valid->{'hash'};
		$row{'app'} = $valid->{'app'} if length($valid->{'app'} // '');
		$row{'scope'} = $req->{'scope'} // 'house';
		$row{'device'} = $req->{'device'} // 'all';
	}
	elsif ($kind eq 'gesture') {
		my $spec = $req->{'spec'};
		if (ref $spec ne 'HASH') {
			my $gesture = $req->{'gesture'};
			return { ok => 0, error => 'spec_not_object' } unless ref $gesture eq 'HASH';
			$spec = {
				name => $req->{'name'},
				app => $req->{'app'},
				action => $gesture,
				words => $req->{'words'},
				desc => $req->{'desc'},
				speech => $req->{'speech'},
				surfaces => $req->{'surfaces'},
				risk => $req->{'risk'},
			};
		}
		elsif (!defined $spec->{'name'} && defined $req->{'name'}) {
			$spec = { %{$spec}, name => $req->{'name'} };
		}
		my $valid = &agent_tool_gesture_validate($spec);
		return { ok => 0, error => $valid->{'error'} // 'bad_gesture' } unless $valid->{'ok'};
		my $clean = $valid->{'spec'};
		$row{'name'} = $clean->{'name'};
		$row{'words'} = $clean->{'words'} // '';
		$row{'desc'} = $clean->{'desc'} // '';
		$row{'app'} = $clean->{'app'} // '';
		$row{'spec'} = JSON::PP->new->canonical->encode($clean);
		$row{'spec_hash'} = $valid->{'hash'};
		$row{'scope'} = 'house';
		$row{'device'} = 'all';
	}
	elsif ($kind eq 'plan') {
		# A plan is a phrase -> typed read/action rule, checked by the same seam
		# the planner uses. The row stores the canonical spec and its hash; a
		# merge appends the rule to __president/data_plan_rules.
		my $spec = $req->{'spec'};
		if (ref $spec ne 'HASH') {
			my $rule_kind = $req->{'rule_kind'};
			$rule_kind = $req->{'kind'}
				if !defined $rule_kind && defined $req->{'kind'} && $req->{'kind'} ne 'plan';
			my %built;
			for my $field (qw(name words pattern data action format examples
				priority confidence read_only review_after source requested_turn notes)) {
				$built{$field} = $req->{$field} if defined $req->{$field};
			}
			$built{'kind'} = $rule_kind if defined $rule_kind;
			$built{'words'} = [ $built{'words'} ]
				if defined $built{'words'} && ref $built{'words'} ne 'ARRAY';
			$spec = \%built;
		}
		elsif (!defined $spec->{'name'} && defined $req->{'name'}) {
			$spec = { %{$spec}, name => $req->{'name'} };
		}
		my $name = ref $spec eq 'HASH' ? ($spec->{'name'} // '') : '';
		return { ok => 0, error => 'name_taken' }
			if defined $name && length $name && &_agent_tool_name_taken($name);
		my $valid = &data_plan_rule_validate($spec);
		return { ok => 0, error => $valid->{'error'} // 'bad_plan' } unless $valid->{'ok'};
		my $clean = $valid->{'spec'};
		$row{'name'} = $clean->{'name'};
		$row{'words'} = &_agent_tool_clip(join(' ', @{ $clean->{'words'} }), 500);
		$row{'spec'} = $valid->{'json'};
		$row{'spec_hash'} = $valid->{'hash'};
		$row{'scope'} = 'house';
		$row{'device'} = 'all';
	}
	elsif ($kind eq 'patch') {
		my $name = $req->{'name'} // '';
		return { ok => 0, error => 'bad_name' } unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		return { ok => 0, error => 'name_taken' } if &_agent_tool_name_taken($name);
		$row{'name'} = $name;
		$row{'words'} = $req->{'words'} // '';
		$row{'desc'} = $req->{'desc'} // '';
		$row{'scope'} = $req->{'scope'} // 'trunk';
		$row{'device'} = $req->{'device'} // '';
		$row{'app'} = $req->{'app'} if defined $req->{'app'};
		$row{'files'} = '';
		$row{'test_path'} = '';
		$row{'spec_hash'} = '';
		my $files = $req->{'files'};
		# A Guide proposal carries no files yet: the Coding agent fills them when a
		# person asks for the build. A patch that arrives pre-built is checked now.
		if (ref $files eq 'HASH' && scalar keys %{$files}) {
			my @paths = sort keys %{$files};
			return { ok => 0, error => 'file_count' } unless @paths >= 1 && @paths <= 10;
			my $total = 0;
			foreach my $rel (@paths) {
				return { ok => 0, error => 'bad_path: ' . $rel } unless &agent_tool_path_ok($rel);
				my $content = $files->{$rel};
				return { ok => 0, error => 'bad_content: ' . $rel } unless defined $content && !ref $content;
				my $length = length $content;
				return { ok => 0, error => 'file_too_large: ' . $rel } if $length > 200 * 1024;
				$total += $length;
			}
			return { ok => 0, error => 'total_too_large' } if $total > 500 * 1024;
			my $test_path = $req->{'test_path'} // '';
			return { ok => 0, error => 'bad_test_path' } unless length $test_path && exists $files->{$test_path};
			return { ok => 0, error => 'bad_test_path' } unless &agent_tool_path_ok($test_path);
			$row{'files'} = encode_json($files);
			$row{'test_path'} = $test_path;
			$row{'spec_hash'} = &agent_tool_hash({ files => $files, test_path => $test_path });
		}
		elsif (defined $req->{'test_path'} && length $req->{'test_path'}) {
			return { ok => 0, error => 'bad_test_path' };
		}
	}
	else {
		return { ok => 0, error => 'bad_kind' };
	}
	$row{'uuid'} = &subs::random_string_creator(15);
	my $inserted = &subs::db_insert('agent_tools', \%row);
	# Clear after the write as well as before: a write path may have read and
	# cached a list derived from the old rows, and the key it used is still a
	# valid key for the next read.
	&agent_tool_active_cache_clear();
	return { ok => defined $inserted ? 1 : 0, error => defined $inserted ? undef : 'insert_failed', uuid => $row{'uuid'} };
}

# Move a row within the contract's matrix. An unknown edge, a terminal row or the
# wrong actor is refused; $extra carries the columns the move records.
sub agent_tool_transition {
	&agent_tool_active_cache_clear();
	my ($uuid, $to, $actor, $extra) = @_;
	return { ok => 0, error => 'no_uuid' } unless defined $uuid && length $uuid;
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	$to = '' unless defined $to;
	$actor = '' unless defined $actor;
	my $from = $row->{'status'} // '';
	return { ok => 0, error => 'terminal' } if $from eq 'merged' || $from eq 'rejected';
	my %needs = (
		'proposed|building' => 'coding',
		'proposed|rejected' => 'person',
		'building|built' => 'coding',
		'building|quarantined' => 'coding',
		'built|tested' => 'coding',
		'built|quarantined' => 'coding',
		'tested|approved' => 'person',
		'tested|rejected' => 'person',
		'approved|merged' => 'person',
		'approved|rejected' => 'person',
		'quarantined|building' => 'coding',
	);
	my $need;
	if ($from eq 'proposed' && $to eq 'approved') {
		# A binding, a definition, a gesture and a plan are data, not code: a
		# person may approve one from proposed. A patch still has to be built and
		# tested first.
		my $kind = $row->{'kind'} // '';
		return { ok => 0, error => 'unknown_transition' }
			unless $kind eq 'binding' || $kind eq 'definition' || $kind eq 'gesture'
				|| $kind eq 'plan';
		$need = 'person';
	}
	else {
		$need = $needs{$from . '|' . $to};
		return { ok => 0, error => 'unknown_transition' } unless defined $need;
	}
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq $need;
	my %update = (status => $to, updated_at => &subs::rightNow());
	if (ref $extra eq 'HASH') {
		foreach my $key (keys %{$extra}) {
			next if $key eq 'uuid' || $key eq 'status' || $key eq 'created_at' || $key eq 'ost';
			$update{$key} = $extra->{$key};
		}
	}
	my $ok = eval { &subs::db_update('agent_tools', \%update, { uuid => $uuid }); 1 };
	return { ok => 0, error => 'update_failed' } unless $ok;
	&agent_tool_active_cache_clear();
	return { ok => 1, status => $to };
}

# A row with its spec and files decoded. undef when there is no such row.
sub agent_tool_get {
	my ($uuid) = @_;
	return undef unless defined $uuid && length $uuid;
	my ($row) = @{ &_agent_tool_rows('agent_tools', { uuid => $uuid }) };
	return undef unless $row;
	$row->{'spec'} = eval { decode_json($row->{'spec'}) }
		if defined $row->{'spec'} && length $row->{'spec'};
	$row->{'files'} = eval { decode_json($row->{'files'}) }
		if defined $row->{'files'} && length $row->{'files'};
	return $row;
}

# Bounded, newest first. The filter is a plain hash so the ordinary db_select path
# answers it; ordering and the cap are applied here.
sub agent_tool_list {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $limit = $opts->{'limit'} // 100;
	$limit = int($limit);
	$limit = 1 if $limit < 1;
	$limit = 500 if $limit > 500;
	my %params;
	$params{'kind'} = $opts->{'kind'} if defined $opts->{'kind'} && length $opts->{'kind'};
	$params{'status'} = $opts->{'status'} if defined $opts->{'status'} && length $opts->{'status'};
	my @rows = @{ &_agent_tool_rows('agent_tools', \%params) };
	@rows = sort { ($b->{'created_at'} // 0) <=> ($a->{'created_at'} // 0) } @rows;
	splice @rows, $limit if @rows > $limit;
	foreach my $row (@rows) {
		$row->{'spec'} = eval { decode_json($row->{'spec'}) }
			if defined $row->{'spec'} && length $row->{'spec'};
		$row->{'files'} = eval { decode_json($row->{'files'}) }
			if defined $row->{'files'} && length $row->{'files'};
	}
	return \@rows;
}

# The bindings a person has activated: the canonical specs in the synced
# __president/agent_bindings setting. That setting can lag a machine behind (a
# peer's settings pull may be held, as the laptop's was), so the merged row is
# also read: it is the record the setting is derived from, and it arrives with
# the agent_tools table. A disabled binding keeps its row and a note; it stays
# out of both.
sub agent_tool_active_bindings {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_bindings', device => 'all' }) };
	my $key = &_agent_tool_active_key('agent_bindings', $raw);
	my $cached = &_agent_tool_active_cache_get($key);
	return $cached if $cached;
	my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	my @rows = grep { ref $_ eq 'HASH' } @{$list};
	my %have = map { ($_->{'name'} // '') => 1 } @rows;
	foreach my $row ( @{ &_agent_tool_rows('agent_tools', { kind => 'binding', status => 'merged' }) } ) {
		my $name = $row->{'name'} // '';
		next unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		next if $have{$name};
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $spec = eval { decode_json($row->{'spec'} // '') };
		next unless ref $spec eq 'HASH';
		push @rows, $spec;
		$have{$name} = 1;
	}
	return &_agent_tool_active_cache_put($key, \@rows);
}

# The definitions a person has activated: the compiled bundles in the synced
# __president/agent_definitions setting, plus any merged row whose setting pull
# has not arrived. This is a separate setting from agent_bindings on purpose: a
# definition is not a binding and the current executor must not try to run one
# as a closed primitive row. Nothing here runs; it is the list and activation
# record for the executor follow-up.
sub agent_tool_active_definitions {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_definitions', device => 'all' }) };
	my $key = &_agent_tool_active_key('agent_definitions', $raw);
	my $cached = &_agent_tool_active_cache_get($key);
	return $cached if $cached;
	my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	my @rows = grep { ref $_ eq 'HASH' } @{$list};
	my %have = map { ($_->{'name'} // '') => 1 } @rows;
	# The approved row carries the words and the one-line desc the Guide should
	# show. A setting entry written before those fields existed has neither, so
	# read them from the merged row and fill the entry that has none. The row's
	# own name column lets a row already supplied by the setting skip the spec
	# decode, which is the expensive part when a house has approved many.
	my %meta;
	foreach my $row ( @{ &_agent_tool_rows('agent_tools', { kind => 'definition', status => 'merged' }) } ) {
		next unless ref $row eq 'HASH';
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $name = $row->{'name'} // '';
		$name = '' if ref $name;
		$meta{$name} = {
			words => $row->{'words'} // '',
			desc  => $row->{'desc'} // '',
		} if length $name;
		next if length $name && $have{$name};
		my $spec = $row->{'spec'};
		$spec = eval { decode_json($spec) } if defined $spec && !ref $spec && length $spec;
		next unless ref $spec eq 'HASH' && ref $spec->{'compiled'} eq 'HASH';
		$name = &_agent_tool_definition_name($spec->{'compiled'}) unless length $name;
		next unless length $name;
		next if $have{$name};
		push @rows, {
			name      => $name,
			source    => $spec->{'source'} // '',
			compiled  => $spec->{'compiled'},
			spec_hash => $row->{'spec_hash'} // '',
			words     => $row->{'words'} // '',
			desc      => $row->{'desc'} // '',
		};
		$have{$name} = 1;
	}
	foreach my $entry (@rows) {
		my $name = $entry->{'name'} // '';
		next unless length $name && $meta{$name};
		$entry->{'words'} = $meta{$name}{'words'}
			if !defined $entry->{'words'} || !length $entry->{'words'};
		$entry->{'desc'} = $meta{$name}{'desc'}
			if !defined $entry->{'desc'} || !length $entry->{'desc'};
	}
	return &_agent_tool_active_cache_put($key, \@rows);
}

# The plan rules a person has activated. A plan is data like a binding: the
# merged row is the review record and DataPlanRegistry reads the live list from
# the synced __president/data_plan_rules setting (with merged-row fallback).
sub agent_tool_active_plans {
	return &data_plan_rules_active();
}

# A stored gesture entry, or undef when it is not one: a valid name and either an
# action hash (one control) or a steps array (a multi-step task) whose shape the
# page agent can run. Used for both the synced setting and a merged row whose pull
# has not arrived.
sub _agent_tool_gesture_record {
	my ($entry) = @_;
	return undef unless ref $entry eq 'HASH';
	my $name = $entry->{'name'} // '';
	return undef if ref $name || $name !~ /^[a-z][a-z0-9_]{1,40}$/;
	my $check_action = sub {
		my ($action) = @_;
		return 0 unless ref $action eq 'HASH';
		my $do = $action->{'do'} // '';
		$do = '' if ref $do;
		return 0 unless $do =~ /^(?:press|click|key|fill|type|select|focus|hover|scroll)$/;
		if ($do eq 'key') {
			my $key = $action->{'key'};
			return 0 unless defined $key && !ref $key && length $key;
		}
		elsif ($do =~ /^(?:fill|type|select)$/) {
			my $value = $action->{'value'};
			return 0 unless defined $value;
			if (ref $value eq 'HASH') {
				return 0 unless defined $value->{'slot'} && !ref $value->{'slot'};
			}
			elsif (ref $value) {
				return 0;
			}
		}
		else {
			my $target = $action->{'target'};
			return 0 unless defined $target && !ref $target && length $target;
		}
		return 1;
	};

	my $action = $entry->{'action'};
	my $steps = $entry->{'steps'};
	my @carry;
	if (ref $steps eq 'ARRAY') {
		return undef unless @{$steps} >= 1 && @{$steps} <= 20;
		foreach my $step ( @{$steps} ) {
			return undef unless $check_action->($step);
		}
		@carry = (steps => $steps);
	}
	elsif (ref $action eq 'HASH') {
		return undef unless $check_action->($action);
		@carry = (action => $action);
	}
	else {
		return undef;
	}

	my $app = $entry->{'app'} // '';
	$app = '' if ref $app;
	my @surfaces;
	if (ref $entry->{'surfaces'} eq 'ARRAY') {
		my %seen;
		foreach my $surface ( @{ $entry->{'surfaces'} } ) {
			next unless defined $surface && !ref $surface
				&& $surface =~ /^(?:guide|associate|voice|peer|script)$/;
			next if $seen{$surface}++;
			push @surfaces, $surface;
		}
	}
	@surfaces = qw(guide associate) unless @surfaces;
	my $risk = $entry->{'risk'} // 'low';
	$risk = 'low' unless defined $risk && !ref $risk && $risk =~ /^(?:low|high)$/;
	my $text = sub {
		my ($value) = @_;
		return (defined $value && !ref $value) ? $value : '';
	};
	my %record = (
		name => $name,
		app => $app,
		@carry,
		words => $text->($entry->{'words'}),
		desc => $text->($entry->{'desc'}),
		speech => $text->($entry->{'speech'}),
		surfaces => \@surfaces,
		risk => $risk,
		spec_hash => $text->($entry->{'spec_hash'}),
	);
	$record{'slots'} = { %{ $entry->{'slots'} } } if ref $entry->{'slots'} eq 'HASH';
	return \%record;
}

# The gestures a person has activated: the synced __president/agent_gestures
# setting, plus any merged gesture row whose setting pull has not arrived. A
# disabled gesture keeps its row and a note; it stays out of both.
sub agent_tool_active_gestures {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_gestures', device => 'all' }) };
	my $key = &_agent_tool_active_key('agent_gestures', $raw);
	my $cached = &_agent_tool_active_cache_get($key);
	return $cached if $cached;
	my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	my (@rows, %have);
	foreach my $entry ( grep { ref $_ eq 'HASH' } @{$list} ) {
		my $clean = &_agent_tool_gesture_record($entry);
		next unless $clean;
		next if $have{ $clean->{'name'} };
		push @rows, $clean;
		$have{ $clean->{'name'} } = 1;
	}
	foreach my $row ( @{ &_agent_tool_rows('agent_tools', { kind => 'gesture', status => 'merged' }) } ) {
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		# The row's own name column skips the spec decode for a row the setting
		# already supplies; the merged body is only needed on a miss.
		my $have_name = $row->{'name'} // '';
		$have_name = '' if ref $have_name;
		next if length $have_name && $have{$have_name};
		my $spec = $row->{'spec'};
		$spec = eval { decode_json($spec) } if defined $spec && !ref $spec && length $spec;
		next unless ref $spec eq 'HASH';
		my $clean = &_agent_tool_gesture_record({
			%{$spec},
			spec_hash => ($row->{'spec_hash'} // $spec->{'spec_hash'} // ''),
		});
		next unless $clean;
		next if $have{ $clean->{'name'} };
		push @rows, $clean;
		$have{ $clean->{'name'} } = 1;
	}
	return &_agent_tool_active_cache_put($key, \@rows);
}

# Build a patch with the Coding agent's existing propose loop. One model run, the
# existing step cap and purse; nothing here is applied. The files, test and
# verifier result land on the tool row, which moves to built or quarantined.
sub agent_tool_build {
	my ($uuid, $actor) = @_;
	$actor = 'coding' unless defined $actor && length $actor;
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq 'coding';
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	return { ok => 0, error => 'binding_needs_no_build' } unless ($row->{'kind'} // '') eq 'patch';
	my $status = $row->{'status'} // '';
	return { ok => 0, error => 'bad_status' }
		unless $status eq 'proposed' || $status eq 'quarantined' || $status eq 'building';
	my $off = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_tools_off' }) };
	return { ok => 0, error => 'disabled' } if defined $off && $off eq 'on';
	if ($status ne 'building') {
		my $move = &agent_tool_transition($uuid, 'building', 'coding');
		return { ok => 0, error => $move->{'error'} } unless $move->{'ok'};
	}
	my $meta = eval { decode_json($row->{'note'} // '') };
	$meta = {} unless ref $meta eq 'HASH';
	my $sample = join("\n",
		'words: ' . ($row->{'words'} // ''),
		'app: ' . ($row->{'app'} // ''),
		'effect: ' . ($meta->{'effect'} // ''),
		'why: ' . ($meta->{'why'} // ''),
	);
	my $staged_uuid = &subs::random_string_creator(15);
	&subs::db_insert('staged_fixes', {
		uuid => $staged_uuid,
		source => 'agent_tool',
		signature => 'tool:' . $uuid,
		sample => $sample,
		status => 'new',
		model => $row->{'model'},
	});
	my ($staged) = @{ &_agent_tool_rows('staged_fixes', { uuid => $staged_uuid }) };
	return { ok => 0, error => 'stage_failed' } unless $staged;
	eval { &subs::coding_propose_fix($staged); 1 };
	my ($back) = @{ &_agent_tool_rows('staged_fixes', { uuid => $staged_uuid }) };
	$back = {} unless $back;
	my $files = eval { decode_json($back->{'files'} // '') };
	$files = {} unless ref $files eq 'HASH';
	my @names = sort keys %{$files};
	# The propose loop's own guard is error_watch_path; a tool patch is held to
	# the stricter surface too, and to the same 10-file / 500 KB caps.
	my (%accepted, @problems);
	my $total = 0;
	foreach my $rel (@names) {
		if (!&agent_tool_path_ok($rel)) { push @problems, 'refused path: ' . $rel; next; }
		my $content = $files->{$rel};
		$content = '' unless defined $content;
		my $length = length $content;
		if ($length > 200 * 1024) { push @problems, 'file too large: ' . $rel; next; }
		$total += $length;
		$accepted{$rel} = $content;
	}
	if (scalar(keys %accepted) > 10 || $total > 500 * 1024) {
		push @problems, 'the proposed change is over the file cap';
		%accepted = ();
	}
	@names = sort keys %accepted;
	my $test_path = '';
	foreach my $rel (@names) {
		if ($rel =~ m{^t/.*\.t$}) { $test_path = $rel; last; }
	}
	$test_path = $row->{'test_path'}
		if !length $test_path && defined $row->{'test_path'} && exists $accepted{$row->{'test_path'}};
	push @problems, 'the proposal has no test file' unless length $test_path;
	foreach my $rel (@names) {
		my $problem = eval { &subs::coding_verify_text($rel, $accepted{$rel}) } // '';
		push @problems, $rel . ': ' . $problem if length $problem;
	}
	push @problems, 'the Coding agent proposed no file change' unless @names;
	my $test_status = @problems ? 'failed' : 'passed';
	my $note = $back->{'summary'} // '';
	my $steps = eval { decode_json($back->{'steps'} // '') };
	if (ref $steps eq 'ARRAY' && @{$steps}) {
		my @text = map {
			my $action = ref $_->{'action'} eq 'HASH' ? encode_json($_->{'action'}) : '';
			$action . ' -> ' . ($_->{'observation'} // '')
		} @{$steps};
		$note .= ($note ? "\n\n" : '') . "steps:\n" . join("\n", @text);
	}
	my %extra = (
		files => @names ? encode_json(\%accepted) : '',
		test_path => $test_path,
		test_status => $test_status,
		test_log => @problems ? join("\n", @problems) : 'ok',
		note => $note,
		model => $back->{'model'} // $row->{'model'},
		base_commit => &_agent_tool_head(),
	);
	# The person reviews the *built* files, so the pin moves with them.
	$extra{'spec_hash'} = &agent_tool_hash({ files => \%accepted, test_path => $test_path }) if @names;
	my $to = (@names && !@problems) ? 'built' : 'quarantined';
	my $done = &agent_tool_transition($uuid, $to, 'coding', \%extra);
	return { ok => 0, error => $done->{'error'} // 'transition_failed' } unless $done->{'ok'};
	return $to eq 'built'
		? { ok => 1, status => 'built' }
		: { ok => 0, error => 'test_failed', status => 'quarantined' };
}

# Merge a reviewed row. A binding is appended to the synced setting; a definition
# is appended to its own synced setting; a patch is applied locally by
# staged_fix_apply on the machine the person names. Refuses on spec drift, a moved
# base commit, or a patch merge aimed at another machine.
sub agent_tool_merge {
	&agent_tool_active_cache_clear();
	my ($uuid, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $actor = $opts->{'actor'} // 'person';
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq 'person';
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	my $off = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_tools_off' }) };
	return { ok => 0, error => 'disabled' } if defined $off && $off eq 'on';
	my $kind = $row->{'kind'} // '';
	my $status = $row->{'status'} // '';
	my $now = &subs::rightNow();
	my $version = eval { &subs::jawn_version() } // '';
	if ($kind eq 'binding') {
		# A binding has no build or test step, but it still takes two presses:
		# a person approves it from proposed, then merges it.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
		my $spec = $row->{'spec'};
		return { ok => 0, error => 'spec_missing' } unless ref $spec eq 'HASH';
		my $hash = &agent_tool_hash($spec);
		return { ok => 0, error => 'spec_drift' }
			if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $hash ne $row->{'spec_hash'};
		my @keep = grep { ($_->{'name'} // '') ne ($spec->{'name'} // '') } @{ &agent_tool_active_bindings() };
		push @keep, $spec;
		&subs::setting_setter({
			app => '__president',
			setting => 'agent_bindings',
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
		&agent_tool_active_cache_clear();
		&subs::db_update('agent_tools', {
			status => 'merged',
			updated_at => $now,
			merged_at => $now,
			merged_device => 'all',
			merged_version => $version,
		}, { uuid => $uuid });
		return { ok => 1, version => $version, device => 'all' };
	}
	if ($kind eq 'plan') {
		# A plan is data like a binding: two presses, and the rule joins the live
		# list in the synced __president/data_plan_rules setting. The merged row
		# stays the review record.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
		my $spec = $row->{'spec'};
		return { ok => 0, error => 'spec_missing' } unless ref $spec eq 'HASH';
		my $hash = &data_plan_rule_hash($spec);
		return { ok => 0, error => 'spec_drift' }
			if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $hash ne $row->{'spec_hash'};
		my $name = $spec->{'name'} // '';
		return { ok => 0, error => 'spec_missing' } unless length $name;
		my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'data_plan_rules', device => 'all' }) };
		my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
		$list = [] unless ref $list eq 'ARRAY';
		# The planner's live-list reader caps at 200. Refuse a merge that would
		# exceed it (replacing an existing name is still allowed) instead of
		# silently dropping the 201st rule on read.
		my @existing = grep { ref $_ eq 'HASH' } @{$list};
		return { ok => 0, error => 'rule_cap' }
			if @existing >= 200 && !grep { ($_->{'name'} // '') eq $name } @existing;
		my @keep = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') ne $name } @{$list};
		push @keep, { %{$spec}, spec_hash => $hash };
		&subs::setting_setter({
			app => '__president',
			setting => 'data_plan_rules',
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
		&agent_tool_active_cache_clear();
		&subs::db_update('agent_tools', {
			status => 'merged',
			updated_at => $now,
			merged_at => $now,
			merged_device => 'all',
			merged_version => $version,
		}, { uuid => $uuid });
		return { ok => 1, version => $version, device => 'all' };
	}
	if ($kind eq 'definition') {
		# Like a binding, a definition is data and takes two presses. It is
		# appended to its own setting so the current executor never mistakes it
		# for a binding; a future executor reads agent_definitions.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
		my $spec = $row->{'spec'};
		return { ok => 0, error => 'spec_missing' }
			unless ref $spec eq 'HASH' && ref $spec->{'compiled'} eq 'HASH';
		my $hash = &subs::capability_lang_hash($spec->{'compiled'});
		return { ok => 0, error => 'spec_drift' }
			if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $hash ne $row->{'spec_hash'};
		# Recompile the source: a primitive or a declared action that changed since
		# the review moves the hash and refuses the merge rather than storing a
		# body the compiler no longer accepts.
		my $re = &agent_tool_definition_validate($spec->{'source'} // '',
			fingerprint => ($spec->{'fingerprint'} ? 1 : 0));
		return { ok => 0, error => 'spec_drift' }
			unless $re->{'ok'} && $re->{'hash'} eq $hash;
		my $name = &_agent_tool_definition_name($spec->{'compiled'});
		return { ok => 0, error => 'spec_missing' } unless length $name;
		my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_definitions', device => 'all' }) };
		my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
		$list = [] unless ref $list eq 'ARRAY';
		my @keep = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') ne $name } @{$list};
		push @keep, {
			name      => $name,
			source    => $spec->{'source'} // '',
			compiled  => $spec->{'compiled'},
			spec_hash => $hash,
			words     => $row->{'words'} // '',
			desc      => $row->{'desc'} // '',
		};
		&subs::setting_setter({
			app => '__president',
			setting => 'agent_definitions',
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
		&agent_tool_active_cache_clear();
		&subs::db_update('agent_tools', {
			status => 'merged',
			updated_at => $now,
			merged_at => $now,
			merged_device => 'all',
			merged_version => $version,
		}, { uuid => $uuid });
		return { ok => 1, version => $version, device => 'all' };
	}
	if ($kind eq 'gesture') {
		# A gesture is data and takes the same two presses as a binding. It is
		# appended to its own setting so the page agent (not the executor) runs it.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
		my $spec = $row->{'spec'};
		return { ok => 0, error => 'spec_missing' } unless ref $spec eq 'HASH';
		my $hash = &agent_tool_hash($spec);
		return { ok => 0, error => 'spec_drift' }
			if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $hash ne $row->{'spec_hash'};
		my $name = $spec->{'name'} // '';
		return { ok => 0, error => 'spec_missing' }
			unless defined $name && !ref $name && $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		my $action = $spec->{'action'};
		my $steps = $spec->{'steps'};
		return { ok => 0, error => 'spec_missing' }
			unless ref $action eq 'HASH' || ref $steps eq 'ARRAY';
		my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_gestures', device => 'all' }) };
		my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
		$list = [] unless ref $list eq 'ARRAY';
		my @keep = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') ne $name } @{$list};
		push @keep, {
			name => $name,
			app => $spec->{'app'} // '',
			(ref $action eq 'HASH' ? (action => $action) : ()),
			(ref $steps eq 'ARRAY' ? (steps => $steps) : ()),
			(ref $spec->{'slots'} eq 'HASH' ? (slots => { %{ $spec->{'slots'} } }) : ()),
			words => $spec->{'words'} // '',
			desc => $spec->{'desc'} // '',
			speech => $spec->{'speech'} // '',
			surfaces => ref $spec->{'surfaces'} eq 'ARRAY' ? $spec->{'surfaces'} : [],
			risk => $spec->{'risk'} // 'low',
			spec_hash => $hash,
		};
		&subs::setting_setter({
			app => '__president',
			setting => 'agent_gestures',
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
		&agent_tool_active_cache_clear();
		&subs::db_update('agent_tools', {
			status => 'merged',
			updated_at => $now,
			merged_at => $now,
			merged_device => 'all',
			merged_version => $version,
		}, { uuid => $uuid });
		return { ok => 1, version => $version, device => 'all' };
	}
	return { ok => 0, error => 'bad_kind' } unless $kind eq 'patch';
	return { ok => 0, error => 'bad_status' } unless $status eq 'approved';
	my $files = $row->{'files'};
	return { ok => 0, error => 'no_files' } unless ref $files eq 'HASH' && scalar keys %{$files};
	return { ok => 0, error => 'no_test' }
		unless length($row->{'test_path'} // '') && ($row->{'test_status'} // '') eq 'passed';
	my $spec_hash = &agent_tool_hash({ files => $files, test_path => ($row->{'test_path'} // '') });
	return { ok => 0, error => 'spec_drift' }
		if defined $row->{'spec_hash'} && length $row->{'spec_hash'} && $spec_hash ne $row->{'spec_hash'};
	my $head = &_agent_tool_head();
	if (defined $row->{'base_commit'} && length $row->{'base_commit'} && length $head && $row->{'base_commit'} ne $head) {
		return { ok => 0, error => 'base_commit_drift', commit => $head };
	}
	my $device = $opts->{'device'};
	$device = &_agent_tool_local_name() unless defined $device && length $device;
	return { ok => 0, error => 'merge_on_device', device => $device }
		unless &_agent_tool_is_this_machine($device);
	my $staged_uuid = &subs::random_string_creator(15);
	&subs::db_insert('staged_fixes', {
		uuid => $staged_uuid,
		source => 'agent_tool',
		signature => 'tool:' . $uuid,
		status => 'proposed',
		summary => $row->{'desc'} // $row->{'name'} // 'agent tool',
		files => encode_json($files),
	});
	my $applied = eval { &subs::staged_fix_apply($staged_uuid) } || { error => ($@ || 'no result') };
	return { ok => 0, error => ($applied->{'error'} // 'apply_failed'), checks => $applied->{'checks'} }
		if $applied->{'error'};
	my $merged_version = $applied->{'version'} // $version;
	my $done = &agent_tool_transition($uuid, 'merged', 'person', {
		merged_at => $now,
		merged_device => $device,
		merged_version => $merged_version,
	});
	return { ok => 0, error => $done->{'error'} // 'transition_failed' } unless $done->{'ok'};
	return {
		ok => 1,
		version => $merged_version,
		commit => $applied->{'commit'},
		push => $applied->{'push'},
		device => $device,
	};
}

# Disable a merged binding, definition, gesture or plan by a person's press. The
# name leaves the synced setting so the executor or planner stops offering it; the
# row keeps its history and a disabled flag in note (no new column). A patch is
# disabled by a revert, not here.
sub agent_tool_disable {
	&agent_tool_active_cache_clear();
	my ($uuid, $actor) = @_;
	$actor = 'person' unless defined $actor && length $actor;
	return { ok => 0, error => 'actor_not_allowed' } unless $actor eq 'person';
	my $row = &agent_tool_get($uuid);
	return { ok => 0, error => 'not_found' } unless $row;
	my $kind = $row->{'kind'} // '';
	return { ok => 0, error => 'not_a_binding' }
		unless $kind eq 'binding' || $kind eq 'definition' || $kind eq 'gesture'
			|| $kind eq 'plan';
	return { ok => 0, error => 'bad_status' } unless ($row->{'status'} // '') eq 'merged';
	my $spec = $row->{'spec'};
	my $name = $kind eq 'definition'
		? &_agent_tool_definition_name(ref $spec eq 'HASH' ? $spec->{'compiled'} : undef)
		: (ref $spec eq 'HASH' ? ($spec->{'name'} // '') : '');
	return { ok => 0, error => 'spec_missing' } unless length $name;
	if ($kind eq 'plan') {
		# Filter the raw list, not the active view: the active view drops each
		# rule's spec_hash, and the other plans must keep their pins.
		my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'data_plan_rules', device => 'all' }) };
		my $list = defined $raw && length $raw ? eval { decode_json($raw) } : [];
		$list = [] unless ref $list eq 'ARRAY';
		my @keep = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') ne $name } @{$list};
		&subs::setting_setter({
			app => '__president',
			setting => 'data_plan_rules',
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
	}
	else {
		my ($setting, $active) = $kind eq 'definition'
			? ('agent_definitions', &agent_tool_active_definitions())
			: $kind eq 'gesture'
			? ('agent_gestures', &agent_tool_active_gestures())
			: ('agent_bindings', &agent_tool_active_bindings());
		my @keep = grep { ($_->{'name'} // '') ne $name } @{$active};
		&subs::setting_setter({
			app => '__president',
			setting => $setting,
			device => 'all',
			value => JSON::PP->new->canonical->encode(\@keep),
		});
	}
	my $note = $row->{'note'} // '';
	$note .= ($note ? "\n" : '') . 'disabled ' . &subs::rightNow();
	&subs::db_update('agent_tools', { note => $note, updated_at => &subs::rightNow() }, { uuid => $uuid });
	&agent_tool_active_cache_clear();
	return { ok => 1 };
}

1;
