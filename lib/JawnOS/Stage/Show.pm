#!/usr/bin/perl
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

# The seconds from the track start a cue's follow marker names. A bare number
# or { at } / { seconds } is seconds; { bar } and { beat } are 1-based with
# `bpm` (default 120) and `beats_per_bar` (default 4). Returns undef when the
# cue has no follow marker.
sub _follow_seconds {
	my ($cue) = @_;
	return undef unless ref $cue eq 'HASH' && exists $cue->{'follow'};
	my $follow = $cue->{'follow'};
	return undef unless defined $follow;
	if (!ref $follow) {
		return "$follow" =~ /^\d+(?:\.\d+)?$/ ? 0 + $follow : undef;
	}
	return undef unless ref $follow eq 'HASH';
	for my $field (qw(at seconds)) {
		next unless exists $follow->{$field};
		my $value = $follow->{$field};
		return (defined $value && !ref $value && "$value" =~ /^\d+(?:\.\d+)?$/)
			? 0 + $value : undef;
	}
	my $bpm = (defined $follow->{'bpm'} && !ref $follow->{'bpm'}
		&& "$follow->{'bpm'}" =~ /^\d+(?:\.\d+)?$/ && $follow->{'bpm'} > 0)
		? 0 + $follow->{'bpm'} : 120;
	my $bpb = (defined $follow->{'beats_per_bar'} && !ref $follow->{'beats_per_bar'}
		&& "$follow->{'beats_per_bar'}" =~ /^\d+(?:\.\d+)?$/ && $follow->{'beats_per_bar'} > 0)
		? 0 + $follow->{'beats_per_bar'} : 4;
	my $bar = (exists $follow->{'bar'} && !ref $follow->{'bar'}
		&& "$follow->{'bar'}" =~ /^\d+(?:\.\d+)?$/ && $follow->{'bar'} >= 1)
		? 0 + $follow->{'bar'} : undef;
	my $beat = (exists $follow->{'beat'} && !ref $follow->{'beat'}
		&& "$follow->{'beat'}" =~ /^\d+(?:\.\d+)?$/ && $follow->{'beat'} >= 1)
		? 0 + $follow->{'beat'} : undef;
	if (defined $bar) {
		my $within = defined $beat ? $beat : 1;
		return (($bar - 1) * $bpb + ($within - 1)) * 60 / $bpm;
	}
	return defined $beat ? ($beat - 1) * 60 / $bpm : undef;
}

# The audio transport position for a follow step: the request's own `position`
# when given, otherwise this machine's Music player cache. A missing cache is a
# paused transport at zero, never an invented position.
sub _follow_position {
	my ($spec) = @_;
	my $given = $spec->{'position'};
	if (defined $given && !ref $given && length _text($given)) {
		my $text = _text($given);
		return { error => "the follow position '$text' is not a non-negative number" }
			unless $text =~ /^\d+(?:\.\d+)?$/;
		return { position => 0 + $text, playing => 1, explicit => 1 };
	}
	my $player = eval { &subs::cache_get({ app => 'music', context => 'player' }) };
	$player = {} unless ref $player eq 'HASH';
	my $pos = $player->{'currentTime'};
	$pos = (defined $pos && !ref $pos && "$pos" =~ /^-?\d+(?:\.\d+)?$/) ? 0 + $pos : 0;
	return {
		position => ($pos < 0 ? 0 : $pos),
		playing  => $player->{'state'} ? 1 : 0,
		explicit => 0,
	};
}

my $SHOW_FILE_FORMAT = 'jawnos-stage-show';
my $SHOW_FILE_VERSION = 1;

