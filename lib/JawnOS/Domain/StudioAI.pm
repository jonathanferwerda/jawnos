#!/usr/bin/perl
package subs;

# Studio AI control surface (parent job 00000575, slice 00000576).
#
# The model-facing describe + batched command API for the Studio app. This module
# is the pure safety core: control schema, whole-batch validation, command planning
# and undo planning. It deliberately has no Mojo controller and no live audio-engine
# socket, so the contract is unit-testable without a device. The HTTP actions in
# Controller/manager_misc9.pm decode the JSON batch, call these subs, and apply the
# cleaned plan through JawnOS::Audio::Engine and the existing studio_* validators;
# the engine and the target-specific param validators stay the final authority at
# apply time.
#
# Command shape: every item in a batch is a HASH with `op` plus params. The whole
# batch is validated before anything is applied; one invalid op rejects the batch
# and reports its index. Ranges mirror the controller validators in
# lib/JawnOS/Controller/manager_misc9.pm (studio_transport_fields,
# studio_transport_clips, studio_transport_synth_clips and the take param targets).

use strict;
use warnings;
no warnings 'once';
use utf8;
# The domain layer imports JSON::PP as a namespace, not into `subs`: another
# domain module (Feel.pm) exports encode_json/decode_json into `subs`, and
# relying on that made this file work only when that module happened to be
# loaded (t/535 ran the pending tokens with no subs::encode_json at all).
use JSON::PP ();

# Finite JSON number, exponent allowed; mirrors studio_transport_decimal in the
# controller so the domain layer does not depend on the request object.
sub studio_ai_decimal {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && length $value;
	return undef unless $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	my $n = $value + 0;
	return undef unless $n == $n && abs($n) < 1e308;
	return $n;
}

sub studio_ai_int {
	my ($value) = @_;
	my $n = studio_ai_decimal($value);
	return undef unless defined $n && $n == int($n);
	return int($n);
}

sub studio_ai_bool {
	my ($value) = @_;
	return 0 unless defined $value;
	return 1 if ref $value;
	return 1 if $value =~ /\A\s*(?:1|true|yes|on)\s*\z/i;
	return 0 if $value =~ /\A\s*(?:0|false|no|off)\s*\z/i;
	return undef;
}

# The writable ops the model sees. Keep the ranges in step with manager_misc9.pm.
sub studio_ai_schema {
	return {
		version => 1,
		ops     => {
			transport => {
				desc    => 'Read or change Studio transport: play, stop, seek, tempo, signature, loop and the running plan.',
				actions => [qw(status start stop seek update)],
				params  => {
					action        => { type => 'enum', values => [qw(status start stop seek update)], required => 1 },
					bpm           => { type => 'num', min => 0, exclusive_min => 1, desc => 'tempo, beats per minute, greater than zero' },
					beats_per_bar => { type => 'int', min => 1, max => 32 },
					gain          => { type => 'num', min => 0, max => 1 },
					position      => { type => 'num', min => 0, unit => 'seconds' },
					loop_start    => { type => 'num', min => 0, unit => 'seconds' },
					loop_end      => { type => 'num', min => 0, unit => 'seconds', note => 'when both are set, loop_end must be greater than loop_start' },
				},
				update_requires_one_of => [qw(clips sends master master_values drums synth_clips)],
				note => 'A clips[] or synth_clips.clips[] entry may carry repeat_passes (whole passes from 1 to 128 when loop is on) and mute_windows ([{start,end}] silent spans from the clip start: seconds for clips, beats for synth_clips). GET /manager/studio/companion?key=Eb+major&bass_only=1 returns a synth bass clip in a key to place this way.',
			},
			'param.set' => {
				desc   => 'Set one engine or insert parameter by dotted path for a take target (listen, master or input).',
				params => {
					target => { type => 'enum', values => [qw(listen master input)], required => 1 },
					name   => { type => 'str', required => 1, nonempty => 1, desc => 'dotted engine/insert parameter path, e.g. loop.bars or a pedal id.param' },
					value  => { type => 'any', required => 1 },
					strip  => { type => 'int', min => 0, optional => 1 },
				},
				note => 'Target-specific ranges and names are enforced by studio_listen_param, studio_master_param and studio_input_param and by the engine at apply time.',
			},
			synth => {
				desc    => 'Real-time synth events while the transport owns the output.',
				actions => [qw(note patch all_off routing)],
				params  => {
					action   => { type => 'enum', values => [qw(note patch all_off routing)], required => 1 },
					note     => { type => 'int', min => 0, max => 127, required_for => ['note'] },
					velocity => { type => 'num', min => 0, max => 1, default => 1 },
					on       => { type => 'bool', desc => 'true to press, false to release a note' },
				},
			},
			drums => {
				desc    => 'Audition the studio kit: open the output for pads, hit a voice, or close.',
				actions => [qw(open hit close)],
			},
			'media.generate' => {
				desc   => 'Generate a real audio or video track from a text prompt (job 00000578). Not applied in a command batch: POST /manager/studio/ai/generate starts the job (paid models need confirm=1), poll its status, then adopt imports the result onto a track.',
				params => {
					kind     => { type => 'enum', values => [qw(audio video)], required => 1 },
					prompt   => { type => 'str', required => 1, nonempty => 1, desc => 'what to generate, e.g. a video of a person singing these lyrics down a street' },
					model    => { type => 'str', desc => 'a catalogue model for the kind cap; absent uses the Plat generation setting' },
					duration => { type => 'int', min => 1, max => 120, desc => 'requested seconds where the provider allows it' },
					voice    => { type => 'str', desc => 'speech voice for a TTS audio model' },
				},
			},
		},
	};
}

