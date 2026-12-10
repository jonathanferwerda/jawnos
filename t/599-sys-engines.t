# tests-for: lib/JawnOS/Domain/EngineStatus.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm perl/Audio.pl templates/configure/system_setting_list.html.ep perl/help/topics_configure.pl
# covers:    the Sys panel's Engines section. engine_status_report reads the
#            audio and video supervisors' status files (~/.president/audio.json
#            and video.json) without probing any socket: a present running
#            audio file (pid, adopted, restarts, backoff, backend/device,
#            last_quit_reason) and a present running video file (its own
#            `running` flag and last_error) normalise to display rows, a
#            missing file is "not running on this machine", a corrupt file is
#            marked corrupt rather than dying, a down audio supervisor (null
#            pid, not adopted) reads as not running, and a status stamp older
#            than 120s is stale with its age. The domain loader maps both
#            helpers, perl/Audio.pl's status writer emits last_quit_reason and
#            its quit sites capture it, the controller passes `engines`, and
#            the template carries the section with subs::ui literals.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use Test::More;

my $root = "$FindBin::Bin/..";

require "$root/lib/JawnOS/Domain/EngineStatus.pm";
require "$root/lib/JawnOS/Domain/Loader.pm";

ok(subs::provides('engine_status_report'), 'the loader maps engine_status_report');
ok(subs::provides('engine_status_read'), 'the loader maps engine_status_read');

my $now = 2_000_000_000;
my $dir = tempdir(CLEANUP => 1);

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} JSON::PP->new->canonical->encode($data), "\n";
	close $fh;
	return $path;
}

sub write_text {
	my ($path, $text) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} $text;
	close $fh;
	return $path;
}

# --- missing files -----------------------------------------------------------

my $report = &subs::engine_status_report({ dir => $dir, now => $now });
is(scalar @{$report}, 2, 'the report carries both engines');
is($report->[0]->{'kind'}, 'audio', 'the first row is audio');
is($report->[1]->{'kind'}, 'video', 'the second row is video');
for my $row (@{$report}) {
	is($row->{'present'}, 0, $row->{'name'} . ': a missing file is not present');
	is($row->{'corrupt'}, 0, $row->{'name'} . ': a missing file is not corrupt');
	is($row->{'running'}, 0, $row->{'name'} . ': a missing file is not running');
	is($row->{'age_seconds'}, undef, $row->{'name'} . ': a missing file has no age');
}

# --- present, running ----------------------------------------------------------

write_json("$dir/audio.json", {
	pid                  => 4242,
	adopted              => JSON::PP::false,
	supervisor_pid       => 4000,
	socket               => "$dir/audio.sock",
	backend              => 'alsa',
	device               => 'hw:1,0',
	started_at           => $now - 600,
	restarts             => 3,
	last_exit            => 'exit 1',
	last_quit_reason     => 'the engine runs backend pipewire; the saved plan says alsa; asking it to restart on the saved choice',
	consecutive_restarts => 2,
	backoff              => 5,
	updated_at           => $now - 10,
});
write_json("$dir/video.json", {
	ok                   => JSON::PP::true,
	pid                  => 5151,
	adopted              => JSON::PP::false,
	running              => JSON::PP::true,
	supervisor_pid       => 5000,
	socket               => "$dir/video.sock",
	restarts             => 1,
	last_error           => 'the engine binary is missing',
	last_exit            => 'exit 2',
	consecutive_restarts => 1,
	backoff              => 2,
	started_at           => $now - 300,
	updated_at           => $now - 5,
});

$report = &subs::engine_status_report({ dir => $dir, now => $now });
my ($audio, $video) = @{$report};
is($audio->{'present'}, 1, 'audio: the status file is present');
is($audio->{'running'}, 1, 'audio: a pid means running (audio has no running flag)');
is($audio->{'adopted'}, 0, 'audio: not adopted');
is($audio->{'pid'}, 4242, 'audio: pid carried through');
is($audio->{'supervisor_pid'}, 4000, 'audio: supervisor_pid carried through');
is($audio->{'restarts'}, 3, 'audio: restarts carried through');
is($audio->{'backoff'}, 5, 'audio: backoff carried through');
is($audio->{'backend'}, 'alsa', 'audio: backend carried through');
is($audio->{'device'}, 'hw:1,0', 'audio: device carried through');
is($audio->{'socket'}, "$dir/audio.sock", 'audio: socket carried through');
is($audio->{'last_exit'}, 'exit 1', 'audio: last_exit carried through');
like($audio->{'last_quit_reason'}, qr/saved plan says alsa/,
	'audio: last_quit_reason carried through');
is($audio->{'last_error'}, undef, 'audio: no last_error field stays undef');
is($audio->{'stale'}, 0, 'audio: a fresh stamp is not stale');
is($audio->{'age_seconds'}, 10, 'audio: age is now minus updated_at');

