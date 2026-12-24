package JawnOS::Stage::Show;

# Stage's show cue runner: a show is a named cue list, each cue a scene with its
# runtime options. GO runs the next cue, Back the previous one, Jump a chosen
# cue, and Hold pauses the show. A cue runs through JawnOS::Stage::Runner, so a
# cue is an ordinary scene run (resolved mode, policy gate, device drivers, run
# record) and its result is returned and named in the answer.
#
# The show definition is house-wide (JawnOS::Stage::Store). The cue position and
# the held flag are this machine's own state, kept in the `stage` setting
# `show_position` keyed by show name, so a browser reload or a manager restart
# resumes at the same cue. `last` is the index of the cue last executed (-1
# before the first GO).
#
# `stage_show_go($c, $spec)` takes `show`, `action` (go/back/jump/hold), `index`
# or `cue` for jump, and `release` to clear a hold. A jump names a 0-based index
# or a cue's name/scene. A cue marked `critical` (the default) that fails stops
# the show without advancing; a non-critical failed cue is reported but the
# show moves past it. An unknown action is refused.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);

require JawnOS::Stage::Store;

my $POSITION_SETTING = 'show_position';

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _key {
	my ($name) = @_;
	return '' if !defined $name || ref $name;
	my $key = eval { &subs::unformat_name($name) };
	return $key if defined $key && !ref $key;
	$name = "$name";
	$name =~ s/[\x00-\x1f\x7f]+//g;
	$name = lc $name;
	$name =~ s/\s+/_/g;
	$name =~ s/_+/_/g;
	$name =~ s/^_+|_+$//g;
	return $name;
}

sub _flag {
	my ($value, $default) = @_;
	return $default unless defined $value && !ref $value;
	my $text = lc _text($value);
	return 1 if $text =~ /^(?:1|yes|on|true)$/;
	return 0 if $text =~ /^(?:0|no|off|false)$/;
	return $default;
}

sub _machine {
	return JawnOS::Stage::Store::stage_store_machine();
}

sub _state_map {
	my $raw = eval {
		&subs::setting_grabber({
			app     => 'stage',
			setting => $POSITION_SETTING,
			device  => _machine(),
		});
	};
	my $map = (defined $raw && !ref $raw && length $raw) ? eval { decode_json($raw) } : {};
	return ref $map eq 'HASH' ? $map : {};
}

sub _state_write {
	my ($map) = @_;
	my $ok = eval {
		&subs::setting_setter({
			app     => 'stage',
			setting => $POSITION_SETTING,
			device  => _machine(),
			value   => encode_json($map),
		});
		1;
	};
	return $ok ? 1 : 0;
}

# The cue position and held flag for one show on this machine. A show with no
# stored state starts before its first cue (last -1) and is not held.
sub stage_show_state {
	my ($name) = @_;
	my $key = _key($name);
	my $map = _state_map();
	my $state = length $key && ref $map->{$key} eq 'HASH' ? $map->{$key} : {};
	my $last = (defined $state->{'last'} && !ref $state->{'last'} && $state->{'last'} =~ /^-?\d+$/)
		? 0 + $state->{'last'} : -1;
	return { last => $last, held => $state->{'held'} ? 1 : 0 };
}

