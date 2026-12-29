#!/usr/bin/perl
package Manager;

# manager_studio_notes: the note chart behind a recorded Studio take (job
# 00000588, parent 00000575). The pure detector and key/companion maths live in
# lib/JawnOS/Domain/StudioNotes.pm; this file is the HTTP/DB side.
#
#   GET  /manager/studio/chart      the invisible chart + key for a saved song
#   POST /manager/studio/chart      store the page's chart, or analyse a take file
#   GET  /manager/studio/companion  a bass/chord synth clip in the chart's key
#
# The chart lives in the song appointment's own `data` JSON under
# `admin.note_chart`, so it travels with the song and never draws a control.
# The Studio AI reads it through GET /manager/studio/chart (or the song's data).

use strict;
use warnings;
use utf8;
use Mojo::JSON qw(decode_json encode_json);
use File::Spec ();
use IPC::Open3 qw(open3);

# The saved Studio song row: the uuid named by the caller, else the house's
# last_song setting (the same pointer /manager/studio/load uses).
sub studio_notes_song_row {
	my ($uuid) = @_;
	if (!defined $uuid || ref $uuid || $uuid eq '') {
		$uuid = &subs::setting_grabber({ app => 'studio', setting => 'last_song' }) || '';
	}
	$uuid = '' unless $uuid =~ /\A[A-Za-z0-9_\-]{1,80}\z/;
	return undef unless length $uuid;
	my $row = &subs::db_select('appointments', undef, { type => 'studio', uuid => $uuid })->hashes->[0];
	return $row;
}