is($video->{'present'}, 1, 'video: the status file is present');
is($video->{'running'}, 1, 'video: its own running flag is used');
is($video->{'pid'}, 5151, 'video: pid carried through');
is($video->{'restarts'}, 1, 'video: restarts carried through');
is($video->{'last_error'}, 'the engine binary is missing',
	'video: last_error carried through');
is($video->{'last_quit_reason'}, undef, 'video: no last_quit_reason stays undef');
is($video->{'backend'}, undef, 'video: no backend field stays undef');

# --- adopted and down ----------------------------------------------------------

write_json("$dir/audio.json", {
	pid            => undef,
	adopted        => JSON::PP::true,
	supervisor_pid => 4000,
	restarts       => 0,
	backoff        => 0,
	updated_at     => $now - 3,
});
write_json("$dir/video.json", {
	pid            => undef,
	adopted        => JSON::PP::false,
	running        => JSON::PP::false,
	restarts       => 7,
	backoff        => 30,
	last_error     => 'spawn refused',
	updated_at     => $now - 3,
});

$report = &subs::engine_status_report({ dir => $dir, now => $now });
($audio, $video) = @{$report};
is($audio->{'running'}, 1, 'audio: an adopted engine counts as running with no pid');
is($audio->{'adopted'}, 1, 'audio: adopted carried through');
is($audio->{'pid'}, undef, 'audio: an adopted engine names no child pid');
is($video->{'running'}, 0, 'video: running false stays down even with restarts recorded');
is($video->{'restarts'}, 7, 'video: a down supervisor still shows its restarts');

write_json("$dir/audio.json", {
	pid            => undef,
	adopted        => JSON::PP::false,
	supervisor_pid => 4000,
	restarts       => 2,
	backoff        => 2,
	updated_at     => $now - 3,
});
$report = &subs::engine_status_report({ dir => $dir, now => $now });
is($report->[0]->{'running'}, 0, 'audio: null pid and not adopted is down (a backoff)');

# --- stale ---------------------------------------------------------------------

write_json("$dir/audio.json", {
	pid            => 4242,
	adopted        => JSON::PP::false,
	restarts       => 0,
	backoff        => 0,
	updated_at     => $now - 300,
});
$report = &subs::engine_status_report({ dir => $dir, now => $now });
is($report->[0]->{'stale'}, 1, 'a stamp older than 120s is stale');
is($report->[0]->{'age_seconds'}, 300, 'the age is reported in seconds');

# --- corrupt -------------------------------------------------------------------

write_text("$dir/audio.json", "{not json\n");
write_text("$dir/video.json", "[1,2,3]\n");
$report = &subs::engine_status_report({ dir => $dir, now => $now });
is($report->[0]->{'corrupt'}, 1, 'audio: broken JSON is corrupt, not fatal');
is($report->[0]->{'present'}, 0, 'audio: broken JSON is not present');
is($report->[1]->{'corrupt'}, 1, 'video: a JSON array is corrupt, not a status object');

# --- the loader maps the helpers to this module --------------------------------

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::EngineStatus' for qw\([^)]*\bengine_status_report\b/,
	'the loader maps engine_status_report to Domain::EngineStatus');

# --- perl/Audio.pl records why it last asked its engine to quit ----------------

my $audio_pl = read_file("$root/perl/Audio.pl");
like($audio_pl, qr/last_quit_reason\s*=>\s*\$last_quit_reason/,
	'Audio.pl write_status emits last_quit_reason');
like($audio_pl, qr/sub note_quit_reason/,
	'Audio.pl has one place that captures a quit reason');
like($audio_pl, qr/note_quit_reason\(\$why\)/,
	'Audio.pl quit sites call note_quit_reason');
like($audio_pl, qr/\$last_quit_reason = 'the supervisor is stopping'/,
	'Audio.pl stop path captures its quit reason');
like($audio_pl, qr/my \$last_exit;/, 'Audio.pl still records last_exit (child_exited)');

# --- the Sys panel ---------------------------------------------------------------

my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($controller, qr/engines => &subs::engine_status_report\(\)/,
	'the system_list action passes engines to the panel');

my $tpl = read_file("$root/templates/configure/system_setting_list.html.ep");
like($tpl, qr/data-acc="sys-engines"/, 'the template carries the Engines section');
like($tpl, qr/&subs::ui\('Engines'\)/, 'the section heading is a ui() literal');
like($tpl, qr/&subs::ui\('The \{0\} engine supervisor is not running on this machine\.'\)/,
	'the absent-file sentence is a ui() literal');
like($tpl, qr/&subs::ui\('Last asked to quit'\)/,
	'the quit reason is labelled with a ui() literal');
like($tpl, qr/&subs::ui\('Last error'\)/,
	'the video error is labelled with a ui() literal');
like($tpl, qr/&subs::ui\('restarts'\)/, 'restarts are labelled with a ui() literal');
unlike($tpl, qr/engine_command|IO::Socket/,
	'the panel section probes no engine socket');

my $help = read_file("$root/perl/help/topics_configure.pl");
like($help, qr/Engines section shows this machine/,
	'the Configure help topic names the Engines section');

done_testing();
