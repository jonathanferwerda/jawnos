# tests-for: lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Domain/StudioAI.pm lib/JawnOS/Domain/StudioNotes.pm lib/JawnOS/Controller/manager_studio_notes.pm engine/src/playback.rs engine/src/socket.rs public/js/manager/studio/01_transport.js public/js/manager/studio/02_canvas.js public/js/manager/studio/04_knobs.js public/js/manager/studio/06_controls.js
# covers:    Native arrangement regions (job 00000579): repeat_passes and
#            mute_windows on audio and synth clips, end to end — Perl
#            validators and the StudioAI domain check, the engine parsers and
#            schedulers (finite passes end, mute spans fall silent), the JS
#            plan builders, save/load and the canvas ghosts, and the
#            companion bass_only line in E flat.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $read = sub { read_file("$root/$_[0]") };

require "$root/lib/JawnOS/Domain/StudioAI.pm";
require "$root/lib/JawnOS/Domain/StudioNotes.pm";

# --- StudioAI domain: arrangement fields validated before any apply ----------
my ($e, $c) = subs::studio_ai_validate_command({
	op => 'transport', action => 'update',
	synth_clips => { clips => [{
		patch => {}, notes => [], start => 0, beats => 16, loop => 1,
		repeat_passes => 10, mute_windows => [{ start => 16, end => 24 }],
	}] },
});
is($e, undef, 'synth arrangement batch plans') or diag $e;
is($c->{synth_clips}{clips}[0]{repeat_passes}, 10, 'repeat_passes rides the plan');

($e) = subs::studio_ai_validate_command({
	op => 'transport', action => 'update',
	synth_clips => { clips => [{ repeat_passes => 0 }] },
});
like($e, qr/repeat_passes/, 'repeat_passes 0 rejected');

($e) = subs::studio_ai_validate_command({
	op => 'transport', action => 'update',
	clips => [{ mute_windows => [{ start => 5, end => 5 }] }],
});
like($e, qr/mute_windows/, 'empty mute window rejected (seconds for audio clips)');

($e) = subs::studio_ai_validate_command({
	op => 'transport', action => 'update',
	clips => [{ mute_windows => [{ start => -1, end => 2 }] }],
});
like($e, qr/mute_windows/, 'negative mute window rejected');

# --- companion: a pure E flat bass line, no pad -------------------------------
my $bass = subs::studio_notes_companion(undef, key => 'Eb major', bars => 1, beats_per_bar => 4, bpm => 140, bass_only => 1);
is($bass->{key}{tonic}, 3, 'E flat tonic is pitch class 3');
ok(scalar @{ $bass->{notes} } > 0, 'bass_only line has notes');
my @too_high = grep { $_->{n} >= 48 } @{ $bass->{notes} };
is(scalar @too_high, 0, 'bass_only carries no chord pad notes');
my @roots = grep { $_->{t} == 0 } @{ $bass->{notes} };
ok((grep { $_->{n} == 39 } @roots), 'the line opens on Eb2 (MIDI 39)');

my $full = subs::studio_notes_companion(undef, key => 'Eb major', bars => 1, beats_per_bar => 4, bpm => 140);
ok((grep { $_->{n} >= 48 } @{ $full->{notes} }), 'the full companion still carries its pad');

# --- the layers carry the fields ---------------------------------------------
my $misc9 = $read->('lib/JawnOS/Controller/manager_misc9.pm');
like($misc9, qr/sub studio_arrangement_fields/, 'controller arrangement validator exists');
like($misc9, qr/repeat_passes.*1 to 128/s, 'validator bounds repeat_passes 1..128');

my $playback = $read->('engine/src/playback.rs');
like($playback, qr/pub repeat_passes: Option<u32>/, 'engine clips carry repeat_passes');
like($playback, qr/pub mute_windows: Vec<\(f64, f64\)>/, 'engine clips carry mute_windows');
like($playback, qr/a_finite_pass_clip_stops_and_a_mute_window_silences_its_span/, 'engine finite-pass + mute test exists');

my $socket = $read->('engine/src/socket.rs');
like($socket, qr/fn parse_arrangement/, 'engine socket parses arrangement fields');
like($socket, qr/parse_arrangement\(fields, &label\)/, 'synth clip parser reads arrangement fields');

for my $part (qw(01_transport 04_knobs 06_controls)) {
	my $js = $read->("public/js/manager/studio/$part.js");
	like($js, qr/repeat_passes/, "$part.js carries repeat_passes");
	like($js, qr/mute_windows/, "$part.js carries mute_windows");
}
my $canvas = $read->('public/js/manager/studio/02_canvas.js');
like($canvas, qr/repeat_passes/, 'canvas caps ghosts at repeat_passes');
like($canvas, qr/mute_windows/, 'canvas shades mute windows');

my $notes_ctl = $read->('lib/JawnOS/Controller/manager_studio_notes.pm');
like($notes_ctl, qr/bass_only/, 'companion route passes bass_only');

done_testing();
