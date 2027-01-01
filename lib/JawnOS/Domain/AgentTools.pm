package subs;

# Agent tools: the holding table for a capability the Guide asked for. The Guide
# may name an ability it does not have; it may not create one. A `binding` is a
# closed JSON spec that maps words to an action the executor already declares, and
# a person activates it by appending it to the synced __president/agent_bindings
# setting. A `definition` is a jawncode source that compiles to a closed
# capability record; its source and canonical compiled bundle are stored on the
# row as data, and a person approves it and merges a compact activation row into
# __president/agent_definitions (docs/jawncode-index.md). A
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

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD, so
# it is false in a fresh worker until the module happens to load. Ask the
# Loader's map instead (subs::provides) when the Loader is loaded.
my $_subs_provides = sub {
	my ($name) = @_;
	return (defined &subs::provides && subs::provides($name)) ? 1 : 0;
};
use Digest::SHA qw(sha256_hex);
use Encode ();
use File::Basename ();
use JSON::PP ();
use Time::HiRes ();
use Unicode::Normalize qw(NFD);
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

# The derived jawncode index cache (see jawncode_index_snapshot): the manifest
# version and row count key a compact snapshot, never a compiled bundle.
our %jawncode_index_cache;   # key => { snapshot => hashref, age => n }
our $JAWNCODE_INDEX_CACHE_MAX = 4;
my $jawncode_index_cache_age = 0;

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
	%jawncode_index_cache = ();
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
	if ($_subs_provides->('format_name')) {
		my $formatted = eval { &subs::format_name($app) };
		$app = $formatted if defined $formatted && !ref $formatted && length $formatted;
	}
	$app = &subs::unformat_name($app) if $_subs_provides->('unformat_name');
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
	return '' unless $_subs_provides->('setting_grabber');
	my $pos = eval { &subs::setting_grabber({ app => $app, setting => 'pos' }) };
	return '' if ref $pos;
	return &_agent_tool_gesture_pos($pos);
}