sub studio_ai_err {
	my ($index, $error) = @_;
	return (defined $index ? "command $index: $error" : $error);
}

# Clean + range-check a transport command. Returns ($error, $clean).
# Arrangement fields on one nested clip (job 00000579): the same ranges the
# controller validators enforce, checked here so a batch is refused before
# anything is applied. $unit names the mute_windows measure in the error.
sub studio_ai_arrangement_error {
	my ($clip, $unit) = @_;
	return 'clip arrangement must be an object' unless ref $clip eq 'HASH';
	if (exists $clip->{repeat_passes} && defined $clip->{repeat_passes}) {
		my $passes = studio_ai_int($clip->{repeat_passes});
		return 'repeat_passes must be a whole number from 1 to 128'
			unless defined $passes && $passes >= 1 && $passes <= 128;
	}
	if (exists $clip->{mute_windows} && defined $clip->{mute_windows}) {
		my $windows = $clip->{mute_windows};
		return 'mute_windows must be an array of {start,end} objects' unless ref $windows eq 'ARRAY';
		return 'a clip may carry at most 32 mute windows' if @{$windows} > 32;
		for my $i (0 .. $#{$windows}) {
			my $w = $windows->[$i];
			return "mute_windows[$i] must be an object with start and end" unless ref $w eq 'HASH';
			my $start = studio_ai_decimal($w->{start});
			my $end   = studio_ai_decimal($w->{end});
			return "mute_windows[$i] needs finite start and end ($unit from the clip start), end greater than start"
				unless defined $start && defined $end && $start >= 0 && $end > $start;
		}
	}
	return undef;
}