sub studio_notes_song_data {
	my ($row) = @_;
	my $data = eval { decode_json($row->{'data'} // '') };
	return ref $data eq 'HASH' ? $data : {};
}

sub studio_notes_song_write {
	my ($row, $data) = @_;
	&subs::db_update('appointments', { data => encode_json($data) },
		{ uuid => $row->{'uuid'}, type => 'studio' });
}

# The tempo, meter, key and title the song saved (Set Measures writes tempo,
# signature and key at bar 0 in admin.time). Used as the sheet/companion
# defaults when the request does not override them.
sub studio_notes_song_music {
	my ($data, $row) = @_;
	my $time = ref $data->{'admin'} eq 'HASH' && ref $data->{'admin'}->{'time'} eq 'HASH'
		? $data->{'admin'}->{'time'} : {};
	my $bpm = &subs::studio_notes_number($time->{'bpm'});
	$bpm = 120 unless defined $bpm && $bpm >= 20 && $bpm <= 400;
	my $sig = defined $time->{'sig'} && !ref $time->{'sig'} && length $time->{'sig'} ? $time->{'sig'} : '4/4';
	my ($num) = $sig =~ /(\d+)/;
	my $bpb = defined $num && $num >= 1 && $num <= 32 ? int($num) : 4;
	my $key_text = $time->{'key'};
	if ((!defined $key_text || !length $key_text) && ref $time->{'measures'} eq 'ARRAY') {
		for my $m (@{ $time->{'measures'} }) {
			next unless ref $m eq 'HASH';
			if (defined $m->{'key'} && !ref $m->{'key'} && length $m->{'key'}) { $key_text = $m->{'key'}; last; }
		}
	}
	my $key = defined $key_text && !ref $key_text && length $key_text ? &subs::studio_notes_parse_key($key_text) : undef;
	my $title = $row && defined $row->{'app'} && length $row->{'app'} ? &subs::format_name($row->{'app'}) : 'Studio take';
	return { bpm => $bpm, beats_per_bar => $bpb, key => $key, title => $title, time_signature => $sig };
}

# How many bars the chart's chord progression spans at the given tempo; the
# companion's default length follows the recorded progression instead of
# always making four bars.
sub studio_notes_chart_bars {
	my ($chart, $bpm, $bpb) = @_;
	$bpm = 120 unless defined $bpm && $bpm > 0;
	$bpb = 4 unless defined $bpb && $bpb >= 1;
	my $bar_sec = (60 / $bpm) * $bpb;
	my $max_end = 0;
	if (ref $chart eq 'HASH') {
		for my $c (@{ $chart->{'chords'} || [] }) {
			next unless ref $c eq 'HASH';
			my $e = ($c->{'t'} || 0) + ($c->{'d'} || 0);
			$max_end = $e if $e > $max_end;
		}
		if (ref $chart->{'takes'} eq 'HASH') {
			for my $one (values %{ $chart->{'takes'} }) {
				next unless ref $one eq 'HASH';
				my $e = ($one->{'start'} || 0) + ($one->{'duration'} || 0);
				$max_end = $e if $e > $max_end;
			}
		}
		if ($chart->{'duration'}) {
			my $e = ($chart->{'start'} || 0) + $chart->{'duration'};
			$max_end = $e if $e > $max_end;
		}
	}
	return 4 unless $max_end > 0;
	my $bars = int($max_end / $bar_sec + 0.999999);
	$bars = 1 if $bars < 1;
	$bars = 64 if $bars > 64;
	return $bars;
}

# Render a chart as the sheet payload: the quantized score, the staff/guitar
# SVG and the MusicXML. The caller chooses which form to return.
sub studio_notes_sheet_render {
	my ($chart, %opts) = @_;
	require JawnOS::Domain::StudioSheet;
	my $score = &subs::studio_sheet_score($chart, %opts);
	my $svg = &subs::studio_sheet_svg($chart, %opts);
	my $xml = &subs::studio_sheet_musicxml($chart, %opts);
	return ($score, $svg, $xml);
}

sub studio_notes_sheet_respond {
	my ($c, $chart, $opts) = @_;
	my $format = lc($c->param('format') || 'json');
	$format = 'json' unless $format eq 'svg' || $format eq 'musicxml' || $format eq 'json';
	my ($score, $svg, $xml) = eval { &studio_notes_sheet_render($chart, %{ $opts || {} }) };
	unless ($score) {
		if ($format eq 'json') {
			$c->render(json => { ok => 0, error => 'the sheet music could not be rendered' }, status => 500);
		}
		else {
			$c->render(text => 'the sheet music could not be rendered', status => 500);
		}
		return;
	}
	if ($format eq 'svg') {
		$c->res->headers->content_type('image/svg+xml; charset=utf-8');
		$c->render(text => $svg);
		return;
	}
	if ($format eq 'musicxml') {
		$c->res->headers->content_type('application/vnd.recordare.musicxml+xml; charset=utf-8');
		$c->render(text => $xml);
		return;
	}
	$c->render(json => {
		ok => 1,
		sheet => $score,
		svg => $svg,
		musicxml => $xml,
		key => $score->{'key'},
		progression => $score->{'progression'},
		chords => $score->{'chords'},
		description => &subs::studio_notes_describe($chart),
	});
}

# Resolve a take name or its take_file URL to a real file inside the recording
# folder. Nothing outside that folder named studio-take-* can be analysed.
sub studio_notes_resolve_file {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && length $value;
	if ($value =~ m{\A/manager/studio/take_file\?}) {
		return &studio_engine_take_source_path($value) if defined &studio_engine_take_source_path;
		return undef;
	}
	my $folder = &studio_take_folder();
	return undef unless defined $folder && length $folder;
	(my $base = $value) =~ s{.*/}{};
	return undef unless $base =~ /\Astudio-take-\d+-\d+(?:-ch\d+)?\.(?:wav|webm|mp4|mkv|mov)\z/;
	my $path = File::Spec->catfile($folder, $base);
	return (-f $path && -r $path) ? $path : undef;
}

sub studio_notes_ffmpeg {
	my $staged = $ENV{'JAWNOS_FFMPEG'};
	return $staged if defined $staged && length $staged && -x $staged;
	return &studio_export_ffmpeg() if defined &studio_export_ffmpeg;
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		my $path = File::Spec->catfile($dir, 'ffmpeg');
		return $path if -x $path;
	}
	return '';
}

# Decode a take file to 4 kHz mono signed 16-bit PCM through ffmpeg (a pipe,
# never a shell), then hand it to the detector. A small WAV is read directly so
# a machine without ffmpeg still charts its engine takes.
sub studio_notes_analyze_file {
	my ($path, %opts) = @_;
	return (undef, 'no take file to analyse') unless defined $path && length $path && -f $path && -r $path;
	my $max = $opts{max_seconds} || 180;
	$max = 180 if $max > 180;
	my $size = -s $path || 0;
	my $head = '';
	if (open(my $h, '<:raw', $path)) {
		read($h, $head, 12);
		close $h;
	}
	if ($size > 0 && $size <= 8 * 1024 * 1024 && substr($head, 0, 4) eq 'RIFF' && substr($head, 8, 4) eq 'WAVE') {
		open(my $in, '<:raw', $path) or return (undef, 'the take file could not be read');
		local $/;
		my $bytes = <$in>;
		close $in;
		return &subs::studio_notes_analyze_wav($bytes, max_seconds => $max);
	}
	my $ffmpeg = &studio_notes_ffmpeg();
	return (undef, 'no audio decoder is available for this take') unless length $ffmpeg;
	my ($in, $out);
	open(my $null, '>', '/dev/null') or return (undef, 'the decoder could not start');
	my $pid = eval {
		open3($in, $out, $null, $ffmpeg,
			'-nostdin', '-v', 'error', '-i', $path,
			'-t', $max, '-vn', '-ac', '1', '-ar', '4000', '-f', 's16le', '-');
	};
	close $null;
	return (undef, 'the decoder did not start') unless $pid;
	close $in if defined $in;
	my $pcm = '';
	my $read = eval {
		local $SIG{ALRM} = sub { die "timeout\n" };
		alarm 90;
		local $/;
		$pcm = <$out>;
		alarm 0;
		1;
	};
	alarm 0;
	unless ($read) {
		kill 'KILL', $pid;
		waitpid($pid, 0);
		close $out if $out;
		return (undef, 'the decoder took too long');
	}
	close $out if $out;
	waitpid($pid, 0);
	my $status = $? >> 8;
	return (undef, 'the take could not be decoded') unless $status == 0 && defined $pcm && length($pcm) >= 2;
	return &subs::studio_notes_analyze_pcm16le($pcm, 4000, max_seconds => $max);
}

# Save-time hook: chart every real take in a song whose uploaded/adopted file
# is in `$files` ({ uuid =>, f => }). A take already in admin.note_chart is
# kept, so a re-save does not re-decode the whole song. Returns the count
# analysed; errors are skipped rather than failing Save.
sub studio_notes_song_attach {
	my ($data, $files) = @_;
	return 0 unless ref $data eq 'HASH' && ref $files eq 'ARRAY';
	require JawnOS::Domain::StudioNotes;
	my %by_uuid;
	for my $f (@$files) {
		next unless ref $f eq 'HASH' && defined $f->{'uuid'} && length $f->{'uuid'};
		$by_uuid{$f->{'uuid'}} = $f->{'f'} if defined $f->{'f'} && length $f->{'f'};
	}
	my $existing = ref $data->{'admin'} eq 'HASH' && ref $data->{'admin'}->{'note_chart'} eq 'HASH'
		? $data->{'admin'}->{'note_chart'} : undef;
	my %have = $existing && ref $existing->{'takes'} eq 'HASH' ? %{ $existing->{'takes'} } : ();
	my $summary = $existing;
	my $count = 0;
	my $now = int(time() * 1000);
	for my $ch (sort { $a <=> $b } grep { /^\d+$/ } keys %$data) {
		my $track = $data->{$ch};
		next unless ref $track eq 'HASH' && ref $track->{'mixer'} eq 'HASH';
		my $out = $track->{'mixer'}->{'out'};
		next unless ref $out eq 'ARRAY';
		for my $ir (0 .. $#$out) {
			my $take = $out->[$ir];
			next unless ref $take eq 'HASH';
			next if $take->{'note_clip'};
			next unless defined $take->{'uuid'} && length $take->{'uuid'};
			my $key = $ch . ':' . $ir;
			next if $have{$key} && ref $have{$key} eq 'HASH';
			my $file = $by_uuid{$take->{'uuid'}};
			next unless defined $file && length $file;
			my ($chart, $error) = &studio_notes_analyze_file($file);
			next unless $chart;
			my ($next_summary, $merge_error) = &subs::studio_notes_chart_merge($summary, $chart, {
				take_key => $key, channel => $ch, take => $ir,
				start => $take->{'startTime'}, uuid => $take->{'uuid'},
				source => ($take->{'encoding'} || 'audio'), updated => $now,
			});
			next unless $next_summary;
			$summary = $next_summary;
			$have{$key} = $summary->{'takes'}->{$key};
			$count++;
		}
	}
	if ($count) {
		$data->{'admin'} = {} unless ref $data->{'admin'} eq 'HASH';
		$data->{'admin'}->{'note_chart'} = $summary;
	}
	return $count;
}

# GET /manager/studio/chart — the invisible note chart and key for a song.
# `uuid` names the song; omitted means the house's last_song.
sub action_44050 {
	my $c = shift;
	my $row = &studio_notes_song_row($c->param('uuid'));
	unless ($row) {
		$c->render(json => { ok => 0, error => 'there is no saved song to read a note chart from' });
		return;
	}
	my $data = &studio_notes_song_data($row);
	my $chart = ref $data->{'admin'} eq 'HASH' ? $data->{'admin'}->{'note_chart'} : undef;
	my $key = ref $chart eq 'HASH' ? $chart->{'key'} : undef;
	$c->render(json => {
		ok => 1,
		uuid => $row->{'uuid'},
		app => $row->{'app'},
		has_chart => ref $chart eq 'HASH' ? 1 : 0,
		chart => (ref $chart eq 'HASH' ? $chart : undef),
		key => (ref $key eq 'HASH' ? $key : undef),
		description => &subs::studio_notes_describe($chart),
	});
}

# POST /manager/studio/chart — store a finished take's chart. The page sends
# `chart_json` (the chart it decoded from the take), or `file` (the take file
# name/URL) for the server to read. `channel`, `take`, `take_key`, `start` and
# `uuid` place the chart on the song timeline.
sub action_44051 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $row = &studio_notes_song_row($uuid);
	unless ($row) {
		$c->render(json => { ok => 0, error => 'save the song before its note chart can be stored' });
		return;
	}
	my $raw = $c->param('chart_json');
	$raw = $c->param('chart') unless defined $raw && length $raw;
	my $file = $c->param('file');
	my ($chart, $error);
	if (defined $raw && !ref $raw && length $raw) {
		if (length($raw) > 4_000_000) {
			$c->render(json => { ok => 0, error => 'the note chart is too large' }, status => 400);
			return;
		}
		my $decoded = eval { decode_json($raw) };
		unless (ref $decoded eq 'HASH') {
			$c->render(json => { ok => 0, error => 'the note chart must be a JSON object' }, status => 400);
			return;
		}
		($error, $chart) = &subs::studio_notes_chart_clean($decoded);
	}
	elsif (defined $file && !ref $file && length $file) {
		my $path = &studio_notes_resolve_file($file);
		unless ($path) {
			$c->render(json => { ok => 0, error => 'no such recorded take on this machine' }, status => 404);
			return;
		}
		($chart, $error) = &studio_notes_analyze_file($path);
	}
	else {
		$c->render(json => { ok => 0, error => 'give chart_json or a take file to analyse' }, status => 400);
		return;
	}
	unless ($chart) {
		$c->render(json => { ok => 0, error => ($error || 'the take could not be charted') }, status => 400);
		return;
	}

	my $data = &studio_notes_song_data($row);
	my $existing = ref $data->{'admin'} eq 'HASH' ? $data->{'admin'}->{'note_chart'} : undef;
	my $channel = $c->param('channel');
	$channel = undef unless defined $channel && !ref $channel && $channel =~ /\A\d+\z/;
	my $take = $c->param('take');
	$take = undef unless defined $take && !ref $take && $take =~ /\A\d+\z/;
	my $take_key = $c->param('take_key');
	$take_key = undef unless defined $take_key && !ref $take_key && length $take_key;
	$take_key = (defined $channel && defined $take) ? "$channel:$take" : ($c->param('take_uuid') || $take_key || 'take');
	my $source = $c->param('source');
	if (!defined $source || ref $source || !length $source) {
		$source = 'audio';
		if (defined $channel && defined $take) {
			my $track = $data->{$channel};
			if (ref $track eq 'HASH' && ref $track->{'mixer'} eq 'HASH' && ref $track->{'mixer'}->{'out'} eq 'ARRAY') {
				my $entry = $track->{'mixer'}->{'out'}->[$take];
				$source = $entry->{'encoding'} if ref $entry eq 'HASH' && defined $entry->{'encoding'} && length $entry->{'encoding'};
			}
		}
	}
	my ($summary, $merge_error) = &subs::studio_notes_chart_merge($existing, $chart, {
		take_key => $take_key,
		channel => $channel,
		take => $take,
		start => $c->param('start'),
		uuid => $c->param('take_uuid'),
		source => $source,
		updated => int(time() * 1000),
	});
	unless ($summary) {
		$c->render(json => { ok => 0, error => ($merge_error || 'the note chart could not be merged') }, status => 400);
		return;
	}
	$data->{'admin'} = {} unless ref $data->{'admin'} eq 'HASH';
	$data->{'admin'}->{'note_chart'} = $summary;
	&studio_notes_song_write($row, $data);
	$c->render(json => {
		ok => 1,
		uuid => $row->{'uuid'},
		take_key => $take_key,
		has_chart => 1,
		chart => $summary,
		key => $summary->{'key'},
		description => &subs::studio_notes_describe($summary),
	});
}