sub agent_tool_gesture_app_key {
	my ($app) = @_;
	$app = '' if ref $app;
	$app =~ s/^\s+|\s+$//g;
	return '' unless length $app;
	$app = &subs::unformat_name($app) if $_subs_provides->('unformat_name');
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

# A program's steps may be wrapped (fallback/optional/retry); the manifest cares
# about the capability calls inside them, so flatten the tree to those leaves.
sub _agent_tool_definition_program_steps {
	my ($steps) = @_;
	my @out;
	foreach my $st (@{ ref $steps eq 'ARRAY' ? $steps : [] }) {
		next unless ref $st eq 'HASH';
		my $kind = $st->{'kind'} // '';
		if ($kind eq 'fallback') {
			push @out, &_agent_tool_definition_program_steps($st->{'steps'});
			next;
		}
		if ($kind eq 'optional' || $kind eq 'retry') {
			push @out, &_agent_tool_definition_program_steps([ $st->{'step'} ]);
			next;
		}
		push @out, $st;
	}
	return @out;
}

# The surfaces a definition is offered on. A capability carries its own list; a
# program has none of its own, so it is the union of its supporting capabilities.
sub _agent_tool_definition_surfaces {
	my ($compiled) = @_;
	return [] unless ref $compiled eq 'HASH';
	my @caps = ($compiled->{'kind'} // '') eq 'program'
		? @{ $compiled->{'capabilities'} || [] }
		: ($compiled->{'capability'});
	my %seen;
	my @out;
	foreach my $cap (@caps) {
		next unless ref $cap eq 'HASH';
		foreach my $surface ( @{ ref $cap->{'surfaces'} eq 'ARRAY' ? $cap->{'surfaces'} : [] } ) {
			next unless defined $surface && !ref $surface && length $surface;
			push @out, $surface unless $seen{$surface}++;
		}
	}
	return [ sort @out ];
}

# The registry group a definition belongs to (its first capability's group).
sub _agent_tool_definition_group {
	my ($compiled) = @_;
	return 'records' unless ref $compiled eq 'HASH';
	my @caps = ($compiled->{'kind'} // '') eq 'program'
		? @{ $compiled->{'capabilities'} || [] }
		: ($compiled->{'capability'});
	foreach my $cap (@caps) {
		next unless ref $cap eq 'HASH';
		my $group = $cap->{'group'};
		return $group if defined $group && !ref $group && length $group;
	}
	return 'records';
}

# The argument schema the prompt and the executor use. A capability's slots are
# its call's arguments; a program binds some at compile time, so only a slot a
# step leaves unbound is offered. Stored compact so search never decodes a
# compiled bundle.
sub _agent_tool_definition_slots {
	my ($compiled) = @_;
	return {} unless ref $compiled eq 'HASH';
	my %slots;
	if (($compiled->{'kind'} // '') eq 'program') {
		my %caps = map { ($_->{'name'} // '') => $_ }
			grep { ref $_ eq 'HASH' } @{ $compiled->{'capabilities'} || [] };
		foreach my $st (&_agent_tool_definition_program_steps($compiled->{'program'}{'steps'})) {
			next unless ref $st eq 'HASH';
			my $cap = $caps{ $st->{'capability'} // '' };
			next unless ref $cap eq 'HASH';
			my $bound = ref $st->{'args'} eq 'HASH' ? $st->{'args'} : {};
			my $schema = ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
			foreach my $key (keys %{$schema}) {
				next if exists $bound->{$key};
				$slots{$key} = ref $schema->{$key} eq 'HASH' ? { %{ $schema->{$key} } } : {};
			}
		}
	}
	else {
		my $cap = $compiled->{'capability'};
		my $schema = ref $cap eq 'HASH' && ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
		foreach my $key (keys %{$schema}) {
			$slots{$key} = ref $schema->{$key} eq 'HASH' ? { %{ $schema->{$key} } } : {};
		}
	}
	return \%slots;
}

# One compact manifest row: everything search and the prompt need, and never the
# source or the compiled bundle. source_hash makes a changed source visible
# without carrying it; spec_hash stays the reviewer's pin.
sub _agent_tool_definition_compact_row {
	my ($row, $spec, $spec_hash, $updated) = @_;
	$row = {} unless ref $row eq 'HASH';
	$spec = {} unless ref $spec eq 'HASH';
	my $compiled = ref $spec->{'compiled'} eq 'HASH' ? $spec->{'compiled'} : {};
	my $name = &_agent_tool_definition_name($compiled);
	$name = $row->{'name'} // '' unless length $name;
	$name = '' if ref $name;
	my $source = $spec->{'source'} // '';
	$source = '' if ref $source;
	my $uuid = $row->{'uuid'} // '';
	$uuid = '' if ref $uuid;
	my $words = $row->{'words'} // '';
	$words = '' if ref $words;
	my $desc = $row->{'desc'} // '';
	$desc = '' if ref $desc;
	$updated = $row->{'updated_at'} if !defined $updated && defined $row->{'updated_at'};
	$updated = '' unless defined $updated && !ref $updated;
	my $hash = defined $spec_hash && !ref $spec_hash && length $spec_hash
		? $spec_hash
		: (defined $row->{'spec_hash'} && !ref $row->{'spec_hash'} ? $row->{'spec_hash'} : '');
	return {
		name        => $name,
		uuid        => $uuid,
		kind        => 'definition',
		surfaces    => &_agent_tool_definition_surfaces($compiled),
		app         => &_agent_tool_definition_app($compiled),
		group       => &_agent_tool_definition_group($compiled),
		words       => $words,
		desc        => $desc,
		slots       => &_agent_tool_definition_slots($compiled),
		source_hash => sha256_hex($source),
		spec_hash   => $hash,
		updated     => $updated,
	};
}

# Normalize a manifest row read back from the setting: scalars stay scalars, an
# array stays an array, a slot hash stays a hash. A row without a valid name is
# not a definition and is dropped rather than offered.
sub _agent_tool_manifest_row_clean {
	my ($r) = @_;
	return undef unless ref $r eq 'HASH';
	my $name = $r->{'name'} // '';
	return undef if ref $name || $name !~ /^[a-z][a-z0-9_]{1,40}$/;
	my $text = sub {
		my $v = $_[0];
		return (defined $v && !ref $v) ? "$v" : '';
	};
	my $uuid = $text->($r->{'uuid'});
	my $kind = $text->($r->{'kind'});
	$kind = 'definition' unless length $kind;
	my @surfaces;
	if (ref $r->{'surfaces'} eq 'ARRAY') {
		my %seen;
		foreach my $surface ( @{ $r->{'surfaces'} } ) {
			next unless defined $surface && !ref $surface && length $surface;
			push @surfaces, $surface unless $seen{$surface}++;
		}
	}
	my $slots = {};
	if (ref $r->{'slots'} eq 'HASH') {
		foreach my $key (keys %{ $r->{'slots'} }) {
			next unless defined $key && !ref $key && length $key;
			$slots->{$key} = ref $r->{'slots'}{$key} eq 'HASH' ? { %{ $r->{'slots'}{$key} } } : {};
		}
	}
	return {
		name        => $name,
		uuid        => $uuid,
		kind        => $kind,
		surfaces    => \@surfaces,
		app         => $text->($r->{'app'}),
		group       => $text->($r->{'group'}),
		words       => $text->($r->{'words'}),
		desc        => $text->($r->{'desc'}),
		slots       => $slots,
		source_hash => $text->($r->{'source_hash'}),
		spec_hash   => $text->($r->{'spec_hash'}),
		updated     => $text->($r->{'updated'}),
	};
}

# Read every setting shape into one compact document. The current shape is a
# version marker { version, updated, schema => 2 } with no rows at all (the
# table is the source of truth); Stage 1 was { version, updated, rows => [...] };
# the old shape is an array of full bundles. A missing rows array is an empty
# list, never a walk over every definition. The old array is only walked once,
# on the first read after an upgrade, and its compiled bundle is folded into a
# compact row. Nothing here returns source or compiled, so search never carries
# a bundle.
sub _agent_tool_manifest_doc {
	my ($raw) = @_;
	my $empty = { version => 'empty', updated => 0, rows => [] };
	return $empty unless defined $raw && length $raw && !ref $raw;
	my $data = eval { decode_json($raw) };
	my $legacy_version = 'legacy:' . substr(sha256_hex($raw), 0, 16);
	return { version => $legacy_version, updated => 0, rows => [] } unless defined $data;
	if (ref $data eq 'HASH' && (ref $data->{'rows'} eq 'ARRAY' || exists $data->{'schema'} || exists $data->{'version'})) {
		my @rows;
		if (ref $data->{'rows'} eq 'ARRAY') {
			foreach my $entry ( @{ $data->{'rows'} } ) {
				my $clean = &_agent_tool_manifest_row_clean($entry);
				push @rows, $clean if $clean;
			}
		}
		my $version = $data->{'version'};
		$version = '' if !defined $version || ref $version;
		$version = 'manifest:' . substr(sha256_hex($raw), 0, 16) unless length $version;
		my $updated = $data->{'updated'};
		$updated = 0 if !defined $updated || ref $updated;
		my $schema = $data->{'schema'};
		$schema = 0 if !defined $schema || ref $schema || $schema !~ /^\d+$/;
		return { version => "$version", updated => $updated, schema => $schema + 0, rows => \@rows };
	}
	if (ref $data eq 'ARRAY') {
		my @rows;
		foreach my $entry (@{$data}) {
			next unless ref $entry eq 'HASH';
			my $row = &_agent_tool_definition_compact_row(
				{ uuid => $entry->{'uuid'} // '', words => $entry->{'words'} // '',
				  desc => $entry->{'desc'} // '', updated_at => 0 },
				$entry, $entry->{'spec_hash'} // '', 0);
			push @rows, $row if length($row->{'name'} // '');
		}
		return { version => $legacy_version, updated => 0, rows => \@rows };
	}
	return { version => $legacy_version, updated => 0, rows => [] };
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
	my $library = eval { &subs::capability_lang_macro_source() };
	$library = '' unless defined $library && !ref $library;
	# A source that declares its own macro is new-macro authoring: a code change
	# that belongs behind the patch/fingerprint gate. A source that only calls a
	# library macro is an instantiation and needs no build.
	my $authored = eval { &subs::capability_lang_macros($source) };
	$authored = [] unless ref $authored eq 'ARRAY';
	my @gate = (@$authored && !$opts{'fingerprint'})
		? ('macro_authoring_requires_fingerprint') : ();
	my $compiled = eval {
		&subs::capability_lang_compile($source,
			action_kind => $action_kind, tool_kind => $tool_kind,
			macro_source => $library);
	};
	return { ok => 0, error => 'compile_failed', errors => [ $@ || 'compile_failed' ] }
		unless ref $compiled eq 'HASH';
	my @errors = (@gate, @{ $compiled->{'errors'} || [] });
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
	# New-macro authoring is admitted only on the fingerprint path (a person's
	# unlock). Mark the approved record so the executor recompiles with the same
	# flag and the hash stays stable. It is not a per-run unlock: the expansion is
	# fixed at approval, and the body still reaches only closed primitives.
	if (@$authored && $opts{'fingerprint'} && $bundle) {
		my $rec = ($bundle->{'kind'} // '') eq 'program'
			? $bundle->{'program'} : $bundle->{'capability'};
		$rec->{'macro_authoring'} = 1 if ref $rec eq 'HASH';
	}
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

# The definitions a person has activated. The durable source of truth is the
# merged agent_tools row: it carries the full source and compiled bundle, the
# approved words and desc, and the updated_at stamp a merge or a disable moves.
# The synced __president/agent_definitions setting is only a version marker now
# (schema 2); on an unupgraded machine it can still be the Stage 1 {rows} list
# or the old array of full bundles, and those are folded in for rows the table
# does not have. A peer's merged row arrives with the table, so it is active even
# when its settings pull has not moved the marker. This is a separate setting
# from agent_bindings on purpose: a definition is not a binding and the current
# executor must not try to run one as a closed primitive row. The returned shape
# is unchanged: { name, source, compiled, spec_hash, words, desc }.
sub agent_tool_active_definitions {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_definitions', device => 'all' }) };

	# A peer's row reaches the table, not necessarily the setting, so the cache
	# key carries the table's own signature (count and newest updated_at) as well
	# as the setting. The signature is one aggregate query, so a warm read does
	# not carry every spec string just to look up the cache. Without it a row
	# that arrived alone would stay hidden behind a warm active-list cache.
	my ($table_count, $table_max) = &_agent_tool_definition_stats();
	my $key = &_agent_tool_active_key('agent_definitions', $raw)
		. ':' . $table_count . ':' . $table_max;
	my $cached = &_agent_tool_active_cache_get($key);
	return $cached if $cached;

	my $data = defined $raw && length $raw ? eval { decode_json($raw) } : [];
	my $list = ref $data eq 'HASH' && ref $data->{'rows'} eq 'ARRAY' ? $data->{'rows'}
		: ref $data eq 'ARRAY' ? $data : [];

	# Every merged definition row, read once, now only on a cache miss. The
	# approved row carries the words and one-line desc the Guide shows, and the
	# source and compiled bundle the executor needs. Map by uuid and by name so a
	# legacy setting row joins its row without a query per definition. A disabled
	# row stays out of both.
	my @db = @{ &_agent_tool_rows('agent_tools', { kind => 'definition', status => 'merged' }) };

	my (%by_name, %by_uuid, %meta, %disabled, @order);
	foreach my $row (@db) {
		next unless ref $row eq 'HASH';
		my $uuid = $row->{'uuid'} // '';
		$uuid = '' if ref $uuid;
		my $name = $row->{'name'} // '';
		$name = '' if ref $name;
		my $disabled = &_jawncode_index_row_disabled($row) ? 1 : 0;
		if (length $name) {
			$disabled{$name} = 1 if $disabled;
			$meta{$name} = {
				words => $row->{'words'} // '',
				desc  => $row->{'desc'} // '',
			} unless $disabled;
		}
		next if $disabled;
		my $spec = $row->{'spec'};
		$spec = eval { decode_json($spec) } if defined $spec && !ref $spec && length $spec;
		next unless ref $spec eq 'HASH' && ref $spec->{'compiled'} eq 'HASH';
		my $bundle_name = length $name ? $name : &_agent_tool_definition_name($spec->{'compiled'});
		next unless length $bundle_name;
		my $entry = {
			name      => $bundle_name,
			source    => $spec->{'source'} // '',
			compiled  => $spec->{'compiled'},
			spec_hash => $row->{'spec_hash'} // '',
			words     => $row->{'words'} // '',
			desc      => $row->{'desc'} // '',
			uuid      => $uuid,
		};
		$by_name{$bundle_name} = $entry unless exists $by_name{$bundle_name};
		$by_uuid{$uuid} = $entry if length $uuid;
		push @order, $entry;
	}

	my (@rows, %have);
	foreach my $item (@{$list}) {
		next unless ref $item eq 'HASH';
		my $name = $item->{'name'} // '';
		$name = '' if ref $name;
		my $uuid = $item->{'uuid'} // '';
		$uuid = '' if ref $uuid;
		my $found = (length $uuid && $by_uuid{$uuid}) || (length $name && $by_name{$name});
		# A legacy setting row whose table row is disabled is no longer active.
		next if !$found && length $name && $disabled{$name};
		my $entry;
		if ($found) {
			# The table is the source of truth; a legacy bundle entry yields to
			# the merged row that superseded it.
			$entry = { %{$found} };
		}
		elsif (ref $item->{'compiled'} eq 'HASH') {
			# The old setting shape carries a full bundle and no table row.
			my $bundle_name = length $name ? $name : &_agent_tool_definition_name($item->{'compiled'});
			$entry = {
				name      => $bundle_name,
				source    => $item->{'source'} // '',
				compiled  => $item->{'compiled'},
				spec_hash => $item->{'spec_hash'} // '',
				words     => $item->{'words'} // '',
				desc      => $item->{'desc'} // '',
				uuid      => $uuid,
			};
		}
		else {
			# A compact manifest row with no merged row is not active.
			next;
		}
		my $final = length($entry->{'name'} // '') ? $entry->{'name'} : $name;
		next unless length $final;
		$entry->{'name'} = $final;
		next if $have{$final};
		push @rows, $entry;
		$have{$final} = 1;
	}
	# The merged rows are the primary source now: append any the setting did
	# not name (a marker names none).
	foreach my $entry (@order) {
		my $name = $entry->{'name'} // '';
		next unless length $name;
		next if $have{$name};
		push @rows, { %{$entry} };
		$have{$name} = 1;
	}
	# An entry written before words/desc existed gets them from the merged row.
	foreach my $entry (@rows) {
		my $name = $entry->{'name'} // '';
		next unless length $name && $meta{$name};
		$entry->{'words'} = $meta{$name}{'words'}
			if !defined $entry->{'words'} || ref $entry->{'words'} || !length $entry->{'words'};
		$entry->{'desc'} = $meta{$name}{'desc'}
			if !defined $entry->{'desc'} || ref $entry->{'desc'} || !length $entry->{'desc'};
	}
	return &_agent_tool_active_cache_put($key, \@rows);
}

# The snapshot cache is keyed by the manifest version and row count, so a new
# merge or disable is a miss without an explicit invalidation. The writer paths
# clear it through agent_tool_active_cache_clear, and perl/hooks.pl clears it
# with the request-scoped setting memo. It holds compact rows only: no compiled
# bundle is ever decoded to build it.

# Fold text the way the mirror's unicode61 tokenizer sees it: lowercase, NFD,
# strip combining marks, then split on anything that is not a letter or number.
# "café" and "cafe" therefore index and query as the same token.
my $jawncode_fold = sub {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	my $s = $text;
	# DBD::SQLite may hand back bytes; NFD needs characters. A byte string that
	# is not valid UTF-8 is left as-is rather than guessed at.
	if (!utf8::is_utf8($s)) {
		my $decoded = eval { Encode::decode('UTF-8', $s, Encode::FB_CROAK) };
		$s = $decoded if defined $decoded;
	}
	$s = lc $s;
	$s = NFD($s);
	$s =~ s/\p{Mn}+//g;
	return $s;
};

my $jawncode_tokens = sub {
	my ($text) = @_;
	my $folded = $jawncode_fold->($text);
	return grep { length } split /[^\p{L}\p{N}]+/, $folded;
};

# The compact terms one row is searchable by: its name, words, desc, app and
# group, each whole and as tokens, plus its declared surfaces. Folded so the
# term map and the unicode61 mirror agree about a token.
sub _jawncode_row_terms {
	my ($row) = @_;
	return () unless ref $row eq 'HASH';
	my %term;
	foreach my $field (qw(name words desc app group)) {
		my $value = $row->{$field};
		next unless defined $value && !ref $value;
		my $folded = $jawncode_fold->($value);
		$term{$folded} = 1 if length $folded;
		foreach my $token ($jawncode_tokens->($value)) {
			$term{$token} = 1 if length $token;
		}
	}
	foreach my $surface ( @{ ref $row->{'surfaces'} eq 'ARRAY' ? $row->{'surfaces'} : [] } ) {
		next unless defined $surface && !ref $surface && length $surface;
		my $folded = $jawncode_fold->($surface);
		$term{$folded} = 1 if length $folded;
	}
	return keys %term;
}

# A row's match score: an exact name outranks a name token, which outranks the
# words, the description, the app and the group. Every term contributes, so a
# row matching more of the utterance ranks higher. Both the row and the terms are
# folded, so a query with or without diacritics scores the same.
sub _jawncode_row_score {
	my ($row, $terms) = @_;
	my $name = $jawncode_fold->($row->{'name'});
	my $words = $jawncode_fold->($row->{'words'});
	my $desc = $jawncode_fold->($row->{'desc'});
	my $app = $jawncode_fold->($row->{'app'});
	my $group = $jawncode_fold->($row->{'group'});
	my %name_token = map { $_ => 1 } $jawncode_tokens->($row->{'name'});
	my %word_token = map { $_ => 1 } $jawncode_tokens->($row->{'words'});
	my %desc_token = map { $_ => 1 } $jawncode_tokens->($row->{'desc'});
	my $score = 0;
	foreach my $raw (@{$terms}) {
		my $term = $jawncode_fold->($raw);
		next unless length $term;
		my $hit = 0;
		$hit += 12 if $name eq $term;
		$hit += 6 if $name_token{$term};
		$hit += 2 if $name ne $term && index($name, $term) >= 0;
		$hit += 5 if $word_token{$term};
		$hit += 2 if !$word_token{$term} && index($words, $term) >= 0;
		$hit += 3 if $desc_token{$term};
		$hit += 1 if !$desc_token{$term} && index($desc, $term) >= 0;
		$hit += 4 if $app eq $term;
		$hit += 2 if $app ne $term && $app =~ /(?:^|[^\p{L}\p{N}])\Q$term\E(?:$|[^\p{L}\p{N}])/;
		$hit += 2 if $group eq $term;
		$hit += 1 if $group ne $term && $group =~ /(?:^|[^\p{L}\p{N}])\Q$term\E(?:$|[^\p{L}\p{N}])/;
		$score += $hit;
	}
	return $score;
}

# ---- the machine-local index, derived from agent_tools -----------------------
#
# agent_tools is the durable, synced source of truth for a merged definition:
# its row holds the spec ({ source, compiled }) and the updated_at stamp a merge
# or a disable moves. The synced __president/agent_definitions setting is only a
# version marker now; the local jawncode_index table is a compact, machine-local
# copy of those rows, rebuilt from them and never synced or backed up
# ($gb::forbidden). A peer's merged row reaches this machine with the table, not
# the setting, so the index reconciles from the table and the setting cannot hide
# it.

our $JAWNCODE_INDEX_SCHEMA = 1;

# The newest updated_at in the merged definition rows. The aggregate query keeps
# the snapshot's freshness check from reading (and carrying) every spec string.
# When the aggregate is unavailable - a test double, an engine without the
# function - the table reader is the fallback.
sub _jawncode_index_table_watermark {
	my (undef, $max) = &_agent_tool_definition_stats();
	return $max;
}

# The table's own signature for a cache key: the merged definition count and the
# newest updated_at. The aggregate query keeps a warm read from carrying every
# spec string; when it is unavailable (a test double, an engine without the
# function) the row reader is the fallback.
sub _agent_tool_definition_stats {
	my $q = eval {
		&subs::db_query("select count(*) as n, coalesce(max(updated_at), '') as m from agent_tools where kind = 'definition' and status = 'merged'");
	};
	my $row = $q ? eval { $q->hash } : undef;
	if (ref $row eq 'HASH') {
		my $n = $row->{'n'};
		$n = 0 if !defined $n || ref $n;
		my $m = defined $row->{'m'} ? "$row->{'m'}" : '';
		return ($n + 0, $m);
	}
	my @rows = @{ &_agent_tool_rows('agent_tools', { kind => 'definition', status => 'merged' }) };
	my $max = '';
	foreach my $r (@rows) {
		next unless ref $r eq 'HASH';
		my $u = $r->{'updated_at'} // '';
		$u = '' if ref $u;
		$max = $u if $u gt $max;
	}
	return (scalar @rows, $max);
}

sub _jawncode_index_row_disabled {
	my ($row) = @_;
	return (ref $row eq 'HASH' && ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/) ? 1 : 0;
}

sub _jawncode_index_meta_row {
	my ($row) = @{ &_agent_tool_rows('jawncode_index_meta', {}) };
	return ref $row eq 'HASH' ? $row : undef;
}

sub _jawncode_index_db_rows {
	my ($params) = @_;
	return &_agent_tool_rows('jawncode_index', $params || {});
}

sub _jawncode_index_meta_put {
	my ($meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $row = &_jawncode_index_meta_row();
	if ($row) {
		&subs::db_update('jawncode_index_meta',
			{ %{$meta}, server_time => &subs::rightNow() },
			{ uuid => $row->{'uuid'} });
		return 1;
	}
	&subs::db_insert('jawncode_index_meta', {
		uuid => 'jawncode-index-meta',
		%{$meta},
	});
	return 1;
}

# The optional FTS5 mirror of the compact index. It is machine-local, like
# jawncode_index itself, and both the table and its shadow tables are named in
# $gb::forbidden. The mirror is contentful (fts5 stores its own copy), so an
# explicit delete by name is exact and no triggers are needed: every index write
# calls the helpers below. When the table is absent, or the engine has no FTS5,
# availability is false and search keeps the in-memory term map. Test hook: a
# defined $JAWNCODE_INDEX_FTS forces the path (0 off, 1 on) so the parity and
# fallback tests can exercise both.
our $JAWNCODE_INDEX_FTS;

# One sqlite_master probe per process is enough. The schema can only change when
# SQLite's schema cookie moves, so the cached answer is keyed by the database
# path and PRAGMA schema_version; a dropped mirror is therefore re-probed, which
# is what the t/765 fallback test depends on. The $JAWNCODE_INDEX_FTS hook
# bypasses the cache entirely.
my %jawncode_fts_available_cache;

sub jawncode_index_fts_available {
	return $JAWNCODE_INDEX_FTS ? 1 : 0 if defined $JAWNCODE_INDEX_FTS;
	my $schema;
	{
		my $q = eval { &subs::db_query('pragma schema_version') };
		my $h = $q ? eval { $q->hash } : undef;
		$schema = (ref $h eq 'HASH' && defined $h->{'schema_version'} && !ref $h->{'schema_version'})
			? $h->{'schema_version'} + 0 : undef;
	}
	my $database = (ref $gb::database_holder eq 'HASH') ? ($gb::database_holder->{'database'} // '') : '';
	my $key = defined $schema ? join("\0", $database, $schema) : undef;
	return $jawncode_fts_available_cache{$key}
		if defined $key && exists $jawncode_fts_available_cache{$key};
	my $ok = eval {
		my $q = &subs::db_query(
			"select 1 from sqlite_master where type = 'table' and name = 'jawncode_index_fts'");
		my $row = $q ? eval { $q->hash } : undef;
		ref $row eq 'HASH' ? 1 : 0;
	};
	$ok = $ok ? 1 : 0;
	$jawncode_fts_available_cache{$key} = $ok if defined $key;
	return $ok;
}

# A mirror write that fails is counted and reported once per process; a read
# then heals the drift (jawncode_index_snapshot). This keeps the failure from
# vanishing without ever dying on the write path.
my $jawncode_fts_write_failures = 0;
my $jawncode_fts_write_logged = 0;
my %jawncode_fts_heal_failed;   # source watermark => 1 after a failed heal

my $jawncode_fts_note_failure = sub {
	my ($op, $err) = @_;
	$jawncode_fts_write_failures++;
	return 1 if $jawncode_fts_write_logged;
	$jawncode_fts_write_logged = 1;
	my $line = 'jawncode_index_fts ' . (defined $op && length $op ? $op : 'write')
		. ' failed: ' . (defined $err && length $err ? $err : 'unknown error');
	$line =~ s/\s+/ /g;
	eval { &subs::log_writer($line); 1 };
	return 1;
};

# How many rows the mirror disagrees with the index about, or undef when the
# check itself cannot run. A full rebuild is in sync only at zero: every index
# row has an identical mirror row and the mirror holds no extra name.
my $jawncode_fts_drift = sub {
	my $sql = 'select '
		. '(select count(*) from jawncode_index i '
		. 'left join jawncode_index_fts f on f.name = i.name '
		. 'where f.name is null or f.words is not i.words or f."desc" is not i."desc" '
		. 'or f.app is not i.app or f.grp is not i.grp or f.surfaces is not i.surfaces) '
		. '+ (select count(*) from jawncode_index_fts f '
		. 'left join jawncode_index i on i.name = f.name where i.name is null) as n';
	my $q = eval { &subs::db_query($sql) };
	my $h = $q ? eval { $q->hash } : undef;
	return undef unless ref $h eq 'HASH' && defined $h->{'n'} && !ref $h->{'n'};
	return $h->{'n'} + 0;
};

# Copy one compact row into the mirror from jawncode_index, so the two cannot
# disagree about a column. Delete first: an fts5 row has no unique key, and a
# name is unique in the index. A missing or broken mirror is a no-op, never an
# error on the write path.
sub _jawncode_index_fts_put {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name && length $name;
	return 0 unless &jawncode_index_fts_available();
	my $err;
	my $ok = eval {
		&subs::db_query('delete from jawncode_index_fts where name = ?', $name);
		&subs::db_query(
			'insert into jawncode_index_fts(rowid, name, words, "desc", app, grp, surfaces) '
			. 'select rowid, name, words, "desc", app, grp, surfaces from jawncode_index where name = ?',
			$name);
		1;
	} || do { $err = $@; 0 };
	$jawncode_fts_note_failure->('put', $err) unless $ok;
	return $ok ? 1 : 0;
}

sub _jawncode_index_fts_delete {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name && length $name;
	return 0 unless &jawncode_index_fts_available();
	my $err;
	my $ok = eval { &subs::db_query('delete from jawncode_index_fts where name = ?', $name); 1 }
		|| do { $err = $@; 0 };
	$jawncode_fts_note_failure->('delete', $err) unless $ok;
	return $ok ? 1 : 0;
}

sub _jawncode_index_fts_clear {
	return 0 unless &jawncode_index_fts_available();
	my $err;
	my $ok = eval { &subs::db_query('delete from jawncode_index_fts'); 1 }
		|| do { $err = $@; 0 };
	$jawncode_fts_note_failure->('clear', $err) unless $ok;
	return $ok ? 1 : 0;
}

# The names the mirror matches for these terms, or undef when there is no usable
# mirror (absent, broken, or no term). Each term is quoted, so a person's words
# are search terms and never fts5 syntax. bm25 orders the matches best first, so
# a term matching more rows than the cap keeps the best ones. An empty array
# means the mirror answered with nothing; the caller then still takes the term
# map, because the two candidate sets are unioned.
sub _jawncode_index_fts_candidates {
	my ($terms) = @_;
	return undef unless ref $terms eq 'ARRAY' && @{$terms};
	return undef unless &jawncode_index_fts_available();
	my @quoted;
	foreach my $term (@{$terms}) {
		next unless defined $term && !ref $term && length $term;
		(my $q = $term) =~ s/"/""/g;
		push @quoted, '"' . $q . '"';
	}
	return undef unless @quoted;
	my $rows = eval {
		&subs::db_query(
			'select name from jawncode_index_fts where jawncode_index_fts match ? '
			. 'order by bm25(jawncode_index_fts) limit 500',
			join(' OR ', @quoted))->hashes;
	};
	return undef unless ref $rows;
	return [ grep { defined $_ && !ref $_ && length $_ } map { $_->{'name'} } @{$rows} ];
}

sub _jawncode_index_row_put {
	my ($row) = @_;
	return 0 unless ref $row eq 'HASH';
	my $name = $row->{'name'} // '';
	return 0 if ref $name || !length $name;
	my ($existing) = @{ &_agent_tool_rows('jawncode_index', { name => $name }) };
	if ($existing) {
		&subs::db_update('jawncode_index', $row, { name => $name });
	}
	else {
		&subs::db_insert('jawncode_index', $row);
	}
	&_jawncode_index_fts_put($name);
	return 1;
}

sub _jawncode_index_row_delete {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name && length $name;
	eval { &subs::db_delete('jawncode_index', { name => $name }); 1 };
	&_jawncode_index_fts_delete($name);
	return 1;
}

sub _jawncode_index_clear {
	&_jawncode_index_fts_clear();
	foreach my $row ( @{ &_jawncode_index_db_rows({}) } ) {
		my $name = $row->{'name'} // '';
		next if ref $name || !length $name;
		eval { &subs::db_delete('jawncode_index', { name => $name }); 1 };
	}
	return 1;
}

sub _jawncode_index_decode_json {
	my ($text, $want) = @_;
	return $want eq 'ARRAY' ? [] : {} unless defined $text && !ref $text && length $text;
	my $data = eval { decode_json($text) };
	return $data if ref $data eq $want;
	return $want eq 'ARRAY' ? [] : {};
}

# A compact snapshot row from its jawncode_index column row. The column is `grp`
# because `group` is reserved in SQL; callers keep the `group` key.
sub _jawncode_index_row_out {
	my ($row) = @_;
	return undef unless ref $row eq 'HASH';
	my $name = $row->{'name'} // '';
	return undef if ref $name || !length $name;
	my $kind = $row->{'kind'} // 'definition';
	$kind = 'definition' if ref $kind || !length $kind;
	my $grp = $row->{'grp'} // $row->{'group'} // '';
	$grp = '' if ref $grp;
	my $text = sub {
		my $v = $_[0];
		return (defined $v && !ref $v) ? "$v" : '';
	};
	return {
		name        => $name,
		uuid        => $text->($row->{'uuid'}),
		kind        => $kind,
		surfaces    => &_jawncode_index_decode_json($row->{'surfaces'}, 'ARRAY'),
		app         => $text->($row->{'app'}),
		group       => $grp,
		words       => $text->($row->{'words'}),
		desc        => $text->($row->{'desc'}),
		slots       => &_jawncode_index_decode_json($row->{'slots'}, 'HASH'),
		source_hash => $text->($row->{'source_hash'}),
		spec_hash   => $text->($row->{'spec_hash'}),
		updated     => $text->($row->{'updated'}),
	};
}

# The compact rows from the table alone, for the fallback path when the local
# index is unavailable. This decodes each merged spec, the old cost; the index
# exists so the normal path never does.
sub _jawncode_index_fallback_rows {
	my ($manifest) = @_;
	my (%seen, @rows);
	foreach my $row ( @{ &_agent_tool_rows('agent_tools', { kind => 'definition', status => 'merged' }) } ) {
		next unless ref $row eq 'HASH';
		next if &_jawncode_index_row_disabled($row);
		my $name = $row->{'name'} // '';
		next if ref $name || !length $name || $seen{$name};
		my $spec = $row->{'spec'};
		$spec = eval { decode_json($spec) } if defined $spec && !ref $spec && length $spec;
		next unless ref $spec eq 'HASH' && ref $spec->{'compiled'} eq 'HASH';
		my $compact = &_agent_tool_definition_compact_row($row, $spec, $row->{'spec_hash'} // '', $row->{'updated_at'});
		next unless length($compact->{'name'} // '');
		push @rows, $compact;
		$seen{$compact->{'name'}} = 1;
	}
	# A legacy setting row whose table row has not arrived still reads.
	foreach my $row ( @{ $manifest->{'rows'} || [] } ) {
		next unless ref $row eq 'HASH';
		my $name = $row->{'name'} // '';
		next if ref $name || !length $name || $seen{$name};
		push @rows, $row;
		$seen{$name} = 1;
	}
	return \@rows;
}

# Rebuild or extend the local index from the merged definition rows. A normal
# pass reads the rows once and decodes/upserts only those whose updated_at is
# newer than the recorded watermark; full => 1 clears and rebuilds (a first run
# or a schema change). Rows no longer active (a disabled note, a withdrawn row)
# are removed. The table is machine-local, so this is the reconcile step: a
# peer's row that arrived without the setting is picked up here.
sub jawncode_index_refresh {
	my (%opts) = @_;
	my $t0 = Time::HiRes::time();
	my $now = &subs::rightNow();
	my $meta = &_jawncode_index_meta_row();
	my $schema = $meta ? ($meta->{'schema_version'} // 0) : 0;
	my $full = ($opts{'full'} || !$meta || $schema != $JAWNCODE_INDEX_SCHEMA) ? 1 : 0;
	my $watermark = $full ? '' : ($meta->{'watermark'} // '');

	my $rows = &_agent_tool_rows('agent_tools', { kind => 'definition', status => 'merged' });
	my (%active, $max_updated);
	$max_updated = $watermark // '';
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $u = $row->{'updated_at'} // '';
		$u = '' if ref $u;
		$max_updated = $u if $u gt ($max_updated // '');
		my $name = $row->{'name'} // '';
		next if ref $name || !length $name;
		next if &_jawncode_index_row_disabled($row);
		$active{$name} = 1;
	}

	&_jawncode_index_clear() if $full;

	my $changed = 0;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $name = $row->{'name'} // '';
		next if ref $name || !length $name;
		next if &_jawncode_index_row_disabled($row);
		my $u = $row->{'updated_at'} // '';
		$u = '' if ref $u;
		next if !$full && length($watermark // '') && $u le $watermark;
		my $spec = $row->{'spec'};
		$spec = eval { decode_json($spec) } if defined $spec && !ref $spec && length $spec;
		next unless ref $spec eq 'HASH' && ref $spec->{'compiled'} eq 'HASH';
		my $compact = &_agent_tool_definition_compact_row($row, $spec, $row->{'spec_hash'} // '', $row->{'updated_at'});
		next unless length($compact->{'name'} // '');
		&_jawncode_index_row_put({
			name        => $compact->{'name'},
			uuid        => $compact->{'uuid'} // '',
			kind        => 'definition',
			surfaces    => JSON::PP->new->canonical->encode($compact->{'surfaces'} || []),
			app         => $compact->{'app'} // '',
			grp         => $compact->{'group'} // '',
			words       => $compact->{'words'} // '',
			desc        => $compact->{'desc'} // '',
			slots       => JSON::PP->new->canonical->encode($compact->{'slots'} || {}),
			source_hash => $compact->{'source_hash'} // '',
			spec_hash   => $compact->{'spec_hash'} // '',
			updated     => $compact->{'updated'} // '',
			indexed_at  => $now,
		});
		$changed++;
	}

	my $removed = 0;
	foreach my $idx ( @{ &_jawncode_index_db_rows({}) } ) {
		my $name = $idx->{'name'} // '';
		next if ref $name || !length $name;
		next if $active{$name};
		&_jawncode_index_row_delete($name);
		$removed++;
	}

	# Merge the mirror's segments after a full rebuild so the next MATCH reads
	# them in one pass. Best effort: a broken mirror or an engine without the
	# optimize command is not an error here.
	if ($full && &jawncode_index_fts_available()) {
		eval {
			&subs::db_query(
				"insert into jawncode_index_fts(jawncode_index_fts) values('optimize')");
			1;
		};
	}

	my $count = scalar @{ &_jawncode_index_db_rows({}) };
	my $ms = int((Time::HiRes::time() - $t0) * 1000 + 0.5);
	&_jawncode_index_meta_put({
		schema_version => $JAWNCODE_INDEX_SCHEMA,
		watermark      => ($max_updated // ''),
		built_at       => $now,
		count          => $count,
		build_ms       => $ms,
	});
	# An explicit full rebuild is a fresh start: allow a later read to heal drift
	# at this watermark again.
	%jawncode_fts_heal_failed = () if $full;
	return {
		ok             => 1,
		schema_version => $JAWNCODE_INDEX_SCHEMA,
		scanned        => scalar @{$rows},
		changed        => $changed,
		removed        => $removed,
		count          => $count,
		watermark      => ($max_updated // ''),
		ms             => $ms,
	};
}

# What the panel and the CLI report: the index's schema, the manifest's row
# count (a marker has none), the table's active-definition count, how many
# compact rows the local index holds, whether the index is behind the table, and
# whether the optional FTS mirror is present and matches the index.
sub jawncode_index_status {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	&jawncode_index_refresh() if $opts->{'refresh'};

	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_definitions', device => 'all' }) };
	my $manifest = &_agent_tool_manifest_doc($raw);
	my $manifest_rows = scalar @{ $manifest->{'rows'} || [] };

	my ($table_rows, $table_max) = (0, '');
	foreach my $row ( @{ &_agent_tool_rows('agent_tools', { kind => 'definition', status => 'merged' }) } ) {
		next unless ref $row eq 'HASH';
		my $u = $row->{'updated_at'} // '';
		$u = '' if ref $u;
		$table_max = $u if $u gt $table_max;
		next if &_jawncode_index_row_disabled($row);
		$table_rows++;
	}

	my $meta = &_jawncode_index_meta_row();
	my $indexed = scalar @{ &_jawncode_index_db_rows({}) };
	my $fts_present = &jawncode_index_fts_available() ? 1 : 0;
	my $fts_rows = 0;
	my $fts_in_sync = 0;
	if ($fts_present) {
		my $q = eval { &subs::db_query('select count(*) as n from jawncode_index_fts') };
		my $h = $q ? eval { $q->hash } : undef;
		$fts_rows = (ref $h eq 'HASH' && defined $h->{'n'} && !ref $h->{'n'}) ? $h->{'n'} + 0 : 0;
		# Row count alone misses a same-count content drift, so compare every
		# mirrored column and reject an extra mirror name. A check that cannot
		# run falls back to the count comparison.
		my $drift = $jawncode_fts_drift->();
		$fts_in_sync = defined $drift
			? ($drift == 0 ? 1 : 0)
			: ($fts_rows == $indexed ? 1 : 0);
	}
	my $schema = $meta ? ($meta->{'schema_version'} // 0) : 0;
	my $watermark = $meta ? ($meta->{'watermark'} // '') : '';
	my $stale = (!$meta
		|| $schema != $JAWNCODE_INDEX_SCHEMA
		|| $watermark lt $table_max
		|| $indexed != $table_rows) ? 1 : 0;

	return {
		ok              => 1,
		schema_version  => $JAWNCODE_INDEX_SCHEMA,
		manifest_rows   => $manifest_rows,
		table_rows      => $table_rows,
		indexed_rows    => $indexed,
		fts_present     => $fts_present,
		fts_rows        => $fts_rows,
		fts_in_sync     => $fts_in_sync,
		stale           => $stale,
		watermark       => $watermark,
		table_watermark => $table_max,
		built_at        => $meta ? ($meta->{'built_at'} // '') : '',
		build_ms        => $meta ? ($meta->{'build_ms'} // 0) : 0,
	};
}

# The derived jawncode index: one compact snapshot of the active definitions.
# The merged agent_tools rows are the source of truth and the local jawncode_index
# table is their compact copy; the synced setting is only a version marker (or a
# legacy bundle list). A peer's row reaches the table and is indexed on the next
# read even when the setting has not moved, so the snapshot reconciles from the
# index/table rather than from the setting. Source and compiled live in the table
# and are fetched by name on the cold execution path. Callers treat the returned
# hash as read-only.
sub jawncode_index_snapshot {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'agent_definitions', device => 'all' }) };
	my $manifest = &_agent_tool_manifest_doc($raw);
	my $manifest_version = $manifest->{'version'} // '';

	my $table_max = &_jawncode_index_table_watermark();
	my $meta = &_jawncode_index_meta_row();
	my $ready = $meta && (($meta->{'schema_version'} // 0) == $JAWNCODE_INDEX_SCHEMA) ? 1 : 0;
	my $stale = !$ready
		|| (($meta->{'watermark'} // '') lt ($table_max // ''))
		# An emptied table cannot move the watermark forward, so a non-empty
		# index over an empty table is stale too.
		|| (($table_max // '') eq '' && ($meta->{'count'} // 0) > 0) ? 1 : 0;
	if ($stale) {
		eval { &jawncode_index_refresh(full => $ready ? 0 : 1) };
		$meta = &_jawncode_index_meta_row();
		$ready = $meta && (($meta->{'schema_version'} // 0) == $JAWNCODE_INDEX_SCHEMA) ? 1 : 0;
	}

	my $cache_key = join(':', 'idx', $manifest_version,
		$meta ? ($meta->{'schema_version'} // '') : '-',
		$meta ? ($meta->{'watermark'} // '') : '-',
		$meta ? ($meta->{'built_at'} // '') : '-',
		$meta ? ($meta->{'count'} // '') : '-');
	if (exists $jawncode_index_cache{$cache_key}) {
		return $jawncode_index_cache{$cache_key}{'snapshot'};
	}

	# A cold read heals the mirror. An incremental refresh skips an unchanged
	# index row, so a missing or tampered mirror row would otherwise persist; one
	# full rebuild restores it. A rebuild that still leaves drift at the same
	# source watermark is not retried, so a permanently broken mirror cannot make
	# every read rebuild.
	if ($ready && &jawncode_index_fts_available()) {
		my $drift = $jawncode_fts_drift->();
		if (defined $drift && $drift > 0) {
			my $heal_sig = $table_max // '';
			unless ($jawncode_fts_heal_failed{$heal_sig}) {
				eval { &jawncode_index_refresh(full => 1) };
				$meta = &_jawncode_index_meta_row();
				$ready = $meta && (($meta->{'schema_version'} // 0) == $JAWNCODE_INDEX_SCHEMA) ? 1 : 0;
				my $after = $ready ? $jawncode_fts_drift->() : undef;
				$jawncode_fts_heal_failed{$heal_sig} = 1 if !defined $after || $after > 0;
				$cache_key = join(':', 'idx', $manifest_version,
					$meta ? ($meta->{'schema_version'} // '') : '-',
					$meta ? ($meta->{'watermark'} // '') : '-',
					$meta ? ($meta->{'built_at'} // '') : '-',
					$meta ? ($meta->{'count'} // '') : '-');
				return $jawncode_index_cache{$cache_key}{'snapshot'}
					if exists $jawncode_index_cache{$cache_key};
			}
		}
	}

	my (@rows, %seen);
	if ($ready) {
		foreach my $dbr ( @{ &_jawncode_index_db_rows({}) } ) {
			my $row = &_jawncode_index_row_out($dbr);
			next unless $row;
			push @rows, $row;
			$seen{$row->{'name'}} = 1;
		}
		# A legacy setting row the table does not have still reads.
		foreach my $row ( @{ $manifest->{'rows'} || [] } ) {
			next unless ref $row eq 'HASH';
			my $name = $row->{'name'} // '';
			next if ref $name || !length $name || $seen{$name};
			push @rows, $row;
			$seen{$name} = 1;
		}
	}
	else {
		@rows = @{ &_jawncode_index_fallback_rows($manifest) };
	}

	my (%by_name, %by_term);
	for my $i (0 .. $#rows) {
		my $row = $rows[$i];
		next unless ref $row eq 'HASH';
		my $name = $row->{'name'} // '';
		$by_name{$name} = $row if !ref $name && length $name;
		foreach my $term (&_jawncode_row_terms($row)) {
			push @{ $by_term{$term} }, $i;
		}
	}
	my $version = $ready ? 'index:' . ($meta->{'watermark'} // '') . ':' . ($meta->{'built_at'} // '')
		: $manifest_version;
	# An old array-of-bundles setting keeps its derived legacy version even when
	# the index is ready: callers use that prefix to tell an unupgraded setting.
	$version = $manifest_version if $manifest_version =~ /^legacy:/;
	my $snapshot = {
		version => "$version",
		rows    => \@rows,
		by_name => \%by_name,
		by_term => \%by_term,
	};
	if (!exists $jawncode_index_cache{$cache_key}
		&& scalar(keys %jawncode_index_cache) >= $JAWNCODE_INDEX_CACHE_MAX) {
		my ($oldest) = sort {
			$jawncode_index_cache{$a}{'age'} <=> $jawncode_index_cache{$b}{'age'}
		} keys %jawncode_index_cache;
		delete $jawncode_index_cache{$oldest} if defined $oldest;
	}
	$jawncode_index_cache{$cache_key} = { snapshot => $snapshot, age => ++$jawncode_index_cache_age };
	return $snapshot;
}

# Slice 13 service boundary: the landed jawnql-service JawncodeIndex
# (lookup_best/search + documents/FTS rows) is bridged in by a code ref
# installed with jawncode_service_lookup_set. The Guide/voice call sites
# (jawncode_index_search here and the one-call lookup_best below) prefer
# that bridge and fall back to the local snapshot when it is absent, raises
# or declines (returns undef). The callback receives
# ($method, $query, $surface, $app, $limit) for 'search' and
# ($method, $query, $surface, $app) for 'lookup_best', and returns a list
# of hit hashes ({ row => {...}, plan => ... } or a bare row) or a single
# hit hash, or undef to fall back.
our $JAWNCODE_SERVICE_LOOKUP;
our $JAWNCODE_SERVICE_SOCKET;
our $JAWNCODE_SERVICE_CONN;

sub jawncode_service_lookup_set {
	my ($code) = @_;
	$JAWNCODE_SERVICE_LOOKUP = ref $code eq 'CODE' ? $code : undef;
	$JAWNCODE_SERVICE_SOCKET = undef
		unless ref $JAWNCODE_SERVICE_LOOKUP eq 'CODE'
			&& $JAWNCODE_SERVICE_LOOKUP == \&jawncode_service_socket_lookup;
	return ref $JAWNCODE_SERVICE_LOOKUP eq 'CODE' ? 1 : 0;
}

# The local jawnqld socket the bridge speaks on: misc/minion_jawnql_socket,
# else JAWNQL_SOCKET (the same resolution Minion/Archive.pm use).
sub jawncode_service_socket_path {
	my ($socket) = @_;
	if (!defined $socket || ref $socket || !length "$socket") {
		$socket = eval { &subs::setting_grabber({ app => 'misc', setting => 'minion_jawnql_socket' }) };
	}
	$socket = $ENV{'JAWNQL_SOCKET'}
		if (!defined $socket || ref $socket || !length "$socket")
			&& defined $ENV{'JAWNQL_SOCKET'};
	$socket = '' unless defined $socket && !ref $socket;
	$socket =~ s/^\s+|\s+$//g;
	return $socket;
}

# Install the Opcode::Jawncode socket bridge (slice 13) when a socket is
# configured; with no socket the local snapshot stays the only path.
sub jawncode_service_socket_install {
	my (%opt) = @_;
	my $socket = defined $opt{'socket'} ? $opt{'socket'} : &jawncode_service_socket_path();
	$socket = '' unless defined $socket && !ref $socket;
	$socket =~ s/^\s+|\s+$//g;
	return 0 unless length $socket;
	$JAWNCODE_SERVICE_SOCKET = $socket;
	$JAWNCODE_SERVICE_LOOKUP = \&jawncode_service_socket_lookup;
	return 1;
}

sub jawncode_service_socket_installed {
	return (ref $JAWNCODE_SERVICE_LOOKUP eq 'CODE'
		&& $JAWNCODE_SERVICE_LOOKUP == \&jawncode_service_socket_lookup)
		? ($JAWNCODE_SERVICE_SOCKET // '') : '';
}

# One kept connection per process/socket; a transport error drops it so the
# next call reconnects (or keeps falling back while the daemon is absent).
sub _jawncode_service_conn {
	my ($socket) = @_;
	my $conn = $JAWNCODE_SERVICE_CONN;
	if (ref $conn eq 'HASH' && ($conn->{'pid'} // 0) == $$ && ($conn->{'socket'} // '') eq $socket) {
		return $conn->{'dbh'};
	}
	&_jawncode_service_conn_drop();
	require DBI;
	require DBD::JawnQL;
	my $dbh = DBI->connect("dbi:JawnQL:socket=$socket;name=jawncode-bridge", '', '',
		{ RaiseError => 1, PrintError => 0 });
	die "cannot connect to jawnqld\n" unless $dbh;
	$JAWNCODE_SERVICE_CONN = { pid => $$, socket => $socket, dbh => $dbh };
	return $dbh;
}

sub _jawncode_service_conn_drop {
	my $conn = $JAWNCODE_SERVICE_CONN;
	$JAWNCODE_SERVICE_CONN = undef;
	eval { $conn->{'dbh'}->disconnect } if ref $conn eq 'HASH' && $conn->{'dbh'};
	return;
}

# The bridge callback jawncode_service_lookup_set receives: the one-call
# lookup_best crosses Opcode::Jawncode and returns the winning capability with
# its compiled plan; a missing socket, transport error, service refusal or
# no-hit reply returns undef so the caller falls back to the local snapshot.
# The wire reply carries one hit, so `search` also declines and falls back.
sub jawncode_service_socket_lookup {
	my ($method, $query, $surface, $app, $limit) = @_;
	$method = defined $method && !ref $method ? "$method" : '';
	return undef unless $method eq 'lookup_best';
	my $socket = defined $JAWNCODE_SERVICE_SOCKET
		? "$JAWNCODE_SERVICE_SOCKET" : &jawncode_service_socket_path();
	return undef unless defined $socket && length $socket;
	my $request = {
		query   => defined $query && !ref $query ? "$query" : '',
		surface => defined $surface && !ref $surface ? "$surface" : '',
		app     => defined $app && !ref $app ? "$app" : '',
		limit   => 1,
	};
	my $reply = eval {
		my $dbh = &_jawncode_service_conn($socket);
		$dbh->func($request, 'jawnql_jawncode_lookup');
	};
	if ($@) {
		&_jawncode_service_conn_drop();
		return undef;
	}
	return undef unless ref $reply eq 'HASH';
	my $name = $reply->{'name'} // '';
	return undef if ref $name || !length $name;
	my $score = $reply->{'score'};
	$score = 0 if !defined $score || ref $score;
	my $canonical = $reply->{'canonical'} // '';
	my $ir = $reply->{'ir'} // '';
	return {
		row    => { name => $name, score => $score, ir => $ir },
		plan   => { canonical => $canonical, ir => $ir },
		source => $ir,
		score  => $score,
	};
}

# Opcode::Jawncode read plan (op 2) over the local socket; undef when no
# socket is configured or the service declines/errors so the local snapshot
# can answer.
sub jawncode_service_read {
	my ($query, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $socket = defined $JAWNCODE_SERVICE_SOCKET
		? "$JAWNCODE_SERVICE_SOCKET" : &jawncode_service_socket_path();
	return undef unless defined $socket && length $socket;
	my $limit = $opts->{'limit'};
	$limit = 5 unless defined $limit && !ref $limit && $limit =~ /^\d+$/ && $limit >= 1;
	my $request = {
		query   => defined $query && !ref $query ? "$query" : '',
		surface => defined $opts->{'surface'} && !ref $opts->{'surface'} ? "$opts->{'surface'}" : '',
		app     => defined $opts->{'app'} && !ref $opts->{'app'} ? "$opts->{'app'}" : '',
		limit   => $limit,
	};
	my $rows = eval {
		my $dbh = &_jawncode_service_conn($socket);
		$dbh->func($request, 'jawnql_jawncode_read');
	};
	if ($@) {
		&_jawncode_service_conn_drop();
		return undef;
	}
	return undef unless ref $rows eq 'ARRAY';
	return { ok => 1, rows => $rows, service => 1 };
}

# ---- jawnql slice 13: Perl policy/confirm lists for compiled programs ----

# A capability name in the emitted registry spelling (matching
# CapabilityLang.pm _cap_lang_sym and scripts/jawncode_emit_registry.pl).
sub _jawncode_cap_sym {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s = lc $s;
	$s =~ s/[^a-z0-9_]+/_/g;
	$s =~ s/^_+|_+$//g;
	$s = 'p_' . $s if $s =~ /^[0-9]/;
	$s = 'p' if $s eq '';
	return $s;
}

# The Perl policy rows for capability names: the hand-written %CAPABILITY_POLICY
# (help::capability_policy), the app actions (help::APP_ACTION_INDEX) and the
# guide tools (conservative write default). Each row carries kind/confirm and
# the app/do or route/function a confirmed write needs.
sub jawncode_policy_index {
	my %by;
	my @policy = eval { defined &help::capability_policy ? &help::capability_policy() : () };
	foreach my $r (@policy) {
		next unless ref $r eq 'HASH';
		my $name = &_jawncode_cap_sym($r->{'name'} // $r->{'function'} // '');
		next unless length $name;
		$by{$name} = {
			name     => $name,
			kind     => (($r->{'kind'} // 'read') eq 'write') ? 'write' : 'read',
			confirm  => $r->{'confirm'} ? 1 : 0,
			route    => $r->{'route'},
			method   => $r->{'method'},
			function => $r->{'function'},
			surfaces => [qw(guide associate script)],
			source   => $r->{'source'} // 'policy',
		};
	}
	if (defined &help::_app_action_index && eval { &help::_app_action_index(); 1 }) {
		foreach my $key (keys %help::APP_ACTION_INDEX) {
			my $a = $help::APP_ACTION_INDEX{$key};
			next unless ref $a eq 'HASH';
			my $app = $a->{'app'} // '';
			my $do = $a->{'do'} // '';
			my $name = &_jawncode_cap_sym($app . '_' . $do);
			next unless length $name;
			$by{$name} = {
				name     => $name,
				kind     => (($a->{'kind'} // 'read') eq 'write') ? 'write' : 'read',
				confirm  => $a->{'confirm'} ? 1 : 0,
				app      => $app,
				do       => $do,
				route    => $a->{'route'},
				method   => $a->{'method'},
				surfaces => [qw(voice guide associate script)],
				source   => 'app',
			};
		}
	}
	foreach my $t (@gb::guide_tools) {
		next unless ref $t eq 'HASH';
		my $name = &_jawncode_cap_sym($t->{'name'} // '');
		next unless length $name;
		next if $by{$name};
		$by{$name} = {
			name     => $name,
			kind     => 'write',
			confirm  => 1,
			tool     => $name,
			surfaces => [qw(voice guide associate script)],
			source   => 'tool',
		};
	}
	return \%by;
}

# A capability-name list option: arrayref/hashref of names, a single name, or
# 1/all/* meaning every capability.
sub _jawncode_name_list {
	my ($v) = @_;
	my (%set, $all);
	if (ref $v eq 'ARRAY') {
		foreach my $name (@$v) {
			next if ref $name || !defined $name || !length "$name";
			$set{ &_jawncode_cap_sym("$name") } = 1;
		}
	}
	elsif (ref $v eq 'HASH') {
		foreach my $name (keys %$v) {
			next if !$v->{$name} || ref $name || !length "$name";
			$set{ &_jawncode_cap_sym("$name") } = 1;
		}
	}
	elsif (defined $v && !ref $v && length "$v") {
		if ("$v" =~ /^(?:1|all|\*)$/i) { $all = 1; }
		else { $set{ &_jawncode_cap_sym("$v") } = 1; }
	}
	return (\%set, $all ? 1 : 0);
}

# Walk the (call ...) steps of a compiled program through its wrappers.
sub _jawncode_walk_clause_caps {
	my ($steps, $cb) = @_;
	foreach my $step (@{ ref $steps eq 'ARRAY' ? $steps : [] }) {
		&_jawncode_walk_clause_step($step, $cb);
	}
	return;
}

sub _jawncode_walk_clause_step {
	my ($step, $cb) = @_;
	if (ref $step eq 'ARRAY') { &_jawncode_walk_clause_caps($step, $cb); return; }
	return unless ref $step eq 'HASH';
	my $kind = $step->{'kind'} // '';
	if ($kind eq 'fallback') { &_jawncode_walk_clause_caps($step->{'steps'}, $cb); return; }
	if ($kind eq 'optional' || $kind eq 'retry') {
		&_jawncode_walk_clause_step($step->{'step'}, $cb);
		return;
	}
	my $cap = $step->{'capability'} // '';
	return if ref $cap || !length $cap;
	$cb->($cap, $step);
	return;
}

# The allow/confirm capability-name lists a compiled program needs, decided in
# Perl from the existing policy and confirmation sources: the capability's own
# declared effect/confirm/surfaces, %CAPABILITY_POLICY and the app/guide
# registry rows, plus the caller's confirmation decision ($opts->{confirmed}|
# {resume}|{auto_confirm}, the __president guide_confirm setting off, or a
# waived per-app rule). Reads always run; a write is listed in allowed only when
# a confirmation decision covers it, and in confirmed only when confirmed.
# Surface policy keeps a capability off a surface it does not declare.
sub jawncode_policy_lists {
	my ($source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $index = &jawncode_policy_index();
	my %meta;
	my %called;
	my $text = defined $source && !ref $source ? "$source" : '';
	my $compiled = eval {
		$_subs_provides->('capability_lang_compile') ? &subs::capability_lang_compile($text) : undef;
	};
	if (ref $compiled eq 'HASH') {
		foreach my $cap (@{ ref $compiled->{'capabilities'} eq 'ARRAY' ? $compiled->{'capabilities'} : [] }) {
			next unless ref $cap eq 'HASH';
			my $name = $cap->{'name'} // '';
			next if ref $name || !length $name;
			my $body0 = ref $cap->{'body'} eq 'ARRAY' && ref $cap->{'body'}[0] eq 'HASH'
				? $cap->{'body'}[0] : {};
			$meta{$name} = {
				kind     => (($cap->{'effect'} // 'read') eq 'read') ? 'read' : 'write',
				confirm  => length($cap->{'confirm'} // '') ? 1 : 0,
				surfaces => ref $cap->{'surfaces'} eq 'ARRAY' ? $cap->{'surfaces'} : [],
				app      => (($body0->{'prim'} // '') eq 'app') ? $body0->{'app'} : undef,
				do       => (($body0->{'prim'} // '') eq 'app') ? $body0->{'do'} : undef,
				route    => $cap->{'route'},
				function => $cap->{'function'},
			};
		}
		foreach my $prog (@{ ref $compiled->{'programs'} eq 'ARRAY' ? $compiled->{'programs'} : [] }) {
			next unless ref $prog eq 'HASH';
			&_jawncode_walk_clause_caps($prog->{'steps'}, sub {
				my ($name, $step) = @_;
				$called{$name} = 1;
				$meta{$name} ||= {
					kind    => (($step->{'effect'} // 'read') eq 'read') ? 'read' : 'write',
					confirm => (($step->{'effect'} // 'read') eq 'read') ? 0 : 1,
				};
			});
		}
	}
	if (!%called && length $text) {
		while ($text =~ /\(call\s+"([a-z][a-z0-9_-]*)"/g) {
			$called{ &_jawncode_cap_sym($1) } = 1;
		}
	}
	my $surface = (defined $opts->{'surface'} && !ref $opts->{'surface'} && length "$opts->{'surface'}")
		? "$opts->{'surface'}" : '';
	my ($allowed_explicit, $allowed_all) = &_jawncode_name_list(
		exists $opts->{'allowed'} ? $opts->{'allowed'} : $opts->{'allow'});
	my ($confirmed_explicit, $confirmed_all) = &_jawncode_name_list(
		exists $opts->{'confirmed'} ? $opts->{'confirmed'} : $opts->{'confirm'});
	my $site_auto = 0;
	$site_auto = 1 if $opts->{'auto_confirm'} || $opts->{'confirmed_all'} || $opts->{'resume'};
	$site_auto = 1 if $confirmed_all;
	if (!$site_auto && $_subs_provides->('setting_grabber')) {
		my $setting = eval {
			&subs::setting_grabber({ app => '__president', setting => 'guide_confirm', device => 'all' });
		};
		$site_auto = 1 if defined $setting && $setting eq 'off';
	}
	my (@allowed, @confirmed);
	my %seen;
	foreach my $name (sort keys %called) {
		my $info = $meta{$name} || {};
		my $pol = $index->{$name} || {};
		my $kind = $info->{'kind'} // $pol->{'kind'} // 'write';
		next if $kind eq 'read';
		my $surfaces = ref $info->{'surfaces'} eq 'ARRAY' && @{ $info->{'surfaces'} }
			? $info->{'surfaces'}
			: (ref $pol->{'surfaces'} eq 'ARRAY' ? $pol->{'surfaces'} : []);
		if (length $surface && @$surfaces && !grep { $_ eq $surface } @$surfaces) {
			next;
		}
		my $app = $info->{'app'} // $pol->{'app'};
		my $auto = $site_auto ? 1 : 0;
		if (!$auto && defined $app && length $app) {
			$auto = 1 if eval {
				$_subs_provides->('guide_rule_confirmation_waived')
					? &subs::guide_rule_confirmation_waived($app) : 0;
			};
		}
		my $is_confirmed = ($auto || $confirmed_all || $confirmed_explicit->{$name}) ? 1 : 0;
		my $is_allowed = ($is_confirmed || $allowed_all || $allowed_explicit->{$name}) ? 1 : 0;
		next unless $is_allowed;
		push @allowed, $name unless $seen{$name}++;
		push @confirmed, $name if $is_confirmed;
	}
	return { allowed => \@allowed, confirmed => \@confirmed };
}

# Dispatch one confirmed write capability through the existing Perl app-route
# layer. A caller-supplied $opts->{dispatch} coderef wins (Guide/Coding tests
# and custom hosts); otherwise the capability's declared app action runs through
# Manager::app_action_execute with the confirmation already given.
sub jawncode_dispatch_write {
	my ($name, $params, $opts, $cap) = @_;
	$params = {} unless ref $params eq 'HASH';
	$opts = {} unless ref $opts eq 'HASH';
	if (ref $opts->{'dispatch'} eq 'CODE') {
		my $r = eval { $opts->{'dispatch'}->($name, $params, $opts, $cap) };
		my $died = $@;
		return { ok => 0, error => "$died" } if $died;
		if (ref $r eq 'HASH') {
			return { ok => 0, error => ($r->{'error'} // 'that write did not run') }
				unless $r->{'ok'};
			my $value = defined $r->{'value'} && !ref $r->{'value'} ? "$r->{'value'}"
				: (defined $r->{'speech'} && !ref $r->{'speech'} ? "$r->{'speech'}" : undef);
			return { ok => 1, value => $value };
		}
		return { ok => 1, value => (defined $r && !ref $r ? "$r" : undef) };
	}
	my $app = ref $cap eq 'HASH' ? $cap->{'app'} : undef;
	my $do = ref $cap eq 'HASH' ? $cap->{'do'} : undef;
	if ((!defined $app || !length "$app") || (!defined $do || !length "$do")) {
		my $pol = &jawncode_policy_index()->{$name} || {};
		$app = $pol->{'app'} // $app;
		$do = $pol->{'do'} // $do;
	}
	return { ok => 0, error => "write_dispatch_unavailable:$name" }
		unless defined $app && length "$app" && defined $do && length "$do"
			&& defined &Manager::app_action_execute;
	my $controller = ref $opts->{'controller'} ? $opts->{'controller'} : undef;
	if (!$controller && $_subs_provides->('controller_builder')) {
		$controller = eval { &subs::controller_builder() };
	}
	my $r = eval {
		&Manager::app_action_execute($controller, {
			action => 'app', app => "$app", do => "$do",
			params => { %$params }, confirmed => 1,
		}, { %$opts, resume => 1, definition => 1 });
	};
	my $died = $@;
	return { ok => 0, error => "$died" } if $died;
	return { ok => 0, error => (ref $r eq 'HASH' ? ($r->{'error'} // 'that write did not run') : 'that write did not run') }
		unless ref $r eq 'HASH' && $r->{'ok'};
	my $value = defined $r->{'speech'} && !ref $r->{'speech'} ? "$r->{'speech'}" : undef;
	return { ok => 1, value => $value };
}

# Opcode::Jawncode program run (op 3) over the local socket; undef when no
# socket is configured or the service declines/errors so the local VM
# fallback can answer.
sub jawncode_service_program {
	my ($source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $socket = defined $JAWNCODE_SERVICE_SOCKET
		? "$JAWNCODE_SERVICE_SOCKET" : &jawncode_service_socket_path();
	return undef unless defined $socket && length $socket;
	my $request = {
		source => defined $source && !ref $source ? "$source" : '',
	};
	$request->{'now_ms'} = int($opts->{'now_ms'})
		if defined $opts->{'now_ms'} && !ref $opts->{'now_ms'} && $opts->{'now_ms'} =~ /^-?\d+$/;
	$request->{'place'} = "$opts->{'place'}"
		if defined $opts->{'place'} && !ref $opts->{'place'} && length "$opts->{'place'}";
	my $policy = &jawncode_policy_lists($source, $opts);
	$request->{'allowed'} = $policy->{'allowed'} if @{ $policy->{'allowed'} };
	$request->{'confirmed'} = $policy->{'confirmed'} if @{ $policy->{'confirmed'} };
	my $results = eval {
		my $dbh = &_jawncode_service_conn($socket);
		$dbh->func($request, 'jawnql_jawncode_program');
	};
	if ($@) {
		&_jawncode_service_conn_drop();
		return undef;
	}
	return undef unless ref $results eq 'ARRAY';
	return { ok => 1, results => $results, service => 1 };
}

# Local fallback for the read-plan op: search the local snapshot and carry
# each capability's compiled bundle (canonical JSON) as its ir (service => 0).
sub jawncode_index_read {
	my ($query, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $service = &jawncode_service_read($query, $opts);
	return $service if ref $service eq 'HASH';
	my $limit = $opts->{'limit'};
	$limit = 5 unless defined $limit && !ref $limit && $limit =~ /^\d+$/ && $limit >= 1;
	$limit = 50 if $limit > 50;
	my $terms = &jawncode_index_terms($query);
	my $rows = &jawncode_index_search($terms, {
		%$opts, limit => $limit, no_service => 1,
	});
	my @out;
	foreach my $row (@{ ref $rows eq 'ARRAY' ? $rows : [] }) {
		next unless ref $row eq 'HASH';
		my $name = $row->{'name'} // '';
		next if ref $name || !length $name;
		my $full = &jawncode_index_get($name);
		my $ir = '';
		if (ref $full eq 'HASH') {
			if (defined $full->{'ir'} && !ref $full->{'ir'}) {
				$ir = "$full->{'ir'}";
			}
			elsif (ref $full->{'compiled'} eq 'HASH') {
				$ir = JSON::PP->new->canonical->encode($full->{'compiled'});
			}
			elsif (defined $full->{'source'} && !ref $full->{'source'}) {
				$ir = "$full->{'source'}";
			}
		}
		push @out, { name => $name, ir => $ir };
	}
	return { ok => 1, rows => \@out, service => 0 };
}

# Local program VM fallback: compile the source with CapabilityLang and run
# each program's calls against the compiled capabilities (mirroring the
# service's lowered run_program: when gate, let bindings, fallback/optional/
# retry). Returns undef when the source does not compile.
sub _jawncode_local_program_run {
	my ($source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless defined $source && !ref $source && length $source;
	my $compiled = eval { &subs::capability_lang_compile($source) };
	return undef unless ref $compiled eq 'HASH';
	return undef if ref $compiled->{'errors'} eq 'ARRAY' && @{ $compiled->{'errors'} };
	my %caps;
	foreach my $cap (@{ ref $compiled->{'capabilities'} eq 'ARRAY' ? $compiled->{'capabilities'} : [] }) {
		next unless ref $cap eq 'HASH';
		my $name = $cap->{'name'} // '';
		$caps{$name} = $cap if !ref $name && length $name;
	}
	my %ctx;
	$ctx{'now'} = 0 + $opts->{'now_ms'}
		if defined $opts->{'now_ms'} && !ref $opts->{'now_ms'} && $opts->{'now_ms'} =~ /^-?\d+$/;
	$ctx{'place'} = "$opts->{'place'}"
		if defined $opts->{'place'} && !ref $opts->{'place'} && length "$opts->{'place'}";
	my $policy = &jawncode_policy_lists($source, $opts);
	my %allowed = map { $_ => 1 } @{ $policy->{'allowed'} };
	my %confirmed = map { $_ => 1 } @{ $policy->{'confirmed'} };
	my @results;
	foreach my $prog (@{ ref $compiled->{'programs'} eq 'ARRAY' ? $compiled->{'programs'} : [] }) {
		next unless ref $prog eq 'HASH';
		my @calls;
		my $gate = 1;
		if (defined $prog->{'when'} && $_subs_provides->('jawncode_vm_condition_ok')) {
			$gate = eval { &subs::jawncode_vm_condition_ok($prog->{'when'}, \%ctx) } ? 1 : 0;
		}
		my ($ok, $value) = (1, 'nil');
		if ($gate) {
			my %bound;
			($ok, $value) = &_jawncode_local_program_steps($prog->{'steps'}, \%caps, \%bound, \@calls, $opts, \%allowed, \%confirmed);
		}
		unless ($ok) {
			my $err = defined $value && !ref $value && length "$value" ? "$value" : 'program failed';
			return { ok => 0, error => $err, service => 0 };
		}
		push @results, {
			name        => $prog->{'name'} // '',
			value       => defined $value ? "$value" : 'nil',
			effect      => $prog->{'effect'} // 'read',
			fingerprint => $prog->{'fingerprint'} ? 1 : 0,
			calls       => \@calls,
		};
	}
	return { ok => 1, results => \@results, service => 0 };
}

sub _jawncode_local_program_steps {
	my ($steps, $caps, $bound, $calls, $opts, $allowed, $confirmed) = @_;
	my $last = 'nil';
	foreach my $step (@{ ref $steps eq 'ARRAY' ? $steps : [] }) {
		my ($ok, $value) = &_jawncode_local_program_step($step, $caps, $bound, $calls, $opts, $allowed, $confirmed);
		return (0, $value) unless $ok;
		$last = $value;
	}
	return (1, $last);
}

sub _jawncode_local_program_step {
	my ($step, $caps, $bound, $calls, $opts, $allowed, $confirmed) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$allowed = {} unless ref $allowed eq 'HASH';
	$confirmed = {} unless ref $confirmed eq 'HASH';
	return (0, 'bad_step') unless ref $step eq 'HASH';
	my $kind = $step->{'kind'} // '';
	if ($kind eq 'fallback') {
		my $last = 'fallback had no branch';
		foreach my $branch (@{ ref $step->{'steps'} eq 'ARRAY' ? $step->{'steps'} : [] }) {
			my ($ok, $value) = &_jawncode_local_program_step($branch, $caps, $bound, $calls, $opts, $allowed, $confirmed);
			return (1, $value) if $ok;
			$last = $value;
		}
		return (0, $last);
	}
	if ($kind eq 'optional') {
		my ($ok, $value) = &_jawncode_local_program_step($step->{'step'}, $caps, $bound, $calls, $opts, $allowed, $confirmed);
		return $ok ? (1, $value) : (1, 'nil');
	}
	if ($kind eq 'retry') {
		my $attempts = $step->{'attempts'};
		$attempts = 1 unless defined $attempts && !ref $attempts && $attempts =~ /^\d+$/ && $attempts >= 1;
		my $last = 'retry exhausted';
		for (1 .. $attempts) {
			my ($ok, $value) = &_jawncode_local_program_step($step->{'step'}, $caps, $bound, $calls, $opts, $allowed, $confirmed);
			return (1, $value) if $ok;
			$last = $value;
		}
		return (0, $last);
	}
	my $cap_name = $step->{'capability'} // '';
	my $cap = !ref $cap_name ? $caps->{$cap_name} : undef;
	return (0, "unknown_capability:$cap_name") unless ref $cap eq 'HASH';
	my $args = ref $step->{'args'} eq 'HASH' ? $step->{'args'} : {};
	my (@resolved, %resolved_h);
	foreach my $slot (sort keys %$args) {
		my $arg = $args->{$slot};
		my $value;
		if (ref $arg eq 'HASH' && defined $arg->{'result'} && !ref $arg->{'result'}) {
			return (0, "missing_result:$arg->{'result'}")
				unless exists $bound->{$arg->{'result'}};
			$value = $bound->{$arg->{'result'}};
		}
		else {
			$value = $arg;
		}
		$value = defined $value && !ref $value ? "$value" : '';
		push @resolved, [ $slot, $value ];
		$resolved_h{$slot} = $value;
	}
	my $effect = $cap->{'effect'} // $step->{'effect'} // 'read';
	my $needs_confirm = ($effect eq 'write' || length($cap->{'confirm'} // '')) ? 1 : 0;
	if ($effect ne 'read') {
		return (0, "capability_not_allowed:$cap_name") unless $allowed->{$cap_name};
		return (0, "confirmation_required:$cap_name") if $needs_confirm && !$confirmed->{$cap_name};
	}
	my $ir = JSON::PP->new->canonical->encode($cap);
	my $value = $ir;
	if ($effect ne 'read') {
		my $sent = &jawncode_dispatch_write($cap_name, \%resolved_h, $opts, $cap);
		return (0, ($sent->{'error'} // "write_dispatch_failed:$cap_name")) unless $sent->{'ok'};
		$value = $sent->{'value'} if defined $sent->{'value'};
	}
	push @$calls, {
		capability  => $cap_name,
		effect      => $step->{'effect'} // $effect,
		group       => $step->{'group'} // 'records',
		fingerprint => $step->{'fingerprint'} ? 1 : 0,
		requires_confirmation => $needs_confirm,
		bind        => (defined $step->{'bind'} && !ref $step->{'bind'} && length "$step->{'bind'}")
			? "$step->{'bind'}" : undef,
		args        => \@resolved,
	};
	if (defined $step->{'bind'} && !ref $step->{'bind'} && length "$step->{'bind'}") {
		$bound->{$step->{'bind'}} = $value;
	}
	return (1, $value);
}

# Decode one wire cap_value_text string back to a plain argument.
sub _jawncode_wire_value {
	my ($text) = @_;
	$text = '' unless defined $text && !ref $text;
	if ($text =~ /^"(.*)"$/s) {
		my $body = $1;
		$body =~ s/\\(["\\n])/$1 eq 'n' ? "\n" : $1/ge;
		return $body;
	}
	return $text;
}

# Dispatch the write calls a service program run reported through the existing
# Perl app-route layer (the service only reads the capability row; the Perl
# policy layer performs the confirmed write).
sub _jawncode_dispatch_service_writes {
	my ($service, $source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return $service unless ref $service eq 'HASH' && ref $service->{'results'} eq 'ARRAY';
	return $service if $opts->{'no_write_dispatch'};
	foreach my $result (@{ $service->{'results'} }) {
		next unless ref $result eq 'HASH' && ref $result->{'calls'} eq 'ARRAY';
		foreach my $call (@{ $result->{'calls'} }) {
			next unless ref $call eq 'HASH';
			my $effect = $call->{'effect'} // 'read';
			next if $effect eq 'read';
			my %params;
			foreach my $pair (@{ ref $call->{'args'} eq 'ARRAY' ? $call->{'args'} : [] }) {
				next unless ref $pair eq 'ARRAY' && @$pair >= 2;
				$params{ $pair->[0] } = &_jawncode_wire_value($pair->[1]);
			}
			my $cap_name = $call->{'capability'} // '';
			my $sent = &jawncode_dispatch_write($cap_name, \%params, $opts, undef);
			$call->{'dispatch'} = $sent;
			$service->{'dispatch_error'} //= $sent->{'error'} unless $sent->{'ok'};
		}
	}
	return $service;
}

# Program run entry point: Opcode::Jawncode op 3 over the socket, falling back
# to the local compiled-program VM when the socket is absent or declines. A
# service run dispatches its confirmed write calls through the Perl app-route
# layer; the local VM does the same per call.
sub jawncode_index_program {
	my ($source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $service = &jawncode_service_program($source, $opts);
	if (ref $service eq 'HASH') {
		return &_jawncode_dispatch_service_writes($service, $source, $opts);
	}
	return &_jawncode_local_program_run($source, $opts);
}

sub jawncode_service_lookup_get {
	return $JAWNCODE_SERVICE_LOOKUP if ref $JAWNCODE_SERVICE_LOOKUP eq 'CODE';
	&jawncode_service_socket_install();
	return ref $JAWNCODE_SERVICE_LOOKUP eq 'CODE' ? $JAWNCODE_SERVICE_LOOKUP : undef;
}

sub _jawncode_service_hit_row {
	my ($hit) = @_;
	return undef unless ref $hit eq 'HASH';
	my $row = ref $hit->{'row'} eq 'HASH' ? $hit->{'row'} : $hit;
	my $name = $row->{'name'} // '';
	return undef if ref $name || !length $name;
	my %out = %$row;
	$out{'name'} = $name;
	return { row => \%out, plan => $hit->{'plan'}, source => $hit->{'source'}, score => $hit->{'score'} };
}

# Fold a free-text query into the index's search terms.
sub jawncode_index_terms {
	my ($query) = @_;
	$query = '' unless defined $query && !ref $query;
	my (%seen, @terms);
	foreach my $term ($jawncode_tokens->($query)) {
		next if $seen{$term}++;
		push @terms, $term;
	}
	return \@terms;
}

# The leaf/hub recent window default for capability lookups (decision 5: a
# leaf keeps about a month back). Used when role => 'leaf' and recent_ms is
# omitted.
our $JAWNCODE_LEAF_RECENT_MS = 30 * 86400 * 1000;

# The Guide/voice one-call lookup: the best capability for $query (on
# $opts->{surface}/$opts->{app}) plus its compiled plan in one call,
# mirroring JawncodeIndex::lookup_best. Prefers the service bridge; the local
# search + get pair is the fallback (marked service => 0).
#
# Leaf/hub split (docs/jawnql.md decision 24, mirroring retrieval_search): a
# leaf (`role => 'leaf'`) only answers capabilities whose row `updated` is
# inside the recent window (`recent_ms`, default $JAWNCODE_LEAF_RECENT_MS;
# `now` defaults to time*1000). Older local rows are withheld and counted in
# `withheld`; the leaf then asks its `hub` coderef as ('deep', $query, %opts)
# when `deep`, rows were withheld, or no local hit answered. The hub serves
# the full capability index and deep lookups; its best hit merges with the
# local hit by score and the result reports `withheld` and `hub_asked`.
sub jawncode_index_lookup_best {
	my ($query, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $surface = (defined $opts->{'surface'} && !ref $opts->{'surface'} && length $opts->{'surface'})
		? "$opts->{'surface'}" : '';
	my $app = (defined $opts->{'app'} && !ref $opts->{'app'} && length $opts->{'app'})
		? "$opts->{'app'}" : '';
	my $text = defined $query && !ref $query ? "$query" : '';
	# Resolve the leaf/hub role: role/device_class ('leaf'|'hub'; mobile/phone
	# mean leaf). No role means the whole local index answers.
	my $role = ref $opts eq 'HASH' ? (defined $opts->{'role'} ? $opts->{'role'} : ($opts->{'device_class'} // '')) : '';
	$role = '' if ref $role;
	$role = lc "$role";
	$role = 'leaf' if $role =~ /^(?:leaf|mobile|phone)$/;
	$role = 'hub' if $role =~ /^(?:hub|server|computer)$/;
	$role = '' unless $role eq 'leaf' || $role eq 'hub';
	my $now = (defined $opts->{'now'} && !ref $opts->{'now'} && "$opts->{'now'}" =~ /^\d+$/)
		? 0 + $opts->{'now'} : int(time() * 1000);
	my $recent_ms = (defined $opts->{'recent_ms'} && !ref $opts->{'recent_ms'} && "$opts->{'recent_ms'}" =~ /^\d+$/)
		? 0 + $opts->{'recent_ms'} : undef;
	$recent_ms = $JAWNCODE_LEAF_RECENT_MS if !defined $recent_ms && $role eq 'leaf';
	$recent_ms = undef if $role eq 'hub';
	my $cutoff = defined $recent_ms ? $now - $recent_ms : undef;
	my $updated_ms = sub {
		my ($row) = @_;
		return undef unless ref $row eq 'HASH';
		my $u = $row->{'updated'};
		return undef if !defined $u || ref $u;
		$u =~ s/^\s+|\s+$//g;
		return undef unless $u =~ /^\d+$/;
		return length($u) >= 12 ? 0 + $u : 0 + $u * 1000;
	};
	my $is_recent = sub {
		my ($row) = @_;
		return 1 unless defined $cutoff;
		my $u = $updated_ms->($row);
		return 1 unless defined $u;
		return $u >= $cutoff ? 1 : 0;
	};
	my $hub_hits = sub {
		my ($answer) = @_;
		my @raw = ref $answer eq 'ARRAY' ? @$answer : ref $answer eq 'HASH' ? ($answer) : ();
		my @out;
		for my $hit (@raw) {
			my $norm = ref $hit eq 'HASH' ? &_jawncode_service_hit_row($hit) : undef;
			push @out, $norm if ref $norm eq 'HASH';
		}
		return \@out;
	};
	my $hub = ref $opts->{'hub'} eq 'CODE' ? $opts->{'hub'} : undef;
	my ($local, $withheld, $hub_asked) = (undef, 0, 0);
	my $service = ref $opts->{'service_lookup'} eq 'CODE'
		? $opts->{'service_lookup'} : &jawncode_service_lookup_get();
	if (ref $service eq 'CODE' && !$opts->{'no_service'}) {
		my $hit = eval { $service->('lookup_best', $text, $surface, $app) };
		my $norm = $hit ? &_jawncode_service_hit_row($hit) : undef;
		if (ref $norm eq 'HASH') {
			my $row = $norm->{'row'};
			my $snap = &jawncode_index_snapshot();
			my $srow = ref $snap->{'by_name'} eq 'HASH' ? $snap->{'by_name'}{$row->{'name'}} : undef;
			my $check = ref $srow eq 'HASH' ? $srow : $row;
			if (&$is_recent($check)) {
				$local = {
					name     => $row->{'name'},
					row      => $row,
					full     => undef,
					compiled => $norm->{'plan'},
					source   => $norm->{'source'},
					score    => $norm->{'score'},
					service  => 1,
				};
			}
			else { $withheld++ }
		}
	}
	if (!$local) {
		my $rows = &jawncode_index_search(&jawncode_index_terms($text), {
			(length $surface ? (surface => $surface) : ()),
			(length $app ? (app => $app) : ()),
			limit => (defined $cutoff ? 50 : 1),
			no_service => 1,
		});
		$rows = [] unless ref $rows eq 'ARRAY';
		for my $row (@$rows) {
			unless (&$is_recent($row)) { $withheld++; next }
			my $full = &jawncode_index_get($row->{'name'});
			$local = {
				name     => $row->{'name'},
				row      => $row,
				full     => $full,
				compiled => ref $full eq 'HASH' ? $full->{'compiled'} : undef,
				source   => ref $full eq 'HASH' ? $full->{'source'} : undef,
				score    => $row->{'score'},
				service  => 0,
			};
			last;
		}
	}
	if ($hub && ($opts->{'deep'} || $withheld > 0 || !$local)) {
		$hub_asked = 1;
		my $answer = eval { $hub->('deep', $text, %$opts) };
		my $hits = $hub_hits->($answer);
		my ($best) = sort { ($b->{'score'} // 0) <=> ($a->{'score'} // 0) } @$hits;
		if (ref $best eq 'HASH') {
			my $row = $best->{'row'};
			my $score = $best->{'score'} // $row->{'score'} // 0;
			if (!$local || $score > ($local->{'score'} // 0)) {
				$local = {
					name     => $row->{'name'},
					row      => $row,
					full     => undef,
					compiled => $best->{'plan'},
					source   => $best->{'source'},
					score    => $score,
					service  => 0,
					hub      => 1,
				};
			}
		}
	}
	return undef unless ref $local eq 'HASH';
	$local->{'withheld'} = $withheld;
	$local->{'hub_asked'} = $hub_asked ? 1 : 0;
	$local->{'role'} = $role if length $role;
	return $local;
}

# Search the snapshot. Terms are lowercase words; a surface and an app narrow the
# rows before scoring. Best match first, at most limit (default 20, max 50). The
# candidate names are the union of the FTS5 mirror's matches and the inverted
# term map's matches, so a partially stale mirror narrows but never hides a row.
# A term the map cannot find still falls back to a linear scan. Every candidate
# is ranked by the same score, so the result does not depend on the path.
sub jawncode_index_search {
	my ($terms, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$terms = [$terms] if defined $terms && !ref $terms;
	$terms = [] unless ref $terms eq 'ARRAY';
	my @terms;
	foreach my $term (@{$terms}) {
		next unless defined $term && !ref $term;
		$term = $jawncode_fold->($term);
		$term =~ s/^\s+|\s+$//g;
		push @terms, $term if length $term;
	}
	my $limit = $opts->{'limit'};
	$limit = 20 unless defined $limit && !ref $limit && $limit =~ /^\d+$/;
	$limit = 1 if $limit < 1;
	$limit = 50 if $limit > 50;
	my $surface = $opts->{'surface'};
	$surface = '' if !defined $surface || ref $surface;
	my $app = $opts->{'app'};
	$app = '' if !defined $app || ref $app;

	# Slice 13 service boundary: prefer the native jawnql-service
	# JawncodeIndex bridge when installed (the Guide/voice call sites
	# arrive here); an absent or declining bridge falls back below.
	my $service = ref $opts->{'service_lookup'} eq 'CODE'
		? $opts->{'service_lookup'} : &jawncode_service_lookup_get();
	if (ref $service eq 'CODE' && !$opts->{'no_service'}) {
		my $native = eval {
			$service->('search', (@terms ? join(' ', @terms) : ''), $surface, $app, $limit)
		};
		if (ref $native eq 'ARRAY') {
			my @native_rows;
			foreach my $hit (@$native) {
				my $norm = &_jawncode_service_hit_row($hit);
				push @native_rows, $norm->{'row'} if ref $norm eq 'HASH';
			}
			return \@native_rows;
		}
	}

	my $snapshot = &jawncode_index_snapshot();
	my $rows = $snapshot->{'rows'} || [];
	my $by_term = ref $snapshot->{'by_term'} eq 'HASH' ? $snapshot->{'by_term'} : {};
	my @candidates;
	if (@terms) {
		# The candidate set is the union of the mirror's names and the term map's
		# rows. The mirror narrows; a partial or stale mirror must never subtract
		# a row the map can still find. An absent or broken mirror contributes
		# nothing, and an empty union still falls back to the full scan below.
		my %seen;
		my $push = sub {
			my ($row) = @_;
			return unless ref $row eq 'HASH';
			my $name = $row->{'name'};
			my $key = (defined $name && !ref $name && length $name)
				? 'n:' . $name : 'r:' . $row;
			return if $seen{$key}++;
			push @candidates, $row;
		};
		my $names = &_jawncode_index_fts_candidates(\@terms);
		if (defined $names) {
			my $by_name = ref $snapshot->{'by_name'} eq 'HASH' ? $snapshot->{'by_name'} : {};
			$push->($by_name->{$_}) for @{$names};
		}
		foreach my $term (@terms) {
			$push->($rows->[$_]) for @{ $by_term->{$term} || [] };
		}
		@candidates = @{$rows} unless @candidates;
	}
	else {
		@candidates = @{$rows};
	}
	my @scored;
	foreach my $row (@candidates) {
		next unless ref $row eq 'HASH';
		if (length $surface) {
			my @surfaces = @{ ref $row->{'surfaces'} eq 'ARRAY' ? $row->{'surfaces'} : [] };
			next unless grep { defined $_ && !ref $_ && $_ eq $surface } @surfaces;
		}
		next if length $app && ($row->{'app'} // '') ne $app;
		my $score = @terms ? &_jawncode_row_score($row, \@terms) : 0;
		next if @terms && $score <= 0;
		push @scored, [ $score, $row ];
	}
	@scored = sort {
		$b->[0] <=> $a->[0] || ($a->[1]{'name'} // '') cmp ($b->[1]{'name'} // '')
	} @scored;
	splice(@scored, $limit) if @scored > $limit;
	return [ map { $_->[1] } @scored ];
}

# One definition by name, with the full source and compiled bundle from its
# merged row. This is the cold execution path: the snapshot names the row, and
# agent_tool_get decodes the one bundle that will run.
sub jawncode_index_get {
	my ($name) = @_;
	return undef unless defined $name && !ref $name && length $name;
	my $snapshot = &jawncode_index_snapshot();
	my $row = ref $snapshot->{'by_name'} eq 'HASH' ? $snapshot->{'by_name'}{$name} : undef;
	my $uuid = ref $row eq 'HASH' ? ($row->{'uuid'} // '') : '';
	my $db;
	$db = &agent_tool_get($uuid) if length $uuid;
	if (!ref $db) {
		my ($found) = @{ &_agent_tool_rows('agent_tools', { name => $name }) };
		if (ref $found eq 'HASH') {
			$found->{'spec'} = eval { decode_json($found->{'spec'}) }
				if defined $found->{'spec'} && !ref $found->{'spec'} && length $found->{'spec'};
			$db = $found;
		}
	}
	return undef unless ref $db eq 'HASH';
	my $spec = ref $db->{'spec'} eq 'HASH' ? $db->{'spec'} : {};
	my %out = ref $row eq 'HASH' ? %{$row} : ();
	$out{'name'} = $name;
	$out{'uuid'} = length $uuid ? $uuid : ($db->{'uuid'} // '');
	$out{'source'} = $spec->{'source'} // '';
	$out{'compiled'} = $spec->{'compiled'};
	$out{'spec_hash'} = defined $db->{'spec_hash'} && !ref $db->{'spec_hash'} && length $db->{'spec_hash'}
		? $db->{'spec_hash'}
		: ($out{'spec_hash'} // '');
	$out{'words'} = $db->{'words'} // $out{'words'} // '';
	$out{'desc'} = $db->{'desc'} // $out{'desc'} // '';
	$out{'slots'} = {} unless ref $out{'slots'} eq 'HASH';
	return \%out;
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
	# A no-code ability the Guide requested (a binding or a compiled jawncode
	# definition) is safe to activate without a second press: it is closed data,
	# validated at creation, and the request_tool path passes auto => 1. A person
	# proposal, a patch, a gesture or a plan still needs the approval step.
	my $auto_no_code = $opts->{'auto'}
		&& ($kind eq 'binding' || $kind eq 'definition')
		&& ($row->{'requested_by'} // '') eq 'guide'
		&& $status eq 'proposed' ? 1 : 0;
	my $now = &subs::rightNow();
	my $version = eval { &subs::jawn_version() } // '';
	if ($kind eq 'binding') {
		# A binding has no build or test step. A person approves it first; a
		# Guide request_tool no-code binding is activated automatically.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved' || $auto_no_code;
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
		# Like a binding, a definition is data and takes two presses unless it
		# is a Guide request_tool no-code definition, which activates automatically.
		# Its own setting keeps it out of agent_bindings (the executor must not
		# mistake it for a closed binding); it is a compact manifest now, not a
		# bundle copy.
		return { ok => 0, error => 'bad_status' } unless $status eq 'approved' || $auto_no_code;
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
		# The setting is only a version marker now: the full spec stays in this
		# table row, which is the durable, synced source of truth, and each machine
		# derives its own local index from the merged rows. Rewriting the whole row
		# list here would make every merge O(N) on the sync rail for data the table
		# already carries (docs/jawncode-index.md).
		&subs::setting_setter({
			app => '__president',
			setting => 'agent_definitions',
			device => 'all',
			value => JSON::PP->new->canonical->encode({
				version => "$now",
				updated => $now,
				schema  => 2,
			}),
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
	elsif ($kind eq 'definition') {
		# The name leaves the active set by the table row's disabled note below;
		# the setting only records that a write moved its version. Do not rewrite
		# a row list: the table is the source of truth and the local index
		# reconciles from it.
		my $now = &subs::rightNow();
		&subs::setting_setter({
			app => '__president',
			setting => 'agent_definitions',
			device => 'all',
			value => JSON::PP->new->canonical->encode({
				version => "$now",
				updated => $now,
				schema  => 2,
			}),
		});
	}
	else {
		my ($setting, $active) = $kind eq 'gesture'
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