sub studio_ai_clean_transport {
	my ($p) = @_;
	return ('transport needs an action', undef) unless ref $p eq 'HASH';
	my $action = $p->{action};
	$action = '' unless defined $action && !ref $action;
	$action = lc $action;
	unless (grep { $_ eq $action } qw(status start stop seek update)) {
		return ('transport action must be one of start, stop, seek, update or status', undef);
	}
	my %c = (op => 'transport', action => $action);

	if (exists $p->{bpm} && length $p->{bpm}) {
		my $bpm = studio_ai_decimal($p->{bpm});
		return ('transport bpm must be a finite number greater than zero', undef)
			unless defined $bpm && $bpm > 0;
		$c{bpm} = $bpm;
	}
	if (exists $p->{beats_per_bar} && length $p->{beats_per_bar}) {
		my $b = studio_ai_int($p->{beats_per_bar});
		return ('transport beats_per_bar must be a whole number from 1 to 32', undef)
			unless defined $b && $b >= 1 && $b <= 32;
		$c{beats_per_bar} = $b;
	}
	if (exists $p->{gain} && length $p->{gain}) {
		my $g = studio_ai_decimal($p->{gain});
		return ('transport gain must be a number from 0 to 1', undef)
			unless defined $g && $g >= 0 && $g <= 1;
		$c{gain} = $g;
	}
	for my $key (qw(position loop_start loop_end)) {
		next unless exists $p->{$key} && length $p->{$key};
		my $n = studio_ai_decimal($p->{$key});
		return ("transport $key must be a finite, non-negative number of seconds", undef)
			unless defined $n && $n >= 0;
		$c{$key} = $n;
	}
	if (defined $c{loop_start} && defined $c{loop_end} && $c{loop_end} <= $c{loop_start}) {
		return ('transport loop_end must be greater than loop_start, or both cleared', undef);
	}
	# seek needs a position; the controller enforces the same.
	if ($action eq 'seek' && !exists $c{position}) {
		return ('seek needs position: seconds on the song timeline', undef);
	}
	# A running-transport update carries a plan change. Scalar-only tempo/gain
	# changes ride engine params (param.set), mirroring studio_transport_fields.
	if ($action eq 'update') {
		my %plan_key = map { $_ => 1 } qw(clips sends master master_values drums synth_clips);
		my $has = 0;
		for my $k (keys %plan_key) { $has = 1 if exists $p->{$k}; }
		unless ($has) {
			return ('update needs clips, sends, master, master_values, drums or synth_clips: the change for the running transport', undef);
		}
		# Pass the complex plan structures through; the controller's
		# studio_transport_fields validates their nested shape and ranges, and
		# the arrangement fields are range-checked here so a bad batch is
		# refused before anything is applied.
		for my $k (qw(clips sends master master_values drums synth_clips)) {
			$c{$k} = $p->{$k} if exists $p->{$k};
		}
		if (ref $c{clips} eq 'ARRAY') {
			for my $clip (@{ $c{clips} }) {
				my $e = studio_ai_arrangement_error($clip, 'seconds');
				return ($e, undef) if defined $e;
			}
		}
		if (ref $c{synth_clips} eq 'HASH' && ref $c{synth_clips}{clips} eq 'ARRAY') {
			for my $clip (@{ $c{synth_clips}{clips} }) {
				my $e = studio_ai_arrangement_error($clip, 'beats');
				return ($e, undef) if defined $e;
			}
		}
	}
	return (undef, \%c);
}

sub studio_ai_clean_param {
	my ($p) = @_;
	return ('param.set needs params', undef) unless ref $p eq 'HASH';
	my $target = $p->{target};
	$target = '' unless defined $target && !ref $target;
	$target = lc $target;
	unless (grep { $_ eq $target } qw(listen master input)) {
		return ('param.set target must be listen, master or input', undef);
	}
	my $name = $p->{name};
	$name = '' unless defined $name && !ref $name;
	$name =~ s/^\s+|\s+\z//g;
	return ('param.set needs a non-empty parameter name', undef) unless length $name;
	return ('param.set needs a value', undef) unless exists $p->{value} && defined $p->{value};

	my %c = (op => 'param.set', target => $target, name => $name, value => $p->{value});
	if (exists $p->{strip} && defined $p->{strip} && length $p->{strip}) {
		my $strip = studio_ai_int($p->{strip});
		return ('strip must be a whole, non-negative number', undef)
			unless defined $strip && $strip >= 0;
		$c{strip} = $strip;
	}
	return (undef, \%c);
}