# GET /manager/studio/companion — a bass line + chord pad in the chart's key.
# The clip is returned in both shapes the Studio already understands: `clip`
# (patch, notes in beats, beats, start) for the note editor and `synth_clips`
# for a running transport update. `bars`, `bpm`, `beats_per_bar`, `start`,
# `key` ("A minor") or `tonic`/`mode` and `patch_json` may be passed over.
# `bass_only=1` drops the chord pad, leaving the bass line alone (job 00000579).
sub action_44052 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $row = &studio_notes_song_row($uuid);
	my $data = $row ? &studio_notes_song_data($row) : {};
	my $music = $row ? &studio_notes_song_music($data, $row) : {};
	my $chart = $row && ref $data->{'admin'} eq 'HASH' ? $data->{'admin'}->{'note_chart'} : undef;
	my $key_text = $c->param('key');
	my $key;
	if (defined $key_text && !ref $key_text && length $key_text) {
		$key = &subs::studio_notes_parse_key($key_text);
		unless ($key) {
			$c->render(json => { ok => 0, error => 'key must name a note and major or minor, for example A minor' }, status => 400);
			return;
		}
	}
	elsif (defined $c->param('tonic') || defined $c->param('mode')) {
		my $tonic = $c->param('tonic');
		my $mode = lc($c->param('mode') || 'major');
		$tonic = 0 unless defined $tonic && !ref $tonic && $tonic =~ /\A\d+\z/ && $tonic <= 11;
		$mode = 'major' unless $mode eq 'major' || $mode eq 'minor';
		$key = { tonic => int($tonic), mode => $mode };
	}
	my $patch;
	my $patch_raw = $c->param('patch_json');
	if (defined $patch_raw && !ref $patch_raw && length $patch_raw) {
		my $decoded = eval { decode_json($patch_raw) };
		$patch = $decoded if ref $decoded eq 'HASH';
	}
	my $chart_has_key = ref $chart eq 'HASH' && ref $chart->{'key'} eq 'HASH' && defined $chart->{'key'}{'tonic'};
	$key = $music->{'key'} if !$key && !$chart_has_key && ref $music->{'key'} eq 'HASH';
	my %opts;
	$opts{bpm} = $music->{'bpm'} if defined $music->{'bpm'};
	$opts{beats_per_bar} = $music->{'beats_per_bar'} if defined $music->{'beats_per_bar'};
	if (ref $chart eq 'HASH') {
		$opts{bars} = &studio_notes_chart_bars($chart, $opts{bpm} || 120, $opts{beats_per_bar} || 4);
	}
	for my $name (qw(bars bpm beats_per_bar start)) {
		my $value = $c->param($name);
		$opts{$name} = $value if defined $value && !ref $value && length $value;
	}
	$opts{key} = $key if $key;
	$opts{patch} = $patch if $patch;
	$opts{bass_only} = 1 if ($c->param('bass_only') // '') =~ /^\s*(?:1|true|yes|on)\s*$/i;
	my $companion = &subs::studio_notes_companion($chart, %opts);
	my $clip = {
		patch => $companion->{'patch'},
		notes => $companion->{'notes'},
		start => $companion->{'start'},
		beats => $companion->{'beats'},
		loop => 0,
	};
	$c->render(json => {
		ok => 1,
		uuid => ($row ? $row->{'uuid'} : undef),
		chart_key => (ref $chart eq 'HASH' ? $chart->{'key'} : undef),
		key => $companion->{'key'},
		progression => $companion->{'progression'},
		followed => $companion->{'followed'},
		description => &subs::studio_notes_describe($chart),
		companion => $companion,
		clip => $clip,
		synth_clips => { clips => [ $clip ] },
	});
}

