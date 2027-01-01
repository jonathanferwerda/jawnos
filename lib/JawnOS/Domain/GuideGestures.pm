package subs;

# GuideGestures - the house's camera-gesture bindings: one row per catalog
# gesture mapping it to a built-in action or to a typed instruction compiled
# through the Guide's own contract model. The setting is house-wide
# (__president/guide_gestures, device 'all'); a row's compiled JSON is only
# kept for the `guide` action and only when it parses as a JSON object. No
# imagery is stored here.
#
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

use Mojo::JSON qw(decode_json encode_json);

our @GESTURES = qw(Thumb_Up Thumb_Down Wave Middle_Finger A_OK Nod Shake Peace Vulcan Fingers_1 Fingers_3 Fingers_4 Fingers_5 Smile Gasp Point_Head Point_Eyes Point_Mouth Face_Hold);
our %GESTURE_OK = map { $_ => 1 } @GESTURES;
our %ACTION_OK = map { $_ => 1 } qw(none rate_good rate_bad wake close_all yes no guide);
our %GESTURE_DEFAULT = (
	Thumb_Up      => 'rate_good',
	Thumb_Down    => 'rate_bad',
	Wave          => 'wake',
	Middle_Finger => 'close_all',
	A_OK          => 'none',
	Nod           => 'yes',
	Shake         => 'no',
	Peace         => 'none',
	Vulcan        => 'none',
	Fingers_1     => 'none',
	Fingers_3     => 'none',
	Fingers_4     => 'none',
	Fingers_5     => 'none',
	Smile         => 'none',
	Gasp          => 'none',
	Point_Head    => 'none',
	Point_Eyes    => 'none',
	Point_Mouth   => 'none',
	Face_Hold     => 'none',
);

my $SETTING_APP = '__president';
my $SETTING_NAME = 'guide_gestures';
my $TEXT_MAX = 300;
my $COMPILED_MAX = 4000;

sub _guide_gestures_text {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	$text = &subs::text_chars($text) if $_subs_provides->('text_chars');
	$text = "$text";
	$text =~ s/\s+/ /g;
	$text =~ s/^ //;
	$text =~ s/ $//;
	if (length($text) > $TEXT_MAX) {
		$text = substr($text, 0, $TEXT_MAX);
		$text =~ s/ $//;
	}
	return $text;
}

sub _guide_gestures_compiled_ok {
	my ($compiled) = @_;
	return 0 unless defined $compiled && !ref $compiled && length $compiled;
	return 0 if length($compiled) > $COMPILED_MAX;
	my $bytes = $compiled;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	my $parsed = eval { decode_json $bytes };
	return (ref $parsed eq 'HASH') ? 1 : 0;
}

sub _guide_gestures_floor {
	my ($floor) = @_;
	return '' unless defined $floor && !ref $floor && $floor =~ /^\d+(?:\.\d+)?$/;
	return '' if $floor < 0.5 || $floor > 0.75;
	return sprintf('%.2f', $floor);
}

sub _guide_gestures_calib {
	my ($field, $v) = @_;
	my %range = (ext => [0.95, 1.20], raise => [0.03, 0.15], open => [0.20, 0.50], radius => [0.8, 2.5]);
	my $r = $range{$field || ''};
	return '' unless $r && defined $v && !ref $v && $v =~ /^\d+(?:\.\d+)?$/;
	return '' if $v < $r->[0] || $v > $r->[1];
	return sprintf('%.2f', $v);
}

sub _guide_gestures_clean {
	my ($rows) = @_;
	my %by_gesture;
	if (ref $rows eq 'ARRAY') {
		for my $row (@{$rows}) {
			next unless ref $row eq 'HASH';
			my $gesture = $row->{'gesture'};
			my $action  = $row->{'action'};
			next unless defined $gesture && !ref $gesture && $GESTURE_OK{$gesture};
			next unless defined $action && !ref $action && $ACTION_OK{$action};
			next if exists $by_gesture{$gesture};
			my $text = _guide_gestures_text($row->{'text'});
			my $compiled = '';
			if ($action eq 'guide') {
				my $c = $row->{'compiled'};
				$compiled = "$c" if _guide_gestures_compiled_ok($c);
			}
			$by_gesture{$gesture} = {
				gesture  => $gesture,
				action   => $action,
				text     => $text,
				compiled => $compiled,
				floor    => _guide_gestures_floor($row->{'floor'}),
				ext      => _guide_gestures_calib('ext', $row->{'ext'}),
				raise    => _guide_gestures_calib('raise', $row->{'raise'}),
				open     => _guide_gestures_calib('open', $row->{'open'}),
				radius   => _guide_gestures_calib('radius', $row->{'radius'}),
			};
		}
	}
	my @out;
	for my $gesture (@GESTURES) {
		my $row = $by_gesture{$gesture};
		$row ||= {
			gesture  => $gesture,
			action   => $GESTURE_DEFAULT{$gesture},
			text     => '',
			compiled => '',
			floor    => '',
			ext      => '',
			raise    => '',
			open     => '',
			radius   => '',
		};
		$row->{'compiled'} = '' unless $row->{'action'} eq 'guide';
		push @out, $row;
	}
	return \@out;
}