sub studio_ai_clean_synth {
	my ($p) = @_;
	return ('synth needs params', undef) unless ref $p eq 'HASH';
	my $action = $p->{action};
	$action = '' unless defined $action && !ref $action;
	$action = lc $action;
	unless (grep { $_ eq $action } qw(note patch all_off routing)) {
		return ('synth action must be note, patch, all_off or routing', undef);
	}
	my %c = (op => 'synth', action => $action);
	if ($action eq 'note') {
		my $note = studio_ai_int($p->{note});
		return ('synth note needs a whole number from 0 to 127', undef)
			unless defined $note && $note >= 0 && $note <= 127;
		$c{note} = $note;
		my $velocity = 1;
		if (exists $p->{velocity} && defined $p->{velocity} && length $p->{velocity}) {
			$velocity = studio_ai_decimal($p->{velocity});
			return ('synth velocity must be a number from 0 to 1', undef)
				unless defined $velocity && $velocity >= 0 && $velocity <= 1;
		}
		$c{velocity} = $velocity;
		if (exists $p->{on}) {
			my $on = studio_ai_bool($p->{on});
			return ('synth on must be boolean', undef) unless defined $on;
			$c{on} = $on ? 1 : 0;
		}
	}
	for my $k (qw(patch_json patch routing_json routing)) {
		$c{$k} = $p->{$k} if exists $p->{$k};
	}
	return (undef, \%c);
}

sub studio_ai_clean_drums {
	my ($p) = @_;
	return ('drums needs params', undef) unless ref $p eq 'HASH';
	my $action = $p->{action};
	$action = '' unless defined $action && !ref $action;
	$action = lc $action;
	unless (grep { $_ eq $action } qw(open hit close)) {
		return ('drums action must be open, hit or close', undef);
	}
	my %c = (op => 'drums', action => $action);
	for my $k (qw(drums_json drums master_json master master_values_json master_values)) {
		$c{$k} = $p->{$k} if exists $p->{$k};
	}
	return (undef, \%c);
}

