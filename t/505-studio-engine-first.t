# tests-for: public/js/manager/studio.js public/js/manager/studio/01_transport.js public/js/manager/studio/05_inputs.js public/js/manager/studio/06_controls.js
# covers:    The engine's control socket serves one client at a time, so a
#            "a client is already connected" refusal is a wait and never a dead
#            engine: a busy status or transport answer is retried instead of
#            clearing availability or dropping the transport. While the engine
#            is the audio path, the browser take fallback and the browser device
#            tap are gated off, the browser metronome never clicks, and an
#            engine count-in starts the engine transport at the non-negative
#            pre-roll position and hands it the real plan at the punch.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");
my $studio    = read_file("$root/public/js/manager/studio.js");
my $transport = read_file("$root/public/js/manager/studio/01_transport.js");
my $inputs    = read_file("$root/public/js/manager/studio/05_inputs.js");
my $controls  = read_file("$root/public/js/manager/studio/06_controls.js");

sub body {
	my ($src, $name) = @_;
	my ($b) = $src =~ /^(?:async )?function \Q$name\E\([^)]*\) \{(.*?)^\}/ms;
	return defined $b ? $b : '';
}

# --- one busy test, one engine truth ---------------------------------------
like($studio, qr/function studioEngineBusy\(answer\)/, 'the one-client refusal has one named test');
like($studio, qr{\/a client is already connected\/i}, 'it matches the engine\'s busy sentence');
my $owns = body($studio, 'studioEngineOwnsAudio');
like($owns, qr/studioAudioBackend\(\) === 'engine'/, 'the engine truth is the engine backend');
like($owns, qr/studioEngineAvailable !== false/, 'and a socket that is not reported dead');
like($studio, qr/function studioEngineBusyRetry[\s\S]{0,200}studioEngineStatus\(\)/, 'a busy retry is coalesced onto the status poll');

# --- a busy status is a wait, never death ----------------------------------
my $status = body($studio, 'studioEngineStatus');
like(
	$status,
	qr/if \(studioEngineBusy\(data\)\) \{ studioEngineBusyRetry\(\); return; \}/,
	'a busy status schedules a retry and returns'
);
unlike($status, qr/studioEngineBusy\(data\)\) \{[^}]*studioEngineAvailable =/,
	'busy never touches availability inside its branch');
unlike($status, qr/studioEngineBusy\(data\)\) \{[^}]*studioEngineRecording =/,
	'busy never touches the recording state inside its branch');
unlike($status, qr/studioEngineBusy\(data\)\) \{[^}]*engine_take/,
	'busy never clears the take flag inside its branch');
my $failed = body($studio, 'studioEngineFailed');
like(
	$failed,
	qr/if \(studioEngineBusy\(data\)\) \{ studioEngineBusyRetry\(\); return; \}/,
	'a busy xhr error retries like the success path'
);

# --- a busy transport answer keeps the transport ---------------------------
my $poll = body($transport, 'studioEngineTransportPoll');
like($poll, qr/if \(studioEngineBusy\(data\)\) \{ return; \}/, 'a busy poll returns with its timer still running');
unlike($poll, qr/studioEngineBusy\(data\)\) \{[^}]*studioEngineTransportDrop/,
	'a busy poll never drops the transport');
unlike($poll, qr/studioEngineBusy\(data\)\) \{[^}]*studioEngineTransportPollStop/,
	'a busy poll never stops polling');
my $sync = body($transport, 'studioEngineTransportSync');
like($sync, qr/if \(studioEngineBusy\(data\)\) \{ return; \}/, 'a busy retune leaves it for the next poll');
unlike($sync, qr/studioEngineBusy\(data\)\) \{[^}]*studioEngineTransportDrop/,
	'a busy retune never drops the transport');
like($sync, qr/if \(mixer\['time'\]\['engine_count_in'\]\) \{ return; \}/,
	'a count-in keeps its forced click gain through a retune');