# Build the portable show file for one stored show: the show's cue list plus the
# stored definition and version of every scene its cues name. A scene missing
# from the store is named in `missing_scenes` rather than invented. With `path`
# the file JSON is also written there.
sub stage_show_export {
	my ($spec) = @_;
	$spec = { name => $spec } unless ref $spec eq 'HASH';
	my $name = _key($spec->{'name'});
	return { ok => 0, error => 'the show file export names no show' } unless length $name;
	my $show = JawnOS::Stage::Store::stage_show_get($name);
	unless (ref $show eq 'HASH') {
		return { ok => 0, show => $name, error => "no show named '$name'" };
	}
	my $stored = _text($show->{'name'});
	my $cues = ref $show->{'cues'} eq 'ARRAY' ? $show->{'cues'} : [];
	my (@scenes, @missing, %seen);
	for my $cue ( @{ $cues } ) {
		next unless ref $cue eq 'HASH';
		my $scene_name = _text($cue->{'scene'});
		next unless length $scene_name;
		my $key = _key($scene_name);
		next if $seen{$key}++;
		my $scene = JawnOS::Stage::Store::stage_scene_get($scene_name);
		if (ref $scene eq 'HASH' && !$scene->{'generated'}) {
			my %copy = %{ $scene };
			delete @copy{qw(uuid server_time ost)};
			push @scenes, \%copy;
		}
		else {
			push @missing, $scene_name;
		}
	}
	my $bundle = {
		format         => $SHOW_FILE_FORMAT,
		format_version => $SHOW_FILE_VERSION,
		show           => {
			name    => $stored,
			room    => _text($show->{'room'}),
			cues    => $cues,
			version => 0 + ($show->{'version'} // 0),
		},
		scenes          => \@scenes,
		missing_scenes  => \@missing,
	};
	my $json = encode_json($bundle);
	my $path = $spec->{'path'};
	if (defined $path && !ref $path && length _text($path)) {
		$path = _text($path);
		my $ok = eval {
			open my $fh, '>', $path or die "open: $!";
			print {$fh} $json;
			close $fh or die "close: $!";
			1;
		};
		return { ok => 0, show => $stored, error => 'the show file could not be written: ' . ($@ || 'unknown error') }
			unless $ok;
		return {
			ok => 1, show => $stored, path => $path, bytes => length $json,
			file => $bundle, json => $json,
		};
	}
	return { ok => 1, show => $stored, file => $bundle, json => $json };
}

# Read a portable show file back into this house: the file's scenes are saved
# when absent (or when `replace` is set) and the show is saved with its cue
# list. An existing show of the same name is refused unless `replace`, so an
# import never overwrites a show by accident. The answer names every scene
# imported, kept or refused and every cue reference resolved afterwards.
sub stage_show_import {
	my ($spec) = @_;
	$spec = { file => $spec } unless ref $spec eq 'HASH';
	my $bundle;
	my $path = $spec->{'path'};
	if (defined $path && !ref $path && length _text($path)) {
		$path = _text($path);
		my $text = eval {
			open my $fh, '<', $path or die "open: $!";
			local $/;
			my $body = <$fh>;
			close $fh;
			$body;
		};
		return { ok => 0, error => 'the show file could not be read: ' . ($@ || 'unknown error') }
			unless defined $text;
		$bundle = eval { decode_json($text) };
		return { ok => 0, error => 'the show file is not valid JSON' } if $@;
	}
	elsif (ref $spec->{'file'} eq 'HASH') {
		$bundle = $spec->{'file'};
	}
	elsif (defined $spec->{'json'} && !ref $spec->{'json'}) {
		$bundle = eval { decode_json($spec->{'json'}) };
		return { ok => 0, error => 'the show file is not valid JSON' } if $@;
	}
	return { ok => 0, error => 'the import names no show file' } unless ref $bundle eq 'HASH';
	my $format = _text($bundle->{'format'});
	return { ok => 0, error => "the file is not a stage show file (format '$format')" }
		unless $format eq $SHOW_FILE_FORMAT;
	my $version = $bundle->{'format_version'};
	return { ok => 0, error => 'the show file names no format version' }
		unless defined $version && !ref $version && "$version" =~ /^\d+$/;
	return { ok => 0, error => "show file version $version is not supported (this house reads version $SHOW_FILE_VERSION)" }
		unless 0 + $version == $SHOW_FILE_VERSION;

	my $show_in = ref $bundle->{'show'} eq 'HASH' ? $bundle->{'show'} : {};
	my $name = _key($show_in->{'name'});
	return { ok => 0, error => 'the show file names no show' } unless length $name;
	my $replace = _flag($spec->{'replace'}, 0);

	my $existing = JawnOS::Stage::Store::stage_show_get($name);
	if (ref $existing eq 'HASH' && !$replace) {
		return {
			ok => 0, show => $name, exists => 1,
			error => "a show named '$name' already exists in this house",
		};
	}

	my (@imported, @kept, @refused);
	my $scene_in = ref $bundle->{'scenes'} eq 'ARRAY' ? $bundle->{'scenes'} : [];
	for my $scene ( @{ $scene_in } ) {
		next unless ref $scene eq 'HASH';
		my $scene_name = _key($scene->{'name'} // '');
		next unless length $scene_name;
		my $current = JawnOS::Stage::Store::stage_scene_get($scene_name);
		if (ref $current eq 'HASH' && !$current->{'generated'} && !$replace) {
			push @kept, $scene_name;
			next;
		}
		my %write = %{ $scene };
		$write{'name'} = $scene_name;
		delete $write{'version'};
		my $saved = JawnOS::Stage::Store::stage_scene_save(\%write);
		if ($saved->{'ok'}) {
			push @imported, $scene_name;
		}
		else {
			push @refused, { name => $scene_name, error => _text($saved->{'error'}) || 'the scene could not be saved' };
		}
	}

	my %show_write = (
		name => $name,
		cues => ref $show_in->{'cues'} eq 'ARRAY' ? $show_in->{'cues'} : [],
	);
	$show_write{'room'} = _text($show_in->{'room'})
		if defined $show_in->{'room'} && !ref $show_in->{'room'};
	my $saved = JawnOS::Stage::Store::stage_show_save(\%show_write);
	unless ($saved->{'ok'}) {
		return {
			ok => 0, show => $name, imported_scenes => \@imported, kept_scenes => \@kept,
			refused_scenes => \@refused,
			error => _text($saved->{'error'}) || 'the show could not be imported',
		};
	}
	my $stored = $saved->{'show'};
	my (@resolved, @unresolved, %ref_seen);
	for my $cue ( @{ ref $stored->{'cues'} eq 'ARRAY' ? $stored->{'cues'} : [] } ) {
		next unless ref $cue eq 'HASH';
		my $scene_name = _key($cue->{'scene'} // '');
		next unless length $scene_name;
		next if $ref_seen{$scene_name}++;
		my $scene = JawnOS::Stage::Store::stage_scene_get($scene_name);
		if (ref $scene eq 'HASH') { push @resolved, $scene_name }
		else                      { push @unresolved, $scene_name }
	}
	return {
		ok                => 1,
		show              => $stored,
		cue_count         => scalar @{ ref $stored->{'cues'} eq 'ARRAY' ? $stored->{'cues'} : [] },
		imported_scenes   => \@imported,
		kept_scenes       => \@kept,
		refused_scenes    => \@refused,
		resolved_scenes   => \@resolved,
		unresolved_scenes => \@unresolved,
		replaced          => (ref $existing eq 'HASH' ? 1 : 0),
	};
}

# ---------------------------------------------------- wall clock / timecode
# Seconds of day from 'HH:MM' or 'HH:MM:SS'. undef when malformed.
sub _wall_seconds {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	return undef unless $text =~ /^(\d{1,2}):(\d{2})(?::(\d{2}))?$/;
	my ($h, $m, $s) = (0 + $1, 0 + $2, defined $3 ? 0 + $3 : 0);
	return undef if $h > 23 || $m > 59 || $s > 59;
	return $h * 3600 + $m * 60 + $s;
}

# Show timecode seconds from 'HH:MM:SS' or 'HH:MM:SS:FF' at `fps` frames a second.
sub _timecode_seconds_for {
	my ($text, $fps) = @_;
	return undef unless defined $text && !ref $text;
	$fps = 25 unless defined $fps && !ref $fps && "$fps" =~ /^\d+(?:\.\d+)?$/ && $fps > 0;
	if ($text =~ /^(\d+):(\d{2}):(\d{2}):(\d{2})$/) {
		my ($h, $m, $s, $f) = (0 + $1, 0 + $2, 0 + $3, 0 + $4);
		return undef if $m > 59 || $s > 59 || $f >= $fps;
		return $h * 3600 + $m * 60 + $s + $f / $fps;
	}
	return undef unless $text =~ /^(\d+):(\d{2}):(\d{2})$/;
	my ($h, $m, $s) = (0 + $1, 0 + $2, 0 + $3);
	return undef if $m > 59 || $s > 59;
	return $h * 3600 + $m * 60 + $s;
}

sub _now_ms {
	my $now = eval { &subs::rightNow() };
	return 0 + $now if defined $now && !ref $now && "$now" =~ /^\d+$/;
	return time * 1000;
}

# The cue's own timing marker: `time` (wall clock HH:MM:SS) or `timecode`
# (HH:MM:SS[:FF] with `fps`, default 25). Returns undef when the cue has neither.
sub _cue_timing {
	my ($cue) = @_;
	return undef unless ref $cue eq 'HASH';
	my $time = _text($cue->{'time'});
	if (length $time) {
		my $secs = _wall_seconds($time);
		return { kind => 'wall', due => $secs, text => $time } if defined $secs;
	}
	my $tc = $cue->{'timecode'};
	if (defined $tc && !ref $tc) {
		my $fps = (defined $cue->{'fps'} && !ref $cue->{'fps'}
			&& "$cue->{'fps'}" =~ /^\d+(?:\.\d+)?$/ && $cue->{'fps'} > 0)
			? 0 + $cue->{'fps'} : 25;
		my $text = _text($tc);
		my $secs = _timecode_seconds_for($text, $fps);
		return { kind => 'timecode', due => $secs, text => $text, fps => $fps } if defined $secs;
	}
	return undef;
}

# The tick position: the request's fixed `time` (HH:MM[:SS]) or `timecode`
# (or seconds), otherwise the wall time of `now` (epoch ms, default this
# moment) in the house zone. A timecode cue with no timecode position waits.
sub _tick_position {
	my ($timing, $spec) = @_;
	if ($timing->{'kind'} eq 'wall') {
		my $given = $spec->{'time'};
		if (defined $given && !ref $given && length _text($given)) {
			my $secs = _wall_seconds(_text($given));
			return { error => "the wall time '$given' is not HH:MM or HH:MM:SS" } unless defined $secs;
			return { position => $secs, explicit => 1 };
		}
		my $now = $spec->{'now'};
		$now = _now_ms() unless defined $now && !ref $now && "$now" =~ /^\d+$/;
		my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
		my @t = localtime(int(0 + $now / 1000));
		$restore->() if ref $restore eq 'CODE';
		return { position => $t[2] * 3600 + $t[1] * 60 + $t[0], explicit => 0 };
	}
	my $given = $spec->{'timecode'};
	if (!defined $given || ref $given) {
		return { position => undef };
	}
	if ("$given" =~ /^\d+(?:\.\d+)?$/) {
		return { position => 0 + $given, explicit => 1 };
	}
	my $secs = _timecode_seconds_for(_text($given), $timing->{'fps'} || 25);
	return { error => "the timecode '$given' is not HH:MM:SS, HH:MM:SS:FF or seconds" } unless defined $secs;
	return { position => $secs, explicit => 1 };
}

# The runner tick: advance any show whose next cue is timed by the wall clock
# or a timecode and is due now. A show with no timed cue in its list is skipped
# without reading its state. Returns the fired cues (one per show).
sub stage_show_tick {
	my ($spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	my $names;
	if (defined $spec->{'show'} && !ref $spec->{'show'} && length _text($spec->{'show'})) {
		$names = [ _text($spec->{'show'}) ];
	}
	else {
		my $shows = JawnOS::Stage::Store::stage_show_list();
		$names = [ map { _text($_->{'name'}) }
			grep { ref $_ eq 'HASH' && length _text($_->{'name'}) }
			@{ ref $shows eq 'ARRAY' ? $shows : [] } ];
	}
	my @fired;
	my @clock = ( grep { defined } map { $spec->{$_} } qw(now time timecode) ) ? 1 : 0;
	for my $name ( @{ $names } ) {
		my $show = JawnOS::Stage::Store::stage_show_get($name);
		next unless ref $show eq 'HASH';
		my $cues = ref $show->{'cues'} eq 'ARRAY' ? $show->{'cues'} : [];
		next unless grep { ref $_ eq 'HASH' && (defined $_->{'time'} || defined $_->{'timecode'}) } @{ $cues };
		my $answer = stage_show_go(undef, { %{ $spec }, show => $name, action => 'tick' });
		next unless ref $answer eq 'HASH';
		next unless $answer->{'ok'} && $answer->{'advanced'};
		push @fired, { show => $answer->{'show'}, answer => $answer };
	}
	return \@fired;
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

	unless ($action eq 'go' || $action eq 'back' || $action eq 'jump' || $action eq 'follow' || $action eq 'tick') {
		return {
			ok     => 0,
			show   => $stored_name,
			action => $action,
			total  => $total,
			error  => "unknown show action '$action' (go, back, jump, hold, follow or tick)",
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
	my $followed;
	my $timed;
	my $timed_text;
	if ($action eq 'follow') {
		my $next_index = $state->{'last'} + 1;
		if ($next_index >= $total) {
			return {
				%base, ok => 1, done => 1, at_end => 1,
				last   => $state->{'last'},
				speech => $total ? 'the show is at its end' : 'the show has no cues',
			};
		}
		my $next = ref $cues->[$next_index] eq 'HASH' ? $cues->[$next_index] : {};
		my $due = _follow_seconds($next);
		unless (defined $due) {
			return {
				%base, ok => 1, waiting => 1, manual => 1, next_index => $next_index,
				speech => 'the next cue does not follow the transport',
			};
		}
		my $pos = _follow_position($spec);
		if (my $error = $pos->{'error'}) {
			return { ok => 0, show => $stored_name, action => $action, total => $total, error => $error };
		}
		unless ($pos->{'explicit'} || $pos->{'playing'}) {
			return {
				%base, ok => 1, waiting => 1, playing => 0, next_index => $next_index,
				due_at => $due, position => $pos->{'position'},
				speech => 'the transport is not playing',
			};
		}
		if ($due > $pos->{'position'}) {
			return {
				%base, ok => 1, waiting => 1, next_index => $next_index,
				due_at => $due, position => $pos->{'position'},
				speech => 'the next cue follows at ' . $due . ' seconds',
			};
		}
		$index = $next_index;
		$followed = $due;
	}
	elsif ($action eq 'tick') {
		my $next_index = $state->{'last'} + 1;
		if ($next_index >= $total) {
			return {
				%base, ok => 1, done => 1, at_end => 1,
				last   => $state->{'last'},
				speech => $total ? 'the show is at its end' : 'the show has no cues',
			};
		}
		my $next = ref $cues->[$next_index] eq 'HASH' ? $cues->[$next_index] : {};
		my $timing = _cue_timing($next);
		unless ($timing) {
			return {
				%base, ok => 1, waiting => 1, manual => 1, next_index => $next_index,
				speech => 'the next cue is not timed by the clock or a timecode',
			};
		}
		my $pos = _tick_position($timing, $spec);
		if (my $error = $pos->{'error'}) {
			return { ok => 0, show => $stored_name, action => $action, total => $total, error => $error };
		}
		unless (defined $pos->{'position'}) {
			return {
				%base, ok => 1, waiting => 1, next_index => $next_index,
				due_at => $timing->{'due'}, due_text => $timing->{'text'}, kind => $timing->{'kind'},
				speech => 'no timecode position is supplied',
			};
		}
		if ($timing->{'due'} > $pos->{'position'} + 0.000001) {
			my $label = $timing->{'kind'} eq 'wall' ? 'the wall clock' : 'the timecode';
			return {
				%base, ok => 1, waiting => 1, next_index => $next_index,
				due_at => $timing->{'due'}, due_text => $timing->{'text'}, kind => $timing->{'kind'},
				position => $pos->{'position'},
				speech => "the next cue waits for $label at $timing->{'text'}",
			};
		}
		$index = $next_index;
		$timed = $timing->{'kind'};
		$timed_text = $timing->{'text'};
	}
	elsif ($action eq 'go') {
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
		$speech .= ' following the transport at ' . $followed . ' seconds'
			if defined $followed;
		$speech .= ($timed eq 'wall' ? ' on the wall clock at ' : ' on the timecode at ') . $timed_text
			if defined $timed;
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
	$answer{'followed'} = 1 if defined $followed;
	$answer{'follow_at'} = $followed if defined $followed;
	$answer{'timed'} = $timed if defined $timed;
	$answer{'timed_at'} = $timed_text if defined $timed;
	$answer{'stopped'} = 1 if $stopped;
	return \%answer;
}

1;