sub guide_gestures_read {
	my $raw = eval { &subs::setting_grabber({ app => $SETTING_APP, setting => $SETTING_NAME, device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => $SETTING_APP, setting => $SETTING_NAME }) }
		unless defined $raw && !ref $raw && length $raw;
	my $rows;
	if (defined $raw && !ref $raw && length $raw) {
		my $bytes = $raw;
		utf8::encode($bytes) if utf8::is_utf8($bytes);
		my $parsed = eval { decode_json $bytes };
		$rows = $parsed if ref $parsed eq 'ARRAY';
	}
	return _guide_gestures_clean($rows);
}

sub guide_gestures_write {
	my ($rows) = @_;
	return 0 unless ref $rows eq 'ARRAY';
	my $clean = _guide_gestures_clean($rows);
	my $json = encode_json($clean);
	my $ok = eval {
		&subs::setting_setter({
			app     => $SETTING_APP,
			setting => $SETTING_NAME,
			device  => 'all',
			value   => $json,
		});
		1;
	};
	return $ok ? 1 : 0;
}

sub guide_gesture_compile {
	my ($instruction) = @_;
	my $text = _guide_gestures_text($instruction);
	return { ok => 0, error => 'type an instruction first' } unless length $text;
	# Fixed phrases compile deterministically to executor verbs, never to a
	# model roll of the dice (the same sentence compiled to close_windows
	# one save and screen_context the next):
	my $norm = lc $text;
	$norm =~ s/\s+/ /g;
	$norm =~ s/[.!]+$//;
	my %exact = (
		'close all windows'   => { action => 'close_windows', all => 1 },
		'close every window'  => { action => 'close_windows', all => 1 },
		'close all the windows' => { action => 'close_windows', all => 1 },
		'close music'         => { action => 'close_windows', app => 'music' },
		'close music app'     => { action => 'close_windows', app => 'music' },
		'close music window'  => { action => 'close_windows', app => 'music' },
		'open music'          => { action => 'open_app', app => 'music' },
		'open music app'      => { action => 'open_app', app => 'music' },
		'open music window'   => { action => 'open_app', app => 'music' },
		'mute toggle'         => { action => 'mute_toggle' },
		'toggle mute'         => { action => 'mute_toggle' },
		'toggle muted'        => { action => 'mute_toggle' },
		'toggle sound'        => { action => 'mute_toggle' },
	);
	if (my $fixed = $exact{$norm}) {
		my $json = eval { encode_json($fixed) };
		return { ok => 1, action => $fixed, compiled => $json }
			if defined $json && length $json;
	}
	require './perl/help.pl' unless defined &help::guide_contract_prompt;
	my $system = eval { help::guide_contract_prompt('guide', '', 'principal', '', 0, undef) };
	$system = '' unless defined $system && !ref $system;
	$system .= "\n\nThis instruction will be saved to a camera gesture. Reply with one JSON action object and nothing else.";
	my $thinking = eval { &subs::ai_role_thinking_effective('help_assistant') };
	my ($reply, $err) = eval {
		&subs::evaluation_model_call_role('help_assistant', $system, $text, $thinking, { json => 1 });
	};
	if (defined $err && length $err) {
		return { ok => 0, error => 'the model is not available' };
	}
	if (!defined $reply || ref $reply || !length $reply) {
		return { ok => 0, error => 'the model returned nothing readable' };
	}
	my $parsed = eval { &subs::json_from_model($reply) };
	return { ok => 0, error => 'the model reply could not be read' } unless ref $parsed eq 'HASH';
	my $action = eval { &subs::guide_contract_normalize($parsed) };
	return { ok => 0, error => 'the model reply could not be read' } unless ref $action eq 'HASH';
	my $name = $action->{'action'};
	return { ok => 0, error => 'the model returned no action' }
		unless defined $name && !ref $name && length $name;
	my $json = eval { encode_json($action) };
	return { ok => 0, error => 'the compiled action is too long' }
		unless defined $json && length $json && length($json) <= $COMPILED_MAX;
	return { ok => 1, action => $action, compiled => $json };
}