# Clean a media generation request (job 00000578). The catalogue/paid checks
# live in the controller because they read house settings; this is the pure
# shape gate shared by the batch validator and the /ai/generate route.
sub studio_ai_clean_media {
	my ($p) = @_;
	return ('media.generate needs params', undef) unless ref $p eq 'HASH';
	my $kind = lc($p->{kind} // '');
	return ('media.generate kind must be audio or video', undef)
		unless $kind eq 'audio' || $kind eq 'video';
	my $prompt = $p->{prompt};
	$prompt = '' unless defined $prompt && !ref $prompt;
	$prompt =~ s/^\s+|\s+$//g;
	return ('media.generate needs a prompt describing what to generate', undef) unless length $prompt;
	return ('media.generate prompt is too long (2000 characters)', undef) if length $prompt > 2000;
	my %c = (op => 'media.generate', kind => $kind, prompt => $prompt);
	for my $key (qw(model voice)) {
		next unless exists $p->{$key} && defined $p->{$key} && !ref $p->{$key} && length $p->{$key};
		return ("media.generate $key is too long", undef) if length $p->{$key} > 200;
		$c{$key} = $p->{$key};
	}
	if (exists $p->{duration} && defined $p->{duration} && length $p->{duration}) {
		my $d = studio_ai_int($p->{duration});
		return ('media.generate duration must be a whole number from 1 to 120', undef)
			unless defined $d && $d >= 1 && $d <= 120;
		$c{duration} = $d;
	}
	return (undef, \%c);
}

# The model gate for a generation request: a requested model must be in the
# catalogue values for the kind cap; no request means the Plat setting (the
# controller resolves and reports which). $values is the controller-built
# list of catalogue model ids for 'audio-gen' or 'video-gen'.
sub studio_ai_media_model_error {
	my ($kind, $model, $values) = @_;
	return undef unless defined $model && !ref $model && length $model;
	return "unknown $kind generation model '$model'" unless ref $values eq 'ARRAY';
	for my $v (@{$values}) { return undef if defined $v && $v eq $model; }
	return "model '$model' is not an available $kind generation model";
}

sub studio_ai_validate_command {
	my ($cmd) = @_;
	return ('command must be an object', undef) unless ref $cmd eq 'HASH';
	my $op = $cmd->{op};
	$op = '' unless defined $op && !ref $op;
	if ($op eq 'transport') { return studio_ai_clean_transport($cmd); }
	if ($op eq 'param.set') { return studio_ai_clean_param($cmd); }
	if ($op eq 'synth')     { return studio_ai_clean_synth($cmd); }
	if ($op eq 'drums')     { return studio_ai_clean_drums($cmd); }
	if ($op eq 'media.generate') { return studio_ai_clean_media($cmd); }
	return ("unknown studio op '$op': expected transport, param.set, synth, drums or media.generate", undef);
}

# Validate the whole batch before apply. Returns ($error, $plan, $index). On success
# $error is undef and $plan is the arrayref of cleaned commands. On failure $plan is
# undef and $index is the offending batch position (0-based).
sub studio_ai_plan {
	my ($commands) = @_;
	return ('commands must be an array of objects', undef, undef)
		unless ref $commands eq 'ARRAY';
	my @plan;
	for my $i (0 .. $#{$commands}) {
		my ($error, $clean) = studio_ai_validate_command($commands->[$i]);
		if (defined $error) {
			return (studio_ai_err($i, $error), undef, $i);
		}
		push @plan, $clean;
	}
	return (undef, \@plan, undef);
}

# Reverse an applied batch from a captured before-state, best effort. $before is:
#   { transport => { bpm=>.., gain=>.., beats_per_bar=>.., loop_start=>.., loop_end=>.. },
#     params    => { "listen:3:loop.bars" => $old_value, ... } }
# Returns an arrayref of reverse command hashes in apply order (reverse of the batch).
# Ops with no captured prior value have no automatic reverse and are skipped; the
# apply layer reports those as non-undoable.
sub studio_ai_reverse {
	my ($commands, $before) = @_;
	$commands = [] unless ref $commands eq 'ARRAY';
	$before   = {} unless ref $before eq 'HASH';
	my $prior_t = ref $before->{transport} eq 'HASH' ? $before->{transport} : {};
	my $prior_p = ref $before->{params}    eq 'HASH' ? $before->{params}    : {};
	my @reverse;

	for my $cmd (reverse @{$commands}) {
		next unless ref $cmd eq 'HASH';
		my $op = $cmd->{op} // '';

		if ($op eq 'param.set') {
			my $strip = defined $cmd->{strip} ? $cmd->{strip} : '';
			my $key = join(':', $cmd->{target} // '', $strip, $cmd->{name} // '');
			if (exists $prior_p->{$key}) {
				push @reverse, {
					op      => 'param.set',
					target  => $cmd->{target},
					name    => $cmd->{name},
					defined $cmd->{strip} ? (strip => $cmd->{strip}) : (),
					value   => $prior_p->{$key},
				};
			}
		}
		elsif ($op eq 'transport') {
			# Restore the scalar transport fields the batch changed, where the
			# before-state captured them. The apply layer sends these through the
			# same engine path (a running plan restore may also carry master/clips).
			my %restore;
			for my $field (qw(bpm gain beats_per_bar loop_start loop_end)) {
				if (exists $cmd->{$field} && exists $prior_t->{$field}) {
					$restore{$field} = $prior_t->{$field};
				}
			}
			if (%restore) {
				push @reverse, { op => 'transport', action => 'update', %restore };
			}
		}
		# synth/drums are momentary events; their safe reverse is all_off/close,
		# which the apply layer adds when the session is live.
	}
	return \@reverse;
}

# --- proposed batches + server undo tokens (job 00000576 remainder, #645) ----
# A whole-plan replacement (transport update/seek carrying clips, synth_clips or
# drums) overwrites the running arrangement, so it is confirm-gated even when a
# caller applies automatically. Scalars, param.set, synth notes and drums hits
# are the immediate/auto-apply path. Paid media generation (slice #578) keeps
# its own server-side gate in its route.
sub studio_ai_batch_needs_confirm {
	my ($plan) = @_;
	return 0 unless ref $plan eq 'ARRAY';
	for my $cmd (@{$plan}) {
		next unless ref $cmd eq 'HASH';
		return 1 if ($cmd->{op} // '') eq 'media.generate';
		next unless ($cmd->{op} // '') eq 'transport';
		next unless ($cmd->{action} // '') eq 'update' || ($cmd->{action} // '') eq 'seek';
		for my $k (qw(clips synth_clips drums)) {
			return 1 if exists $cmd->{$k};
		}
	}
	return 0;
}

sub studio_ai_pending_root {
	my ($dir) = @_;
	if (defined $dir && length $dir) { return $dir; }
	my $home = eval { &subs::home('~/.president/studio_ai_pending') };
	return (defined $home && length $home) ? $home : '';
}

sub studio_ai_token_ok {
	my ($token) = @_;
	$token = '' unless defined $token && !ref $token;
	return ($token =~ /^stai_[0-9a-f]{16,64}$/) ? $token : '';
}

# Store one pending payload ({kind:"propose"|"undo", ...}) under a fresh token.
# Returns the token, or '' when the store is unwritable (callers then fall back
# to the inline undo ops). Tokens live one hour; get drops expired ones.
sub studio_ai_pending_put {
	my ($payload, $dir) = @_;
	return '' unless ref $payload eq 'HASH';
	my $root = studio_ai_pending_root($dir);
	return '' unless length $root;
	eval { require File::Path; File::Path::make_path($root) };
	return '' unless -d $root;
	require Digest::SHA;
	my $token = 'stai_' . substr(Digest::SHA::sha256_hex(join(':', time, $$, rand, rand)), 0, 32);
	my $data = { %{$payload}, created => time };
	my $json = eval { JSON::PP::encode_json($data) };
	return '' unless defined $json;
	my $path = "$root/$token.json";
	my $tmp  = "$path.$$.tmp";
	return '' unless open(my $fh, '>', $tmp);
	print {$fh} $json;
	close $fh;
	rename($tmp, $path) or return '';
	return $token;
}

sub studio_ai_pending_get {
	my ($token, $dir) = @_;
	$token = studio_ai_token_ok($token);
	return undef unless length $token;
	my $root = studio_ai_pending_root($dir);
	return undef unless length $root;
	my $path = "$root/$token.json";
	return undef unless -f $path;
	my $raw = '';
	if (open(my $fh, '<', $path)) { local $/; $raw = <$fh> // ''; close $fh; }
	my $data = eval { JSON::PP::decode_json($raw) };
	unless (ref $data eq 'HASH') { unlink $path; return undef; }
	my $age = time - ($data->{created} // 0);
	if ($age < 0 || $age > 3600) { unlink $path; return undef; }
	return $data;
}

sub studio_ai_pending_drop {
	my ($token, $dir) = @_;
	$token = studio_ai_token_ok($token);
	return 0 unless length $token;
	my $root = studio_ai_pending_root($dir);
	return 0 unless length $root;
	return unlink("$root/$token.json") ? 1 : 0;
}

# --- embedded Guide chat bridge (job 00000645, for the #580 panel) ----------
# POST /manager/studio/ai/ask mirrors Travel's /travel/ask: bounded question in,
# Guide-role answer out, with the current studio state + control schema as
# context. The model may propose a batch by ending its reply with a line
# "STUDIO_COMMANDS: <json array>"; the server extracts and validates it here
# and the controller stores it as a proposal token — nothing is applied by the
# ask itself. Applying stays with /ai/command (immediate, confirm, or the
# panel's auto-apply confirm), so chat text alone can never move the engine.
sub studio_ai_ask_question {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	my $q = "$text";
	$q =~ s/^\s+|\s+$//g;
	$q =~ s/\s+/ /g;
	return '' unless length $q;
	return substr($q, 0, 2000);
}

# Split a model reply into (answer, commands, error). No marker means a plain
# answer with no proposal; a marker whose JSON does not decode to an array is
# reported, never guessed at.
sub studio_ai_extract_commands {
	my ($text) = @_;
	return ('', undef, 'the studio assistant returned nothing') unless defined $text && !ref $text && length $text;
	my ($answer, $rest) = split(/STUDIO_COMMANDS:\s*/, $text, 2);
	$answer = '' unless defined $answer;
	$answer =~ s/^\s+|\s+$//g;
	$answer =~ s/```.*$//s if $answer =~ /```/ && !length ($rest // '');
	return ($answer, undef, undef) unless defined $rest && length $rest;
	$rest =~ s/^```(?:json)?\s*//;
	$rest =~ s/\s*```.*$//s;
	$rest =~ s/^\s+|\s+$//g;
	my $commands = eval { JSON::PP::decode_json($rest) };
	return ($answer, undef, 'the proposed studio commands were not readable JSON') if $@ || ref $commands ne 'ARRAY';
	return ($answer, $commands, undef);
}

sub studio_ai_ask_system {
	my ($state) = @_;
	$state = {} unless ref $state eq 'HASH';
	my $schema_json = eval { JSON::PP::encode_json(&studio_ai_schema()) } // '{}';
	my $t = ref $state->{transport} eq 'HASH' ? $state->{transport} : {};
	my $tt = ref $t->{transport} eq 'HASH' ? $t->{transport} : {};
	my $song = ref $state->{last_song} eq 'HASH' ? $state->{last_song} : {};
	my $lines = [
		'You are the Studio assistant inside the JawnOS Studio app, helping the musician with the song open in front of them.',
		'Answer helpfully and briefly about the song, its transport, tracks and controls.',
		'You may propose studio control changes only with these ops (schema JSON follows): ' . $schema_json,
		'If you propose a change, end your reply with a final line exactly: STUDIO_COMMANDS: [..json array of command objects..]',
		'The proposal is shown to the musician and applied only after Apply (or their auto-apply setting); say "proposed" not "done".',
		'Song: ' . ($song->{name} // $song->{app} // 'none open'),
		'Engine available: ' . ((ref $state->{engine} eq 'HASH' && $state->{engine}{available}) ? 'yes' : 'no'),
		'Transport: bpm=' . ($tt->{bpm} // '?') . ' gain=' . ($tt->{gain} // '?') . ' position=' . ($tt->{position} // '?'),
	];
	if (ref $state->{chart} eq 'HASH' && length ($state->{chart}{key} // '')) {
		push @{$lines}, 'Note chart key signature: ' . $state->{chart}{key};
	}
	return join("\n", @{$lines});
}

# One panel question. $model is optional: a picker choice from the shared model
# picker, run through the house fallback resolver; empty means the Guide role.
sub studio_ai_ask {
	my ($question, $state, $model) = @_;
	my $q = studio_ai_ask_question($question);
	return { error => 'ask a question about the song first', answer => '' } unless length $q;
	my $role = 'help_assistant';
	my ($primary) = eval { &subs::ai_role_models($role) };
	$model = '' unless defined $model && !ref $model;
	if (!length $model && (!defined $primary || !length $primary)) {
		return { error => 'no Guide model is set', answer => '', role => $role };
	}
	my $system = studio_ai_ask_system($state);
	my $thinking = eval { &subs::ai_role_thinking_effective($role) };
	my @msgs = ({ role => 'system', content => $system }, { role => 'user', content => $q });
	my ($text, $err);
	if (length $model) {
		my ($parts, $perr) = eval { &subs::ai_chat_parts_with_fallback($model, $primary // '', \@msgs, $thinking, $role) };
		if (ref $parts eq 'ARRAY') {
			$text = join '', map { $_->{text} // '' } grep { ($_->{type} // '') eq 'text' } @{$parts};
		}
		$err = $perr || $@;
	}
	else {
		($text, $err) = eval { &subs::ai_chat_role($role, \@msgs, $thinking) };
		$err = $@ if $@;
	}
	my ($answer, $commands, $cerr) = studio_ai_extract_commands($text);
	if ($err || !length $answer) {
		return { error => $err || $cerr || 'the studio assistant returned nothing readable', answer => '', role => $role };
	}
	return { answer => substr($answer, 0, 4000), role => $role, commands => $commands, commands_error => $cerr };
}

1;