sub _set_state {
	my ($name, $state) = @_;
	my $key = _key($name);
	return 0 unless length $key;
	my $map = _state_map();
	$map->{$key} = {
		last => 0 + ($state->{'last'} // -1),
		held => $state->{'held'} ? 1 : 0,
	};
	return _state_write($map);
}

sub stage_show_go {
	my ($c, $spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	my $name = _key($spec->{'show'});
	return { ok => 0, error => 'the show command names no show' } unless length $name;

	my $show = JawnOS::Stage::Store::stage_show_get($name);
	unless (ref $show eq 'HASH') {
		return { ok => 0, show => $name, error => "no show named '$name'" };
	}
	my $stored_name = $show->{'name'};
	my $cues = ref $show->{'cues'} eq 'ARRAY' ? $show->{'cues'} : [];
	my $total = scalar @{ $cues };

	my $action = lc _text($spec->{'action'});
	$action = 'go' unless length $action;

	my $state = stage_show_state($stored_name);
	my %base = (
		ok     => 1,
		show   => $stored_name,
		action => $action,
		total  => $total,
		last   => $state->{'last'},
		held   => $state->{'held'},
	);

	if ($action eq 'hold') {
		my $release = $spec->{'release'};
		my $want_held = 1;
		if (defined $release && !ref $release && $release =~ /^(?:1|yes|on|true|release)$/i) {
			$want_held = 0;
		}
		my $next = { %{ $state }, held => $want_held };
		_set_state($stored_name, $next);
		return {
			%base,
			ok       => 1,
			held     => $want_held,
			released => $want_held ? 0 : 1,
			state    => { %{ $next } },
			speech   => $want_held ? 'the show is held' : 'the show is released',
		};
	}

	unless ($action eq 'go' || $action eq 'back' || $action eq 'jump') {
		return {
			ok     => 0,
			show   => $stored_name,
			action => $action,
			total  => $total,
			error  => "unknown show action '$action' (go, back, jump or hold)",
		};
	}

	if ($state->{'held'}) {
		return {
			%base,
			ok      => 1,
			held    => 1,
			skipped => 1,
			last    => $state->{'last'},
			speech  => 'the show is held',
		};
	}

	my $index;
	if ($action eq 'go') {
		$index = $state->{'last'} + 1;
		if ($index >= $total) {
			return {
				%base, ok => 1, done => 1, at_end => 1,
				last   => $state->{'last'},
				speech => $total ? 'the show is at its end' : 'the show has no cues',
			};
		}
	}
	elsif ($action eq 'back') {
		$index = $state->{'last'} - 1;
		if ($index < 0) {
			return {
				%base, ok => 1, at_start => 1,
				last   => $state->{'last'},
				speech => 'the show is at its start',
			};
		}
	}
	else {
		my $cue_name = $spec->{'cue'};
		if (defined $cue_name && !ref $cue_name && length _text($cue_name)) {
			my $want = _key($cue_name);
			my $found;
			for my $i ( 0 .. $total - 1 ) {
				my $cue = $cues->[$i];
				next unless ref $cue eq 'HASH';
				my $cue_key = _key($cue->{'name'} // '');
				my $scene_key = _key($cue->{'scene'} // '');
				if ((length $cue_key && $cue_key eq $want)
					|| (length $scene_key && $scene_key eq $want)) {
					$found = $i;
					last;
				}
			}
			unless (defined $found) {
				return {
					ok => 0, show => $stored_name, action => $action, total => $total,
					error => "no cue named '$cue_name' in show '$stored_name'",
				};
			}
			$index = $found;
		}
		else {
			my $raw = $spec->{'index'};
			unless (defined $raw && !ref $raw && $raw =~ /^-?\d+$/) {
				return {
					ok => 0, show => $stored_name, action => $action, total => $total,
					error => 'jump needs a cue index or cue name',
				};
			}
			$index = 0 + $raw;
			if ($index < 0 || $index >= $total) {
				return {
					ok => 0, show => $stored_name, action => $action, total => $total,
					error => "cue index $index is outside the show's $total cues",
				};
			}
		}
	}

	my $cue = ref $cues->[$index] eq 'HASH' ? $cues->[$index] : {};
	my $scene = _text($cue->{'scene'});
	my %opts;
	for my $field (qw(room mode requested music_query machine late_night force)) {
		$opts{$field} = $cue->{$field} if exists $cue->{$field};
	}
	my $result = eval {
		require JawnOS::Stage::Runner;
		JawnOS::Stage::Runner::stage_run_scene($c, $scene, \%opts);
	};
	if (my $error = $@) {
		$error =~ s/\s+\z//;
		$result = {
			ok => 0, scene => $scene, steps => [],
			error => "the show cue could not run: $error",
		};
	}
	$result = { ok => 0, scene => $scene, steps => [], error => 'the show cue returned no result' }
		unless ref $result eq 'HASH';

	my $cue_ok = $result->{'ok'} ? 1 : 0;
	my $critical = _flag($cue->{'critical'}, 1);
	my $advanced = 0;
	my $stopped = 0;
	if ($cue_ok) {
		$state->{'last'} = $index;
		$advanced = 1;
	}
	elsif ($critical) {
		$stopped = 1;
	}
	else {
		$state->{'last'} = $index;
		$advanced = 1;
	}
	_set_state($stored_name, $state);

	my $cue_name = _text($cue->{'name'});
	my $label = length $cue_name
		? "$cue_name (cue " . ($index + 1) . ')'
		: 'cue ' . ($index + 1);
	my $speech;
	if ($cue_ok) {
		$speech = "ran $label of '$stored_name'";
	}
	elsif ($stopped) {
		$speech = "the critical $label of '$stored_name' failed and the show stopped";
	}
	else {
		$speech = "the $label of '$stored_name' failed, but the show moved on";
	}

	my %answer = (
		%base,
		ok        => $cue_ok,
		cue_index => $index,
		last      => $state->{'last'},
		state     => { %{ $state } },
		cue       => $cue,
		critical  => $critical,
		advanced  => $advanced,
		result    => $result,
		speech    => $speech,
	);
	$answer{'stopped'} = 1 if $stopped;
	return \%answer;
}

1;