sub guide_gesture_bind {
	my ($gesture, $action, $text) = @_;
	return { ok => 0, error => 'unknown gesture' }
		unless defined $gesture && !ref $gesture && $GESTURE_OK{$gesture};
	return { ok => 0, error => 'unknown action' }
		unless defined $action && !ref $action && $ACTION_OK{$action};
	my $clean_text = _guide_gestures_text($text);
	my $compiled = '';
	if ($action eq 'guide') {
		return { ok => 0, error => 'type an instruction for the guide action' }
			unless length $clean_text;
		my $compiled_res = guide_gesture_compile($clean_text);
		return { ok => 0, error => ($compiled_res->{'error'} || 'the instruction could not be compiled') }
			unless ref $compiled_res eq 'HASH' && $compiled_res->{'ok'};
		$compiled = $compiled_res->{'compiled'};
		$compiled = '' unless defined $compiled && !ref $compiled;
		return { ok => 0, error => 'the instruction could not be compiled' }
			unless _guide_gestures_compiled_ok($compiled);
	}
	my $rows = guide_gestures_read();
	my $found = 0;
	for my $row (@{$rows}) {
		next unless $row->{'gesture'} eq $gesture;
		$row->{'action'} = $action;
		$row->{'text'} = $clean_text;
		$row->{'compiled'} = $compiled;
		$found = 1;
	}
	return { ok => 0, error => 'unknown gesture' } unless $found;
	my $out_rows = _guide_gestures_clean($rows);
	my $saved = guide_gestures_write($out_rows);
	return { ok => 0, error => 'the gesture bindings could not be saved' } unless $saved;
	return {
		ok       => 1,
		gesture  => $gesture,
		action   => $action,
		text     => $clean_text,
		compiled => $compiled,
		rows     => $out_rows,
	};
}

# Training: learn this person's confirm floor for one gesture from held
# samples (the browser measures, the domain only bounds and stores). Only
# the floor changes; the row's action, text and compiled action stand.
sub guide_gesture_train_floor {
	my ($gesture, $floor) = @_;
	return { ok => 0, error => 'unknown gesture' }
		unless defined $gesture && !ref $gesture && $GESTURE_OK{$gesture};
	my $clean_floor = _guide_gestures_floor($floor);
	return { ok => 0, error => 'that trained floor is out of range' } unless length $clean_floor;
	my $rows = guide_gestures_read();
	for my $row (@{$rows}) {
		next unless $row->{'gesture'} eq $gesture;
		$row->{'floor'} = $clean_floor;
	}
	my $out_rows = _guide_gestures_clean($rows);
	my $saved = guide_gestures_write($out_rows);
	return { ok => 0, error => 'the trained floor could not be saved' } unless $saved;
	return { ok => 1, gesture => $gesture, floor => $clean_floor, rows => $out_rows };
}

# Training for the landmark gestures: learn this person's thresholds from
# held samples the browser measured (finger-extension ratio, mouth
# raise/open, pointing radius). Only the named fields change.
sub guide_gesture_train_calib {
	my ($gesture, $calib) = @_;
	return { ok => 0, error => 'unknown gesture' }
		unless defined $gesture && !ref $gesture && $GESTURE_OK{$gesture};
	return { ok => 0, error => 'nothing to train' } unless ref $calib eq 'HASH';
	my %clean;
	for my $field (qw(ext raise open radius)) {
		next unless exists $calib->{$field};
		my $v = _guide_gestures_calib($field, $calib->{$field});
		return { ok => 0, error => 'that trained value is out of range' } unless length $v;
		$clean{$field} = $v;
	}
	return { ok => 0, error => 'nothing to train' } unless %clean;
	my $rows = guide_gestures_read();
	for my $row (@{$rows}) {
		next unless $row->{'gesture'} eq $gesture;
		$row->{$_} = $clean{$_} for keys %clean;
	}
	my $out_rows = _guide_gestures_clean($rows);
	my $saved = guide_gestures_write($out_rows);
	return { ok => 0, error => 'the trained values could not be saved' } unless $saved;
	return { ok => 1, gesture => $gesture, calib => \%clean, rows => $out_rows };
}

1;
