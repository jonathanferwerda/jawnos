package subs;

use strict;
use warnings;
use utf8;
use feature 'signatures';
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(md5_sum);
use Time::Piece;

BEGIN { $INC{"JawnOS/Domain/VoiceFunnel2.pm"} = __FILE__; }
require "JawnOS/Domain/VoiceFunnel.pm" unless $INC{"JawnOS/Domain/VoiceFunnel.pm"};

our $CATALOG;
our %STOP;
our %VF_COMMAND_VERB;
our %VF_NOISE_LEAD;
our %VF_NOTE_TOPIC_STOP;
our %VF_QUERY_LEAD;
our %VOICE_FUNNEL_SYNONYM;
our %voice_funnel_history_generic;
our %voice_funnel_history_not;
our %voice_funnel_history_strip;

sub voice_funnel_appointments_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_appointments_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_appointments_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'appointments', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a studio-shaped question into guide_studio_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the Studio engine and its saved libraries: the last song and the song
# list, the transport's state/position/tempo/loop, the engine's state,
# the (unmeasured) latency line, the effect palette and one effect's
# controls, the saved pedalboards and master racks, and three settings
# with a real read. It declines, so their own lanes keep them: music
# playback, queue, outputs and the player equalizer (music_query and
# the media answer), volume (the sound app), synth presets and patches
# (the Synth panel), bare and named transport (the transport and
# play_music lanes), "load my last song" and measuring the latency
# (the media answer's studio lanes), people, travel and appointment
# shapes, and every command (the staged studio transport and latency
# actions are planned on the Guide screen by studio_intent_plan; an
# effect-control command has no staged action and declines there too).
sub _voice_funnel_studio_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# Volume is the sound app's.
	return undef if $low =~ /\bvolume\b/;
	# The Music player's own shapes: queue, outputs, now playing, and
	# its equalizer preset.
	return undef if $low =~ /\bqueue\b|\boutputs?\b|\bspeakers?\b|\brooms?\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+playing\b/
		|| $low =~ /\bwhat\s+song\s+is\s+(?:this|that|playing)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:this|that)\s+(?:song|track)\b/;
	return undef if $low =~ /\bequali[sz]er\b/ && $low !~ /\bstudio\s+(?:effect|palette|effects?)\b/;
	# The Synth panel owns its presets and patches.
	return undef if $low =~ /\bsynth\b|\bpresets?\b.*\bsynth\b|\bpatches?\b/;
	# Bare or named transport is the transport lane's imperative.
	return undef if $low =~ /^(?:please\s+)?(?:play|pause|resume|stop|toggle|skip|next|previous|prev)\b/;
	return undef if $low =~ /\bplay\b/ && $low !~ /\bplaying\b/;
	# "Load my last song" and measuring the latency are the media
	# answer's own studio lanes.
	return undef if $low =~ /\bload\b.*\blast\s+song\b/;
	return undef if $low =~ /^(?:please\s+)?(?:measure|check|run|test)\b.*\blatency\b/;
	# People, travel and appointment shapes are their own parsers'.
	return undef if $low =~ /\bbirthdays?\b|\broster\b|\bcontacts?\b|\brelationships?\b|\bmy\s+people\b/;
	return undef if $low =~ /\bfixes\b|\bmeasured\s+places\b|\btravel(?:led|ling)\b|\btraveled\b/;
	return undef if $low =~ /\bappointments?\b|\bcalendar\b|\bagenda\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:set|turn|switch|bypass|un-?bypass|add|remove|enable|disable|boost|cut|seek|go|send|route|start|make|change|choose)\b/;
	return undef if $low =~ /\b(?:bypass|un-?bypass|stomp)\b/;
	# Recording, exporting and takes are engine-heavy panel work.
	return undef if $low =~ /\b(?:record|export|bounce|render|takes?|clips?|drums?)\b/
		&& $low !~ /\b(?:saved|pedalboards?|master\s+racks?|transport|engine|latency)\b/;

	# The trigger: an explicit studio word, or one of the saved
	# libraries' own distinctive nouns.
	my $studio = $low =~ /\bstudio\b/ ? 1 : 0;
	my $library = $low =~ /\bpedalboards?\b|\bmaster\s+racks?\b/ ? 1 : 0;
	my $engine_word = $low =~ /\baudio\s+engine\b/ ? 1 : 0;
	return undef unless $studio || $library || $engine_word;

	# Settings state, asked as a question.
	if ($studio && $low =~ /\bchannel\s+count\b/) {
		return { mode => 'setting', setting => 'channel_count' };
	}
	if ($library && $low =~ /\bpedal(?:board)?\s+zoom\b/) {
		return { mode => 'setting', setting => 'pedal_zoom' };
	}
	if ($studio && $low =~ /\blatency\s+hint\b/) {
		return { mode => 'setting', setting => 'latency_hint' };
	}

	# The last song, and the saved song list.
	if ($studio && $low =~ /\blast\s+(?:studio\s+)?song\b/
		|| $low =~ /\bwhat\s+song\s+was\s+(?:open|loaded)\s+last\b.*\bstudio\b/
		|| $low =~ /\bstudio\s+song\s+that\s+was\s+open\s+last\b/) {
		return { mode => 'last_song' };
	}
	if ($studio && ($low =~ /\bstudio\s+songs?\b/ || $low =~ /\bsongs?\b.*\bstudio\b/)
		&& $low !~ /\bhow\s+far\b|\btempo\b|\bbpm\b/) {
		my $q;
		$q = $1 if $low =~ /\b(?:matching|search(?:ing)?\s+for|containing|named)\s+(.+?)$/;
		my $args = { mode => 'songs' };
		$args->{'q'} = $q if defined $q && length $q;
		return $args;
	}

	# The transport: state, position, tempo, signature and loop.
	if ($studio && ($low =~ /\bstudio\s+transport\b/
		|| $low =~ /\btransport\b.*\bstudio\b/
		|| $low =~ /\bhow\s+far\b.*\binto\b.*\bstudio\b/
		|| $low =~ /\b(?:what\s+)?(?:bpm|tempo)\b.*\bstudio\b/
		|| $low =~ /\bstudio\b.*\b(?:bpm|tempo|loop)\b/
		|| $low =~ /\bis\s+(?:the\s+)?studio\s+(?:transport|song)\s+(?:playing|paused|stopped|running)\b/)) {
		return { mode => 'transport' };
	}

	# The latency line (never a measurement: that command declined above).
	if ($studio && $low =~ /\blatency\b/
		&& $low =~ /\b(?:what|how|is|are|stored|delay|round[- ]trip)\b/) {
		return { mode => 'latency' };
	}

	# The engine itself.
	if ($low =~ /\baudio\s+engine\b/
		|| ($studio && $low =~ /\bengine\b/ && $low =~ /\b(?:state|status|running|backend|device|what|which|is)\b/)) {
		return { mode => 'engine' };
	}

	# One effect's controls, by name or place in the palette.
	if ($low =~ /\beffect\s+(?:number\s+)?(\d+)\b/) {
		return { mode => 'effect', index => $1 } if $studio || $library;
	}
	if ($low =~ /\b(first|second|third|fourth|fifth)\s+effect\b/) {
		my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
		return { mode => 'effect', index => $ordinal{$1} } if $studio || $library;
	}
	if ($studio && $low =~ /\bcontrols?\b.*\b(?:effect|pedal)\b/
		|| $low =~ /\b(?:effect|pedal)\s+(?:controls?|knobs?)\b.*\bstudio\b/) {
		my $name;
		$name = $1 if $low =~ /\b(?:the|a|an)\s+([a-z][a-z ]*?)\s+(?:effect\s+)?controls?\b/;
		$name = $1 if !defined $name && $low =~ /\bcontrols?\s+(?:of|for)\s+(?:the\s+)?([a-z][a-z ]*?)(?:\s+effect)?(?:\s+in\s+studio)?$/;
		$name =~ s/^\s+|\s+$//g if defined $name;
		$name = undef if defined $name && $name =~ /^(?:the|a|an|studio|effect)$/;
		my $args = { mode => 'effect' };
		$args->{'name'} = $name if defined $name && length $name;
		return $args;
	}

	# The palette as a list.
	if (($studio && $low =~ /\b(?:effects?|palette|pedals?)\b/)
		&& $low =~ /\b(?:which|what|list|show|available|offer|palette)\b/) {
		return { mode => 'effects' };
	}

	# The saved libraries: one board or rack, or the list.
	if ($low =~ /\bmaster\s+racks?\b/) {
		if ($low =~ /\bmaster\s+rack\s+(?:number\s+)?(\d+)\b/) {
			return { mode => 'rack', index => $1 };
		}
		if ($low =~ /\b(first|second|third|fourth|fifth)\s+(?:master\s+)?rack\b/) {
			my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
			return { mode => 'rack', index => $ordinal{$1} };
		}
		if ($low =~ /\bmaster\s+rack\s+(?:called|named)\s+(.+?)$/
			|| $low =~ /\bwhat(?:'s| is)\s+in\s+(?:the\s+)?(.+?)\s+master\s+rack\b/
			|| $low =~ /\b(?:read|show|list)\b.*\b(.+?)\s+master\s+rack\b/) {
			my $name = $1;
			$name =~ s/^\s+|\s+$//g;
			$name =~ s/^(?:the|a|an|saved)\s+//;
			$name =~ s/\s+(?:chain|effects?)$//;
			return { mode => 'rack', name => $name } if length $name;
		}
		return { mode => 'master_racks' };
	}
	if ($low =~ /\bpedalboards?\b/) {
		if ($low =~ /\bpedalboard\s+(?:number\s+)?(\d+)\b/) {
			return { mode => 'pedalboard', index => $1 };
		}
		if ($low =~ /\b(first|second|third|fourth|fifth)\s+pedalboard\b/) {
			my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
			return { mode => 'pedalboard', index => $ordinal{$1} };
		}
		if ($low =~ /\bpedalboard\s+(?:called|named)\s+(.+?)$/
			|| $low =~ /\bwhat(?:'s| is)\s+in\s+(?:the\s+)?(.+?)\s+pedalboard\b/
			|| $low =~ /\b(?:read|show|list)\b.*\b(.+?)\s+pedalboard\b/) {
			my $name = $1;
			$name =~ s/^\s+|\s+$//g;
			$name =~ s/^(?:the|a|an|saved)\s+//;
			$name =~ s/\s+(?:chain|inserts?)$//;
			return { mode => 'pedalboard', name => $name } if length $name;
		}
		return { mode => 'pedalboards' };
	}

	# The studio as a whole.
	if ($studio && $low =~ /\bstudio\s+(?:status|state|summary)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_studio_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_studio_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_studio_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'studio', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a synth-shaped question into guide_synth_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the Synth preset library: the instruments and their sounds, sounds
# matching words, one named sound, and one named sound's named control
# or all its knobs. It declines, so their own lanes keep them: music
# playback (play, pause, stop, skip, next track, what's playing),
# Studio transport, pedals, routing and recording, volume (the sound
# app), the sound chosen in the open Synth window (window-local state
# with no server source), and every command - choosing a sound or
# turning a knob has no staged synth action, so synth_intent_plan
# declines it on the Guide screen. The synth_query tool still answers
# the shaped forms when the model calls it.
sub _voice_funnel_synth_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[.!?]+\s*$//;
	return undef unless length $low;

	# Volume is the sound app's, never a synth control read here.
	# Stage scenes are the stage lane's, not synth presets.
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bvolume\b/;
	# The Sound panel's own device reading - its outputs, inputs, speakers,
	# microphones, house channels, named sound targets, the house level and
	# the panel's own status - is the sound lane's, not a preset read. A
	# synth question about a named sound or its knobs never carries these
	# device words, so the decline is narrow.
	return undef if $low =~ /\b(?:outputs?|inputs?|speakers?|microphones?|mics?|channels?|house\s+level)\b/;
	return undef if $low =~ /\bsound\s+targets?\b/;
	return undef if $low =~ /\bsound\s+(?:status|setup|overview)\b/;
	# Studio transport, pedals, routing and recording are Studio lanes.
	return undef if $low =~ /\b(?:studio|transport|pedalboards?|pedals?|bounce|mixer|routing|recording|recorded)\b/;
	# Music playback and its library shapes are the music lanes'.
	return undef if $low =~ /\bepisodes?\b|\bqueue\b|\bplaylist\b|\bartist\b|\balbum\b/;
	return undef if $low =~ /^(?:please\s+)?(?:play|pause|resume|stop|toggle|skip|next|previous|prev)\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+playing\b/
		|| $low =~ /\bwhat\s+(?:song|track)\s+is\b/
		|| $low =~ /\bnext\s+(?:song|track)\b/;
	# The open window's chosen sound, octave, arpeggiator, sequencer,
	# mono, glide and MIDI-learn state live in that window; no server
	# source backs a spoken read of them.
	return undef if $low =~ /\bcurrently\s+(?:loaded|selected|chosen|set)\b|\bcurrent\s+(?:preset|sound|patch)\b|\bwhat\s+preset\s+(?:is|am i)\b|\bwhat\s+sound\s+(?:is|am i)\b|\bwhich\s+(?:preset|sound)\s+(?:is|am i)\b/;
	return undef if $low =~ /\b(?:arpeggiator|sequencer|midi\s+learn)\b.*\b(?:on|off|set|speed|rate|pattern|octaves?|playing)\b/
		&& $low !~ /\b(?:how many|list|show|which|what sounds|what presets)\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:set|turn|switch|change|load|select|choose|use|make|put|raise|lower|boost|cut|enable|disable)\b/;

	my $clean_name = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/\s+(?:please|now|today)$//;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^(?:the\s+)//;
		$v =~ s/\s+(?:synth\s+)?(?:preset|sound|patch)$//;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $control_word = '(?:filter\s+(?:cutoff|envelope|env|attack|decay|sustain|release|type|q)|oscillator\s+[12]\s+detune|osc[12]\s+detune|lfo\s+(?:rate|pitch|cutoff|speed)|cutoff|resonance|attack|decay|sustain|release|detune|drive|transpose|damping|brightness|waveform|voices?)';

	# One named sound's named control, asked as a reading.
	if ($low =~ /\b($control_word)\b.*\b(?:of|for|in|on)\s+(.+?)$/) {
		my $control = $1;
		my $name = $clean_name->($2);
		return { mode => 'control', control => $control, name => $name } if length $name;
	}
	if ($low =~ /\b(?:what(?:'s| is)|the)\s+($control_word)\b.*\b(?:of|for|in|on)\s+(.+?)$/) {
		my $control = $1;
		my $name = $clean_name->($2);
		return { mode => 'control', control => $control, name => $name } if length $name;
	}
	# All of one sound's knob values.
	if ($low =~ /\b(?:knobs?|all values|control values)\b.*\b(?:of|for)\s+(.+?)$/) {
		my $name = $clean_name->($1);
		return { mode => 'controls', name => $name } if length $name;
	}
	# One sound's counts over the library.
	if ($low =~ /\bhow\s+many\s+(?:synth\s+)?(?:sounds?|presets?|instruments?|families)\b/) {
		return { mode => 'counts' };
	}
	# The instruments themselves.
	if ($low =~ /\bsynth\b.*\b(?:instruments?|families)\b/
		|| ($low =~ /\b(?:which|what|list|show)\b.*\binstruments?\b/ && $low =~ /\bsynth\b/)) {
		return { mode => 'families' };
	}
	# One instrument's sounds.
	if ($low =~ /\b(?:sounds?|presets?)\s+(?:are\s+there\s+|are\s+|is\s+)?(?:in|under|of)\s+(?:the\s+)?(.+?)(?:\s+(?:family|instrument))?$/
		|| $low =~ /\bwhat\s+(?:sounds?|presets?)\s+does\s+(.+?)\s+have\b/
		|| $low =~ /\b(.+?)\s+(?:family|instrument)\b.*\b(?:sounds?|presets?)\b/) {
		my $name = $clean_name->($1);
		return { mode => 'family', family => $name } if length $name && $name !~ /^(?:synth|the synth)$/;
	}
	# Sounds matching words.
	if ($low =~ /\b(?:find|search(?:\s+for)?|looking\s+for)\b.*?\b(?:presets?|sounds?)\s+(?:called\s+|named\s+|matching\s+|for\s+|like\s+)?(.+?)$/
		|| $low =~ /\b(?:presets?|sounds?)\s+(?:called|named|matching)\s+(.+?)$/) {
		my $q = $clean_name->($1);
		$q =~ s/^(?:a\s+|an\s+|the\s+)//;
		return { mode => 'presets', q => $q } if length $q;
	}
	# One named sound read whole.
	if ($low =~ /\bwhat\s+does\s+(.+?)\s+sound\s+like\b/) {
		my $name = $clean_name->($1);
		return { mode => 'preset', name => $name } if length $name;
	}
	if ($low =~ /\b(?:tell\s+me\s+about|describe|read|what\s+is|what(?:'s))\s+(?:the\s+)?(.+?)(?:\s+(?:synth\s+)?(?:preset|sound|patch))?$/) {
		my $name = $clean_name->($1);
		$name =~ s/\s+sounds?$//;
		return { mode => 'preset', name => $name }
			if length $name && $low =~ /\b(?:synth|preset|sound|patch)\b/
			&& $name !~ /^(?:the\s+)?synth$/ && $name !~ /^in\b/ && $name !~ /\blibrary\b/
			&& $name !~ /\b(?:sounds|presets) (?:are|in|does)\b/;
	}
	# The sounds as a list, and the library as a whole.
	if ($low =~ /\b(?:list|show)\b.*\b(?:synth\s+)?(?:presets?|sounds?)\b/
		|| $low =~ /\bwhat\s+(?:presets?|sounds?)\s+(?:are\s+)?(?:there|in the synth)\b/) {
		return { mode => 'presets' };
	}
	if ($low =~ /\bsynth\s+(?:library|status|summary)\b/
		|| $low =~ /\b(?:library|status|summary)\b.*\bsynth\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_synth_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_synth_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_synth_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'synth', mode => $params->{'mode'}, speech => $r->{'speech'} };
}


# Turn a phone-shaped question into guide_phone_answer arguments, or undef
# when the shape does not settle. The decline list is deliberate:
# - chat/text shapes stay with the chat lane (its sibling subagent owns
#   texting): send/text/message/chat/sms words decline here;
# - who-a-person-is shapes stay with People/person: "who is X", the roster,
#   contacts and my people decline - a person named in a calls-from/by
#   shape is used only to find their number through the phone's own
#   contact helper inside guide_phone_answer;
# - last-saw shapes stay history's: "when did I last talk/call X";
# - commands never become reads: dial/call/ring/turn on screening/arm/
#   block/hang up stay with the staged phone actions and
#   help::phone_intent_plan. This parser only reads, and never places a
#   call.
# Claimed: recent calls, who called, the call log, missed calls, callers
# still waiting for a call back, voicemail, screened calls and the words a
# caller left, the screening switch's state, whether a call is up now, and
# calls from a named person or number.
sub _voice_funnel_phone_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# Chat texting is the chat lane's, not a phone read.
	return undef if $low =~ /\b(?:send|sent)\b.*\b(?:text|message|sms|chat)\b/
		|| $low =~ /\b(?:text|message|chat)\s+(?:to\s+)?[a-z0-9+]/ && $low !~ /\bvoicemail\b/
		|| $low =~ /\bsms\b/;
	# People owns who a person is; a phone lookup by name is only the
	# calls-from shape below, which names no who-is question.
	return undef if $low =~ /\bwho\s+(?:is|are)\b(?!\s+waiting\b)/
		|| $low =~ /\broster\b|\bcontacts?\b|\bmy\s+people\b|\brelationships?\b/;
	# Devices waiting to join the house are the Security lane's, not
	# callers waiting for a call back.
	return undef if $low =~ /\bwaiting\s+to\s+join\b/;
	# History keeps last-saw / talked shapes.
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+last\b/
		|| $low =~ /\blast\s+(?:saw|seen|talk(?:ed)?(?:\s+to)?|spoke|call(?:ed)?)\b.*\b(?:when|how long)\b/
		|| $low =~ /\bhow\s+many\s+times\b.*\bcall/;
	# Other panels' shapes.
	return undef if $low =~ /\b(?:weather|forecast|temperature|rain)\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|notes?|tasks?|headlines?)\b/;
	return undef if $low =~ /\bphotos?\b|\bappointments?\b|\bmeetings?\b|\bbirthdays?\b/;
	# Commands never become reads here. The screening-state question is a
	# read and is claimed below before this decline can see it.
	my $screening_read = $low =~ /\bcall\s+screening\b/
		&& $low =~ /^\s*(?:is|are|was|were|what|how)\b/;
	return undef if !$screening_read
		&& $low =~ /^(?:please\s+)?(?:call|dial|ring|phone|send|turn|switch|start|stop|enable|disable|arm|block|unblock|hang\s+up|answer|reject|connect|route)\b/;

	# The trigger shapes, each settling on one read mode.
	# Callers still waiting for a call back.
	if ($low =~ /\bwaiting\b.*\bcall\s*back\b|\bwaiting\b.*\bcallback\b/
		|| $low =~ /\bwho\s+is\s+waiting\b/) {
		return { mode => 'waiting' };
	}
	# The screening switch's state.
	if ($low =~ /\bcall\s+screening\b/ || $low =~ /\bis\s+screening\s+(?:on|off)\b/) {
		return { mode => 'screening' };
	}
	# Whether a call is up now.
	if ($low =~ /\bam\s+(?:i|we)\s+on\s+a\s+call\b/
		|| $low =~ /\bwho\s+am\s+(?:i|we)\s+talking\s+to\s+now\b/
		|| $low =~ /\btalking\s+now\b/
		|| $low =~ /\bcall\s+(?:up|ongoing|in\s+progress)\b/
		|| $low =~ /\bis\s+anyone\s+on\s+a\s+call\b/) {
		return { mode => 'current' };
	}
	# Screened calls and the words their callers left.
	if ($low =~ /\bscreened\s+calls?\b/
		|| $low =~ /\bwhat\s+did\s+the\s+caller\s+(?:say|said)\b/
		|| $low =~ /\bcaller'?s?\s+(?:words|saying)\b/) {
		return { mode => 'screened' };
	}
	# Voicemail.
	if ($low =~ /\bvoicemails?\b/) {
		return { mode => 'voicemail' };
	}
	# Missed calls, listed or counted.
	if ($low =~ /\bmissed\s+calls?\b/ || $low =~ /\bunanswered\s+calls?\b/) {
		return { mode => 'counts' } if $low =~ /\bhow\s+many\b/;
		return { mode => 'missed' };
	}
	if ($low =~ /\bhow\s+many\s+calls?\b/) {
		return { mode => 'counts' };
	}
	# Calls by a person or a number.
	my $args = {};
	my $digits;
	$digits = $1 if $low =~ /(\+?1?[\s().-]*\d[\d\s().-]{6,}\d)\s*$/;
	$digits = undef unless defined $digits && $digits =~ /\d/;
	if (defined $digits) {
		my $clean = $digits;
		$clean =~ s/\D+//g;
		$args->{'number'} = $clean if length $clean >= 7;
	}
	if (!length($args->{'number'} // '') && $low =~ /\bcalls?\s+(?:from|by|with)\s+(.+?)\s*$/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		$who =~ s/\s+(?:today|yesterday|tonight|this\s+week|last\s+week)$//;
		if (length $who && $who !~ /^(?:today|yesterday|missed|voicemail)$/
			&& $low !~ /\bhow\s+many\s+times\b/) {
			$args->{'person'} = $who;
		}
	}
	if (length($args->{'person'} // '') || length($args->{'number'} // '')) {
		return { mode => 'search', %{ $args } };
	}
	# Recent calls, who called, and the call log itself.
	if ($low =~ /\brecent\s+calls?\b/
		|| $low =~ /\bwho\s+called\b/
		|| $low =~ /\bcall\s+log\b/
		|| $low =~ /\blast\s+calls?\b/
		|| $low =~ /^\s*(?:list|show|read|check)\b.*\bcalls?\b/) {
		return { mode => 'recent' };
	}
	return undef;
}

sub voice_funnel_phone_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_phone_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_phone_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'phone_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a chat-shaped question into guide_chat_answer arguments, or undef
# when the shape does not settle. Its decline list is the boundaries:
# - email: any e-mail/inbox/mailbox/letter shape stays email_query's;
# - pen: pen, persona, character and room shapes stay pen's (the Chat
#   panel's Rooms/dial sections are not this tool's conversations);
# - phone calls: call/called/calling/dial/voicemail/ring shapes stay
#   phone's - a "text" is chat, a "call" never is;
# - who-is-person: who is X, what's X's phone/birthday, how old - the
#   person and history tools keep those, even with a name in them;
# - history last-saw and people roster/birthday shapes;
# - every command: send/text X saying..., read X's texts aloud (on/off),
#   mark... - writes stay with chat_intent_plan's staged actions;
# - a bare "what did X send me" with no chat/text/message word anywhere:
#   the channel is ambiguous, so it declines rather than guessing chat.
# Claimed: chats/conversations/messages/texts questions naming a list,
# the latest, unread counts, a word search, one conversation with a named
# person read whole, "what did X send/say ... by chat/text", and whether
# a named person's texts are read aloud.
sub _voice_funnel_chat_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# (The word "email" in the person name Email Test is not the email lane.)
	return undef if $low =~ /\be-?mails?\b(?!\s+test\b)|\binbox\b|\bmailbox\b|\bletters?\b/;
	return undef if $low =~ /\bpen\b|\bpersona\b|\bpersonas\b|\bcharacters?\b|\brooms?\b/;
	return undef if $low =~ /\bvoicemail\b|\bphone\s+call\b|\bcall(?:ed|ing|s)?\b.*\b(?:him|her|them|phone)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:call|dial|ring)\b/;
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+(?:last|call)\b|\blast\s+(?:saw|seen|spoke|talk(?:ed)?)\b/;
	return undef if $low =~ /\bwho\s+is\b|\bwho\s+was\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+.+?'s\s+(?:phone|number|birthday|email|age)\b/;
	return undef if $low =~ /\bhow\s+old\s+is\b|\bbirthdays?\b|\broster\b|\brelationship\b/;
	return undef if $low =~ /\bwhat\s+(?:do|have)\s+(?:i|we)\s+(?:have|got)\b.*\b(?:today|tomorrow)\b/;
	return undef if $low =~ /\b(?:weather|forecast|temperature|rain|steps|weight)\b/;
	return undef if $low =~ /\b(?:my|our)\s+(?:notes?|tasks?)\b|\bappointments?\s+(?:today|tomorrow)\b/;
	return undef if $low =~ /\b(?:photos?|pictures?|gallery|albums?|songs?|music|singers?)\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:send|text|message)\b.*\b(?:saying|say|that\s+says)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:send|text|message)\s+(?:a\s+|an\s+|the\s+)?(?:chat|text|message|sms)\b/;
	return undef if $low =~ /\bread\b.*\btexts?\s+aloud\b|\btexts?\s+aloud\b.*\b(?:on|off|when)\b|\bturn\s+(?:on|off)\b.*\baloud\b/;
	return undef if $low =~ /^(?:please\s+)?(?:stop|start|turn|don'?t|do\s+not)\b.*\baloud\b/;
	return undef if $low =~ /\breading\b.*\btexts?\s+aloud\b/ && $low !~ /^(?:are|is|whose|what)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:mark|delete|remove|clear)\b.*\b(?:chat|chats|messages?|texts?)\b/;

	# The read-aloud state question is a read, with or without a person.
	if ($low =~ /\btexts?\b[^.]*\baloud\b|\baloud\b.*\btexts?\b|\bread\s+aloud\b/) {
		my $person;
		$person = $1 if $low =~ /\b(?:are|is)\s+(.+?)'s\s+(?:incoming\s+)?texts?\s+(?:read\s+)?aloud\b/;
		$person = $1 if !defined $person && $low =~ /\b(?:does|do)\s+(?:i|we)\s+read\s+(.+?)'s\s+texts?\s+aloud\b/;
		my $args = { mode => 'read_aloud' };
		if (defined $person && length $person) {
			$person =~ s/^(?:the\s+)//;
			$args->{'person'} = $person;
		}
		return $args;
	}

	my $has_chat_word = $low =~ /\b(?:chats?|conversations?|texts?|messages?|sms)\b/ ? 1 : 0;

	# "what did X send/say me by chat" - chat context must settle it.
	my $person;
	if ($low =~ /\bwhat\s+(?:did|has|have)\s+(.+?)\s+(?:send|say|text|message|write)\b/) {
		return undef unless $has_chat_word;
		$person = $1;
		$person =~ s/^(?:the\s+)//;
		$person =~ s/\s+(?:to\s+)?(?:me|us)$//;
		return { mode => 'person', person => $person };
	}
	if ($low =~ /\b(?:anything|what)\s+(?:did|has)\s+(.+?)\s+(?:send|say)\s+(?:me|us)\b/) {
		return undef unless $has_chat_word;
		$person = $1;
		$person =~ s/^(?:the\s+)//;
		return { mode => 'person', person => $person };
	}

	# Word search over chats.
	if ($low =~ /\bsearch\b.*\b(?:chats?|conversations?|texts?|messages?)\b/
		|| $low =~ /\bfind\b.*\b(?:chats?|messages?|texts?)\b.*\b(?:about|mentioning|saying|for)\b/
		|| $low =~ /\bwhich\s+(?:chat|message|text)\b.*\b(?:mentions?|says?|about)\b/) {
		my $q;
		$q = $1 if $low =~ /\b(?:search|find)\b.*?\b(?:for|about|mentioning|saying)\s+(.+?)$/;
		$q = $1 if !defined $q && $low =~ /\b(?:mentions?|says?|about)\s+(.+?)$/;
		return undef unless defined $q && length $q;
		$q =~ s/^(?:the\s+words?\s+)//;
		$q =~ s/\s+in\s+(?:my\s+|the\s+)?(?:chats?|texts?|messages?|conversations?)\s*$//;
		$q =~ s/\s+(?:by|in|on)\s+(?:chat|text|sms)\s*$//;
		return undef unless length $q;
		return { mode => 'search', q => $q };
	}

	# Unread.
	if ($low =~ /\bunread\s+(?:chats?|conversations?|messages?|texts?)\b/
		|| $low =~ /\bhow\s+many\s+unread\b.*\b(?:chats?|messages?|texts?)\b/) {
		my $args = { mode => 'unread' };
		if ($low =~ /\bwith\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
			my $who = $1;
			$who =~ s/^(?:the\s+)//;
			$args->{'person'} = $who if length $who && $who !~ /^(?:unread|any|a|the)$/;
		}
		return $args;
	}

	# Counts.
	if ($low =~ /\bhow\s+many\s+(?:chats?|conversations?|messages?|texts?)\b/
		|| $low =~ /\bchats?\s+counts?\b/) {
		return { mode => 'counts' };
	}

	# One conversation with a named person, read whole.
	if ($low =~ /\bread\b.*\b(?:chat|conversation)\b.*\bwith\b\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		return { mode => 'read', person => $who } if length $who;
	}
	if ($low =~ /\b(?:chat|conversation|thread)\s+with\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		return { mode => 'person', person => $who } if length $who;
	}
	if ($low =~ /\bchats?\s+with\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		return { mode => 'person', person => $who } if length $who;
	}

	# The latest chat/message/text, overall or with/from a person.
	if ($low =~ /\blatest\s+(?:chat|message|text|conversation)\b/) {
		my $args = { mode => 'latest' };
		my $who;
		$who = $1 if $low =~ /\bwith\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/;
		$who = $1 if !defined $who && $low =~ /\bfrom\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/;
		if (defined $who && length $who) {
			$who =~ s/^(?:the\s+)//;
			$args->{'person'} = $who;
		}
		return $args;
	}

	# The conversation list.
	if ($low =~ /\b(?:list|show|read)\b.*\b(?:chats?|conversations?)\b/
		|| $low =~ /\bmy\s+(?:chats?|conversations?|recent\s+chats?|recent\s+conversations?)\b/
		|| $low =~ /\brecent\s+(?:chats?|conversations?)\b/
		|| $low =~ /\bwhat\s+chats?\b.*\b(?:have\s+i|do\s+i)\b/) {
		return { mode => 'list' };
	}
	return undef;
}

sub voice_funnel_chat_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_chat_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_chat_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'chat', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an embedded-shaped question into guide_embedded_answer arguments, or
# undef when the shape does not settle. Its decline list is the boundaries:
# - host battery: laptop/computer/phone/this-machine battery shapes (and a
#   bare battery question with no board word) stay the power app's - this
#   tool reads watches, decks and boards;
# - house rooms: temperature/climate/humidity/lights shapes stay the house
#   app's - the rooms guessed here are only the grids a watch or deck shows;
# - people presence: who/where-is-X, is-X-home and last-saw shapes stay
#   people's and travel's, with or without an online word;
# - every command: turn the flashlight on, start an NFC scan, set a room
#   count, pair a device - writes stay with embedded_intent_plan's staged
#   actions, and firmware sends decline there outright (status only here);
# - a bare "is it online / how is its battery" with no board word: the
#   device does not settle, so it declines rather than guessing.
# Claimed: board/watch/deck/pico battery (one named, all, or the lowest),
# online presence of a named board, room counts, firmware status, the
# honest no-state answers for the torch and NFC, and board lists/counts.
sub _voice_funnel_embedded_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	my $has_board_word = $low =~ /\b(?:watch|watches|deck|decks|teletype|boards?|pico|microcontroller|firmware|ota)\b/ ? 1 : 0;

	# --- declines: the neighbours' exact shapes, first ---
	# Paired devices are the Security panel's roster, not boards.
	# The Stage panel's scenes and its device registry are the stage lane's,
	# not embedded boards ("list my stage devices" must not read as boards).
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bpaired\s+devices?\b|\bdevices?\s+(?:is|are)\s+paired\b|\bis\s+.+?\s+paired\b/;
	return undef if $low =~ /\b(?:laptop|computer|desktop)\b.*\bbattery\b|\bbattery\b.*\b(?:laptop|computer|desktop)\b/;
	return undef if $low =~ /\bphone'?s?\s+battery\b|\b(?:my|the)\s+(?:laptop'?s?|computer'?s?|phone'?s?)\s+battery\b/;
	return undef if $low =~ /\bthis\s+(?:machine|computer|pc|laptop)\b.*\bbattery\b/;
	return undef if $low =~ /\b(?:temperature|degrees?|climate|humidity|thermostat)\b/;
	return undef if $low =~ /\blights?\b.*\b(?:room|kitchen|bedroom|hall|house)\b|\broom\s+lights?\b/;
	return undef if $low =~ /\bwho\s+is\b|\bwhere\s+is\b|\bwho'?s\s+(?:home|online|there|awake)\b/;
	return undef if $low =~ /\bis\s+(?!the\s+(?:watch|deck|board|pico|teletype)\b).+\bhome\b/;
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+(?:last|see|last\s+see)\b|\blast\s+(?:saw|seen)\b/;
	return undef if $low =~ /\bhow\s+old\s+is\b|\bbirthdays?\b|\broster\b/;
	return undef if $low =~ /\bweather|forecast|my\s+(?:notes?|tasks?)\b|\bappointments?\s+(?:today|tomorrow)\b/;
	# Commands never become reads here, and a firmware send never becomes
	# anything here: status questions claim ota below, sends decline.
	return undef if $low =~ /\b(?:update|upgrade|flash|install|push|send)\b[^.]*\b(?:firmware|ota)\b/;
	return undef if $low =~ /\b(?:firmware|ota)\b[^.]*\b(?:update|upgrade|flash|install|push|send)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:can\s+you\s+|could\s+you\s+|would\s+you\s+)?(?:turn|switch|set|send|update|upgrade|install|flash|push|pair|start|stop|put|enable|disable|restart|reboot)\b/;
	return undef if $low =~ /\b(?:turn|switch|set)\b[^.]*\b(?:flashlight|torch|nfc|rooms?)\b.*\b(?:on|off)\b|\bset\b[^.]*\bshow\s+\d+\s+rooms?\b/;

	my $clean_name = sub {
		my ($n) = @_;
		return undef unless defined $n;
		$n =~ s/^\s+|\s+$//g;
		$n =~ s/^(?:the|my)\s+//;
		$n =~ s/^(?:is|are|was|were|does|do|what|how|which)\s+//;
		$n =~ s/\s+(?:battery|online|firmware|ota|show|shows|have|has|running|on|off|awake|up|there)\s*$//;
		$n =~ s/\s+(?:please|now)\s*$//;
		$n =~ s/^\s+|\s+$//g;
		return length $n ? $n : undef;
	};

	# The torch and NFC hold no state to read; a state question settles on
	# the honest answer, a command declined above.
	if ($low =~ /\b(?:flashlight|flash\s+light|torch)\b/) {
		return { mode => 'flashlight' };
	}
	if ($low =~ /\bnfc\b/) {
		return { mode => 'nfc' };
	}

	# Firmware status, never a send (sends declined above).
	if ($low =~ /\b(?:firmware|ota)\b/) {
		my $name;
		$name = $1 if $low =~ /\b(?:is|does)\s+(.+?)'s\s+(?:firmware|ota)\b/;
		$name = $1 if !defined $name && $low =~ /\b(?:firmware|ota)\s+(?:on|for|of)\s+(.+?)$/;
		$name = $1 if !defined $name && $low =~ /\b(.+?)(?:'s)?\s+(?:firmware|ota)\b/;
		$name = $clean_name->($name);
		my $args = { mode => 'ota' };
		$args->{'name'} = $name if defined $name && $name !~ /^(?:the|my|what|which|is|does)$/;
		return $args;
	}
	if ($low =~ /\bwhat\s+version\b|\bwhich\s+version\b|\bup\s+to\s+date\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\b(?:is|does)\s+(.+?)\s+(?:running|on)\b/;
		$name = $1 if !defined $name && $low =~ /\bversion\s+(?:is|of|on)\s+(?:the\s+|my\s+)?(.+?)(?:\s+running)?$/;
		$name = $clean_name->($name);
		my $args = { mode => 'ota' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# How many rooms a watch or deck shows (the room grids, not house rooms).
	if ($low =~ /\bhow\s+many\s+rooms?\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\b(?:does|do|is|are)\s+(.+?)\s+show\b/;
		$name = $1 if !defined $name && $low =~ /\bon\s+(.+?)(?:\s+show.*|$)/;
		$name = $1 if !defined $name && $low =~ /\brooms?\s+(?:on|for)\s+(.+?)$/;
		$name = $clean_name->($name);
		my $args = { mode => 'rooms' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# Battery: the lowest, one named board, or every battery reading.
	if ($low =~ /\blowest\s+battery\b|\bwhich\b.*\blowest\b.*\bbattery\b|\bmost\s+flat\b/) {
		return { mode => 'lowest' };
	}
	if ($low =~ /\bbatter(?:y|ies)\b|\bcharge\s+left\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\b(.+?)'s\s+battery\b/;
		$name = $1 if !defined $name && $low =~ /\bbattery\s+(?:of|in|on|for)\s+(.+?)$/;
		$name = $1 if !defined $name && $low =~ /\b(?:does|do|is|has|have)\s+(?:the\s+|my\s+)?(.+?)\s+(?:have|has)\b/;
		$name = $1 if !defined $name && $low =~ /\bbattery\s+(?:is\s+)?(?:on\s+)?(?:the\s+|my\s+)?(.+?)$/;
		$name = $clean_name->($name);
		$name = undef if defined $name && ($name =~ /^(?:the\s+)?(?:watch|deck|board|pico|teletype)$/ || $name =~ /^(?:what|which|how|is|does)$/);
		my $args = { mode => 'battery' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# Presence: a named board online, or which boards are online.
	if ($low =~ /\bonline\b|\bawake\b|\breachable\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\bis\s+(.+?)\s+(?:online|awake|reachable|there|up)\b/;
		$name = $clean_name->($name);
		$name = undef if defined $name && $name =~ /^(?:any|anyone|anybody|everyone|everybody|all)$/;
		my $args = { mode => 'presence' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# Board lists and counts.
	if ($low =~ /\bhow\s+many\s+(?:boards?|watches|decks?|devices?)\b/) {
		return { mode => 'counts' };
	}
	if (($low =~ /\b(?:list|show|display)\b.*\b(?:boards?|watches|decks?|devices?)\b/)
		|| $low =~ /\bmy\s+(?:boards?|watches|decks?)\b/
		|| $low =~ /\bwhat\s+(?:boards?|watches|decks?)\b.*\b(?:have\s+i|do\s+i)\b/) {
		return { mode => 'list' };
	}
	if ($low =~ /\b(?:board|watch|deck|pico|device)\s+status\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_embedded_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_embedded_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_embedded_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'embedded', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a folders-shaped question into guide_folders_answer arguments, or
# undef when the shape does not settle. Declines, first:
# - gallery and music media shapes (photos, pictures, albums, songs,
#   tracks, playing music): those private apps have their own tools and
#   this sibling phase, and a "music folder" question stays theirs;
# - file-sealing business: seal/unseal/encrypt/decrypt/reseal/shred as a
#   verb stays with the Folders window's own commands (a "sealed file"
#   named in a listing question is still a listing);
# - office documents: spreadsheet/slides/writer shapes, and a document
#   question that is not plainly a folder listing, stay office_query's;
# - every command: create/delete/remove/move/rename/copy/archive/cancel/
#   stop/open shapes. There is no staged folders write action (job, queue
#   and space are reads), so no command is invented here;
# - the locked state: when subs::private_reachable_now() together with
#   subs::private_revealed($device) is not open, this parser declines even
#   a plainly folders-shaped question, leaving the spoken locked answer to
#   the tool when the model calls it. It never answers data while locked.
# Claimed: a job by id, the waiting queue, recent jobs, free space here or
# on a named machine, one home folder's listing, and a folders status.
sub _voice_funnel_folders_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' and every command shape, first ---
	# The IDE panel's root, unfolded folders, open tabs and file counts are
	# the ide lane's, not a home folder listing (the IDE seam).
	return undef if $low =~ /\bide\b|\beditor\b|\btree\b|\bunfolded\b|\bopen\s+tabs?\b|\btabs?\s+(?:are\s+)?open\b/;
	return undef if $low =~ /\b(?:gallery|photos?|pictures?|albums?)\b/;
	return undef if $low =~ /\b(?:music|songs?|tracks?|singers?|now\s+playing)\b|\bplay\s+(?:music|a\s+song|some\s+music)\b/;
	return undef if $low =~ /\b(?:seal|unseal|encrypt|decrypt|reseal|shred)\b/;
	return undef if $low =~ /\b(?:office|spreadsheets?|slides?)\b/;
	return undef if $low =~ /\bdocuments?\b/ && $low !~ /\bdocuments?\s+folder\b|\bfolder\b.*\bdocuments?\b|\bfiles?\s+in\s+(?:the\s+)?documents?\b|\bcontents?\s+of\s+(?:the\s+)?documents?\b|\bin\s+(?:the\s+)?documents?\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|chats?|conversations?)\b/;
	return undef if $low =~ /\b(?:weather|forecast|appointments?|my\s+(?:notes?|tasks?))\b/;
	# Saved networks/profiles are the Network app's stored record, not a
	# folder listing: "list my saved Wi-Fi networks" must not be read as
	# listing a home folder of that name (the network seam).
	return undef if $low =~ /\bsaved\b.*\b(?:networks?|profiles?)\b/;
	# Paired devices are the Security panel's roster, not a folder
	# listing: "list my paired devices" must not be read as listing a
	# home folder of that name (the security seam).
	# The Stage panel's scenes and device registry are the stage lane's,
	# not a folder listing of that name (the stage seam).
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bpaired\s+devices?\b|\bdevices?\s+(?:is|are)\s+paired\b|\bis\s+.+?\s+paired\b/;
	# The Sound panel's device reading - its outputs, inputs, speakers,
	# microphones, targets, channels and the house level - is the sound
	# lane's, not a folder listing of that name (the sound seam).
	return undef if $low =~ /\b(?:outputs?|inputs?|speakers?|microphones?|mics?|channels?|sound\s+targets?|house\s+level)\b/;
	return undef if $low =~ /\bsound\s+(?:status|setup|overview)\b/;
	# Commands never become reads here; a noun "copy/archive/cloud job"
	# question is a read and does not start with the verb forms below.
	return undef if $low =~ /^(?:please\s+)?(?:create|delete|remove|move|rename|copy|archive|cancel|stop|seal|unseal|encrypt|decrypt|shred|trash|sync|start|open|edit|play)\b/;
	return undef if $low =~ /\b(?:delete|remove|move|rename|cancel|archive)\b[^.]*\b(?:folder|file|job)s?\b/;
	return undef if $low =~ /\bcancel\b[^.]*\bjob\b|\bstop\b[^.]*\b(?:job|sync|copy|archive)\b/;
	return undef if $low =~ /\bopen\b[^.]*\b(?:folders?|files?)\s+(?:app|window)\b/;

	# Locked: decline the data shape to the tool/model (see the header).
	my $device = $meta->{'chip_id'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	return undef unless $private_open;

	# Free space, here or on a named machine.
	if ($low =~ /\bhow\s+much\s+(?:free\s+)?(?:space|room)\b.*\b(?:on|does|has|for)\s+(.+?)(?:\s+have|\s+got)?$/
		|| $low =~ /\b(?:free\s+space|disk\s+space|space|room)\s+(?:left\s+)?(?:on|for)\s+(.+?)$/
		|| $low =~ /\bspace\s+left\s+on\s+(.+?)$/) {
		my $host = $1;
		$host =~ s/^(?:the\s+machine\s+(?:called\s+)?|the\s+computer\s+(?:called\s+)?|machine\s+|computer\s+)//;
		$host =~ s/^(?:the\s+)//;
		$host =~ s/\s+(?:machine|computer|host)$//;
		return { mode => 'space', host => $host } if length $host;
		return { mode => 'space' };
	}
	if ($low =~ /\bhow\s+much\s+(?:free\s+)?(?:space|room)\b|\bfree\s+space\b|\bdisk\s+space\b/) {
		return { mode => 'space' };
	}

	# One job by id: "job <id>", "status of job <id>", "how is job <id>".
	if ($low =~ /\bjob\s+([A-Za-z0-9][A-Za-z0-9_-]{1,})$/
		|| $low =~ /\bjob\s+([A-Za-z0-9][A-Za-z0-9_-]{1,})(?:\s+(?:going|doing|status|progress)\b|\s*$)/) {
		my $id = $1;
		my %generic = map { $_ => 1 } qw(queue status list recent waiting going doing progress state jobs);
		return { mode => 'job', id => $id } if !$generic{ lc $id };
	}
	if ($low =~ /\b(?:copy|archive|cloud)(?:\s+sync)?\s+job\s+([A-Za-z0-9][A-Za-z0-9_-]{1,})$/) {
		my $id = $1;
		my %generic = map { $_ => 1 } qw(queue status list recent waiting going doing progress state jobs);
		return { mode => 'job', id => $id } if !$generic{ lc $id };
	}

	# The waiting queue, then the recent job list.
	if ($low =~ /\bqueue\b|\bpending\s+jobs?\b|\bqueued\s+jobs?\b|\bwhat\s+(?:is|jobs?\s+are)\s+(?:waiting|queued|pending)\b|\bjobs?\s+(?:are\s+)?waiting\b/) {
		return { mode => 'queue' };
	}
	if ($low =~ /\b(?:recent|latest|all|my)\s+(?:copy|archive|cloud\s+sync|sync)?\s*jobs?\b|\bjobs?\s+list\b/) {
		return { mode => 'jobs' };
	}
	if ($low =~ /\b(?:copy|archive|cloud)\s+(?:sync\s+)?jobs?\b/) {
		return { mode => 'jobs' };
	}

	# One folder's listing, named or the home folder.
	my $path;
	if ($low =~ /\bwhat(?:'s|\s+is)\s+in\s+(?:the\s+)?(.+?)$/
		|| $low =~ /\bshow\s+(?:me\s+)?(?:the\s+)?(?:contents\s+of\s+|files\s+in\s+|folders?\s+in\s+)?(.+?)$/
		|| $low =~ /\blist\s+(?:the\s+)?(?:contents\s+of\s+|files\s+in\s+|folders?\s+in\s+)?(.+?)$/
		|| $low =~ /\b(?:files?|folders?|contents)\s+in\s+(?:the\s+)?(.+?)$/) {
		$path = $1;
	}
	if (defined $path) {
		$path =~ s/^(?:my\s+|the\s+)//;
		$path =~ s/\s+folder$//;
		$path =~ s/\s+on\s+this\s+machine$//;
		$path =~ s/\s+please$//;
		if ($path =~ /^(?:folders?|files?|home|home\s+folder|contents)$/) {
			return { mode => 'list' };
		}
		return { mode => 'list', path => $path } if length $path && $path !~ /^(?:queue|jobs?|space)$/ && $path !~ /\b(?:queue|jobs?|space|status)\b/;
	}

	# A folders status question with no narrower shape above.
	if ($low =~ /\bfolders?\b/ && $low =~ /\b(?:status|happening|going|jobs?|queue|space|waiting|sync)\b/) {
		return { mode => 'status' };
	}
	if ($low =~ /^(?:what|show|list|how)\b.*\bmy\s+folders?\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_folders_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_folders_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_folders_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	# GuidePrivate contract: a revealed folders answer is ephemeral history.
	return { handled => 1, kind => 'folders', mode => $params->{'mode'}, speech => $r->{'speech'}, ($r->{'ephemeral'} ? (ephemeral => 1) : ()) };
}

# Turn a network-shaped question into guide_network_answer arguments, or
# undef when the shape does not settle. Only reads of the stored record are
# claimed. The decline list is deliberate:
# - embedded board radios (the Embedded app owns a board's own Wi-Fi),
#   weather-station shapes, and phone signal/call shapes decline here;
# - power/battery shapes decline (Power owns them);
# - live readings with no stored source decline: internet reachability
#   (a live probe), the full interface list, VPN/tailscale state, Wi-Fi
#   radio and signal, and Bluetooth power/paired/scanning state - the
#   panel shows those live, and this parser never probes;
# - every command declines: join/connect/scan/turn/toggle shapes stay with
#   help::network_intent_plan's staged actions. This parser only reads.
# Claimed: the stored status, the last applied connection (address,
# gateway, interface), the Wi-Fi name in the stored record, saved networks
# and profiles (listed, counted, or one named), the default profile, the
# management switch, the stored public-IP lookup, the public relay, and
# the JawnOS Bluetooth devices lately seen.
sub _voice_funnel_network_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' and live shapes, first ---
	# Embedded boards have their own radios in the Embedded app.
	return undef if $low =~ /\bembedded\b/
		|| $low =~ /\bboard'?s?\b.*\b(?:wi-?fi|wireless|radio|bluetooth)\b/
		|| $low =~ /\b(?:wi-?fi|wireless|radio|bluetooth)\b.*\bboard\b/;
	# Phone signal/call shapes stay with Phone.
	return undef if $low =~ /\b(?:phone|mobile|cell(?:ular)?)\s+signal\b/
		|| $low =~ /\bwho\s+called\b|\bmissed\s+calls?\b|\bvoicemails?\b|\bcall\s+log\b/;
	# Power owns power and battery.
	return undef if $low =~ /\bbattery\b|\bcharge\b|\bpower\s+(?:level|percent|percentage)\b/
		|| $low =~ /\bhow\s+much\s+power\b/;
	# Weather and weather stations stay weather's.
	return undef if $low =~ /\bweather\b|\bforecast\b|\btemperature\b|\brain\b|\bweather\s+station\b|\bstation'?s?\s+(?:radio|wi-?fi)\b/;
	# Other panels.
	return undef if $low =~ /\be-?mails?\b(?!\s+test\b)|\binbox\b|\bmailbox\b|\bchats?\b|\btexts?\b|\bmessages?\b|\bphotos?\b|\bappointments?\b|\bmeetings?\b|\bmusic\b|\bsongs?\b|\bnotes?\b|\btasks?\b/;
	# VPN and tailscale state is live only - never a stored read.
	return undef if $low =~ /\b(?:vpn|tailscale|wireguard|openvpn)\b/;
	# Internet reachability is a live probe - declined, never run here.
	return undef if $low =~ /\binternet\b/
		&& $low =~ /\b(?:up|down|reachable|working|connected|have|outage|available)\b/
		|| $low =~ /\bdo\s+(?:i|we)\s+have\s+(?:wi-?fi|internet|a\s+connection)\b/
		|| $low =~ /\bnetwork\s+(?:working|down|up)\b/;
	# Radio, signal, scanning and Bluetooth power state are live only.
	return undef if $low =~ /\bradio\b|\bsignal\b|\bscan\b/;
	return undef if $low =~ /\bbluetooth\b/
		&& $low !~ /\bbluetooth\s+devices\b|\bjawnos\s+bluetooth\b|\bble\s+devices\b/;
	# Every command declines in the fast path: joining, scanning, toggling.
	return undef if $low =~ /^(?:please\s+)?(?:connect|join|turn|switch|start|stop|enable|disable|toggle|scan|disconnect|forget|look\s+up)\b/
		|| $low =~ /\b(?:turn|switch|toggle)\b[^.]*\b(?:off|on)\b/
		|| $low =~ /\bpassword\b|\bpassphrase\b/;

	# The stored public-IP lookup (never a fresh lookup).
	if ($low =~ /\bpublic\s+ip\b|\boutward\s+(?:address|ip)\b|\bexternal\s+ip\b/) {
		return { mode => 'public_ip' };
	}
	# The public (Tailnet) relay settings.
	if ($low =~ /\bpublic\s+relay\b|\btailnet\s+relay\b|\bderp\b/) {
		return { mode => 'derp' };
	}
	# The JawnOS Bluetooth devices the bridge has lately seen.
	if ($low =~ /\bbluetooth\s+devices\b|\bjawnos\s+bluetooth\b|\bble\s+devices\b/) {
		return { mode => 'bluetooth_devices' };
	}
	# The management switch.
	if ($low =~ /\bjawnos\s+manage[sd]?\s+networking\b|\bnetwork\s+management\b|\bmanage[sd]?\s+networking\b/) {
		return { mode => 'manage' };
	}
	# The default profile.
	if ($low =~ /\bdefault\s+(?:profile|addressing|network\s+profile)\b/) {
		return { mode => 'default' };
	}
	# Saved counts before the saved list.
	if ($low =~ /\bhow\s+many\s+saved\b|\bsaved\s+(?:networks?|profiles?)\s+counts?\b/) {
		return { mode => 'counts' };
	}
	# One named saved profile.
	my $named;
	$named = $1 if $low =~ /\bprofile\s+for\s+(.+?)\s*$/;
	$named = $1 if !defined $named && $low =~ /\b(?:saved\s+network|network)(?:\s+profile)?\s+(?:named|called|for)\s+(.+?)\s*$/;
	if (defined $named) {
		$named =~ s/^(?:the\s+)//;
		$named =~ s/\s+(?:wifi|wi-fi|wireless|network|profile)\s*$//;
		return { mode => 'one', name => $named } if length $named;
	}
	# The saved networks/profiles list.
	if ($low =~ /\bsaved\s+(?:wi-?fi\s+)?networks?\b|\bsaved\s+profiles?\b/
		|| $low =~ /\blist\b.*\b(?:saved\s+)?(?:wi-?fi\s+)?networks?\b/
		|| $low =~ /\bwhich\s+networks?\b.*\bsaved\b/) {
		return { mode => 'saved' };
	}
	# The Wi-Fi name in the stored record.
	if ($low =~ /\bssid\b/
		|| $low =~ /\bwhich\s+(?:wi-?fi|wireless(?:\s+network)?)\b/
		|| $low =~ /\bwhat\s+(?:wi-?fi|wireless\s+network)\b.*\b(?:on|connected|using|am\s+i)\b/
		|| $low =~ /\bwhat\s+wifi\b.*\bam\s+i\b/
		|| $low =~ /\bcurrent\s+(?:wi-?fi|wireless)\b/) {
		return { mode => 'wifi' };
	}
	# The last applied connection: address, gateway, interface.
	if ($low =~ /\bwhich\s+interface\b|\bwhat\s+interface\b/
		|| $low =~ /\bmy\s+(?:ip\s+address|local\s+ip|gateway|connection|address)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:my|the)\s+(?:ip(?:\s+address)?|gateway)\b/
		|| $low =~ /\bip\s+address\b|\bgateway\b/) {
		return { mode => 'connection' };
	}
	# The interfaces list itself is live - decline (the applied interface
	# was claimed just above as "which interface am I on").
	return undef if $low =~ /\binterfaces?\b/;
	# The whole stored status.
	if ($low =~ /\bnetwork\s+status\b|\bconnection\s+status\b/
		|| $low =~ /\bwhat(?:'s| is)\s+my\s+network\b/
		|| $low =~ /^\s*(?:network|connection)\s+status\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_network_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_network_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_network_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'network_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a health-shaped question into guide_health_answer arguments, or undef
# when the shape does not settle. Only reads of the Health record are claimed.
# The decline list is deliberate:
# - feeling logging ("I feel ...", "log my feeling") and check-in answers
#   ("still there", "a little better", "gone") stay with the Health window's
#   own feel follow-up and its staged feel action - this parser never writes;
# - doctor/check-up shapes stay with the doctor_check cast, sleep/rest/nap
#   shapes with the pillow_rest cast and the measure tool's sleep reading;
# - measure shapes (weight, height, steps, body profile) stay with the
#   measure tool and its spoken shapes;
# - people roster / who-is shapes, travel shapes and the appointment agenda
#   (what's on, next appointment) stay with their own panels;
# - every command declines: log/record/add/edit/delete/remove/update shapes.
# The locked state: when subs::private_reachable_now() together with
# subs::private_revealed($device) is not open, this parser declines even a
# plainly health-shaped question, leaving the spoken locked answer (and the
# fingerprint ask) to the tool and the private core when the model calls it.
# It never answers data while locked.
# Claimed: a health status, today's feelings/symptoms, recent feelings listed
# or searched by words, one named symptom's record, and a period's history.
sub _voice_funnel_health_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: logging, the neighbours' shapes and every command, first ---
	# Spoken feeling logging and check-in answers are the Health follow-up's.
	# A question that merely contains "I feel" ("what did I feel today") is a
	# read, not a log, and settles below.
	my $is_question = $low =~ /^(?:what|how|when|show|list|tell|search|find)\b/ ? 1 : 0;
	return undef if !$is_question && $low =~ /\bi feel\b|\bi'?m feeling\b|\bi am feeling\b|\bi have been feeling\b/;
	return undef if $low =~ /^(?:still there|a little better|better|gone|it'?s back|not right now)\b/;
	return undef if $low =~ /\bcheck-?in\b/;
	return undef if $low =~ /\bmy\s+[\w\s]{1,30}?\b(?:hurts|aching|aches)\b/;
	# Doctor and pillow casts keep their own spoken shapes.
	return undef if $low =~ /\bdoctor\b|\bcheck-?up\b/;
	return undef if $low =~ /\bsleep\w*\b|\bslept\b|\brest\b|\bnap\b/;
	# Measures keep their own spoken shapes (the measure tool claimed them
	# earlier in this chain besides).
	return undef if $low =~ /\bweigh\w*\b|\bweight\b|\bheight\b|\bhow tall\b|\bsteps?\b|\bbmi\b|\bbody\s+(?:profile|measures?)\b|\bmeasurements?\b/;
	# People, travel and the agenda stay with their panels.
	return undef if $low =~ /\bwho is\b|\bpeople\b|\broster\b|\bbirthdays?\b/;
	return undef if $low =~ /\bwhere did i go\b|\btrips?\b|\btravel\b/;
	return undef if $low =~ /\bwhat'?s on\b|\bnext appointment\b|\bcalendar\b|\bagenda\b|\bappointments?\s+(?:today|tomorrow)\b/;
	# Other panels.
	return undef if $low =~ /\bweather\b|\bforecast\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bmusic\b|\bsongs?\b/;
	return undef if $low =~ /\bnotes?\b|\btasks?\b/;
	return undef if $low =~ /\be-?mails?\b|\binbox\b|\bchats?\b|\btexts?\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:log|record|add|save|delete|remove|edit|update|change|create|set)\b/;
	return undef if $low =~ /\b(?:log|record|add|save|delete|remove|edit|update|change)\b[^.]*\b(?:feelings?|symptoms?|experiences?|check-?in)s?\b/;

	# Locked: decline the data shape to the tool/model (see the header).
	my $device = $meta->{'chip_id'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	return undef unless $private_open;

	# A word search over the feelings record.
	if ($low =~ /\b(?:search|find|look for)\b.*\b(?:feelings?|symptoms?)\b(?:.*\bfor\b\s+(.+?))?\s*$/
		|| $low =~ /\bfeelings?\s+(?:about|matching|with)\s+(.+?)\s*$/) {
		my $q = $1 // '';
		$q =~ s/^(?:the\s+)//;
		$q =~ s/\s+(?:today|this week|please)$//;
		return { mode => 'feelings', q => $q } if length $q;
		return { mode => 'feelings' };
	}

	# One named symptom or body kind: "how has my headache been", "tell me
	# about my back pain".
	if ($low =~ /\bhow (?:has|have)\b.*\bmy\s+(.+?)\s+been\b/
		|| $low =~ /\b(?:tell me about|what about)\s+my\s+(.+?)(?:\s+(?:today|this week))?\s*$/) {
		my $want = $1 // '';
		$want =~ s/\s+(?:today|this week|please)$//;
		if (length $want && $want =~ /\b(?:pain|ache|itch|rash|fever|cold|flu|swelling|stiffness|numbness|weakness|sore|headache|backache|tiredness|anxiety|knee|back|head|neck|shoulder|arm|leg|hand|foot|stomach|throat|eye|ear|skin)\b/) {
			$want =~ s/_/ /g;
			return { mode => 'symptom', q => $want };
		}
	}

	# A period's history: feelings/symptoms this week, health history.
	if ($low =~ /\b(?:feelings?|symptoms?|health)\b.*\b(?:this week|last week|past week)\b/
		|| $low =~ /\b(?:this week|last week|past week)\b.*\b(?:feelings?|symptoms?)\b/
		|| $low =~ /\bhealth (?:history|trend)\b|\bfeelings? (?:history|trend)\b/) {
		return { mode => 'history' };
	}

	# Today's feelings and symptoms.
	if ($low =~ /\btoday\b/ && $low =~ /\b(?:feel\w*|symptoms?|health)\b/) {
		return { mode => 'today' };
	}
	if ($low =~ /\bwhat symptoms\b|\bcurrent symptoms\b|\bsymptoms? (?:do i have|now|currently)\b/) {
		return { mode => 'today' };
	}

	# Recent feelings listed.
	if ($low =~ /\b(?:recent|latest|my)\s+feelings?\b|\blist\b.*\bfeelings?\b|\bshow\b.*\bfeelings?\b|\bfeelings?\s+(?:list|record)\b/) {
		return { mode => 'feelings' };
	}

	# The health status, with no narrower shape above.
	if ($low =~ /\bhealth (?:status|summary)\b|\bhow is my health\b|\bhow'?s my health\b|\bhow am i feeling\b|\bhow do i feel\b|\bmy health status\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_health_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_health_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_health_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	my $out = { handled => 1, kind => 'health', mode => $params->{'mode'}, speech => $r->{'speech'} };
	$out->{'ephemeral'} = 1 if $r->{'ephemeral'};
	$out->{'needs_fingerprint'} = 1 if $r->{'needs_fingerprint'};
	return $out;
}

# Turn a security-shaped question into guide_security_answer arguments,
# or undef when the shape does not settle. This parser only reads, and
# Security is the highest-sensitivity surface, so it declines more than
# its neighbours:
# - box_office approvals (a different surface, its own window), the
#   Configure app's settings, and embedded presence (boards, watches
#   and decks are the Embedded app's);
# - every command: lock/unlock of the house or a screen, approve,
#   revoke, rotate, replace, restart, enrol, pair, release, create -
#   the Security window's own actions, behind their fresh-fingerprint
#   rule, stay the only way. A lock/unlock command never becomes a
#   read here, and the core's fingerprint flow owns unlocking;
# - asking for secret material itself: a recovery code, house key,
#   share codes, PIN, password or wrapped share named as something to
#   read out. Presence questions ("is a recovery code set") settle;
#   value questions never do;
# - the locked state: when subs::private_reachable_now() together with
#   subs::private_revealed($device) is not open, this parser declines
#   even a plainly security-shaped question, leaving the spoken locked
#   answer to the tool when the model calls it (the private-core
#   contract). It never answers data while locked.
# Claimed: the house lock status, paired devices (listed, counted or
# one named), device requests waiting or lately decided, the padlock
# contexts and gate, recovery/share/rotation key status, share counts,
# and a lockdown.
sub _voice_funnel_security_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# Embedded presence is the Embedded app's.
	# The Stage panel's scenes and device registry are the stage lane's.
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bembedded\b|\bboards?\b|\bwatch(?:es)?\b|\bdecks?\b/;
	# Box-office approvals are a different surface entirely.
	return undef if $low =~ /\bbox[_\s-]office\b/;
	# The Configure app owns settings.
	return undef if $low =~ /\bconfigure\b|\bsettings?\b/;
	# The neighbouring panels keep their shapes.
	return undef if $low =~ /\be-?mails?\b|\binbox\b|\bmailbox\b|\bchats?\b|\btexts?\b|\bmessages?\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bgallery\b|\bmusic\b|\bsongs?\b|\bmedia\b/;
	return undef if $low =~ /\bweather\b|\bforecast\b|\bappointments?\b|\bmeetings?\b|\bnotes?\b|\btasks?\b/;
	return undef if $low =~ /\bwifi\b|\bwi-fi\b|\binternet\b|\bbluetooth\b|\bsaved\s+(?:networks?|profiles?)\b/;
	return undef if $low =~ /\bwho\s+called\b|\bmissed\s+calls?\b|\bphone\s+signal\b|\bbattery\b/;
	return undef if $low =~ /\bfolders?\s+(?:jobs?|queue)\b|\barchive\s+queue\b|\bfree\s+space\b/;

	# --- declines: commands and secret-value asks, next ---
	# Locking or unlocking the house or a screen is never a read here:
	# the core fingerprint flow owns unlocking, and remaining lock
	# commands decline to the Security window.
	return undef if $low =~ /^(?:please\s+)?(?:lock|unlock)\b/
		|| $low =~ /\b(?:lock|unlock)\s+(?:the\s+|my\s+|this\s+)?(?:house|screen|device|phone|padlock)\b/;
	# Every other Security command stays with the Security window's
	# own staged actions and their fresh-fingerprint rule.
	return undef if $low =~ /^(?:please\s+)?(?:approve|revoke|deny|rotate|replace|restart|enrol|enroll|pair|release|create|delete|remove|disable|enable|turn|switch|toggle|add)\b/
		|| $low =~ /\b(?:approve|revoke|rotate|replace|restart)\b[^.]*\b(?:device|request|house|key|shares?|recovery|rotation)\b/
		|| $low =~ /\bturn\b[^.]*\b(?:off|on)\b|\bswitch\b[^.]*\b(?:off|on)\b|\btoggle\b/;
	# Asking for the secret value itself never settles: presence is
	# answerable, the material is not.
	return undef if $low =~ /\bwhat(?:'s| is)\s+(?:the|my|our)\s+(?:recovery code|house key|pin|password|passphrase|share codes?)\b/
		|| $low =~ /\b(?:read|show|tell|say|give|print|recite)\b[^.]*\b(?:recovery code|house key|share codes?|paper shares?|pins?|password|passphrase|wrapped shares?|tokens?|sealed values?)\b/
		|| $low =~ /\b(?:find|fetch|get)\b[^.]*\b(?:recovery code|house key)\b/;

	# Locked: decline the data shape to the tool/model (see the header).
	my $device = $meta->{'chip_id'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	return undef unless $private_open;

	# A lockdown question.
	if ($low =~ /\blockdown\b/) {
		return { mode => 'lockdown' };
	}
	# Share counts and the split, before the broader key status.
	if ($low =~ /\bshares?\b/ && $low =~ /\b(?:how|what|many|configured|held|split|status|count|are|is)\b/
		|| $low =~ /\bhow is the (?:house )?key split\b|\bkey split\b/) {
		return { mode => 'shares' };
	}
	# Recovery, rotation and stale markers: the key's public perimeter.
	if ($low =~ /\brecovery\b|\bhouse\s+key\b|\bkey\s+rotation\b|\brotation\b|\bshamir\b/) {
		return { mode => 'key_status' };
	}
	# Recently decided device requests, before the waiting list.
	if ($low =~ /\brecent\b[^.]*\brequests?\b|\b(?:approv|deni)ed\b[^.]*\brecent|\bapproved or denied\b/) {
		return { mode => 'recent' };
	}
	# Device requests waiting for a decision.
	if ($low =~ /\bdevice\s+requests?\b|\brequests?\s+(?:waiting|pending)\b|\bwaiting\s+to\s+join\b|\bpending\s+devices?\b|\bwho\s+is\s+waiting\b/) {
		return { mode => 'requests' };
	}
	# One named paired device.
	if ($low =~ /\bis\s+(.+?)\s+(?:a\s+)?paired\b/) {
		my $name = $1;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/\s+please$//;
		return { mode => 'devices', name => $name }
			if length $name && length $name <= 40 && $name !~ /\bhouse\b|\bdevice\b|\bdevices\b/;
	}
	# The paired devices, listed or counted.
	if ($low =~ /\bpaired\s+devices?\b|\bwhich\s+devices?\b|\bdevices?\s+(?:paired|registered)\b|\blist\b[^.]*\bdevices?\b|\bhow\s+many\s+devices?\b/) {
		return { mode => 'devices' };
	}
	# The padlock contexts and its gate mode.
	if ($low =~ /\bpadlock\b/
		|| ($low =~ /\bgate\b/ && $low =~ /\b(?:is|what|enforc\w*|shadow|mode|on)\b/)) {
		return { mode => 'padlock' };
	}
	# The whole security status: house lock state first.
	if ($low =~ /\bsecurity\s+(?:status|overview)\b/
		|| $low =~ /\bis\s+the\s+house\s+(?:locked|open)\b/
		|| $low =~ /\bhouse\s+(?:locked|open)\b/
		|| $low =~ /\bsecurity\b[^.]*\b(?:status|locked|open|secure)\b/
		|| $low =~ /\bhow\s+(?:secure|locked)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_security_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_security_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_security_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	my $out = { handled => 1, kind => 'security_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
	$out->{'ephemeral'} = 1 if $r->{'ephemeral'};
	$out->{'needs_fingerprint'} = 1 if $r->{'needs_fingerprint'};
	return $out;
}

# Turn a sound-shaped question into guide_sound_answer arguments, or
# undef when the shape does not settle. This parser only reads the Sound
# panel's own reading: the volume of this machine or of one named sound
# target, the default output (the current sound target) and the other
# outputs, the targets list, the house channels, the house level and app
# profiles, the inputs, and counts. It declines, so their own lanes keep
# them:
# - every command: turn/set/make/put/raise/lower volume, louder/quieter
#   steps and bare "volume up/down" - the clear-intent volume shapes keep
#   routing to the staged set_volume/set_target plans (media_intent_plan
#   and help::sound_intent_plan) and the sound_nudge spoken lane, never
#   to a read here;
# - Music playback shapes: what is playing, the queue, Music's stream
#   outputs and effects, and volume when it means Music normalization
#   (music_query and the music answers own those; an explicit "music
#   channel" volume question is the Sound panel's house channel);
# - Stage scenes and house devices, patchbay/engine meter shapes, and
#   the Clock's alarm chimes and sounds (per-alarm Clock settings; an
#   explicit "alarm channel" question is the house channel above);
# - neighbouring panels: calls, weather, appointments, gallery/media
#   library, network and embedded boards.
sub _voice_funnel_sound_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bpatchbay\b|\bengine\b[^.]*\b(?:meter|level|owns?)\b|\bmeters?\b/;
	return undef if $low =~ /\bcall(?:s|ed|ing)?\b|\bvoicemail\b|\bwho\s+called\b/;
	return undef if $low =~ /\bweather\b|\bforecast\b|\bappointments?\b|\bmeetings?\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bgallery\b|\bepisodes?\b|\blibrary\b/;
	return undef if $low =~ /\bwifi\b|\bwi-fi\b|\binternet\b|\bembedded\b|\bboards?\b/;
	# The Clock's alarm chime/sound choices are per-alarm settings there.
	return undef if $low =~ /\bchimes?\b/
		|| $low =~ /\balarm\s+(?:sound|tune|ringtone)\b/
		|| $low =~ /\bwhat\s+sound\s+(?:will|does)\b[^.]*\balarm\b/;
	# Music playback, queue, stream outputs and effects are Music's -
	# except an explicit house-channel question, handled below.
	if ($low =~ /\bmusic\b/ && $low !~ /\bmusic\s+channel\b/) {
		return undef;
	}
	return undef if $low =~ /\bqueue\b|\bequali[sz]er\b|\bnormali[sz]\w*\b|\bsubtitles?\b|\bcaptions?\b|\bfull\s*-?\s*screen\b|\btheatre\b|\btheater\b|\beffects?\b|\bwhat(?:'s| is)\s+playing\b|\bplaying\b/;

	# --- declines: commands, next. The staged plans own every change;
	# the nudge-volume spoken lane keeps its imperatives.
	return undef if $low =~ /^(?:please\s+)?(?:turn|set|make|put|raise|lower|increase|decrease|adjust|change|switch|move|bring|take|boost|cut|drop)\b/;
	return undef if $low =~ /\b(?:turn|set|make|put|raise|lower|increase|decrease|adjust|change)\b[^.]*\bvolume\b/;
	return undef if $low =~ /\b(?:louder|quieter)\b[^.]*\bby\s*\d/
		|| $low =~ /\bvolume\s+(?:up|down)\b[^.]*\bby\s*\d/
		|| $low =~ /\b(?:up|down)\s+by\s*\d+\b[^.]*\bvolume\b/;
	return undef if $low =~ /^(?:please\s+)?(?:volume|loudness)\s+(?:up|down)$/
		|| $low =~ /^(?:please\s+)?(?:louder|quieter)(?:\s+(?:please|now))?$/;
	return undef if $low =~ /\b(?:mute|unmute|silence)\b[^.]*\b(?:it|the\s+volume|the\s+sound)\b/
		&& $low =~ /^(?:please\s+)?(?:mute|unmute|silence)\b/;
	return undef if $low =~ /\bmake\b[^.]*\b(?:default|louder|quieter)\b/;

	# --- the sound-shaped questions this lane settles ---
	my $has_sound_word = $low =~ /\b(?:sound|volume|loud\w*|speakers?|outputs?|inputs?|mic\w*|microphones?|channels?|targets?|muted?|levels?)\b/;
	return undef unless $has_sound_word;
	my $is_question = $low =~ /^(?:what|how|which|who|when|where|why|is|are|was|were|do|does|can|tell|show|list|read|give)\b/
		|| $low =~ /\b(?:status|setup|overview|level|at|on)\b/;
	return undef unless $is_question;

	my $args = {};
	# Counts of the panel's own lists.
	if ($low =~ /\bhow\s+many\b[^.]*\b(?:outputs?|inputs?|targets?|speakers?|microphones?|channels?)\b/
		|| $low =~ /\bcount\b[^.]*\b(?:outputs?|inputs?|targets?|channels?)\b/) {
		return { mode => 'counts' };
	}
	# The house channels, before a bare "music volume" could settle.
	if ($low =~ /\bchannels?\b/) {
		if ($low =~ /\b(music|phone|alarm)\s+channel\b/) {
			return { mode => 'channels', name => $1 };
		}
		return { mode => 'channels' };
	}
	# The default microphone and the other inputs.
	if ($low =~ /\b(?:microphones?|mics?|inputs?)\b/) {
		if ($low =~ /\bhow\s+loud\s+is\s+(?:the\s+)?(?:microphone|mic|input)\b/) {
			return { mode => 'inputs' };
		}
		return { mode => 'inputs' };
	}
	# The current sound target: the default output, before the list.
	if ($low =~ /\bdefault\s+(?:output|speaker|device)\b/
		|| $low =~ /\bcurrent\s+(?:sound\s+)?(?:target|output)\b/
		|| $low =~ /\bplaying\s+through\b/
		|| $low =~ /\bwhich\s+(?:output|speaker|device)\b[^.]*\b(?:sound|playing|output|speaker)\b/
		|| $low =~ /\bsound\s+target\b[^.]*\b(?:is|now|current)\b/) {
		return { mode => 'output' };
	}
	# Output lists.
	if ($low =~ /\b(?:list|show)\b[^.]*\b(?:outputs?|speakers?)\b/
		|| $low =~ /\bwhat\s+(?:outputs?|speakers?)\b[^.]*\b(?:are|is|do|have)\b/
		|| $low =~ /\boutputs?\s+(?:are|is)\s+there\b/) {
		return { mode => 'outputs' };
	}
	# The named-targets list.
	if ($low =~ /\btargets?\b[^.]*\b(?:list|show|can|are|there)\b/
		|| $low =~ /\bwhat\s+(?:sound\s+)?targets?\b/
		|| $low =~ /\blist\b[^.]*\btargets?\b/) {
		return { mode => 'targets' };
	}
	# The house level and the app profiles - after "volume level" below
	# would have claimed the plain level question, so profiles words only.
	if ($low =~ /\bhouse\s+level\b|\bapp\s+(?:levels?|profiles?)\b|\bprofiles?\b[^.]*\b(?:sound|level|app)\b/
		|| $low =~ /\bwhat\s+level\s+is\s+the\s+house\b/
		|| $low =~ /\bwhich\s+app\b[^.]*\b(?:holding|level|profile)\b/) {
		return { mode => 'profiles' };
	}
	# A named target's level, or this machine's volume.
	if ($low =~ /\bhow\s+loud\s+is\s+(?:it|this(?:\s+machine)?|the\s+(?:volume|sound|house))\b/
		|| $low =~ /\bwhat\s+(?:is\s+)?(?:the\s+)?(?:currently\s+|current\s+)?volume\b/
		|| $low =~ /\bwhat\s+volume\s+(?:am\s+i|is\s+(?:it|this))\b/
		|| $low =~ /\bvolume\s+(?:level|at|is)\b/
		|| $low =~ /\bhow\s+loud\s+(?:is\s+it|am\s+i)\b/) {
		return { mode => 'volume' };
	}
	if ($low =~ /\bhow\s+loud\s+is\s+(?:the\s+)?(.+)$/) {
		my $name = $1;
		$name =~ s/\s+please$//;
		$name =~ s/\s+volume$//;
		return { mode => 'volume', name => $name }
			if length $name && length $name <= 60 && $name !~ /^(?:it|this|the\s+volume|the\s+sound)$/;
	}
	if ($low =~ /\bwhat\s+is\s+(?:the\s+)?(.+?)\s+volume\b/) {
		my $name = $1;
		$name =~ s/^\s+|\s+$//g;
		return { mode => 'volume', name => $name }
			if length $name && length $name <= 60 && $name !~ /^(?:the|current|currently|my)$/;
	}
	if ($low =~ /\b(?:is|are)\b[^.]*\bmuted?\b[^.]*\b(?:volume|sound|output|speaker)\b/
		|| $low =~ /\bmuted?\b[^.]*\b(?:now|currently)\b[^.]*\b(?:volume|sound)\b/) {
		return { mode => 'volume' };
	}
	if ($low =~ /\bvolume\b/) {
		return { mode => 'volume' };
	}
	# The whole status, asked as a question about sound itself.
	if ($low =~ /\bsound\b[^.]*\b(?:status|setup|overview)\b/
		|| $low =~ /\bhow\s+is\s+(?:the\s+)?sound\b/
		|| $low =~ /\btell\s+me\s+about\s+(?:the\s+)?sound\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_sound_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_sound_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_sound_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	my $out = { handled => 1, kind => 'sound_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
	return $out;
}

# Turn a notifications-shaped question into guide_notifications_answer
# arguments, or undef when the shape does not settle. The notifications
# word itself must settle the channel: a bare "what did I miss" could be
# mail, chat or calls, so it declines here to the tool/model even though
# "what did I miss in my notifications" is claimed. Only reads settle:
# - reminders are the Clock lane's future timers, never this table's
#   notices, however they are worded;
# - a named source (email, chat, text, phone/call) keeps its own lane:
#   "email notifications" is not claimed here;
# - the agenda and every command decline: clearing notices and marking
#   them seen stay with help::notifications_intent_plan's staged actions,
#   and turning announcement notifications on or off for an appointment
#   stays with that appointment's own setting.
# Claimed: the notice list, the latest notice, unread (including missed,
# when the notifications word settles it) and seen notices, a search by
# words, a tag or the announcing app, counts, and the whole status.
sub _voice_funnel_notifications_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# Reminders are the clock/remind lane's, not notices already landed.
	return undef if $low =~ /\bremind(?:er|ers|ed|s)?\b|\btimers?\b/;
	# A named source keeps its own lane.
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|chats?|texts?|sms|phone|voicemail)\b/
		|| $low =~ /\bcalls?\b[^.]*\bnotificat/;
	# The agenda is the calendar's.
	return undef if $low =~ /\bagenda\b|\bcalendar\b|\bappointments?\b|\bmeetings?\b/;
	# Commands never become reads here: clearing, deleting, dismissing,
	# marking seen/read, and turning announcements on or off all stage
	# elsewhere (or stay with the appointment's own setting).
	return undef if $low =~ /^(?:please\s+)?(?:clear|delete|remove|dismiss|mark|turn|switch|toggle|stop|start|enable|disable)\b/
		|| $low =~ /\b(?:clear|delete|remove|dismiss)\b[^.]*\bnotificat/
		|| $low =~ /\bmark\b[^.]*\b(?:seen|read)\b/
		|| $low =~ /\bturn\b[^.]*\b(?:off|on)\b[^.]*\bnotificat/;

	# The notifications word settles the channel; without it a shape like
	# "what did I miss" stays ambiguous and declines.
	return undef unless $low =~ /\bnotificat\w*\b|\bnotices?\b/;

	my $clean_capture = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^the\s+//;
		$v =~ s/\s+(?:please|now)$//;
		$v =~ s/[?.!]+\s*$//;
		return (length $v && length $v <= 60) ? $v : '';
	};

	# Counts, before the broader unread list: "how many unread" is a count.
	if ($low =~ /\bhow\s+many\b[^.]*\bnotificat/ || $low =~ /\bnotificat\w*\b[^.]*\bcount/) {
		return { mode => 'counts' };
	}
	# Tagged notices.
	if ($low =~ /\btagged\s+(\S+)/ || $low =~ /\btag\s+(\S+)/) {
		my $tag = $clean_capture->($1);
		return { mode => 'list', tag => $tag } if length $tag;
	}
	# Notices from one announcing app.
	if ($low =~ /\bnotificat\w*\b[^.]*\bfrom\s+(.+)$/) {
		my $app = $clean_capture->($1);
		return { mode => 'list', app => $app }
			if length $app && $app !~ /\b(?:me|us|them|him|her|now|today|yesterday)\b/;
	}
	# A word search over title and message.
	if ($low =~ /\bnotificat\w*\b[^.]*\b(?:about|matching|containing)\s+(.+)$/) {
		my $q = $clean_capture->($1);
		return { mode => 'search', q => $q } if length $q;
	}
	# The seen notices, before the plain list ("read my notifications"
	# alone is a list request, not the seen pool).
	if ($low =~ /\bseen\b/
		|| ($low =~ /\bnotificat\w*\b[^.]*\b(?:read|opened)\b/
			&& $low !~ /^(?:please\s+)?(?:read|show|list)\b/)) {
		return { mode => 'seen' };
	}
	# Unread notices - including "missed", now the word has settled it.
	if ($low =~ /\bunread\b|\bunseen\b|\bnew\s+notificat/
		|| ($low =~ /\bnotificat/ && $low =~ /\bmiss(?:ed|ing)?\b/)) {
		return { mode => 'unread' };
	}
	# The newest notice.
	if ($low =~ /\b(?:latest|newest|most\s+recent|last)\b[^.]*\bnotificat/
		|| $low =~ /\bnotificat\w*\b[^.]*\b(?:latest|newest)\b/) {
		return { mode => 'latest' };
	}
	# The whole status.
	if ($low =~ /\bnotificat\w*\b[^.]*\b(?:status|looking)\b/
		|| $low =~ /\bhow\s+are\s+(?:my|the)\s+notificat/) {
		return { mode => 'status' };
	}
	# Any other settled notifications question reads the list.
	return { mode => 'list' };
}

sub voice_funnel_notifications_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_notifications_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_notifications_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'notifications_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a Stage-shaped question into guide_stage_answer arguments, or
# undef when the shape does not settle. Only reads of the stored record
# are claimed. The decline list is deliberate:
# - house lights and climate decline (the House app owns them);
# - music playback declines (Music owns playing; a scene's music step
#   is only described when the scene itself is asked about);
# - travel places decline (Travel owns places);
# - embedded board shapes decline (the Embedded app owns boards);
# - every command declines: "run scene X" is a command the staged
#   stage run_scene action owns through help::stage_intent_plan, and
#   device commands, scene/device edits, learns and sends stay with
#   the Stage panel. This parser only reads.
# Claimed: the stored status, the scene list and one named scene (what
# it drives and its steps), the device registry and one named device,
# the mode catalogue, counts, and the newest runs kept on this machine.
sub _voice_funnel_stage_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# Embedded boards are the Embedded app's own shapes.
	return undef if $low =~ /\bembedded\b/
		|| $low =~ /\bboards?\b.*\b(?:batter\w*|presence|firmware|stage|device)\b/
		|| $low =~ /\b(?:batter\w*|presence|firmware)\b.*\bboards?\b/;
	# House lights and climate are the House app's, never Stage reads.
	return undef if $low =~ /\b(?:lights?|climate|thermostat|heat\s*pump|hvac|air\s+conditioning|heating|cooling)\b/;
	# Travel places are Travel's own shapes.
	return undef if $low =~ /\btravel\b|\bplaces?\b|\bdirections?\b|\bgoing\s+to\b|\bvisit(?:ed|ing)?\b/;
	# Music playback is Music's: a play verb never settles here.
	return undef if $low =~ /\bplay(?:ing|s)?\b/ || $low =~ /\bnow\s+playing\b|\bqueue\b|\bnext\s+song\b/;
	# The neighbouring panels keep their shapes.
	return undef if $low =~ /\be-?mails?\b|\binbox\b|\bmailbox\b|\bchats?\b|\btexts?\b|\bmessages?\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bgallery\b|\bweather\b|\bforecast\b|\bappointments?\b|\bmeetings?\b/;
	return undef if $low =~ /\bstudio\b|\bsynth\b|\bpedalboard\b|\beffects?\s+rack\b/;
	return undef if $low =~ /\bwho\s+called\b|\bmissed\s+calls?\b|\bphone\s+signal\b|\bbattery\b/;
	return undef if $low =~ /\bsaved\s+(?:networks?|profiles?)\b|\bwi-?fi\b|\binternet\b|\bbluetooth\b/;

	# --- declines: every command, next ---
	# Running a scene is a command for the staged plan lane, never a read.
	return undef if $low =~ /^(?:please\s+)?(?:run|start|begin)\b/
		|| $low =~ /\b(?:run|start|begin)\s+(?:the\s+)?scene\b/;
	return undef if $low =~ /^(?:please\s+)?(?:turn|switch|set|toggle|create|delete|remove|save|edit|add|learn|send|probe|verify|import|paste|command|press)\b/
		|| $low =~ /\b(?:turn|switch|toggle)\b[^.]*\b(?:off|on)\b/
		|| $low =~ /\bsend\s+(?:the\s+|a\s+|one\s+)?(?:ir|code|command|button)\b/;

	# Clean a captured name: trim articles, trailing question words and
	# a trailing room phrase is kept whole (the answer's finder tries
	# the whole name before any room split).
	my $clean_name = sub {
		my ($name) = @_;
		$name = '' unless defined $name;
		$name =~ s/^\s+|\s+$//g;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/\s+please$//;
		$name =~ s/\s+(?:do|steps?|contain|contains|drive|drives|use|uses)$//;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/^\s+|\s+$//g;
		return $name;
	};

	# One named scene: what it does, its steps, what it drives.
	my $scene_name;
	$scene_name = $1 if $low =~ /\bwhat\s+does\s+(?:the\s+)?scene\s+(.+?)\s+do\b/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bwhat\s+does\s+(?:the\s+)?(.+?)\s+scene\s+do\b/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bsteps?\b[^.]*\b(?:in|of|for)\s+(?:the\s+)?scene\s+(.+)$/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bscene\s+(.+?)\s+steps?\b/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\b(?:describe|tell\s+me\s+about|read|show\s+me)\s+(?:the\s+)?(?:stage\s+)?scene\s+(.+)$/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?scene\s+(.+)$/;
	if (defined $scene_name) {
		$scene_name = $clean_name->($scene_name);
		return { mode => 'scene', name => $scene_name } if length $scene_name;
	}

	# One named device: what it is, what it can do.
	my $device_name;
	$device_name = $1 if $low =~ /\bwhat\s+(?:can|does)\s+(?:the\s+)?(.+?)\s+(?:stage\s+)?device\s+(?:do|is)\b/;
	$device_name = $1 if !defined $device_name && $low =~ /\bwhat\s+does\s+(?:the\s+)?(?:stage\s+)?device\s+(.+?)\s+do\b/;
	$device_name = $1 if !defined $device_name && $low =~ /\b(?:describe|tell\s+me\s+about|read|show\s+me)\s+(?:the\s+)?(?:stage\s+)?device\s+(.+)$/;
	$device_name = $1 if !defined $device_name && $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?device\s+(.+)$/;
	$device_name = $1 if !defined $device_name && $low =~ /\bcapabilities?\b[^.]*\b(?:of|for)\s+(?:the\s+)?(.+?)\s+(?:stage\s+)?device\b/;
	if (defined $device_name) {
		$device_name = $clean_name->($device_name);
		return { mode => 'device', name => $device_name } if length $device_name;
	}

	# One named show: its cue list.
	my $show_name;
	$show_name = $1 if $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?show\s+(.+)$/;
	$show_name = $1 if !defined $show_name && $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?(.+?)\s+show\b/;
	$show_name = $1 if !defined $show_name && $low =~ /\b(?:describe|tell\s+me\s+about|read)\s+(?:the\s+)?(?:stage\s+)?show\s+(.+)$/;
	$show_name = $1 if !defined $show_name && $low =~ /\bcues?\b[^.]*\b(?:in|of|for)\s+(?:the\s+)?(?:stage\s+)?show\s+(.+)$/;
	$show_name = $1 if !defined $show_name && $low =~ /\bcues?\b[^.]*\b(?:in|of|for)\s+(?:the\s+)?(.+?)\s+show\b/;
	$show_name = $1 if !defined $show_name && $low =~ /\bshow\s+(.+?)\s+cues?\b/;
	if (defined $show_name) {
		$show_name = $clean_name->($show_name);
		return { mode => 'show', name => $show_name } if length $show_name;
	}

	# The show cue lists.
	if ($low =~ /\bstage\s+shows\b/
		|| $low =~ /\bshows?\b[^.]*\bstage\b/
		|| $low =~ /\bwhat\s+shows\b/
		|| $low =~ /\bwhich\s+shows\b/
		|| $low =~ /\bcue\s+lists?\b/
		|| $low =~ /\blist\b.*\bshows?\b/) {
		return { mode => 'shows' };
	}

	# The newest runs, before the bare status shapes.
	if ($low =~ /\bwhat\s+(?:ran|last\s+ran)\b[^.]*\b(?:last|stage|scene)?\b/
		|| $low =~ /\blast\s+(?:stage\s+)?run\b/
		|| $low =~ /\blast\s+(?:stage\s+)?scene\s+run\b/
		|| $low =~ /\bwhen\s+did\s+(?:a\s+)?scene\s+last\s+run\b/
		|| $low =~ /\bmost\s+recent\s+(?:stage\s+)?run\b/
		|| $low =~ /\brecent\s+(?:stage\s+)?runs?\b/) {
		return { mode => $low =~ /\bruns\b|\brecent\b[^.]*\bruns\b/ ? 'runs' : 'last_run' };
	}
	# Counts, before the lists they count.
	if ($low =~ /\bhow\s+many\s+(?:stage\s+)?(?:scenes?|devices?|modes?|shows?|runs?)\b/
		|| $low =~ /\b(?:scenes?|devices?|modes?|shows?)\s+counts?\b/) {
		return { mode => 'counts' };
	}
	# The mode catalogue, with Stage context only.
	if ($low =~ /\bstage\s+modes\b|\bmodes?\b[^.]*\bstage\b|\bmode\s+catalogue\b|\bmode\s+catalog\b/) {
		return { mode => 'modes' };
	}
	# The device registry.
	if ($low =~ /\bstage\s+devices\b/
		|| $low =~ /\bdevices?\b[^.]*\b(?:stage|registry)\b/
		|| $low =~ /\bwhich\s+devices?\b[^.]*\bstage\b/
		|| $low =~ /\blist\b.*\bdevices?\b[^.]*\bstage\b/) {
		return { mode => 'devices' };
	}
	# The scene list.
	if ($low =~ /\bstage\s+scenes\b/
		|| $low =~ /\bscenes?\b[^.]*\bstage\b/
		|| $low =~ /\bwhat\s+scenes?\b/
		|| $low =~ /\bwhich\s+scenes?\b/
		|| $low =~ /\blist\b.*\bscenes?\b/) {
		return { mode => 'scenes' };
	}
	# The whole stored status.
	if ($low =~ /\bstage\s+(?:status|overview|record)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:on\s+)?stage\b/
		|| $low =~ /^\s*stage\s*$/
		|| $low =~ /\bstage\b[^.]*\b(?:status|stored|record)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_stage_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_stage_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_stage_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'stage_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an IDE-shaped question into guide_ide_answer arguments, or undef
# when the shape does not settle. Only reads of the panel's remembered
# record are claimed: the surface mode (Files/Agent), the tree's root,
# the open tabs and the active one, the unfolded folders, the remembered
# files and counts. The decline list is deliberate:
# - coding conversations, threads, turns and runs decline (Coding's);
# - the terminal and its commands decline (Terminal's);
# - Office documents decline (Office's);
# - Notes declines (Notes' own app);
# - the Folders app's jobs/listings decline;
# - the tree's children decline (the panel lists them live from disk);
# - file content, the buffer and excerpts decline (the text lives in the
#   browser, not in the panel's stored record);
# - saved-versus-unsaved declines (the draft is the browser's);
# - editor theme/wrap/font decline (the house theme owns them);
# - every command declines: opening, closing, creating or deleting a file
#   stays with the IDE window, and saving stages through
#   help::ide_intent_plan's ide save action. This parser only reads.
sub _voice_funnel_ide_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# The IDE's own mode question is a status read, not a coding ask.
	my $mode_ask = $low =~ /\bwhat\s+mode\s+is\s+(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\b(?:is|are)\s+(?:the\s+)?(?:ide|editor)\s+(?:in\s+)?(?:the\s+)?(?:files|agent)\s+mode\b/;

	# --- declines: the neighbours' shapes, first ---
	# Coding agent conversations, threads, turns and runs are Coding's.
	return undef if !$mode_ask && $low =~ /\bcoding\b|\bagents?\b|\bthreads?\b|\bconversations?\b|\bturns?\b|\bsubagents?\b|\bsteer\b|\bmodels?\b|\btokens?\b|\btranscript\b/;
	# The terminal and every command shape are the Terminal's.
	return undef if $low =~ /\bterminals?\b|\bshells?\b|\bbash\b|\bcommand\s+line\b|\bcommands?\b/;
	# Office documents are Office's own shapes.
	return undef if $low =~ /\boffice\b|\bdocuments?\b|\bpdfs?\b|\bspreadsheets?\b|\bslides?\b|\bdeck\b|\bword\s+file\b/;
	# Notes is its own app (a file called notes.txt still reads).
	return undef if $low =~ /\bnotes\b(?!\s*\.)/;
	# The Folders app's listing/job shapes are not the IDE tree.
	return undef if $low =~ /\bfolders?\b/
		&& $low !~ /\bide\b|\beditor\b|\btree\b|\bunfolded\b/
		&& $low =~ /\blist\b|\bjobs?\b|\bqueue\b|\bspace\b|\bseal\w*\b|\bbackground\b|\bwhat\b|\bwhich\b|\bshow\b/;
	# The tree's children are listed live by the panel, not stored.
	return undef if $low =~ /\bwhat(?:'s| is)\s+in\s+(?:the\s+)?(?:folder|tree|directory)\b/
		|| $low =~ /\blist\s+(?:the\s+)?files?\s+in\b/
		|| $low =~ /\bchildren\b|\bshow\s+me\s+the\s+tree\b/;
	# The editor's text, buffer and excerpts are never read.
	return undef if $low =~ /\bcontents?\b|\btext\s+of\b|\bbuffer\b|\bexcerpt\b|\bwhat\s+does\b.*\bsay\b/
		|| $low =~ /\bread\s+(?:the\s+|that\s+|this\s+)?file\b|\bcode\s+in\b|\blines?\s+of\b/;
	# Saved-versus-unsaved is the browser's draft, not the panel's record.
	return undef if $low =~ /\bunsaved\b|\bdirty\b|\bmodified\b|\buncommitted\b|\b(?:is|are)\s+(?:it|the file|the tab)\s+saved\b/;
	# The editor's theme, wrapping and font are the house theme's.
	return undef if $low =~ /\bthemes?\b|\bwrap(?:ping|s)?\b|\bfonts?\b|\bcolou?rs?\b/;
	# Every command; the staged ide save plan owns the save shapes.
	return undef if $low =~ /^(?:please\s+)?(?:open|close|save|write|create|delete|remove|edit|new|switch|press|commit)\b/
		|| $low =~ /\b(?:open|close|save|create|delete|remove|edit|switch)\s+(?:the\s+|this\s+|that\s+|my\s+)?(?:file|tab|editor|ide|buffer)\b/;

	# Only the IDE's own words are claimed; a bare file talk stays the model's.
	my $ctx = $low =~ /\bide\b|\beditor\b|\btree\b|\btabs?\b|\bopen\s+(?:files?|tabs?)\b|\bfiles?\s+(?:are\s+)?open\b|\btabs?\s+(?:are\s+)?open\b|\bunfolded\b|\bactive\s+(?:file|tab)\b/;
	return undef unless $ctx;

	# The active tab, before the one-file shapes it resembles.
	if ($low =~ /\bwhich\s+(?:file|tab)\s+is\s+active\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:the\s+)?active\s+(?:file|tab)\b/
		|| $low =~ /\bactive\s+(?:file|tab)\b/) {
		return { mode => 'active' };
	}

	# One named file: is X open?
	my $name;
	$name = $1 if $low =~ /\bis\s+(.+?)\s+open\s+in\s+(?:the\s+)?(?:ide|editor)\b/;
	$name = $1 if !defined $name && $low =~ /\bis\s+(?:the\s+)?file\s+(.+?)\s+open\b/;
	$name = $1 if !defined $name && $low =~ /\bwhat\s+about\s+(.+?)\s+(?:in\s+(?:the\s+)?(?:ide|editor)|as\s+a\s+tab)\b/;
	$name = $1 if !defined $name && $low =~ /\b(?:is|check)\s+(?:the\s+)?(?:file\s+)?(.+?)\s+open\b/;
	if (defined $name) {
		$name =~ s/^\s+|\s+$//g;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/\s+(?:please|open)$//;
		return { mode => 'tabs' } if $name =~ /^(?:a\s+|any\s+|the\s+)?(?:files?|tabs?|buffer)$/;
		return { mode => 'tab', name => $name } if length $name;
	}
	# Counts, before the lists they count.
	if ($low =~ /\bhow\s+many\s+(?:files?|tabs?)\s+(?:are\s+)?open\b/
		|| $low =~ /\bhow\s+many\s+(?:open\s+)?(?:files?|tabs?)\b/
		|| $low =~ /\bhow\s+many\s+folders?\s+(?:are\s+)?unfolded\b/) {
		return { mode => 'counts' };
	}
	# Folders unfolded and the tree's root.
	if ($low =~ /\bunfolded\s+folders?\b/
		|| $low =~ /\bfolders?\s+(?:are\s+)?unfolded\b/
		|| $low =~ /\bwhich\s+folders?\s+(?:are\s+)?(?:open|unfolded)\b/
		|| $low =~ /\bwhat\s+(?:folder|root)\s+(?:is\s+)?(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\bwhich\s+folder\s+(?:is\s+)?(?:the\s+)?(?:ide|editor)\s+(?:working\s+)?in\b/
		|| $low =~ /\bwhere\s+is\s+(?:the\s+)?ide\s+(?:working|rooted)\b/) {
		return { mode => 'folders' };
	}
	# The files the panel remembers.
	if ($low =~ /\brecent\s+(?:ide\s+)?files?\b/
		|| $low =~ /\bfiles?\s+the\s+ide\s+(?:remembers|has\s+opened)\b/
		|| $low =~ /\bwhat\s+files?\s+has\s+(?:the\s+)?ide\s+opened\b/) {
		return { mode => 'recent' };
	}
	# The open tabs.
	if ($low =~ /\bwhat\s+(?:files?|tabs?)\s+(?:are\s+)?open\b/
		|| $low =~ /\bwhich\s+(?:files?|tabs?)\s+(?:are\s+)?open\b/
		|| $low =~ /\b(?:which|what)\s+(?:file|tab)\s+(?:is\s+)?open\b/
		|| $low =~ /\bwhich\s+files?\s+(?:does|do)\s+(?:the\s+)?ide\s+(?:have\s+)?open\b/
		|| $low =~ /\b(?:is|are)\s+there\s+(?:any\s+)?(?:files?|tabs?)\s+open\b/
		|| $low =~ /\bis\s+(?:a\s+|the\s+|any\s+)?(?:file|tab|buffer)\s+open\b/
		|| $low =~ /\b(?:files?|tabs?)\s+open\s+in\s+(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+open\s+in\s+(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\blist\s+(?:the\s+)?open\s+(?:files?|tabs?)\b/
		|| $low =~ /\bshow\s+(?:me\s+)?(?:the\s+)?open\s+(?:files?|tabs?)\b/
		|| $low =~ /\blist\s+(?:my\s+|the\s+)?(?:ide\s+)?(?:tabs?|open\s+files?)\b/
		|| $low =~ /^\s*open\s+(?:files?|tabs?)\s*$/) {
		return { mode => 'tabs' };
	}
	# The whole remembered status.
	if ($low =~ /\bide\s+(?:status|overview|record)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:the\s+)?ide\b/
		|| $low =~ /^\s*ide\s*$/
		|| $low =~ /\bide\b[^.]*\b(?:status|state|stored|record)\b/
		|| $low =~ /\bhow\s+is\s+(?:the\s+)?ide\b/
		|| $mode_ask) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_ide_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_ide_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_ide_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'ide_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a power-shaped question into guide_power_answer arguments, or undef
# when the shape does not settle. This parser only reads the Power panel's
# stored record: the battery sample the panel caches (percent, charging, AC),
# the saved plan and CPU limit for mains and battery, the saved charge
# ceiling, the sleep and display blocks, the last plan applied, and counts.
# It declines, so their own lanes keep them:
# - embedded board, watch and deck batteries (Embedded's);
# - a phone's own battery (Phone's) and screen brightness (Display's);
# - sleep and rest shapes (last night, a diary, a schedule, a timer), alarms
#   and appointments (the Clock's and the agenda's); only the stored Power
#   sleep settings settle here;
# - the live CPU/thermal/fan readings, the sleep-state list and the daemon
#   probe (the Power window reads those live, so a spoken read declines);
# - uptime (no cached source), and every command: setting a plan, the charge
#   ceiling or a sleep block, sleeping, suspending, shutting down and
#   restarting all stay with the staged power actions or the panel itself.
sub _voice_funnel_power_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, then live probes and commands ---
	# Commands never become reads here; the staged power plans own the writes,
	# and sleep/suspend/shutdown are the Power window's own buttons.
	return undef if $low =~ /^(?:please\s+)?(?:turn|set|change|switch|put|enable|disable|stop|start|charge|recharge|make|boost|cap|raise|lower|increase|decrease|dim|brighten|shut|reboot|restart|suspend|hibernate|sleep)\b/;
	# Embedded boards, watches and decks: their battery is Embedded's.
	return undef if $low =~ /\b(?:watch|watches|deck|decks|teletype|boards?|pico|microcontroller|sensor|sensors|spare)\b/
		&& $low =~ /\bbatter|charge\b/;
	return undef if $low =~ /\b(?:watch|deck|board|pico|teletype)'?s?\s+battery\b/;
	# A phone's own battery is Phone's; this machine's battery is ours only
	# when the question is about this machine.
	return undef if $low =~ /\bphone'?s?\s+battery\b|\b(?:mobile|handset)\b[^.]*\bbattery\b|\bbattery\b[^.]*\b(?:phone|mobile|handset)\b/;
	# Screen brightness is Display's, not a Power setting.
	return undef if $low =~ /\bbrightness\b|\bdim\b|\bbrighten\b/
		|| $low =~ /\bdisplay\b[^.]*\b(?:bright|dim)\b/
		|| $low =~ /\bscreen\b[^.]*\b(?:brightness|bright|dim)\b/;
	# Sleep and rest shapes, alarms and appointments belong to their lanes.
	return undef if $low =~ /\bappointments?\b|\bmeetings?\b|\bnaps?\b|\bbed\s*time\b|\bbedtime\b/;
	return undef if $low =~ /\bsleep\b/
		&& $low =~ /\b(?:last\s+night|slept|diary|schedule|hours?|how\s+(?:long|much)|when|timer|alarm|wake|bed|rest)\b/;
	return undef if $low =~ /\b(?:alarm|timer|wake\s+me|remind\s+me)\b/;
	# The live CPU, thermal and fan readings have no cached source here. A CPU
	# limit is a saved plan setting, not a live CPU reading, so only the
	# reading words decline.
	return undef if $low =~ /\b(?:governor|frequency|mhz|ghz|temperature|temp|thermal|fan|sensor)\b/;
	return undef if $low =~ /\b(?:cpu|processor)\b[^.]*\b(?:speed|frequency|governor|temperature|temp|fan|usage|load)\b/;
	# Who writes the power knobs is a live helper probe.
	return undef if $low =~ /\b(?:who|what)\b[^.]*\b(?:manages?|managing|writes?)\b[^.]*\bpower\b/
		|| $low =~ /\bpower\s+(?:daemons?|manager)\b/
		|| $low =~ /\b(?:tlp|auto-?cpufreq|power-profiles-daemon)\b/;
	# Uptime is a live clock with no cached Power source.
	return undef if $low =~ /\buptime\b/;

	# The question must carry a power word and ask rather than command.
	my $has_power_word = $low =~ /\b(?:battery|batteries|charge|charging|charged|power|mains|ac|plugged|unplugged|cable|plan|profile|sleep|screen|lid|suspend|hibernate|hibernation)\b/;
	return undef unless $has_power_word;
	my $is_question = $low =~ /^(?:what|how|which|who|when|where|why|is|are|am|was|were|do|does|can|could|tell|show|list|read|give)\b/
		|| $low =~ /\b(?:status|level|percentage|percent|settings?|timeout|limit|ceiling|threshold|saved|configured|applied|active|in\s+use)\b/;
	return undef unless $is_question;

	# Counts of the stored plans and profiles.
	if ($low =~ /\bhow\s+many\b[^.]*\b(?:power\s+)?(?:plans?|profiles?|sources?|slots?)\b/
		|| $low =~ /\bcount\b[^.]*\b(?:plans?|profiles?|sources?)\b/) {
		return { mode => 'counts' };
	}
	# The saved charge ceiling before the current charge/charging shapes.
	if ($low =~ /\bcharge\b[^.]*\b(?:limit|ceiling|threshold|cap)\b/
		|| $low =~ /\b(?:limit|ceiling|threshold)\b[^.]*\bcharge\b/
		|| $low =~ /\bhow\s+(?:full|high)\b[^.]*\bcharge\b/) {
		return { mode => 'charge' };
	}
	# The applied/current profile before the saved plans.
	if ($low =~ /\b(?:applied|active|in\s+use|current|effective|running)\b[^.]*\b(?:plan|profile)\b/
		|| $low =~ /\b(?:plan|profile)\b[^.]*\b(?:applied|active|in\s+use|current|effective|running)\b/
		|| $low =~ /\bwhat\s+(?:power\s+)?profile\b/) {
		return { mode => 'profile' };
	}
	# The stored sleep and display settings, never a rest question above.
	if ($low =~ /\bsleep\s+(?:settings?|timeout|state|block|profile)\b/
		|| $low =~ /\b(?:screen|display)\s+(?:timeout|off|sleep)\b/
		|| $low =~ /\bscreen\s+off\s+after\b/
		|| $low =~ /\blid\b/
		|| $low =~ /\bsuspend\s+(?:depth|type)\b/
		|| $low =~ /\bwhen\s+(?:does|will)\s+the\s+screen\b/) {
		return { mode => 'sleep' };
	}
	# The saved plan and CPU limit, optionally for one source.
	if ($low =~ /\b(?:power\s+)?plan\b/ || $low =~ /\bpower\s+profile\b/ || $low =~ /\bcpu\s+limit\b/)
	{
		my $args = { mode => 'plan' };
		if ($low =~ /\b(?:on\s+)?(?:mains|ac|wall|plugged)\b/) { $args->{'name'} = 'ac'; }
		elsif ($low =~ /\b(?:on\s+)?battery\b/) { $args->{'name'} = 'battery'; }
		return $args;
	}
	# Charging and the power source.
	if ($low =~ /\b(?:charging|plugged(?:\s+in)?|unplugged|cable|mains|ac|power\s+source)\b/) {
		return { mode => 'charging' };
	}
	# The battery's own charge.
	if ($low =~ /\b(?:battery|batteries)\b/
		|| $low =~ /\bcharge\s+(?:level|left|remaining)\b/
		|| $low =~ /\bhow\s+much\s+(?:battery|power|charge)\b/
		|| $low =~ /\b(?:power|battery)\s+(?:level|percentage|percent)\b/) {
		return { mode => 'battery' };
	}
	# The whole stored status.
	if ($low =~ /\bpower\s+status\b|\bstatus\s+of\s+(?:the\s+)?power\b|\bhow\s+is\s+(?:the\s+)?power\b|\bpower\s+(?:summary|overview|setup)\b/) {
		return { mode => 'status' };
	}
	if ($low =~ /\bmy\s+power\b|\bthe\s+power\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_power_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_power_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_power_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'power_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a Clock-shaped question into guide_clock_answer arguments, or undef when
# the shape does not settle. The Clock panel's own stored state is the only
# source: the running timers and the shared Reminders, the house alarms and the
# next ring, a snoozed alarm, the stored format and house time zone, the chime
# choice and the finished timers. Only reads settle:
# - creating a reminder or an alarm declines: remind/schedule and the Clock
#   window own those writes, and the staged clock plan never makes one;
# - every command declines (start/stop/cancel a timer, snooze/dismiss an alarm,
#   set/wake me/remind me): help::clock_intent_plan stages the safe clock
#   writes and this parser only reads;
# - the agenda and a free/busy window decline (the appointment log owns them);
# - the world-clock list and the stopwatch decline: this browser keeps them in
#   localStorage, not in a server row;
# - the notifications app's notices, mail/chat/phone sources, music and the
#   weather keep their own lanes.
# Claimed: the whole status and counts, the running timers and reminders, the
# time left, the alarm list and one named alarm, the next alarm, the snooze
# state, the clock's format and time zone, and the stored chimes.
sub _voice_funnel_clock_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# The notifications app's own notices (a Clock notification is a reminder,
	# claimed below), the named mail/chat/phone sources and the agenda.
	return undef if $low =~ /\bnotificat\w*\b|\bnotices?\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|chats?|texts?|sms|voicemail)\b/;
	return undef if $low =~ /\b(?:agenda|calendar|appointments?|meetings?)\b/;
	return undef if $low =~ /\b(?:free|busy)\b/ && $low =~ /\b(?:am|is|are|was|were|when|what|which)\b/;
	# Music, weather and the other rooms keep their shapes.
	return undef if $low =~ /\b(?:music|song|track|playlist|weather|forecast)\b/;
	# The world-clock list and the stopwatch belong to this browser, and a time
	# in another city is the world clock's shape, not a stored row here.
	return undef if $low =~ /\bworld\s*-?\s*clocks?\b|\bstop\s*-?\s*watch\b/;
	return undef if $low =~ /\bwhat\s+time\s+is\s+it\b/;
	return undef if $low =~ /\btime\s*zone\b[^.]*\b(?:in|at)\s+(?!my\b|the\b|this\b|our\b)\w+/;
	return undef if $low =~ /\btime\s+in\s+[a-z]/;

	# --- declines: every command, next ---
	return undef if $low =~ /^(?:please\s+|can\s+you\s+|could\s+you\s+|would\s+you\s+)?(?:set|start|create|add|make|schedule|book|stop|cancel|end|kill|snooze|unsnooze|dismiss|turn|switch|toggle|delete|remove|clear|reset|restart|pause|resume|ring|test|wake|remind|change|move|adjust|enable|disable)\b/;
	return undef if $low =~ /\b(?:remind|wake)\s+me\b/;
	return undef if $low =~ /\b(?:start|stop|cancel|delete|remove|clear|reset|restart|pause|resume)\b[^.]*\b(?:timers?|countdowns?|alarms?|reminders?)\b/;
	return undef if $low =~ /\b(?:snooze|dismiss|toggle|enable|disable|ring|test)\b[^.]*\b(?:alarms?|timers?)\b/;

	# The clock itself must be named by a timer, alarm, reminder, clock or zone
	# word; without one, "what did I miss" and the like stay ambiguous.
	my $has_timer = $low =~ /\btimers?\b|\bcountdowns?\b/;
	my $has_alarm = $low =~ /\balarms?\b/;
	my $has_reminder = $low =~ /\breminders?\b/;
	my $has_clock = $low =~ /\bclocks?\b/;
	my $has_zone = $low =~ /\btime\s*zone\b|\btimezone\b|\btz\b/;
	return undef unless $has_timer || $has_alarm || $has_reminder || $has_clock || $has_zone;

	# A settled question or a list request; "my timer" alone is a command's
	# leftover, not a read.
	my $is_question = $low =~ /^(?:what|how|when|where|which|who|why|is|are|was|were|do|does|did|can|could|tell|show|list|read|give)\b/
		|| $low =~ /\b(?:status|overview|summary|history|left|remaining)\b/;
	return undef unless $is_question;

	my $clean_capture = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^(?:the|my|an?)\s+//;
		$v =~ s/\s+(?:please|now)$//;
		$v =~ s/[?.!]+\s*$//;
		return (length $v && length $v <= 60) ? $v : '';
	};

	# Counts, before the lists they count.
	if ($low =~ /\bhow\s+many\b[^.]*\b(?:alarms?|timers?|reminders?)\b/
		|| $low =~ /\b(?:alarms?|timers?|reminders?)\b[^.]*\bcount\b/) {
		return { mode => 'counts' };
	}
	# The clock's own display settings: format and house time zone.
	if ($low =~ /\b(?:clock\s+)?format\b/
		|| $low =~ /\b(?:12|24)[\s-]*(?:hour|hr)\b/
		|| $has_zone
		|| $low =~ /\bclock\s+(?:settings?|set\s+to)\b/) {
		return { mode => 'settings' };
	}
	# The stored chime choice: an alarm's sound, or a timer's chime flags.
	if ($low =~ /\bchimes?\b|\bringtone\b|\balarm\s+(?:sound|tune)\b/
		|| $low =~ /\bwhat\s+sound\b[^.]*\b(?:alarm|timer|reminder)\b/) {
		return { mode => 'chimes' };
	}
	# The finished and cancelled rows the list keeps.
	if ($low =~ /\b(?:finish(?:ed|es)?|completed|past|cancelled|canceled|history)\b[^.]*\b(?:timers?|reminders?)\b/
		|| $low =~ /\b(?:timers?|reminders?)\b[^.]*\b(?:finish(?:ed|es)?|completed|cancelled|canceled|history)\b/) {
		return { mode => 'history' };
	}
	# How long is left on a timer or reminder (not an alarm: its answer is next).
	if (($has_timer || $has_reminder) && $low !~ /\balarms?\b/) {
		if ($low =~ /\bhow\s+(?:much\s+)?(?:time|long)\b/
			|| $low =~ /\btime\s+left\b|\bleft\s+on\b|\bremaining\b|\bcountdown\b/) {
			my $name = '';
			$name = $clean_capture->($1)
				if $low =~ /\b(?:timer|reminder)\s+(?:for|named|called)\s+(.+)$/;
			return { mode => 'remaining', ($name ? (q => $name) : ()) };
		}
	}
	# The snooze state, before the alarm list: "which alarm is snoozed".
	if ($low =~ /\bsnooz(?:e|ed|es|ing)\b/) {
		return { mode => 'snooze' };
	}
	# The next alarm to ring.
	if ($low =~ /\bnext\b[^.]*\balarm\b/
		|| $low =~ /\balarm\b[^.]*\bnext\b/
		|| $low =~ /\bwhen\b[^.]*\balarm\b[^.]*\b(?:go(?:es)?\s+off|ring|fire)\b/
		|| $low =~ /\bwhat\s+time\b[^.]*\balarm\b[^.]*\b(?:go(?:es)?\s+off|ring|fire)\b/
		|| $low =~ /\bhow\s+long\b[^.]*\balarm\b/
		|| $low =~ /\bwhat\s+alarm\b[^.]*\b(?:is\s+)?next\b/) {
		return { mode => 'next' };
	}
	# One named alarm: "what is the wake alarm", "tell me about the nap alarm".
	if ($low =~ /\b(?:what\s+is|what's|tell\s+me\s+about|read|show|describe)\s+(?:me\s+)?(?:the\s+|my\s+)?(.+?)\s+alarm\b/) {
		my $name = $clean_capture->($1);
		return { mode => 'alarm', name => $name }
			if length $name
			&& $name !~ /^(?:next|first|last|any|all|this|that|it|time|clock|sound|chime|snoozed|ringing|set|off|on|status|list)$/;
	}
	# The reminders, then the timers, then the alarm list.
	if ($has_reminder && !$has_alarm) {
		return { mode => 'reminders' };
	}
	if ($has_timer && !$has_alarm) {
		return { mode => 'timers' };
	}
	if ($has_alarm) {
		return { mode => 'alarms' };
	}
	# The whole stored status, asked of the clock itself.
	if ($has_clock) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_clock_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_clock_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_clock_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'clock_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}


# ---- measures --------------------------------------------------------------
# A measure is recorded on the person's own app: each measure appointment
# carries an array in `measures`, and one element of that array is one reading
# ("weight":172.4, "steps":812, ...). The reading's own timestamp is the moment
# it was taken; the appointment's is the fallback. The keys a reading carries
# for the machinery are not measures.
our %VF_MEASURE_META = map { $_ => 1 } qw(ts timestamp uuid location place app server_time);

sub _voice_funnel_measure_key_ok($key) {
	return 0 unless defined $key && $key =~ /^[a-z][a-z0-9_]*$/;
	return $VF_MEASURE_META{$key} ? 0 : 1;
}

# A reading said the way a person reads it: a whole number keeps its thousands
# commas, a fraction keeps the digits it needs and no trailing zeroes.
sub _voice_funnel_measure_number($value) {
	return '' unless defined $value;
	my $s = "$value";
	return $s unless $s =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	if ($s =~ /\./) {
		$s = sprintf('%.2f', $value);
		$s =~ s/0+$//;
		$s =~ s/\.$//;
	}
	my ($sign, $int, $frac) = $s =~ /^(-?)(\d+)(?:\.(\d+))?$/;
	return "$value" unless defined $int;
	$int =~ s/(\d)(?=(\d{3})+$)/$1,/g;
	return $sign . $int . (defined $frac ? '.' . $frac : '');
}

# Every reading the person recorded in a window, one entry per measure key.
# The apps a self reading may have been filed under. "me" is the legacy self
# app and the alternate spelling is the same person, so a reading written before
# the one canonical app still counts; another person's app is never widened.
our $voice_funnel_self_measure_apps = sub {
	my ($app) = @_;
	my @apps = ($app);
	my $self = eval { &self_app() } || '';
	if (length $app && length $self && $app eq $self) {
		foreach my $legacy (qw(me jonathan_ferwerda)) {
			push @apps, $legacy unless grep { $_ eq $legacy } @apps;
		}
	}
	return @apps;
};

sub _voice_funnel_measure_entries($app, $from = undef, $to = undef) {
	return [] unless defined $app && length $app;
	my @apps = $voice_funnel_self_measure_apps->($app);
	my @rows;
	foreach my $one (@apps) {
		my $sql = 'select uuid, timestamp, measures from appointments where app = ? and measures like ?';
		my @params = ($one, '%{%');
		if (defined $from) { $sql .= ' and cast(timestamp as integer) >= ?'; push @params, $from; }
		if (defined $to) { $sql .= ' and cast(timestamp as integer) < ?'; push @params, $to; }
		$sql .= ' order by cast(timestamp as integer) asc';
		my $got = eval { &subs::db_query($sql, @params)->hashes } || [];
		push @rows, @{$got};
	}
	@rows = sort { (0 + ($a->{'timestamp'} // 0)) <=> (0 + ($b->{'timestamp'} // 0)) } @rows;
	my @out;
	foreach my $row ( @rows ) {
		my $arr = eval { decode_json($row->{'measures'}) } || [];
		next unless ref $arr eq 'ARRAY';
		foreach my $m ( @{$arr} ) {
			next unless ref $m eq 'HASH';
			foreach my $key ( keys %{$m} ) {
				next unless &_voice_funnel_measure_key_ok($key);
				my $v = $m->{$key};
				next if !defined $v || ref $v || !length "$v";
				my $ts = $m->{'ts'} // $m->{'timestamp'} // $row->{'timestamp'};
				next unless defined $ts && $ts =~ /^\d+$/;
				push @out, { key => $key, value => "$v", ts => 0 + $ts, uuid => ($m->{'uuid'} // $row->{'uuid'}) };
			}
		}
	}
	return \@out;
}

# The numeric readings of one measure in a window, oldest first.
sub _voice_funnel_measure_readings($app, $measure, $from = undef, $to = undef) {
	return [] unless defined $measure && length $measure;
	my @out;
	foreach my $e ( @{ &_voice_funnel_measure_entries($app, $from, $to) } ) {
		next unless $e->{'key'} eq $measure;
		next unless $e->{'value'} =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
		push @out, { ts => $e->{'ts'}, value => 0 + $e->{'value'}, uuid => $e->{'uuid'} };
	}
	return \@out;
}

# The measure names the house has recorded lately, so a spoken name can be
# resolved to the key the readings are filed under.
sub _voice_funnel_measure_keys($app) {
	return [] unless defined $app && length $app;
	my @apps = $voice_funnel_self_measure_apps->($app);
	my @rows;
	foreach my $one (@apps) {
		my $got = eval {
			&subs::db_query(
				'select measures from appointments where app = ? and measures like ? order by cast(timestamp as integer) desc limit 200',
				$one, '%{%'
			)->hashes;
		} || [];
		push @rows, @{$got};
	}
	my (%seen, @keys);
	foreach my $row ( @rows ) {
		my $arr = eval { decode_json($row->{'measures'}) } || [];
		next unless ref $arr eq 'ARRAY';
		foreach my $m ( @{$arr} ) {
			next unless ref $m eq 'HASH';
			foreach my $key ( keys %{$m} ) {
				next unless &_voice_funnel_measure_key_ok($key);
				next if $seen{$key}++;
				push @keys, $key;
			}
		}
	}
	return \@keys;
}

# A spoken measure name to its recorded key: the exact slug first, then the
# singular, then the one key that carries every word. Nothing guessed when more
# than one key fits.
sub _voice_funnel_measure_key($app, $words) {
	my $want = lc(defined $words ? $words : '');
	$want =~ s/[^a-z0-9]+/ /g;
	$want =~ s/^\s+|\s+$//g;
	$want =~ s/\s+/ /g;
	return '' unless length $want;
	my $slug = $want;
	$slug =~ s/ /_/g;
	my $keys = &_voice_funnel_measure_keys($app);
	my %has = map { $_ => 1 } @{$keys};
	return $slug if $has{$slug};
	my $sing = $slug;
	$sing =~ s/s$//;
	return $sing if $has{$sing};
	my @want = split / /, $want;
	my @hit = grep {
		my $key = $_;
		$key =~ s/_/ /g;
		my $ok = 1;
		foreach my $w ( @want ) { $ok = 0 if index($key, $w) < 0; }
		$ok;
	} @{$keys};
	return scalar(@hit) == 1 ? $hit[0] : '';
}

# The unit a measure is kept in, from the app's own measure definitions.
sub _voice_funnel_measure_unit($app, $measure) {
	my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || '';
	my $defs = eval { decode_json($raw) } || {};
	my $def = ref $defs eq 'HASH' ? $defs->{$measure} : undef;
	return (ref $def eq 'HASH' && defined $def->{'unit'}) ? $def->{'unit'} : '';
}

# The measure questions a wrist can ask: the last weigh-in and its date, the
# weight trend, the steps taken in a day or week, the step goal, what was
# measured today, a named measure's latest reading, and last night's sleep.
# Each becomes the same arguments the Guide's measure route takes, so the screen
# and the wrist read one answer. A shape another resolver owns, or one the house
# has no reading for, returns undef so the Guide keeps the turn.
sub voice_funnel_measure_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	my ($measure, $period, $when, $reading, $average);
	# A span named in the question ("the last 6 months", "past 3 weeks") is the
	# period a change or an average reads over.
	my $span;
	if ($low =~ /\b(?:last|past|previous|trailing)\s+(?:the\s+)?(\d+)\s+(minute|hour|day|week|month|year)s?\b/
		|| $low =~ /\b(?:in|over|during)\s+(?:the\s+)?(\d+)\s+(minute|hour|day|week|month|year)s?\b/) {
		$span = $1 . ' ' . $2 . ($1 == 1 ? '' : 's');
	}

	if (($low =~ /\b(?:average|mean|averaged|averaging)\b/)
		&& $low =~ /\bweigh(?:t|ts|ed|ing|s)?\b/) {
		($measure, $average) = ('weight', 1);
	}
	elsif ($low =~ /\bweigh(?:t|ts|ed|ing)?\b/ && $low =~ /\b(?:least|lowest|lightest|minimum|min)\b/
		&& $low =~ /\b(?:ever|all\s+time|recorded|weighed|weigh\s+in)\b/) {
		($measure, $when) = ('weight', 'low');
	}
	elsif ($low =~ /\bweigh(?:t|ts|ed|ing)?\b/
		&& ($low =~ /\b(?:highest|heaviest|maximum|max)\b/ || $low =~ /\bmost\b(?!\s+recent)/)
		&& $low =~ /\b(?:ever|all\s+time|recorded|weighed|weigh\s+in)\b/) {
		($measure, $when) = ('weight', 'high');
	}
	elsif ($low =~ /\bweigh(?:ed|ing|s)?\b/ && $low =~ /\b(?:when|what\s+day|how\s+long\s+ago)\b/
		&& $low =~ /\b(?:last|latest|most\s+recent)\b/) {
		($measure, $when) = ('weight', 'last');
	}
	elsif (defined $span && $low =~ /\bweigh(?:t|ts|ed|ing)?\b/
		&& $low =~ /\b(?:gain(?:ed|ing)?|lost|losing|loss|lose|trend|trending|direction|progress|going)\b/) {
		($measure, $period, $when) = ('weight', $span, 'change');
	}
	elsif ($low =~ /\bweigh(?:t|ts)?\b/ && $low =~ /\b(?:trend|trending|gaining|losing|lost|gained|direction|progress|going)\b/) {
		($measure, $when) = ('weight', 'trend');
	}
	elsif ($low =~ /\bwhat\s+(?:did|have|was)\s+(?:i|we)\s+(?:measure|measured|record|recorded|log|logged)\b/
		&& $low =~ /\btoday\b/) {
		($measure, $when) = ('today', '');
	}
	elsif ($low =~ /\bstep(?:s)?\b/ && $low =~ /\b(?:goal|target|budget)\b/
		&& $low =~ /\b(?:on\s+track|on\s+target|am\s+i|how\s+am\s+i|doing|reach|reached|meet|hit)\b/) {
		($measure, $when) = ('steps', 'goal');
	}
	elsif ($low =~ /\bstep(?:s)?\b/ && $low =~ /\b(?:avg|average|mean|per\s+day|a\s+day|daily)\b/) {
		my $p = defined $span ? $span
			: $low =~ /\bthis\s+week\b|\bweek\b/ ? 'week'
			: $low =~ /\bthis\s+year\b|\byear\b/ ? 'year'
			: 'month';
		($measure, $period, $when) = ('steps', $p, 'average');
	}
	elsif ($low =~ /\b(?:step(?:s)?|walk(?:ed|ing)?)\b/
		&& $low =~ /\b(?:what\s+time|when\s+did|part\s+of\s+the\s+day|morning|afternoon|evening|night|breakdown|hourly|by\s+hour)\b/) {
		($measure, $period, $when) = ('steps', 'day', 'parts');
	}
	elsif ($low =~ /\bstep(?:s)?\b/
		&& ($low =~ /\b(?:how\s+many|take|took|walked|count|number)\b/ || $low =~ /\b(?:today|this\s+week)\b/)) {
		($measure, $period) = ('steps', $low =~ /\bthis\s+week\b|\bweek\b/ ? 'week' : 'day');
	}
	elsif ($low =~ /\b(?:how\s+much|how\s+long)\b.*\bsleep\b|\bsleep\b.*\blast\s+night\b|\bhow\s+did\s+i\s+sleep\b/) {
		($measure, $when) = ('sleep', 'last night');
	}
	elsif ($low =~ /\b(?:latest|last|most\s+recent)\b.*\bread(?:ing)?\b/ || $low =~ /\bread(?:ing)?\s+(?:for|of)\b/) {
		my $name;
		if ($low =~ /\bread(?:ing)?\s+(?:for|of)\s+(.+?)\s*[?.!]*$/) { $name = $1; }
		elsif ($low =~ /\bwhat(?:'s|s| is)\s+my\s+(?:latest\s+|last\s+|most\s+recent\s+)?(.+?)\s+read(?:ing)?\b/) { $name = $1; }
		elsif ($low =~ /\b(?:latest|last|most\s+recent)\s+(.+?)\s+read(?:ing)?\b/) { $name = $1; }
		return undef unless defined $name;
		$name =~ s/^\s*(?:the|my|our)\s+//;
		$name =~ s/\s+$//;
		return undef unless length $name;
		($measure, $reading) = ('reading', $name);
	}
	else {
		return undef;
	}

	# "what's my average weight this month" is a mean over the readings in the
	# period, not the latest value or the trend. The house zone bounds it, and a
	# period with no readings leaves the turn.
	if ($average) {
		my $app = eval { &subs::voice_funnel_self_app() } || '';
		return undef unless length $app;
		my $now = &subs::rightNow();
		my ($from, $to, $label);
		if ($low =~ /\b(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\b/) {
			my $anchor = eval { &subs::resolve_when($1, $now) };
			return undef unless defined $anchor;
			($from, $to) = &subs::period_bounds('month', $anchor);
			$label = 'in ' . ucfirst(lc($1));
		}
		elsif ($low =~ /\blast\s+week\b/) {
			my ($this) = &subs::period_bounds('week', $now);
			($from, $to) = &subs::period_bounds('week', $this - 1000);
			$label = 'last week';
		}
		elsif ($low =~ /\bthis\s+week\b|\bweek\b/) {
			($from, $to) = &subs::period_bounds('week', $now);
			$label = 'this week';
		}
		elsif ($low =~ /\blast\s+month\b/) {
			my ($this) = &subs::period_bounds('month', $now);
			($from, $to) = &subs::period_bounds('month', $this - 1000);
			$label = 'last month';
		}
		elsif ($low =~ /\blast\s+year\b/) {
			my ($this) = &subs::period_bounds('year', $now);
			($from, $to) = &subs::period_bounds('year', $this - 1000);
			$label = 'last year';
		}
		elsif ($low =~ /\bthis\s+year\b|\byear\b/) {
			($from, $to) = &subs::period_bounds('year', $now);
			$label = 'this year';
		}
		else {
			($from, $to) = &subs::period_bounds('month', $now);
			$label = 'this month';
		}
		return undef unless defined $from && defined $to;
		my $readings = &_voice_funnel_measure_readings($app, 'weight', $from, $to);
		return undef unless ref $readings eq 'ARRAY' && @{$readings};
		my $sum = 0;
		$sum += $_->{'value'} for @{$readings};
		my $n = scalar @{$readings};
		my $mean = $sum / $n;
		my $unit = &_voice_funnel_measure_unit($app, 'weight');
		$unit = '' if lc($unit) eq 'weight';
		my $speech = 'Your average weight ' . $label . ' was '
			. &_voice_funnel_measure_number($mean) . (length $unit ? ' ' . $unit : '')
			. ', across ' . $n . ($n == 1 ? ' reading.' : ' readings.');
		return { handled => 1, kind => 'measure', measure => 'weight', count => $n, speech => $speech };
	}

	my $answer = eval { &Manager::help_measure($measure, $period // 'month', undef, $when, $reading) };
	return undef unless ref $answer eq 'HASH' && defined $answer->{'text'} && !$answer->{'error'};
	# A resolver that says "no readings" is not an answer: the Guide keeps the
	# turn rather than the wrist claiming the house has measured nothing.
	return undef if defined $answer->{'count'} && !$answer->{'count'};
	return undef if defined $answer->{'readings'} && !$answer->{'readings'};
	return {
		%$answer,
		handled => 1, kind => 'measure', speech => $answer->{'text'},
	};
}

# An appointment entry as a person hears it: the note is the title, and an entry
# with no note is named by its app. A clipped title is cut at a word boundary so
# the spoken line stays short.
sub _voice_funnel_agenda_label($row) {
	my $title = &_voice_funnel_note_text($row->{'notes'});
	$title =~ s/\s+/ /g;
	if (length $title) {
		if (length($title) > 80) {
			my (@kept, $chars);
			foreach my $word ( split / /, $title ) {
				my $add = @kept ? 1 + length($word) : length($word);
				last if ($chars // 0) + $add > 80;
				push @kept, $word;
				$chars += $add;
			}
			$title = join ' ', @kept;
			$title =~ s/\s+$//g;
		}
		return $title;
	}
	my $app = $row->{'app'} // '';
	my $label = eval { &subs::format_name($app) } || $app;
	return length $label ? $label : 'appointment';
}

# The clock time a spoken entry carries: "9am", "3:30pm".
sub _voice_funnel_agenda_clock($ts) {
	my $clock = localtime(int($ts / 1000))->strftime('%I:%M%p');
	$clock =~ s/^0//;
	$clock = lc $clock;
	$clock =~ s/:00(?=[ap]m\z)//;
	return $clock;
}

# The appointment types that are events on the calendar by default: a session's
# start and stop, a record and a command run. Every other type an appointment
# can carry - a measurement, a note, a picture, an invoice, a quote or a
# transaction - is a record of the day, not an event on it. A house may name its
# own set with the synced agenda_types setting; an unset, empty or unusable
# value keeps this default, so a typo never hides the whole day.
our @VF_AGENDA_EVENT_TYPES = qw(start stop record command);

# Answer "what's on today/tomorrow/this week" and "what's my next appointment"
# from the same appointments the Guide's history reads, without a model. Only
# the calendar's event types are read, a daily measurement and a photo or bill
# are left out, each row is gated by the app's visibility and the private lock,
# and the period's rows are grouped by local day. It claims only those shapes;
# an unresolved period or a next appointment with no future row returns undef so
# the Guide keeps its turn.
sub voice_funnel_agenda_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	my ($period, $which);
	# A follow-up ("what's after that?") carries the previous appointment's own
	# instant as `after`; read past it instead of returning the same next row
	# again. `skip` may step further still. A ten-digit figure is Unix seconds;
	# the ledger keeps milliseconds.
	my $after_raw = $meta->{'after'};
	my $after_ts;
	if (defined $after_raw && !ref $after_raw && "$after_raw" =~ /^\d+$/) {
		$after_ts = 0 + $after_raw;
		$after_ts *= 1000 if $after_ts > 0 && $after_ts < 100000000000;
	}
	my $skip = (defined $meta->{'skip'} && !ref $meta->{'skip'} && "$meta->{'skip'}" =~ /^\d+$/)
		? 0 + $meta->{'skip'} : 0;
	if (defined $after_ts
		|| $low =~ /\b(?:what(?:'s|s| is)?\s+)?after\s+that\b/
		|| $low =~ /\bnext\s+one\b/
		|| $low =~ /\bwhat(?:'s|s| is)?\s+next\b/) {
		$which = 'next';
	}
	elsif ($low =~ /\bnext\s+(?:appointment|event|meeting)\b/
		&& $low =~ /\b(?:my|our|calendar|agenda|schedule)\b/) {
		$which = 'next';
	}
	else {
		my $ask = $low =~ /\bwhat(?:'s|s| is)?\s+(?:on|happening)\b/
			|| $low =~ /\bwhat(?:'s|s| is)?\s+(?:my|our)\s+(?:calendar|agenda|schedule)\b/
			|| $low =~ /\bwhat\s+(?:do|have)\s+(?:i|we)\s+(?:have|got)\b/;
		return undef unless $ask;
		$period = $low =~ /\bthis\s+week\b/ ? 'this week'
			: $low =~ /\btomorrow\b/ ? 'tomorrow'
			: $low =~ /\btoday\b/ ? 'today'
			: '';
		return undef unless length $period;
	}
	my $device = $meta->{'chip_id'};
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	my $gate = sub {
		my ($row) = @_;
		my $app = $row->{'app'} // '';
		return 0 unless length $app;
		return 0 unless eval { &Manager::help_app_visible($app, $device) } || 0;
		return 0 if (eval { &subs::appointment_private_now($row) } || 0) && !$private_open;
		return 1;
	};
	my $now = &subs::rightNow();
	# The event-type set is a house choice: one synced setting names the types
	# the agenda reads. Unset, empty or unusable keeps the calendar's own four.
	my $configured = eval { &subs::setting_grabber({ app => '__president', setting => 'agenda_types', device => 'all' }) };
	my @event_types;
	if (defined $configured && length $configured) {
		my %seen;
		@event_types = grep { /^[a-z][a-z0-9_]*$/ && !$seen{$_}++ }
			map { lc } split /[\s,]+/, $configured;
	}
	@event_types = @VF_AGENDA_EVENT_TYPES unless @event_types;
	# The same resolved event-type set narrows both shapes: a day or week list and
	# the next appointment read only the rows the calendar draws as events.
	my $event_sql = join ',', map { '?' } @event_types;
	if (defined $which && $which eq 'next') {
		# The anchor is the later of now and the row just spoken, so a follow-up
		# starts strictly after it. Without `after` the old "next from now" read
		# is unchanged.
		my $next_after = (defined $after_ts && $after_ts > $now) ? $after_ts : $now;
		my $bound = defined $after_ts ? '>' : '>=';
		my $rows = eval {
			&subs::db_query(
				"select uuid, app, type, timestamp, duration, notes from appointments where cast(timestamp as integer) $bound ? and type in ($event_sql) order by cast(timestamp as integer) asc limit 100",
				$next_after, @event_types)->hashes;
		} || [];
		my $left = $skip;
		foreach my $row ( @{$rows} ) {
			my $ts = $row->{'timestamp'};
			next unless defined $ts && $ts =~ /^\d+$/;
			next unless $ts > $next_after;
			next unless $gate->($row);
			if ($left > 0) { $left--; next; }
			my $label = &_voice_funnel_agenda_label($row);
			my $clock = &_voice_funnel_agenda_clock($ts);
			my $day = localtime(int($ts / 1000))->strftime('%A, %B %d');
			my $dur_ms = (defined $row->{'duration'} && $row->{'duration'} =~ /^-?\d+$/)
				? abs($row->{'duration'} + 0) : 0;
			my $duration = $dur_ms ? &_voice_funnel_duration($dur_ms) : '';
			my $base = 'Your next appointment is ' . $label . ' at ' . $clock . ' on ' . $day;
			my $speech;
			# The same next row answers three shapes: how long it lasts, when it
			# ends, and how long until it starts. Each reads the duration it has.
			if ($low =~ /\bhow\s+(?:much\s+)?time\b.*\bbefore\b|\bhow\s+long\s+(?:until|before)\b|\bhow\s+soon\b/) {
				my $gap = eval { &subs::duration_sayer(($ts - $now) / 1000) } // '';
				$speech = length $gap
					? 'Your next appointment is in ' . $gap . ': ' . $label . '.'
					: $base . '.';
			}
			elsif ($low =~ /\b(?:when|what\s+time)\b.*\bends?\b/ && $dur_ms) {
				my $end_ts = $ts + $dur_ms;
				my $end_clock = &_voice_funnel_agenda_clock($end_ts);
				my $end_day = localtime(int($end_ts / 1000))->strftime('%A, %B %d');
				$speech = 'Your next appointment, ' . $label . ', ends at ' . $end_clock . ' on ' . $end_day . '.';
			}
			else {
				$speech = $base . (length $duration ? ', for ' . $duration : '') . '.';
			}
			return {
				handled => 1, kind => 'agenda', which => 'next',
				app => $row->{'app'}, title => $label, timestamp => 0 + $ts,
				duration => $dur_ms,
				speech => $speech,
			};
		}
		return undef;
	}
	my $unit = $period eq 'this week' ? 'week' : 'day';
	my $anchor = $period eq 'tomorrow' ? $now + 86400000 : $now;
	my ($begin, $end) = &subs::period_bounds($unit, $anchor);
	return undef unless defined $begin && defined $end;
	my $rows = eval {
		&subs::db_query(
			"select uuid, app, type, timestamp, notes from appointments where cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? and type in ($event_sql) order by cast(timestamp as integer) asc",
			$begin, $end, @event_types)->hashes;
	} || [];
	my @entry;
	foreach my $row ( @{$rows} ) {
		my $ts = $row->{'timestamp'};
		next unless defined $ts && $ts =~ /^\d+$/;
		next unless $gate->($row);
		push @entry, {
			ts => 0 + $ts,
			label => &_voice_funnel_agenda_label($row),
			clock => &_voice_funnel_agenda_clock($ts),
			day => localtime(int($ts / 1000))->strftime('%Y-%m-%d'),
			day_name => localtime(int($ts / 1000))->strftime('%A'),
		};
	}
	my $count = scalar @entry;
	return {
		handled => 1, kind => 'agenda', period => $period, count => 0,
		speech => 'Nothing on ' . $period . '.',
	} unless $count;
	my @shown = $count > 8 ? @entry[0 .. 7] : @entry;
	my $more = $count > 8 ? ' and ' . ($count - 8) . ' more' : '';
	my $speech;
	if ($period eq 'this week') {
		my (@group, $cur);
		foreach my $e ( @shown ) {
			if (!$cur || $cur->{'key'} ne $e->{'day'}) {
				$cur = { key => $e->{'day'}, name => $e->{'day_name'}, items => [] };
				push @group, $cur;
			}
			push @{$cur->{'items'}}, $e->{'label'} . ' at ' . $e->{'clock'};
		}
		my @span = map { $_->{'name'} . ', ' . &_voice_funnel_list(@{$_->{'items'}}) } @group;
		$speech = 'This week you have ' . ($count == 1 ? 'one appointment' : $count . ' appointments')
			. ': ' . join('; ', @span) . $more . '.';
	}
	else {
		$speech = ucfirst($period) . ' you have ' . ($count == 1 ? 'one appointment' : $count . ' appointments')
			. ': ' . &_voice_funnel_list(map { $_->{'label'} . ' at ' . $_->{'clock'} } @shown) . $more . '.';
	}
	return { handled => 1, kind => 'agenda', period => $period, count => $count, speech => $speech };
}

sub voice_funnel_fast($text, $meta = {}) {
	my $low = lc(defined $text ? $text : '');
	# A stacked request ("play music, and go full screen") is one program for the
	# Guide's intent chain, not a single fast answer: letting one resolver claim
	# the whole line would drop the other commands.
	if (&_voice_funnel_help()) {
		my $clauses = eval { &help::guide_command_split($text) } || 0;
		return undef if $clauses >= 2;
	}
	# Notes and tasks claim their own shapes before any other resolver: a note
	# about the weather is a note, and a task list named after an app is a task
	# list. Neither can be mistaken for a forecast, a visit or a place.
	my $note = &voice_funnel_note_answer($text, $meta);
	return $note if $note;
	my $task = &voice_funnel_task_answer($text, $meta);
	return $task if $task;
	# The measure answers read the person's own readings before history can read
	# "when did I last weigh myself" as a visit.
	my $measure = &voice_funnel_measure_answer($text, $meta);
	return $measure if $measure;
	# The recall analytics (doing at a moment, longest, time spent, friends,
	# seen/unseen, last talk, most time) read the same appointments before the
	# weather/person/place/agenda/history resolvers can read the words as one of
	# their own shapes. An ambiguous person or period stays undef here.
	my $recall = &voice_recall_answer($text, $meta);
	return $recall if $recall;
	# The inventory panel and the warehouse shelf read the same appointments
	# and stock rows recall declines: relative periods it has no words for
	# ("three weeks ago"), anchored comparisons, and the shelf's own shapes
	# (on hand, running low, purchases). Each declines whatever does not
	# settle on one app or item, so the Guide keeps the turn.
	# How an app is doing against the budgets it has set, before the
	# inventory panel's own budget mode (which speaks only value, target
	# and status) and before the life answers' remaining line (which
	# speaks every reading as money and cannot read a duration entry):
	# settled budget questions go to the budget answer, everything else
	# falls through to them.
	my $budget = &voice_funnel_budget_answer($text, $meta);
	return $budget if $budget;
	my $inventory = &voice_funnel_inventory_answer($text, $meta);
	return $inventory if $inventory;
	my $warehouse = &voice_funnel_warehouse_answer($text, $meta);
	return $warehouse if $warehouse;
	# The accounting gaps the money tool leaves: statement lines,
	# breakdowns, income, refunds, transfers, averages, compares, open
	# bills and schedules, payments made and receivables. A plain balance
	# or spend total stays the money tool's and declines here.
	my $accounting = &voice_funnel_accounting_answer($text, $meta);
	return $accounting if $accounting;
	# The shopping list itself: what is on it, what is needed or wanted,
	# what is due to buy and why, one item's place, receipts and barcodes.
	# The errand market reads below still own the plain needs/wants shapes
	# they already speak; this parser settles the rest.
	my $market = &voice_funnel_market_answer($text, $meta);
	return $market if $market;
	# The till itself: open orders and their totals, catalogue prices,
	# what sold in a period, who is on shift, customers, quotes, the
	# floor and the printers. Money, budget and on-hand shapes decline
	# above (their own parsers ran first), and till commands decline to
	# the daily voice mirror below.
	my $store = &voice_funnel_store_answer($text, $meta);
	return $store if $store;
	# Mail, the gallery and the magazine in that order: each declines the
	# others' shapes (budget words, duration shapes, music shapes) before
	# claiming its own.
	my $email = &voice_funnel_email_answer($text, $meta);
	return $email if $email;
	my $gallery = &voice_funnel_gallery_answer($text, $meta);
	return $gallery if $gallery;
	my $news = &voice_funnel_news_answer($text, $meta);
	return $news if $news;
	# The house Office documents, after the magazine: each declines the
	# other panels' shapes (notes and tasks ran first above; mail, news,
	# photos and money shapes decline in the parser itself).
	my $office = &voice_funnel_office_answer($text, $meta);
	return $office if $office;
	# The player itself: where it is in the track, the queue as a list,
	# the speaker it plays through, the effects rack and the settings'
	# current state. Bare transport, named play, volume and the media
	# answer's own now-playing/next shapes decline here (see the parser).
	my $music = &voice_funnel_music_answer($text, $meta);
	return $music if $music;
	# The People panel itself: the roster, who is in a named group,
	# the coming birthdays, counts, groups and staff roles. The
	# person and history answers' own spoken shapes decline here and
	# settle later in this chain (see the parser).
	my $people = &voice_funnel_people_answer($text, $meta);
	return $people if $people;
	# The travel lists TravelVoice and the place funnel do not speak: the
	# measured places, the day's route in order, the trips, the cached
	# branch searches, the home-plate duties and the counts. Their own
	# where/distance/nearest shapes decline in the parser (see above).
	my $travel_query = &voice_funnel_travel_answer($text, $meta);
	return $travel_query if $travel_query;
	# The appointment log itself: period lists, counts, word search, a
	# named app/person/place/project/club filter, upcoming/recent and
	# booked time. Agenda's today/next, recall's analytics, history's
	# last-saw, money and spoken free/busy decline in the parser (see it).
	my $appointments = &voice_funnel_appointments_answer($text, $meta);
	return $appointments if $appointments;
	# The Studio's own engine and saved libraries: the last song and
	# song list, the transport, the engine, the palette and one pedal,
	# and the saved boards and racks. Music playback, volume, synth
	# presets, measuring and every command decline in the parser.
	my $studio = &voice_funnel_studio_answer($text, $meta);
	return $studio if $studio;
	# The Synth preset library: instruments, sounds matching words, one
	# sound and its named controls. Music playback, Studio transport
	# and pedals, volume, the open window's chosen sound and every
	# command decline in the parser (see it).
	my $synth = &voice_funnel_synth_answer($text, $meta);
	return $synth if $synth;
	# The call log itself: recent and missed calls, callers waiting for a
	# call back, voicemail, screened-call words, the screening switch and
	# live call state. Chat texting, who-a-person-is, last-saw and every
	# command decline in the parser (see it) - it only reads.
	my $phone = &voice_funnel_phone_answer($text, $meta);
	return $phone if $phone;
	# The Chat panel's conversations: lists, the latest, unread, a word
	# search and one conversation named by person. Email, pen-room, phone
	# call, who-is-person and command shapes decline in the parser.
	my $chat = &voice_funnel_chat_answer($text, $meta);
	return $chat if $chat;
	# The Embedded boards: batteries, presence, shown rooms and firmware
	# status. Host-computer battery, house climate/lights, people
	# presence and every command (firmware sends outright) decline in
	# the parser (see it) - it only reads.
	my $embedded = &voice_funnel_embedded_answer($text, $meta);
	return $embedded if $embedded;
	# The Folders jobs, queue, space and one folder's listing. Gallery and
	# music media, sealing business, office documents and every command
	# decline in the parser, and a locked folders shape declines there too,
	# leaving the locked speech to the tool when the model calls it.
	my $folders = &voice_funnel_folders_answer($text, $meta);
	return $folders if $folders;
	# The Network panel's stored record: status, the last applied
	# connection, saved networks/profiles, the management switch, the
	# stored public-IP lookup, the relay settings and lately seen JawnOS
	# Bluetooth devices. Live readings (internet, interfaces, VPN,
	# radio/signal, Bluetooth power), board radios, phone signal, power
	# and every command decline in the parser - it only reads.
	my $network = &voice_funnel_network_answer($text, $meta);
	return $network if $network;
	# The Health record: status, today's feelings and symptoms, recent
	# feelings listed or searched, one named symptom and a period's history.
	# Feeling logging and check-in answers, doctor/rest/sleep shapes, measure
	# shapes, people, travel and agenda shapes decline in the parser, and a
	# locked health shape declines there too, leaving the locked speech (and
	# the fingerprint ask) to the tool and the private core.
	my $health = &voice_funnel_health_answer($text, $meta);
	return $health if $health;
	# The Security panel's readable state: house lock status, paired
	# devices, waiting device requests, padlock contexts and gate,
	# recovery/share/rotation booleans, share counts and a lockdown.
	# Box-office approvals, Configure settings, embedded presence,
	# secret-value asks and every command (lock/unlock the house,
	# approve, revoke, rotate, restart) decline in the parser - it
	# only reads, and a locked shape declines there too, leaving the
	# locked speech (and the fingerprint ask) to the tool and the
	# private core.
	my $security = &voice_funnel_security_answer($text, $meta);
	return $security if $security;
	# The Sound panel's own reading: this machine's or a named target's
	# volume, the default output (current sound target), the other
	# outputs, the targets list, house channels, house level/profiles,
	# inputs and counts. Music playback/queue/outputs/effects, Stage
	# scenes and house devices, patchbay/engine meters, alarm chimes
	# and every volume command decline in the parser - commands keep
	# routing to the staged set_volume/set_target plans and the
	# nudge-volume spoken lane.
	my $sound = &voice_funnel_sound_answer($text, $meta);
	return $sound if $sound;
	my $stage = &voice_funnel_stage_answer($text, $meta);
	return $stage if $stage;
	# The IDE panel's remembered record: the Files or Agent mode, the tree's
	# root, the open tabs and the active one, the unfolded folders, the
	# remembered files and counts. Coding conversations, the terminal,
	# Office documents, Notes, the Folders app's jobs, the tree's children,
	# file text and buffers, saved state, editor theme/wrap/font and every
	# command decline in the parser - it only reads.
	my $ide = &voice_funnel_ide_answer($text, $meta);
	return $ide if $ide;
	# The Power panel's own stored record: the cached battery sample, the
	# saved plan and CPU limit for each source, the charge ceiling, the
	# sleep and display blocks, the last plan applied, and counts. Embedded
	# board, watch and deck batteries, a phone's battery, screen brightness,
	# sleep/rest and appointment shapes, the live CPU/thermal/fan readings,
	# the daemon probe, uptime and every command decline in the parser.
	my $power = &voice_funnel_power_answer($text, $meta);
	return $power if $power;
	# The Clock panel's own stored state: the running timers and shared
	# Reminders, the time left, the house alarms and the next ring, a snoozed
	# alarm, the clock's format and house time zone, the stored chimes and the
	# finished timers. Creating a reminder or an alarm declines to the
	# remind/schedule lanes and the Clock window, the agenda/free-busy window,
	# the browser's own world clock/stopwatch and every command decline in the
	# parser - starting/stopping a timer and snoozing stage through
	# help::clock_intent_plan.
	my $clock = &voice_funnel_clock_answer($text, $meta);
	return $clock if $clock;
	# The Notifications panel's own notices: the list, the latest, unread
	# and seen, a word/tag/app search, counts and status. Reminders (the
	# clock lane), email/chat/phone notification sources named by name,
	# the agenda and every command decline in the parser - clearing and
	# marking seen stage through notifications_intent_plan, and a bare
	# "what did I miss" with no notifications word stays ambiguous.
	my $notifications = &voice_funnel_notifications_answer($text, $meta);
	return $notifications if $notifications;
	# Wave 2's family resolvers: travel distance/nearest/named moment, media
	# counts/next episode, and the daily shapes. Each returns undef when it is not
	# sure, so the natural-language Guide keeps the turn.
	my $travel = &voice_travel_answer($text, $meta);
	return $travel if $travel;
	my $media = &voice_media_answer($text, $meta);
	return $media if $media;
	my $daily = &voice_daily_answer($text, $meta);
	return $daily if $daily;
	# Wave 3 family resolvers. Each returns undef when it is not sure, so the
	# natural-language Guide keeps the turn.
	my $life = &voice_life_answer($text, $meta);
	return $life if $life;
	my $errand = &voice_errand_answer($text, $meta);
	return $errand if $errand;
	my $machine = &voice_machine_answer($text, $meta);
	return $machine if $machine;
	my $world = &voice_world_answer($text, $meta);
	return $world if $world;
	# "weather station" is an app, not the forecast; leave that to the app grammar.
	return undef if $low =~ /\bstation\b/;
	# A weather question is answered from the forecast or the archive before the
	# history resolver can mistake the words for a visit. The time words are the
	# same set the target reader understands. Sunrise, sunset and "gets dark"
	# are the sun's own shapes and need no other weather word.
	my $sun_words = ($low =~ /\bsunrise\b|\bsunset\b/ ? 1
		: $low =~ /\b(?:get(?:s|ting)?|go(?:es|ing)?)\s+dark\b/ ? 1
		: $low =~ /\bsun\s+(?:comes?\s+up|go(?:es)?\s+down)\b/ ? 1 : 0);
	if (($low =~ /\bweather\b|\bforecast\b|\brain\b|\bsnow\b|\btemperature\b/ || $sun_words)
		&& ($sun_words || $low =~ /\b(?:what|how|when|will|was|were|did|does|is|forecast|tomorrow|today|yesterday|rain|snow|temperature|outside|high|low|wind|warmer|colder|compare)\b/)) {
		my $what = $low =~ /\brain\b|\bsnow\b|shower|precip/ ? 'precip'
			: $low =~ /\bhigh\b|\blow\b/ ? 'highlow'
			: $low =~ /\bwind\b/ ? 'wind'
			: $sun_words ? 'sun'
			: 'now';
		return &voice_funnel_weather_answer('', $what, $low);
	}
	# A person question claims its own shapes before history; an ambiguous name
	# or a shape history owns ("when did I last see ...") returns undef here.
	my $person = &voice_funnel_person_answer($text, $meta);
	return $person if $person;
	# A place question (where am I / where did I go / which place most) reads the
	# fixes and plates before history can read the same words as a visit.
	my $place = &voice_funnel_place_answer($text, $meta);
	return $place if $place;
	# The agenda reads the appointments in a day or week, or the next one, before
	# history can mistake an unnamed "next appointment" for a named visit.
	my $agenda = &voice_funnel_agenda_answer($text, $meta);
	return $agenda if $agenda;
	# History/visit questions read the person's own appointments. The resolver
	# returns undef when the entity or the question does not resolve, so the
	# router and the model keep their turns.
	my $history = &voice_funnel_history_answer($text, $meta);
	return $history if $history;
	return undef;
}

sub _voice_funnel_weather_location($text) {
	my $where = '';
	$where = $1 if $text =~ /(?:in|at|near)\s+([a-z][a-z\s'\-]{2,40})\s*$/;
	$where =~ s/^\s+|\s+$//g;
	# The weather tool's schema shows "Demo City" as its example place. A model
	# that echoes the example has not named a place, so do not move the forecast
	# onto it; the house's own ground is read instead.
	$where = '' if lc($where) eq 'demo city';
	if (length $where) {
		my $locs = eval { &subs::weather_locations() } || [];
		my @locs = ref $locs eq 'ARRAY' ? @$locs : ();
		my ($loc) = grep {
			my $name = lc($_->{'name'} // '');
			length($name) && (index($name, $where) >= 0 || index($where, $name) >= 0);
		} @locs;
		if ($loc && defined $loc->{'lat'} && defined $loc->{'lon'}) {
			return ($loc->{'lat'}, $loc->{'lon'}, ($loc->{'name'} // $where));
		}
	}
	# No real place was named: the home plate is the ground the forecast is
	# read on. A house that has not set one yet falls back to this device's fix.
	my $home = eval { &subs::weather_home_place() };
	return ($home->{'lat'}, $home->{'lon'}, ($home->{'name'} // 'home'))
		if $home && defined $home->{'lat'} && defined $home->{'lon'};
	my $fix = eval { &subs::weather_device_fix(&subs::signatorial_designer()) };
	return ($fix->{'lat'}, $fix->{'lon'}, 'here') if $fix;
	return;
}

our @VF_WEEKDAY_NAME = qw(sunday monday tuesday wednesday thursday friday saturday);
our %VF_WEEKDAY = map { $VF_WEEKDAY_NAME[$_] => $_ } 0 .. 6;
our %VF_MONTH = (
	january => 1, jan => 1, february => 2, feb => 2, march => 3, mar => 3,
	april => 4, apr => 4, may => 5, june => 6, jun => 6, july => 7, jul => 7,
	august => 8, aug => 8, september => 9, sep => 9, sept => 9,
	october => 10, oct => 10, november => 11, nov => 11, december => 12, dec => 12,
);
our @VF_MONTH_NAME = qw(_ January February March April May June July August September October November December);
our %VF_SEASON = (
	spring => [3, 1, 5, 31], summer => [6, 1, 8, 31],
	fall => [9, 1, 11, 30], autumn => [9, 1, 11, 30], winter => [12, 1, 2, 28],
);

sub _vf_leap($y) {
	return (($y % 4 == 0 && $y % 100 != 0) || $y % 400 == 0) ? 1 : 0;
}

sub _vf_day($date, $delta) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return $date;
	return Time::Piece->localtime($t->epoch + $delta * 86400)->strftime('%Y-%m-%d');
}

sub _vf_month_end($year, $month) {
	my $next = $month == 12 ? sprintf('%04d-01-01', $year + 1) : sprintf('%04d-%02d-01', $year, $month + 1);
	my $t = eval { Time::Piece->strptime($next, '%Y-%m-%d') } or return '';
	return &_vf_day($t->strftime('%Y-%m-%d'), -1);
}

sub _vf_month_shift($date, $n) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return ($date, $date);
	my ($y, $m) = ($t->year, $t->mon + $n);
	while ($m <= 0) { $m += 12; $y--; }
	while ($m > 12) { $m -= 12; $y++; }
	return (sprintf('%04d-%02d-01', $y, $m), &_vf_month_end($y, $m));
}

sub _vf_shift_years($date, $n) {
	my ($y, $m, $d) = $date =~ /^(\d{4})-(\d{2})-(\d{2})$/ or return '';
	my $t = eval { Time::Piece->strptime(sprintf('%04d-%02d-%02d', $y + $n, $m, $d), '%Y-%m-%d') };
	unless ($t) {
		# 29 February has no counterpart in a common year
		$t = eval { Time::Piece->strptime(sprintf('%04d-%02d-28', $y + $n, $m), '%Y-%m-%d') };
	}
	return $t ? $t->strftime('%Y-%m-%d') : '';
}

sub _vf_date_label($date) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return $date;
	return $t->strftime('%B') . ' ' . $t->mday . ', ' . $t->year;
}

sub _vf_day_name($date) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return '';
	return $t->strftime('%A');
}

sub _vf_week_start($date) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return $date;
	my $back = $t->wday == 0 ? 6 : $t->wday - 1;   # Monday starts the week
	return &_vf_day($date, -$back);
}

sub _vf_last_week($today) {
	my $from = &_vf_day(&_vf_week_start($today), -7);
	return ($from, &_vf_day($from, 6));
}

sub _vf_this_week($today) {
	my $from = &_vf_week_start($today);
	return ($from, &_vf_day($from, 6));
}

sub _vf_next_week($today) {
	my $from = &_vf_day(&_vf_week_start($today), 7);
	return ($from, &_vf_day($from, 6));
}

sub _vf_last_season($today, $season) {
	my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') } or return ($today, $today);
	my ($sm, $sd, $em, $ed) = @{ $VF_SEASON{$season} || [3, 1, 5, 31] };
	my $y = $t->year;
	if ($season eq 'winter') {
		my $end_year = $y;
		my $end = sprintf('%04d-02-%02d', $end_year, &_vf_leap($end_year) ? 29 : 28);
		if ($end gt $today) {
			$end_year--;
			$end = sprintf('%04d-02-%02d', $end_year, &_vf_leap($end_year) ? 29 : 28);
		}
		return (sprintf('%04d-12-01', $end_year - 1), $end);
	}
	my $end = sprintf('%04d-%02d-%02d', $y, $em, $ed);
	if ($end gt $today) {
		$y--;
		$end = sprintf('%04d-%02d-%02d', $y, $em, $ed);
	}
	return (sprintf('%04d-%02d-%02d', $y, $sm, $sd), $end);
}

sub _vf_calendar_day($today, $year, $mon, $mday, $last_year = 0) {
	my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') } or return $today;
	my $explicit = (defined $year && $year =~ /^\d{4}$/) ? 1 : 0;
	my $y = $explicit ? $year : $t->year;
	$y = $t->year - 1 if !$explicit && $last_year;
	my $candidate = sprintf('%04d-%02d-%02d', $y, $mon, $mday);
	my $valid = eval { Time::Piece->strptime($candidate, '%Y-%m-%d') };
	return '' unless $valid;
	# No year named: the coming occurrence while it is in the forecast, else the
	# most recent one. "March 5" in November is this year; "December 20" is last
	# year, because that is the last time it happened.
	if (!$explicit && !$last_year) {
		my $ahead = &subs::weather_days_between($today, $candidate);
		if (defined $ahead && $ahead > 14) {
			$candidate = sprintf('%04d-%02d-%02d', $y - 1, $mon, $mday);
		}
	}
	return $candidate;
}

sub _vf_round($v) {
	return undef unless defined $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	return int($n * 10 + ($n < 0 ? -0.5 : 0.5)) / 10;
}

sub _vf_avg {
	my @v = grep { defined } @_;
	return undef unless @v;
	my $sum = 0;
	$sum += $_ for @v;
	return $sum / @v;
}

# The part of the day a weather question names, as a local-hour half-open window
# [start, end). The words are the person's own: morning, afternoon, evening and
# tonight. Returns undef when no part is named, so a plain "will it rain" reads
# the whole next twelve hours.
sub _vf_daypart($s) {
	$s = lc(defined $s ? "$s" : '');
	$s =~ s/[^a-z0-9\s]+/ /g;
	return { start => 5,  end => 12, label => 'this morning' }   if $s =~ /\bmorning\b/;
	return { start => 12, end => 18, label => 'this afternoon' } if $s =~ /\bafternoon\b/;
	return { start => 18, end => 22, label => 'this evening' }   if $s =~ /\bevening\b/;
	return { start => 18, end => 24, label => 'tonight' }        if $s =~ /\btonight\b/;
	return undef;
}

# The day or stretch a weather question names. Returns
#   { from, to, label, compare }
# or undef when the words name no time at all. "compare" is last_year,
# last_month or last_week, and the same period is read again for the answer.
sub _voice_funnel_weather_target($when, $text) {
	my $now = &subs::rightNow();
	my $today = &subs::weather_day_key($now);
	my $s = lc(join(' ', (defined $when ? $when : ''), (defined $text ? $text : '')));
	$s =~ s/\x{2019}/'/g;
	$s =~ s/[^a-z0-9\s\/:.-]+/ /g;
	$s =~ s/\bplease\b//g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return undef unless length $s;

	my $compare = '';
	if ($s =~ /\b(?:compare|compared|versus|vs|difference|warmer|colder|hotter|cooler|wetter|drier)\b/) {
		$compare = 'last_year' if $s =~ /\blast year\b|\byear ago\b/;
		$compare = 'last_month' if $s =~ /\blast month\b/;
		$compare = 'last_week' if $s =~ /\blast week\b/;
		if (length $compare) {
			# the comparison phrase is not the time being asked about
			$s =~ s/\b(?:than|versus|vs|compared to|compare with|to)\s+last (?:year|month|week)\b//g;
			$s =~ s/\b(?:warmer|colder|hotter|cooler|wetter|drier)\s+last (?:year|month|week)\b//g;
			$s =~ s/\blast (?:year|month|week)\b//g if $s =~ /\b(?:warmer|colder|hotter|cooler|wetter|drier)\b/;
		}
	}
	my $last_year = (!$compare && $s =~ /\blast year\b/) ? 1 : 0;

	my ($from, $to, $label);
	if ($s =~ /\b(\d{4})-(\d{2})-(\d{2})\b/) {
		my ($y, $m, $d) = ($1, $2, $3);
		$from = $to = sprintf('%04d-%02d-%02d', $y, $m, $d);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s+(\d{4}))?\b/) {
		my ($mon, $mday, $year) = ($VF_MONTH{$1}, $2, $3);
		$from = $to = &_vf_calendar_day($today, $year, $mon, $mday, $last_year);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\.?(?:,?\s+(\d{4}))?\b/) {
		my ($mday, $mon, $year) = ($1, $VF_MONTH{$2}, $3);
		$from = $to = &_vf_calendar_day($today, $year, $mon, $mday, $last_year);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(\d{1,3}|a|one)\s+(day|days|week|weeks|month|months|year|years)\s+ago\b/) {
		my $n = ($1 eq 'a' || $1 eq 'one') ? 1 : 0 + $1;
		my $unit = $2;
		if ($unit =~ /^day/) {
			$from = $to = &_vf_day($today, -$n);
			$label = 'on ' . &_vf_date_label($from);
		}
		elsif ($unit =~ /^week/) {
			$from = &_vf_day($today, -7 * $n);
			$to = &_vf_day($from, 6);
			$label = 'the week of ' . &_vf_date_label($from);
		}
		elsif ($unit =~ /^month/) {
			my ($fy) = &_vf_month_shift($today, -$n);
			my ($y, $m) = split /-/, $fy;
			$from = sprintf('%04d-%02d-01', $y, $m);
			$to = &_vf_month_end($y, $m);
			$label = 'in ' . $VF_MONTH_NAME[$m] . ' ' . $y;
		}
		else {
			$from = $to = &_vf_shift_years($today, -$n);
			$label = 'on ' . &_vf_date_label($from);
		}
	}
	elsif ($s =~ /\b(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\.?\s+(\d{4})\b/) {
		my ($mon, $y) = ($VF_MONTH{$1}, $2);
		$from = sprintf('%04d-%02d-01', $y, $mon);
		$to = &_vf_month_end($y, $mon);
		$label = 'in ' . $VF_MONTH_NAME[$mon] . ' ' . $y;
	}
	elsif ($s =~ /\b(?:in|during|for)\s+(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\b/) {
		my $mon = $VF_MONTH{$1};
		my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') };
		my $y = $t ? $t->year : (localtime)[5] + 1900;
		$y-- if &_vf_month_end($y, $mon) gt $today;
		$from = sprintf('%04d-%02d-01', $y, $mon);
		$to = &_vf_month_end($y, $mon);
		$label = 'in ' . $VF_MONTH_NAME[$mon] . ' ' . $y;
	}
	elsif ($s =~ /\bday after tomorrow\b/) {
		$from = $to = &_vf_day($today, 2);
		$label = 'the day after tomorrow';
	}
	elsif ($s =~ /\btomorrow\b/) {
		$from = $to = &_vf_day($today, 1);
		$label = 'tomorrow';
	}
	elsif ($s =~ /\byesterday\b/) {
		$from = $to = &_vf_day($today, -1);
		$label = 'yesterday';
	}
	elsif ($s =~ /\btoday\b|\btonight\b|\bnow\b|\bcurrently\b/) {
		$from = $to = $today;
		$label = 'today';
	}
	elsif ($s =~ /\blast\s+(week|month|year|spring|summer|fall|autumn|winter)\b/) {
		my $p = $1;
		if ($p eq 'week') {
			($from, $to) = &_vf_last_week($today);
			$label = 'last week (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
		elsif ($p eq 'month') {
			($from, $to) = &_vf_month_shift($today, -1);
			my ($y, $m) = split /-/, $from;
			$label = 'last month (' . $VF_MONTH_NAME[$m] . ' ' . $y . ')';
		}
		elsif ($p eq 'year') {
			$from = $to = &_vf_shift_years($today, -1);
			$label = 'a year ago today';
		}
		else {
			($from, $to) = &_vf_last_season($today, $p);
			$label = 'last ' . $p . ' (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
	}
	elsif ($s =~ /\bthis\s+(week|month)\b/) {
		my $p = $1;
		if ($p eq 'week') {
			($from, $to) = &_vf_this_week($today);
			$label = 'this week (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
		else {
			($from, $to) = &_vf_month_shift($today, 0);
			my ($y, $m) = split /-/, $from;
			$label = 'this month (' . $VF_MONTH_NAME[$m] . ' ' . $y . ')';
		}
	}
	elsif ($s =~ /\bnext\s+(week|month)\b/) {
		my $p = $1;
		if ($p eq 'week') {
			($from, $to) = &_vf_next_week($today);
			$label = 'next week (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
		else {
			($from, $to) = &_vf_month_shift($today, 1);
			my ($y, $m) = split /-/, $from;
			$label = 'next month (' . $VF_MONTH_NAME[$m] . ' ' . $y . ')';
		}
	}
	elsif ($s =~ /\b(last|next)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my ($which, $name) = ($1, $2);
		my $target = $VF_WEEKDAY{$name};
		my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') };
		my $today_w = $t ? $t->wday : 0;
		my $ahead = ($target - $today_w + 7) % 7;
		if ($which eq 'last') {
			my $back = ($today_w - $target + 7) % 7;
			$back = 7 if $back == 0;
			$from = $to = &_vf_day($today, -$back);
		}
		else {
			$ahead = 7 if $ahead == 0;
			$ahead += 7 if $ahead > 0 && $ahead < 7;
			$from = $to = &_vf_day($today, $ahead);
		}
		$label = 'on ' . &_vf_day_name($from) . ', ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my $target = $VF_WEEKDAY{$1};
		my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') };
		my $today_w = $t ? $t->wday : 0;
		my $ahead = ($target - $today_w + 7) % 7;
		$from = $to = &_vf_day($today, $ahead);
		$label = $ahead == 0 ? 'today' : ($ahead == 1 ? 'tomorrow' : 'on ' . &_vf_day_name($from) . ', ' . &_vf_date_label($from));
	}
	elsif ($s =~ /\bin\s+(\d{1,2})\s+(day|days|week|weeks)\b/) {
		my $n = 0 + $1;
		my $days = $2 =~ /^week/ ? $n * 7 : $n;
		$from = $to = &_vf_day($today, $days);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(\d{1,2})\s+days?\s+from\s+now\b/) {
		$from = $to = &_vf_day($today, 0 + $1);
		$label = 'on ' . &_vf_date_label($from);
	}
	if (!defined $from && length $compare) {
		$from = $to = $today;
		$label = 'today';
	}
	return undef unless defined $from && length $from;
	$label = 'on ' . &_vf_date_label($from) unless defined $label && length $label;
	return { from => $from, to => $to, label => $label, compare => $compare };
}

# The days of a range, from the forecast while it reaches and from Open-Meteo's
# archive for the past. Each row carries its own source so the answer can say
# which record it read.
sub _voice_funnel_weather_range_days($lat, $lon, $from, $to) {
	return [] unless defined $from && defined $to && length $from && length $to && $from le $to;
	my %rows;
	my $today = &subs::weather_day_key(&subs::rightNow());
	if ($to ge $today) {
		my $w = eval { &subs::weather_fetch($lat, $lon, {}) };
		if ($w && ref $w eq 'HASH' && !$w->{'error'}) {
			foreach my $d (@{ $w->{'daily'} || [] }) {
				my $date = $d->{'date'} // '';
				next unless $date ge $from && $date le $to;
				$rows{$date} = { %$d, source => 'forecast' };
			}
		}
	}
	my @missing;
	my $d = $from;
	my $guard = 0;
	while ($d le $to && $guard++ < 400) {
		push @missing, $d if $d lt $today && !$rows{$d};
		$d = &_vf_day($d, 1);
	}
	if (@missing) {
		my $archive = eval { &subs::weather_history_archive_days($lat, $lon, $missing[0], $missing[-1]) } || {};
		foreach my $row (@{ $archive->{'days'} || [] }) {
			my $date = $row->{'date'} // '';
			next unless length $date;
			$rows{$date} = { %$row, source => 'archive' };
		}
	}
	return [ map { $rows{$_} } sort keys %rows ];
}

sub _voice_funnel_weather_range_speech($target, $days, $what, $place) {
	my @d = @{ $days || [] };
	return '' unless @d;
	my $archive = 1;
	$archive = 0 if grep { ($_->{'source'} // '') ne 'archive' } @d;
	my $label = $target->{'label'} // ('on ' . &_vf_date_label($target->{'from'}));
	my $head = $label;
	if ($archive) {
		my $tail = $label;
		$tail =~ s/^(?:on|in|from)\s+//;
		$head = "Open-Meteo's record for " . $tail;
	}
	if (@d == 1) {
		my $d = $d[0];
		my @bits;
		if (($what // '') eq 'precip') {
			if (defined $d->{'precip_mm'}) { push @bits, &_vf_round($d->{'precip_mm'}) . ' mm of rain'; }
			elsif (defined $d->{'precip_prob'}) { push @bits, &_vf_round($d->{'precip_prob'}) . '% chance of precipitation'; }
			else { push @bits, 'no precipitation figure'; }
		}
		elsif (($what // '') eq 'highlow') {
			push @bits, 'high ' . &_vf_round($d->{'high'}) if defined $d->{'high'};
			push @bits, 'low ' . &_vf_round($d->{'low'}) if defined $d->{'low'};
		}
		else {
			push @bits, lc($d->{'condition'}) if length($d->{'condition'} // '');
			push @bits, 'high ' . &_vf_round($d->{'high'}) if defined $d->{'high'};
			push @bits, 'low ' . &_vf_round($d->{'low'}) if defined $d->{'low'};
			if (defined $d->{'precip_mm'} && $d->{'precip_mm'} > 0) { push @bits, &_vf_round($d->{'precip_mm'}) . ' mm of rain'; }
			elsif (defined $d->{'precip_prob'}) { push @bits, &_vf_round($d->{'precip_prob'}) . '% chance of precipitation'; }
			if (($what // '') eq 'wind' && defined $d->{'wind_speed'}) {
				push @bits, 'wind ' . &_vf_round($d->{'wind_speed'}) . ' kilometres an hour' . (length($d->{'wind_direction'} // '') ? ' from the ' . $d->{'wind_direction'} : '');
			}
		}
		@bits = ('no reading') unless @bits;
		return ucfirst($head) . $place . ': ' . join(', ', @bits) . '.';
	}
	my @highs = grep { defined } map { $_->{'high'} } @d;
	my @lows = grep { defined } map { $_->{'low'} } @d;
	my @precips = grep { defined } map { $_->{'precip_mm'} } @d;
	my %conditions;
	$conditions{$_->{'condition'}}++ for grep { length($_->{'condition'} // '') } @d;
	my @bits;
	if (($what // '') eq 'precip') {
		my $total = 0;
		$total += $_ for @precips;
		@bits = @precips ? ('about ' . &_vf_round($total) . ' mm of rain') : ('no rainfall figure');
	}
	elsif (($what // '') eq 'highlow') {
		my $mh = &_vf_avg(@highs);
		my $ml = &_vf_avg(@lows);
		push @bits, 'highs averaging ' . &_vf_round($mh) if defined $mh;
		push @bits, 'lows averaging ' . &_vf_round($ml) if defined $ml;
	}
	else {
		my $mh = &_vf_avg(@highs);
		my $ml = &_vf_avg(@lows);
		push @bits, 'highs averaging ' . &_vf_round($mh) if defined $mh;
		push @bits, 'lows averaging ' . &_vf_round($ml) if defined $ml;
		my ($top) = sort { $conditions{$b} <=> $conditions{$a} || $a cmp $b } keys %conditions;
		push @bits, 'mostly ' . lc($top) if defined $top && length $top;
		my $total = 0;
		$total += $_ for @precips;
		push @bits, &_vf_round($total) . ' mm of rain' if @precips && $total > 0;
	}
	@bits = ('no reading') unless @bits;
	return ucfirst($head) . $place . ': ' . join(', ', @bits) . '.';
}

sub _voice_funnel_weather_compare_range($target) {
	my $kind = $target->{'compare'} // '';
	return () unless length $kind;
	my ($from, $to) = ($target->{'from'}, $target->{'to'});
	return () unless defined $from && defined $to && length $from && length $to;
	if ($kind eq 'last_year') {
		return (&_vf_shift_years($from, -1), &_vf_shift_years($to, -1), 'the same time last year');
	}
	if ($kind eq 'last_month') {
		my ($f, $t) = &_vf_month_shift($from, -1);
		return ($f, $t, 'the month before');
	}
	if ($kind eq 'last_week') {
		return (&_vf_day($from, -7), &_vf_day($to, -7), 'the week before');
	}
	return ();
}

sub _voice_funnel_weather_compare_speech($days, $cdays, $clabel, $what) {
	my @t = @{ $days || [] };
	my @c = @{ $cdays || [] };
	return '' unless @t && @c;
	if (($what // '') eq 'precip') {
		my ($tt, $tn, $ct, $cn) = (0, 0, 0, 0);
		foreach my $d (@t) { if (defined $d->{'precip_mm'}) { $tt += $d->{'precip_mm'}; $tn++; } }
		foreach my $d (@c) { if (defined $d->{'precip_mm'}) { $ct += $d->{'precip_mm'}; $cn++; } }
		return '' unless $tn && $cn;
		my $word = $tt > $ct + 0.5 ? 'wetter' : ($tt < $ct - 0.5 ? 'drier' : 'about as wet');
		return ' That was ' . $word . ' than ' . $clabel . ' (' . &_vf_round($tt) . ' mm against ' . &_vf_round($ct) . ').';
	}
	my $th = &_vf_avg(map { $_->{'high'} } @t);
	my $ch = &_vf_avg(map { $_->{'high'} } @c);
	my $tl = &_vf_avg(map { $_->{'low'} } @t);
	my $cl = &_vf_avg(map { $_->{'low'} } @c);
	return '' unless defined $th && defined $ch;
	my $diff = $th - $ch;
	my $word = $diff > 0.5 ? 'warmer' : ($diff < -0.5 ? 'cooler' : 'about the same');
	my $amount = ($diff > 0.5 || $diff < -0.5) ? ' by ' . &_vf_round(abs($diff)) . ' degrees' : '';
	my $speech = ' That is ' . $word . $amount . ' than ' . $clabel . ' (a high of ' . &_vf_round($th) . ' against ' . &_vf_round($ch);
	$speech .= '; a low of ' . &_vf_round($tl) . ' against ' . &_vf_round($cl) if defined $tl && defined $cl;
	return $speech . ').';
}

# A sun time as a person reads it: "5:45 PM". The forecast carries an ISO
# timestamp whose clock part is the local time at the place.
sub _voice_funnel_sun_clock($iso) {
	my ($h, $m);
	if (($iso // '') =~ /T(\d{1,2}):(\d{2})/) { ($h, $m) = ($1 + 0, $2); }
	elsif (($iso // '') =~ /^(\d{1,2}):(\d{2})/) { ($h, $m) = ($1 + 0, $2); }
	else { return ''; }
	my $ap = $h >= 12 ? 'PM' : 'AM';
	$h %= 12;
	$h = 12 if $h == 0;
	return $h . ':' . sprintf('%02d', $m) . ' ' . $ap;
}

sub voice_funnel_weather_answer($when, $what, $text = '') {
	my ($lat, $lon, $location_label) = &_voice_funnel_weather_location($text);
	unless (defined $lat && defined $lon) {
		return { handled => 1, kind => 'weather', speech => 'I do not have a recent location for the weather.' };
	}
	my $target = &_voice_funnel_weather_target($when, $text);
	# Sunrise and sunset are one day of the forecast, not a weather range. A day
	# outside it, or a day whose record has no sun time, leaves the turn.
	if (($what // '') eq 'sun') {
		my $today = &subs::weather_day_key(&subs::rightNow());
		my ($from, $label) = ($today, 'today');
		if ($target && defined $target->{'from'} && length $target->{'from'}) {
			return undef if defined $target->{'to'} && length $target->{'to'} && $target->{'to'} ne $target->{'from'};
			$from = $target->{'from'};
			$label = $target->{'label'} // ('on ' . $from);
		}
		my $ask = lc(join(' ', defined($when) ? $when : '', defined($text) ? $text : ''));
		my $want_rise = $ask =~ /\bsunrise\b|\bdawn\b|\bsun\s+(?:comes?\s+up|rises?)\b/ ? 1 : 0;
		my $want_set = $ask =~ /\bsunset\b|\bdusk\b|\b(?:get(?:s|ting)?|go(?:es|ing)?)\s+dark\b|\bsun\s+go(?:es)?\s+down\b/ ? 1 : 0;
		my $w = eval { &subs::weather_fetch($lat, $lon, { provider => 'openmeteo' }) };
		return undef unless $w && ref $w eq 'HASH' && !$w->{'error'};
		my ($day) = grep { ($_->{'date'} // '') eq $from } @{ $w->{'daily'} || [] };
		return undef unless $day;
		my $rise = &_voice_funnel_sun_clock($day->{'sunrise'});
		my $set = &_voice_funnel_sun_clock($day->{'sunset'});
		my $place = (length($location_label // '') && $location_label ne 'here') ? ' in ' . $location_label : '';
		my $speech;
		if ($want_rise && !$want_set) {
			return undef unless length $rise;
			$speech = 'The sun rises ' . $label . ' at ' . $rise . $place . '.';
		}
		elsif ($want_set && !$want_rise) {
			return undef unless length $set;
			$speech = 'The sun sets ' . $label . ' at ' . $set . $place . '.';
		}
		else {
			return undef unless length $rise && length $set;
			$speech = ucfirst($label) . ' the sun rises at ' . $rise . ' and sets at ' . $set . $place . '.';
		}
		return { handled => 1, kind => 'weather', what => 'sun', speech => $speech };
	}
	# Rain today is a time, not a daily percentage: read the hourly forecast and
	# say the first slot above the threshold, or say plainly that none is coming
	# in the next twelve hours. A day further out keeps the daily range, whose
	# own speech carries that day's chance.
	if (($what // '') eq 'precip') {
		my $today = &subs::weather_day_key(&subs::rightNow());
		my $from = ($target && length($target->{'from'} // '')) ? $target->{'from'} : $today;
		if ($from eq $today) {
			my $daypart = &_vf_daypart(join(' ',
				defined $when ? $when : '', defined $text ? $text : ''));
			my $w = eval { &subs::weather_fetch($lat, $lon, {}) };
			unless ($w && ref $w eq 'HASH' && !$w->{'error'}) {
				return { handled => 1, kind => 'weather', speech => 'Weather is unavailable right now.' };
			}
			my $now = &subs::rightNow();
			my $threshold = 40;
			my @slots = grep {
				my $t = $_->{'time'} || 0;
				$t >= $now && $t <= $now + 12 * 3600000;
			} @{ $w->{'hourly'} || [] };
			my $hit;
			foreach my $h ( @slots ) {
				my $p = $h->{'precip_prob'};
				next unless defined $p && $p >= $threshold;
				if ($daypart) {
					my @lt = localtime(int(($h->{'time'} || 0) / 1000));
					# localtime wraps midnight to 0; a "tonight" window ends at 24.
					my $hour = $lt[2] == 0 ? 24 : $lt[2];
					next unless $hour >= $daypart->{'start'} && $hour < $daypart->{'end'};
				}
				$hit = $h;
				last;
			}
			my $place = (length($location_label // '') && $location_label !~ /^(?:here|home)$/i)
				? ' in ' . $location_label : '';
			if ($hit) {
				my @lt = localtime(int(($hit->{'time'} || 0) / 1000));
				my $hour = $lt[2];
				my $h12 = $hour % 12;
				$h12 = 12 if $h12 == 0;
				return { handled => 1, kind => 'weather',
					speech => 'Rain from about ' . $h12 . ($hour >= 12 ? 'pm' : 'am') . $place . '.' };
			}
			return { handled => 1, kind => 'weather',
				speech => 'No rain ' . ($daypart ? $daypart->{'label'} : 'in the next 12 hours') . $place . '.' };
		}
	}
	if ($target && length($target->{'from'} // '')) {
		my $place = (length($location_label // '') && $location_label ne 'here') ? ' in ' . $location_label : '';
		my $days = &_voice_funnel_weather_range_days($lat, $lon, $target->{'from'}, $target->{'to'});
		unless (@{$days}) {
			my $missing = $target->{'label'} // 'that time';
			$missing =~ s/^(?:on|in|from)\s+//;
			return { handled => 1, kind => 'weather', speech => 'I have no weather record for ' . lc($missing) . $place . '.' };
		}
		my $speech = &_voice_funnel_weather_range_speech($target, $days, $what, $place);
		my ($cf, $ct, $clabel) = &_voice_funnel_weather_compare_range($target);
		if (length($cf // '')) {
			my $cdays = &_voice_funnel_weather_range_days($lat, $lon, $cf, $ct);
			if (@{$cdays}) {
				$speech .= &_voice_funnel_weather_compare_speech($days, $cdays, $clabel, $what);
			}
			else {
				$speech .= ' I have no record for ' . $clabel . ' to compare.';
			}
		}
		return { handled => 1, kind => 'weather', speech => $speech };
	}
	my $w = eval { &subs::weather_fetch($lat, $lon, {}) };
	unless ($w && ref $w eq 'HASH' && !$w->{'error'}) {
		return { handled => 1, kind => 'weather', speech => 'Weather is unavailable right now.' };
	}
	my $cur = $w->{'current'} || {};
	my $place = length($location_label) ? ' in ' . $location_label : '';
	my $temp = $cur->{'temperature'};
	my $cond = $cur->{'condition'} || '';
	if (($when // '') eq 'tomorrow') {
		my $key = &subs::weather_day_key(&subs::rightNow() + 86400000);
		my ($day) = grep { ($_->{'date'} // '') eq $key } @{ $w->{'daily'} || [] };
		unless ($day) {
			return { handled => 1, kind => 'weather', speech => 'I do not have a forecast for tomorrow yet.' };
		}
		my @bits;
		push @bits, 'Tomorrow' . $place . ':';
		push @bits, lc($day->{'condition'}) if length($day->{'condition'} // '');
		push @bits, 'high ' . $day->{'high'} if defined $day->{'high'} && $day->{'high'} ne '';
		push @bits, 'low ' . $day->{'low'} if defined $day->{'low'} && $day->{'low'} ne '';
		push @bits, ($day->{'precip_prob'} // 0) . '% chance of precipitation' if defined $day->{'precip_prob'};
		return { handled => 1, kind => 'weather', speech => join(', ', @bits) . '.' };
	}
	if (($what // '') eq 'highlow') {
		my ($day) = @{ $w->{'daily'} || [] };
		return { handled => 1, kind => 'weather', speech => 'I do not have today’s high and low.' } unless $day;
		return { handled => 1, kind => 'weather', speech => 'Today' . $place . ': high ' . ($day->{'high'} // '?') . ', low ' . ($day->{'low'} // '?') . (length($day->{'condition'} // '') ? ', ' . lc($day->{'condition'}) : '') . '.' };
	}
	if (($what // '') eq 'wind') {
		return { handled => 1, kind => 'weather', speech => 'The wind is ' . ($cur->{'wind_speed'} // '?') . ' kilometres an hour' . (length($cur->{'wind_direction'} // '') ? ' from the ' . $cur->{'wind_direction'} : '') . $place . '.' };
	}
	unless (defined $temp && $temp ne '') {
		return { handled => 1, kind => 'weather', speech => 'I have no current temperature' . $place . '.' };
	}
	my $speech = 'It is ' . $temp . ' degrees' . (length $cond ? ' and ' . lc($cond) : '') . $place;
	$speech .= ', feels like ' . $cur->{'feels_like'} if defined $cur->{'feels_like'} && $cur->{'feels_like'} ne '';
	return { handled => 1, kind => 'weather', speech => $speech . '.' };
}


1;