# GET /manager/studio/sheet — the staff notation, guitar chord charts and
# MusicXML for a saved song's note chart. format=json (default) returns the
# score plus inline SVG and MusicXML; format=svg or format=musicxml returns the
# printable document itself. `uuid` defaults to the house's last song.
sub action_44053 {
	my $c = shift;
	my $row = &studio_notes_song_row($c->param('uuid'));
	unless ($row) {
		$c->render(json => { ok => 0, error => 'there is no saved song to read a sheet from' }, status => 404);
		return;
	}
	my $data = &studio_notes_song_data($row);
	my $chart = ref $data->{'admin'} eq 'HASH' ? $data->{'admin'}->{'note_chart'} : undef;
	unless (ref $chart eq 'HASH') {
		$c->render(json => { ok => 0, error => 'this song has no note chart yet' }, status => 404);
		return;
	}
	my $music = &studio_notes_song_music($data, $row);
	my %opts = (
		title => $music->{'title'}, bpm => $music->{'bpm'},
		beats_per_bar => $music->{'beats_per_bar'},
	);
	for my $name (qw(title bpm beats_per_bar max_bars origin)) {
		my $value = $c->param($name);
		$opts{$name} = $value if defined $value && !ref $value && length $value;
	}
	my $key_text = $c->param('key');
	if (defined $key_text && !ref $key_text && length $key_text) {
		my $key = &subs::studio_notes_parse_key($key_text);
		unless ($key) {
			$c->render(json => { ok => 0, error => 'key must name a note and major or minor, for example A minor' }, status => 400);
			return;
		}
		$opts{key} = $key;
	}
	elsif ($music->{'key'} && !(ref $chart->{'key'} eq 'HASH' && defined $chart->{'key'}{'tonic'})) {
		$opts{key} = $music->{'key'};
	}
	&studio_notes_sheet_respond($c, $chart, \%opts);
}