my $answer = body($transport, 'studioEngineTransportAnswer');
like($answer, qr/studioEngineTransportBusyTries < 2/, 'a busy start is retried before giving up');
like(
	$answer,
	qr/studioEngineTransportPost\('start', fields, studioEngineTransportAnswer\)/,
	'and the same start fields are posted again'
);
like($answer, qr/if \(studioEngineTransportBusyFields\) \{[\s\S]{0,220}studioEngineTransportDrop\(\)/,
	'only an exhausted busy start drops the transport');

# --- the browser fallback and device tap are gated on an absent engine ------
my $fallback = body($studio, 'studioEngineTakeBrowserFallback');
like(
	$fallback,
	qr/if \(typeof studioEngineOwnsAudio === 'function' && studioEngineOwnsAudio\(\)\) \{[\s\S]{0,240}studioEngineShowError/,
	'the engine path shows its refusal instead of a browser take'
);
like($fallback, qr/studioEngineRecordStopIfAlone\(\)/, 'and ends Record cleanly rather than leaving it hung');
like(
	$fallback,
	qr/studioEngineOwnsAudio\(\)\) \{[\s\S]{0,320}return;[\s\S]{0,200}var wait = \[\]/,
	'the browser captures are opened only past the engine gate'
);

my $record = body($inputs, 'studioRecord');
like(
	$record,
	qr/if \(a\.loop \|\| !engine_truth \|\| !can_take\) \{ browser_takes\.push\(a\); \}/,
	'a device channel never goes to the browser recorder while the engine is the path'
);
like(
	$record,
	qr/if \(typeof studioApplyMonitor === 'function'\) \{ studioApplyMonitor\(\); \}/,
	'Record silences the browser tap at the press, not at the first poll'
);

my $apply = body($studio, 'studioApplyMonitor');
like(
	$apply,
	qr/studioMonitorDeviceChannel = \(!engine_truth && !engine/,
	'the browser device capture only opens with no engine truth'
);
like(
	$apply,
	qr/if \(ch_device && engine_truth\) \{ c\.monGain\.gain\.value = 0; \}/,
	'the device monitor gain is forced to 0 on the engine path'
);
my $monitor_fallback = body($studio, 'studioMonitorEngineFallback');
like(
	$monitor_fallback,
	qr/if \(typeof studioEngineOwnsAudio === 'function' && studioEngineOwnsAudio\(\)\) \{[\s\S]{0,220}studioListenShowError[\s\S]{0,140}return;/,
	'a refused Listen is shown, never swapped to a browser tap while the engine is available'
);

# --- the browser metronome never clicks on the engine path ------------------
my $clicks = body($transport, 'studioScheduleClicks');
like(
	$clicks,
	qr/if \(typeof studioEngineOwnsAudio === 'function' && studioEngineOwnsAudio\(\)\) \{ return; \}/,
	'the browser click scheduler exits when the engine is the path'
);
like(
	$clicks,
	qr/mixer\['time'\]\['engine_take'\] \|\| mixer\['time'\]\['engine_transport'\]/,
	'the old take/transport guard stays for an unavailable engine'
);

# --- the engine count-in runs on the engine transport ----------------------
my $count_in = body($studio, 'studioEngineCountInStart');
like($count_in, qr/var start = Math\.max\(0, punch - count_in\);/, 'the count-in starts at a non-negative position');
like(
	$count_in,
	qr/studioEngineTransportStart\(start, silence, true, null, studioEngineCountInGain\(\)\)/,
	'the engine transport itself sings the count-in, with its click made audible'
);
like(
	$count_in,
	qr/window\.Promise\.resolve\(\[\]\)/,
	'the pre-roll carries no clips, so the song joins at the punch'
);
unlike($count_in, qr/createOscillator/, 'no browser oscillator is created for the count-in');
my $due = body($studio, 'studioEngineCountInDue');
like($due, qr/studioEngineTransportPost\('update'/, 'the real plan rides an update at the punch');
like($due, qr/studioEngineTransportFields\(pending\.punch\)/, 'the punch restores the true metronome gain on a retune');
like($due, qr/studioEngineTransportPost\('start', fields/, 'the engine seeks to the punch with a start, not a restart');
like($due, qr/studioEngineStartNow\(pending\.punch\)/, 'the take starts at the punch-in frame');
unlike($due, qr/createOscillator/, 'the punch-in never falls back to a browser click');

# --- the Record button's count-in also runs on the engine ------------------
my $record = body($inputs, 'studioRecord');
like(
	$record,
	qr/engine_record_count_in.*?studioEngineTransportStart\(at, window\.Promise\.resolve\(\[\]\), true, null/s,
	'Record\'s count-in starts the engine transport with an empty pre-roll plan'
);
my $pending = body($inputs, 'studioStartPendingTakes');
like(
	$pending,
	qr/studioEngineTransportPost\('seek', \{ position: punch \}/,
	'at the punch the engine seeks instead of closing the device'
);
like(
	$pending,
	qr/studioEngineTransportFields\(punch\)/,
	'and restores the true metronome gain'
);
like(
	$pending,
	qr/studioEngineClipsChanged\(\)/,
	'and hands the running transport the real plan'
);

# --- busy take and Listen starts are retried too ---------------------------
my $take = body($studio, 'studioEngineTakeStart');
like($take, qr/if \(!retried && studioEngineBusy\(data\)\)/, 'a busy engine take is retried once');
like($take, qr/studioEngineShowError\(studioEngineLastError\)/, 'its refusal is what the fallback shows');
my $listen = body($controls, 'studioListenStart');
like(
	$listen,
	qr/!retried && typeof studioEngineBusy === 'function' && studioEngineBusy\(data\)/,
	'a busy Listen start is retried before the browser tap is blamed'
);

done_testing();