# POST /manager/studio/sheet — render a chart the page has not saved yet (its
# chart_json) or the saved song's chart, returning the SVG/MusicXML payload for
# the Sheet dialog and its download buttons.
sub action_44054 {
	my $c = shift;
	my $raw = $c->param('chart_json');
	$raw = $c->param('chart') unless defined $raw && length $raw;
	my $row = &studio_notes_song_row($c->param('uuid'));
	my $data = $row ? &studio_notes_song_data($row) : {};
	my ($chart, $error);
	if (defined $raw && !ref $raw && length $raw) {
		if (length($raw) > 4_000_000) {
			$c->render(json => { ok => 0, error => 'the note chart is too large' }, status => 400);
			return;
		}
		my $decoded = eval { decode_json($raw) };
		unless (ref $decoded eq 'HASH') {
			$c->render(json => { ok => 0, error => 'the note chart must be a JSON object' }, status => 400);
			return;
		}
		if (ref $decoded->{'takes'} eq 'HASH') {
			my $summary;
			my $seen = 0;
			for my $tk (sort keys %{ $decoded->{'takes'} }) {
				last if ++$seen > 64;
				my $one = $decoded->{'takes'}->{$tk};
				next unless ref $one eq 'HASH';
				my ($ce, $clean) = &subs::studio_notes_chart_clean($one);
				next if $ce || !$clean;
				my ($next) = &subs::studio_notes_chart_merge($summary, $clean, {
					take_key => $tk, channel => $one->{'channel'}, take => $one->{'take'},
					start => $one->{'start'}, uuid => $one->{'uuid'}, source => $one->{'source'},
				});
				$summary = $next if $next;
			}
			if ($summary) { $chart = $summary; }
			else {
				$c->render(json => { ok => 0, error => 'the note chart has no readable takes' }, status => 400);
				return;
			}
		}
		else {
			($error, $chart) = &subs::studio_notes_chart_clean($decoded);
		}
	}
	elsif ($row && ref $data->{'admin'} eq 'HASH' && ref $data->{'admin'}->{'note_chart'} eq 'HASH') {
		$chart = $data->{'admin'}->{'note_chart'};
	}
	else {
		$c->render(json => { ok => 0, error => 'give chart_json or name a saved song with a note chart' }, status => 400);
		return;
	}
	unless ($chart) {
		$c->render(json => { ok => 0, error => ($error || 'the note chart could not be read') }, status => 400);
		return;
	}
	my $music = $row ? &studio_notes_song_music($data, $row) : { bpm => 120, beats_per_bar => 4, title => 'Studio take' };
	my %opts = (
		title => $music->{'title'}, bpm => $music->{'bpm'},
		beats_per_bar => $music->{'beats_per_bar'},
	);
	for my $name (qw(title bpm beats_per_bar max_bars origin)) {
		my $value = $c->param($name);
		$opts{$name} = $value if defined $value && !ref $value && length $value;
	}
	my $sig = $c->param('sig');
	if (defined $sig && !ref $sig && $sig =~ /(\d+)\s*\/\s*\d+/) {
		my $num = int($1);
		$opts{beats_per_bar} = $num if $num >= 1 && $num <= 32;
	}
	my $key_text = $c->param('key');
	if (defined $key_text && !ref $key_text && length $key_text) {
		my $key = &subs::studio_notes_parse_key($key_text);
		unless ($key) {
			$c->render(json => { ok => 0, error => 'key must name a note and major or minor, for example A minor' }, status => 400);
			return;
		}
		$opts{key} = $key;
	}
	elsif ($music->{'key'} && !(ref $chart->{'key'} eq 'HASH' && defined $chart->{'key'}{'tonic'})) {
		$opts{key} = $music->{'key'};
	}
	&studio_notes_sheet_respond($c, $chart, \%opts);
}

1;
