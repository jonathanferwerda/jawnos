package subs;

# Speaker identity from a voice turn.
#
# The embedder is the separate `jawn-speaker` binary (engine/, built with the
# same sherpa-onnx C API as jawn-asr); this module owns the profiles and the
# comparison, so the model stays out of the server process. A profile is one
# sealed embedding vector per person and microphone; matching is a cosine
# similarity, reported as a hint and never as proof. It never raises privilege:
# the policy gate is still the door (docs/voice-speaker.md).
#
# Everything here is a hint. The Guide may address the person by the matched
# name and a low-confidence match must not be named at all, or a recording of
# someone becomes that someone.
#
# A busy-room clip can hold several voices. `voice_speaker_diarize` runs
# sherpa-onnx's offline diarizer in the same binary and returns one embedding
# per local speaker cluster, and `voice_print_gate_from_clusters` matches those
# clusters to the owner's profile with a duration and margin rule. It is still
# a hint for a non-authentication preference gate, never proof.

use strict;
use warnings;
use Mojo::JSON qw(encode_json decode_json);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

our $VOICE_SPEAKER_DEFAULT_MODEL = 'wespeaker_en_voxceleb_CAM++.onnx';
our $VOICE_SPEAKER_DEFAULT_THRESHOLD = 0.55;
our $VOICE_PRINT_SCHEMA;

sub voice_speaker_bin {
	my $given = $ENV{'JAWNOS_SPEAKER_BIN'};
	return $given if defined $given && length $given;
	return 'perl/audio/jawn-speaker';
}

sub voice_speaker_model {
	my $given = $ENV{'JAWNOS_SPEAKER_MODEL'};
	return $given if defined $given && length $given;
	my $setting = eval { &setting_grabber({ app => 'voice', setting => 'speaker_model' }) };
	return $setting if defined $setting && !ref $setting && length $setting;
	my $dir = eval { &home('~/.local/share/jawnos/speaker') };
	$dir = (($ENV{'HOME'} // '') . '/.local/share/jawnos/speaker')
		unless defined $dir && length $dir;
	return $dir . '/' . $VOICE_SPEAKER_DEFAULT_MODEL;
}

sub voice_speaker_threshold {
	my $setting = eval { &setting_grabber({ app => 'voice', setting => 'speaker_threshold' }) };
	my $value = (defined $setting && !ref $setting && $setting =~ /^0?\.[0-9]+$|^1(?:\.0+)?$/)
		? 0 + $setting : $VOICE_SPEAKER_DEFAULT_THRESHOLD;
	return $value;
}

sub voice_speaker_available {
	my $bin = &voice_speaker_bin();
	my $model = &voice_speaker_model();
	return 0 unless defined $bin && length $bin && -x $bin;
	return 0 unless defined $model && length $model && -s $model;
	return 1;
}

# The pyannote segmentation model the diarizer needs beside the speaker
# embedding model. Same lookup order as voice_speaker_model.
sub voice_speaker_seg_model {
	my $given = $ENV{'JAWNOS_SPEAKER_SEG_MODEL'};
	return $given if defined $given && length $given;
	my $setting = eval { &setting_grabber({ app => 'voice', setting => 'speaker_seg_model' }) };
	return $setting if defined $setting && !ref $setting && length $setting;
	my $dir = eval { &home('~/.local/share/jawnos/speaker') };
	$dir = (($ENV{'HOME'} // '') . '/.local/share/jawnos/speaker')
		unless defined $dir && length $dir;
	return $dir . '/sherpa-onnx-pyannote-segmentation-3-0/model.onnx';
}

sub voice_speaker_diarize_available {
	my $bin = &voice_speaker_bin();
	my $model = &voice_speaker_model();
	my $seg = &voice_speaker_seg_model();
	return 0 unless defined $bin && length $bin && -x $bin;
	return 0 unless defined $model && length $model && -s $model;
	return 0 unless defined $seg && length $seg && -s $seg;
	return 1;
}

# Whether the person has left the voice hint on. Enrolling is the opt-in for a
# profile; this switch is the separate way to stop naming anybody without
# throwing the profile away. A missing or unreadable row is on, which is the
# behaviour every house had before the switch existed.
sub voice_speaker_look_on {
	my $value = eval { &setting_grabber({ app => 'voice', setting => 'speaker_id' }) };
	return !(defined $value && !ref $value && $value eq 'off');
}

# One recorded clip - whatever the recorder produced - as one 16 kHz mono WAV
# file, because the embedder reads a 16-bit PCM WAV and a browser hands back
# webm/opus or mp4/aac. The caller owns the file and unlinks it: a profile is a
# vector, and the clip is never kept (docs/voice-speaker.md).
sub voice_clip_wav_file {
	my ($bytes) = @_;
	return { ok => 0, error => 'no audio to measure' }
		unless defined $bytes && !ref $bytes && length $bytes;
	require File::Temp;
	my ($in_fh, $in) = File::Temp::tempfile('jawn-enrol-XXXXXX', TMPDIR => 1, UNLINK => 0);
	return { ok => 0, error => 'the clip could not be written down' } unless $in_fh;
	binmode $in_fh;
	print {$in_fh} $bytes;
	close $in_fh;
	my $out = $in . '.wav';
	my $ran = system('ffmpeg', '-nostdin', '-loglevel', 'error', '-y',
		'-i', $in, '-ac', '1', '-ar', '16000', '-f', 'wav', $out);
	unlink $in;
	unless ($ran == 0 && -s $out) {
		unlink $out;
		return { ok => 0, error => 'the recording could not be read' };
	}
	return { ok => 1, path => $out };
}

# One embedding from a WAV. The binary is a separate process for the same
# reason the recogniser is: a model load or a C library fault cannot take the
# manager with it. `JAWNOS_SPEAKER_BIN`/`JAWNOS_SPEAKER_MODEL` let a test use a
# stand-in binary without the model or the libraries.
sub voice_speaker_embed {
	my ($wav, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'no audio to embed' }
		unless defined $wav && !ref $wav && length $wav && -f $wav;
	my $bin = (defined $opts->{'bin'} && length !ref $opts->{'bin'})
		? $opts->{'bin'} : &voice_speaker_bin();
	my $model = (defined $opts->{'model'} && length !ref $opts->{'model'})
		? $opts->{'model'} : &voice_speaker_model();
	return { ok => 0, missing => 1, error => 'the speaker embedder is not staged' }
		unless defined $bin && length $bin && -x $bin;
	return { ok => 0, missing => 1, error => 'no speaker embedding model is installed' }
		unless defined $model && length $model && -s $model;

	my ($in, $out, $pid);
	my $err = gensym;
	my $spawned = eval {
		$pid = open3($in, $out, $err, $bin, '--model', $model, '--file', $wav);
		1;
	};
	return { ok => 0, error => 'could not run the speaker embedder' }
		unless $spawned && $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	my $status = $? >> 8;
	if ($status) {
		$stderr =~ s/^\s+|\s+$//g;
		return { ok => 0, status => $status,
			error => (length $stderr ? $stderr : 'the speaker embedder failed') };
	}
	my $data = eval { decode_json($stdout) };
	unless (ref $data eq 'HASH' && ref $data->{'embedding'} eq 'ARRAY'
		&& scalar @{ $data->{'embedding'} }) {
		return { ok => 0, error => 'the speaker embedder returned no embedding' };
	}
	my @values = map { 0 + $_ } @{ $data->{'embedding'} };
	return {
		ok        => 1,
		dim       => scalar @values,
		embedding => \@values,
		rate      => 0 + ($data->{'rate'} // 0),
		seconds   => 0 + ($data->{'seconds'} // 0),
	};
}

# One diarized multi-speaker clip: the sherpa-onnx offline diarizer segments
# it, embeds each local speaker cluster, and returns the segments and clusters.
# The diarizer knows no names; `voice_print_gate_from_clusters` supplies them.
# `JAWNOS_SPEAKER_BIN`, `JAWNOS_SPEAKER_MODEL` and `JAWNOS_SPEAKER_SEG_MODEL`
# let a test use stand-ins without models or libraries.
sub voice_speaker_diarize {
	my ($wav, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'no audio to diarize' }
		unless defined $wav && !ref $wav && length $wav && -f $wav;
	my $bin = (defined $opts->{'bin'} && length !ref $opts->{'bin'})
		? $opts->{'bin'} : &voice_speaker_bin();
	my $model = (defined $opts->{'model'} && length !ref $opts->{'model'})
		? $opts->{'model'} : &voice_speaker_model();
	my $seg = (defined $opts->{'seg_model'} && length !ref $opts->{'seg_model'})
		? $opts->{'seg_model'} : &voice_speaker_seg_model();
	return { ok => 0, missing => 1, error => 'the diarizer is not staged' }
		unless defined $bin && length $bin && -x $bin;
	return { ok => 0, missing => 1, error => 'no speaker embedding model is installed' }
		unless defined $model && length $model && -s $model;
	return { ok => 0, missing => 1, error => 'no speaker segmentation model is installed' }
		unless defined $seg && length $seg && -s $seg;
	my @args = ($bin, '--model', $model, '--seg-model', $seg, '--diarize', '-f', $wav);
	if (defined $opts->{'num_speakers'} && !ref $opts->{'num_speakers'}
		&& $opts->{'num_speakers'} =~ /^\d+$/ && $opts->{'num_speakers'} > 0) {
		push @args, '--num-speakers', int($opts->{'num_speakers'});
	}
	for my $pair (
		['cluster_threshold', '--cluster-threshold'],
		['min_duration_on', '--min-duration-on'],
		['min_duration_off', '--min-duration-off'],
	) {
		my ($key, $flag) = @{$pair};
		next unless defined $opts->{$key} && !ref $opts->{$key};
		next unless $opts->{$key} =~ /^\d+(?:\.\d+)?$/;
		push @args, $flag, "$opts->{$key}";
	}
	my ($in, $out, $pid);
	my $err = gensym;
	my $spawned = eval {
		$pid = open3($in, $out, $err, @args);
		1;
	};
	return { ok => 0, error => 'could not run the diarizer' }
		unless $spawned && $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	my $status = $? >> 8;
	if ($status) {
		$stderr =~ s/^\s+|\s+$//g;
		return { ok => 0, status => $status,
			error => (length $stderr ? $stderr : 'the diarizer failed') };
	}
	my $data = eval { decode_json($stdout) };
	unless (ref $data eq 'HASH' && ref $data->{'speakers'} eq 'ARRAY') {
		return { ok => 0, error => 'the diarizer returned no speaker clusters' };
	}
	return { %{$data}, ok => 1 };
}

sub voice_print_cosine {
	my ($a, $b) = @_;
	return undef unless ref $a eq 'ARRAY' && ref $b eq 'ARRAY';
	return undef unless @{$a} && @{$a} == @{$b};
	my ($dot, $norm_a, $norm_b) = (0, 0, 0);
	for my $i (0 .. $#{ $a }) {
		my $x = 0 + $a->[$i];
		my $y = 0 + $b->[$i];
		$dot += $x * $y;
		$norm_a += $x * $x;
		$norm_b += $y * $y;
	}
	return undef if $norm_a <= 0 || $norm_b <= 0;
	return $dot / (sqrt($norm_a) * sqrt($norm_b));
}

# The model's cosine, shown as a fraction. Not a calibrated posterior: the
# prompt and the docs call it a similarity.
sub voice_print_probability {
	my ($score) = @_;
	return 0 unless defined $score && !ref $score && $score == $score;
	return $score < 0 ? 0 : $score > 1 ? 1 : $score;
}

sub _voice_print_ensure_schema {
	return 1 if $VOICE_PRINT_SCHEMA;
	if (eval { &db_query('select 1 from voice_profile limit 1') }) {
		$VOICE_PRINT_SCHEMA = 1;
		return 1;
	}
	eval {
		&db_query('create table if not exists voice_profile (
			uuid VARCHAR(255) unique,
			person_uuid VARCHAR(255),
			embedding LONGTEXT,
			dim INTEGER,
			model VARCHAR(255),
			mic VARCHAR(255),
			source VARCHAR(25),
			created VARCHAR(25),
			timestamp VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)');
		&db_query('create index if not exists idx1_voice_profile on voice_profile (person_uuid)');
	};
	$VOICE_PRINT_SCHEMA = 1;
	return 1;
}

sub _voice_print_open_embedding {
	my ($sealed) = @_;
	return [] unless defined $sealed && length $sealed;
	my $plain = eval { &secret_open($sealed) };
	$plain = $sealed unless defined $plain && length $plain;
	my $values = eval { decode_json($plain) };
	return ref $values eq 'ARRAY' ? $values : [];
}

# The enrolled people, newest first, without their vectors: a picker or a
# status line asks only for who is enrolled.
sub voice_print_list {
	&_voice_print_ensure_schema();
	my $rows = eval {
		&db_query('select v.uuid, v.person_uuid, v.dim, v.model, v.mic, v.source, v.created, p.name
			from voice_profile v left join people p on p.uuid = v.person_uuid
			order by v.rowid desc')->hashes
	} || [];
	return [ map {
		{
			uuid        => $_->{'uuid'} // '',
			person_uuid => $_->{'person_uuid'} // '',
			name        => $_->{'name'} // '',
			dim         => 0 + ($_->{'dim'} // 0),
			model       => $_->{'model'} // '',
			mic         => $_->{'mic'} // '',
			source      => $_->{'source'} // '',
			created     => $_->{'created'} // '',
		}
	} @{$rows} ];
}

sub _voice_print_rows_with_embedding {
	&_voice_print_ensure_schema();
	my $rows = eval {
		&db_query('select v.uuid, v.person_uuid, v.embedding, v.dim, v.model, v.mic, p.name
			from voice_profile v left join people p on p.uuid = v.person_uuid
			order by v.rowid desc')->hashes
	} || [];
	my @out;
	for my $row (@{$rows}) {
		my $embedding = &_voice_print_open_embedding($row->{'embedding'});
		next unless @{$embedding};
		push @out, {
			uuid        => $row->{'uuid'} // '',
			person_uuid => $row->{'person_uuid'} // '',
			name        => $row->{'name'} // '',
			dim         => 0 + ($row->{'dim'} // scalar @{$embedding}),
			mic         => $row->{'mic'} // '',
			embedding   => $embedding,
		};
	}
	return \@out;
}

# Enrol one embedding for a person (or one WAV to embed first). The row is
# written only on an explicit call: a profile is a biometric template, so this
# is the opt-in, and `voice_print_delete` is the way back out.
sub voice_print_enroll {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	&_voice_print_ensure_schema();
	my $person;
	my $uuid = $args->{'person_uuid'} // '';
	$uuid = '' if ref $uuid;
	if (length $uuid) {
		$person = eval { &db_select('people', undef, { uuid => $uuid, status => 'active' })->hash };
	}
	elsif (defined $args->{'name'} && !ref $args->{'name'} && length $args->{'name'}) {
		my $name = $args->{'name'};
		$person = eval {
			&db_query('select * from people where status = ? and lower(name) = lower(?) limit 1', 'active', $name)->hash
		};
		unless ($person) {
			my $app = eval { &unformat_name($name) } || '';
			$person = eval {
				&db_query('select * from people where status = ? and app = ? limit 1', 'active', $app)->hash
			} if length $app;
		}
	}
	return { ok => 0, error => 'no such active person' } unless ref $person eq 'HASH';
	# The alternate app spelling and the legacy "me" are the same person; a
	# profile belongs to the canonical row so a match names one identity.
	my $settled = eval { &self_person_for_session($person) };
	$person = $settled if ref $settled eq 'HASH';
	my $embedding = $args->{'embedding'};
	if (ref $embedding ne 'ARRAY' && defined $args->{'wav'} && length $args->{'wav'}) {
		my $measured = &voice_speaker_embed($args->{'wav'}, $args);
		return $measured unless $measured->{'ok'};
		$embedding = $measured->{'embedding'};
	}
	return { ok => 0, error => 'an enrollment needs an embedding or a WAV' }
		unless ref $embedding eq 'ARRAY' && @{$embedding};
	my @values = map { 0 + $_ } @{$embedding};
	my $plain = encode_json(\@values);
	my $sealed = eval { &secret_seal($plain) };
	$sealed = $plain unless defined $sealed && length $sealed;
	my $row_uuid = eval { &random_string_creator(25) } || ('voice' . time());
	my $now = eval { &rightNow() } || (time() * 1000);
	&db_insert('voice_profile', {
		uuid        => $row_uuid,
		person_uuid => $person->{'uuid'},
		embedding   => $sealed,
		dim         => scalar @values,
		model       => (($args->{'model'} // '') . ''),
		mic         => (($args->{'mic'} // '') . ''),
		source      => (($args->{'source'} // 'file') . ''),
		created     => $now,
		timestamp   => $now,
		server_time => $now,
		ost         => $now,
	});
	return {
		ok          => 1,
		uuid        => $row_uuid,
		person_uuid => $person->{'uuid'},
		name        => $person->{'name'} // '',
		dim         => scalar @values,
	};
}

# Remove a profile by its own uuid, or every profile a person has.
sub voice_print_delete {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	&_voice_print_ensure_schema();
	my $where;
	if (defined $args->{'uuid'} && !ref $args->{'uuid'} && length $args->{'uuid'}) {
		$where = { uuid => $args->{'uuid'} };
	}
	elsif (defined $args->{'person_uuid'} && !ref $args->{'person_uuid'} && length $args->{'person_uuid'}) {
		$where = { person_uuid => $args->{'person_uuid'} };
	}
	else {
		return { ok => 0, error => 'name a profile uuid or a person uuid' };
	}
	eval { &db_delete('voice_profile', $where) };
	return { ok => 1 };
}

# Compare one embedding to the enrolled profiles (or a caller-supplied list,
# which is how a standalone measurement runs without reading the house's rows).
# The best score is always reported; `speaker` is named only at or above the
# threshold, so a stranger is not turned into somebody.
sub voice_print_match {
	my ($embedding, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $threshold = (defined $opts->{'threshold'} && !ref $opts->{'threshold'})
		? 0 + $opts->{'threshold'} : &voice_speaker_threshold();
	my $rows;
	if (ref $opts->{'profiles'} eq 'ARRAY') {
		$rows = [ map {
			{
				uuid        => $_->{'uuid'} // '',
				person_uuid => $_->{'person_uuid'} // '',
				name        => $_->{'name'} // '',
				mic         => $_->{'mic'} // '',
				embedding   => (ref $_->{'embedding'} eq 'ARRAY' ? $_->{'embedding'} : []),
			}
		} grep { ref $_ eq 'HASH' && ref $_->{'embedding'} eq 'ARRAY' && @{ $_->{'embedding'} } } @{ $opts->{'profiles'} } ];
	}
	else {
		$rows = &_voice_print_rows_with_embedding();
	}
	my $best;
	for my $row (@{$rows}) {
		my $score = &voice_print_cosine($embedding, $row->{'embedding'});
		next unless defined $score;
		next if defined $best && $score <= $best->{'similarity'};
		$best = {
			uuid        => $row->{'uuid'},
			person_uuid => $row->{'person_uuid'},
			name        => $row->{'name'},
			mic         => $row->{'mic'},
			similarity  => $score,
		};
	}
	unless ($best) {
		return { ok => 1, speaker => undef, probability => 0, percent => 0,
			threshold => $threshold, profiles => scalar @{$rows} };
	}
	my $probability = &voice_print_probability($best->{'similarity'});
	my $named = (length($best->{'name'} // '') && $best->{'similarity'} >= $threshold)
		? $best->{'name'} : undef;
	return {
		ok          => 1,
		speaker     => $named,
		nearest     => $best->{'name'},
		person_uuid => $best->{'person_uuid'},
		similarity  => $best->{'similarity'},
		probability => $probability,
		percent     => int(0.5 + 100 * $probability),
		threshold   => $threshold,
		profiles    => scalar @{$rows},
	};
}

sub voice_speaker_measure {
	my ($wav, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $embedded = &voice_speaker_embed($wav, $opts);
	return $embedded unless $embedded->{'ok'};
	my $match = &voice_print_match($embedded->{'embedding'}, $opts);
	return {
		%{$match},
		dim     => $embedded->{'dim'},
		seconds => $embedded->{'seconds'},
		rate    => $embedded->{'rate'},
	};
}

# The busy-room gate: decide whether one speaker cluster in a diarized clip is
# the given person. The diarizer labels local clusters and each cluster is
# embedded; this compares those embeddings to the profiles. It is a hint for a
# non-authentication policy gate, never proof: a short, below-threshold or
# ambiguous cluster refuses the gate, and nothing here raises privilege.
our $VOICE_GATE_MIN_SECONDS = 1.5;
our $VOICE_GATE_MARGIN = 0.08;

sub voice_print_gate_from_clusters {
	my ($clusters, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $owner = $opts->{'person_uuid'} // '';
	$owner = '' if ref $owner;
	return { ok => 0, error => 'the gate needs a person uuid' } unless length $owner;
	my $threshold = (defined $opts->{'threshold'} && !ref $opts->{'threshold'})
		? 0 + $opts->{'threshold'} : &voice_speaker_threshold();
	my $min_seconds = (defined $opts->{'min_seconds'} && !ref $opts->{'min_seconds'})
		? 0 + $opts->{'min_seconds'} : $VOICE_GATE_MIN_SECONDS;
	my $margin = (defined $opts->{'margin'} && !ref $opts->{'margin'})
		? 0 + $opts->{'margin'} : $VOICE_GATE_MARGIN;
	my $rows = ref $opts->{'profiles'} eq 'ARRAY'
		? $opts->{'profiles'} : &_voice_print_rows_with_embedding();
	my @profiles = grep {
		ref $_ eq 'HASH' && ref $_->{'embedding'} eq 'ARRAY' && @{ $_->{'embedding'} }
	} @{ ref $rows eq 'ARRAY' ? $rows : [] };
	my @owner_profiles = grep { ($_->{'person_uuid'} // '') eq $owner } @profiles;
	unless (@owner_profiles) {
		return { ok => 1, gate => 0, reason => 'no_owner_profile',
			profiles => scalar @profiles, threshold => $threshold };
	}
	my $list = ref $clusters eq 'ARRAY' ? $clusters : [];
	my @scored;
	my $index = 0;
	for my $cluster ( @{$list} ) {
		$index++;
		next unless ref $cluster eq 'HASH' && ref $cluster->{'embedding'} eq 'ARRAY'
			&& @{ $cluster->{'embedding'} };
		my ($owner_best, $owner_row, $other_best, $other_row);
		for my $profile ( @profiles ) {
			my $score = &voice_print_cosine($cluster->{'embedding'}, $profile->{'embedding'});
			next unless defined $score;
			if (($profile->{'person_uuid'} // '') eq $owner) {
				if (!defined $owner_best || $score > $owner_best) {
					$owner_best = $score;
					$owner_row = $profile;
				}
			}
			elsif (!defined $other_best || $score > $other_best) {
				$other_best = $score;
				$other_row = $profile;
			}
		}
		next unless defined $owner_best;
		my $seconds = (defined $cluster->{'seconds'} && !ref $cluster->{'seconds'})
			? 0 + $cluster->{'seconds'} : 0;
		push @scored, {
			index        => $index,
			speaker      => $cluster->{'speaker'},
			seconds      => $seconds,
			owner_score  => $owner_best,
			owner_row    => $owner_row,
			other_score  => $other_best,
			other_row    => $other_row,
		};
	}
	unless (@scored) {
		return { ok => 1, gate => 0, reason => 'no_speaker_clusters',
			profiles => scalar @profiles, threshold => $threshold };
	}
	my @eligible = grep { $_->{'seconds'} >= $min_seconds } @scored;
	unless (@eligible) {
		return { ok => 1, gate => 0, reason => 'too_short',
			clusters => scalar @scored, min_seconds => $min_seconds,
			threshold => $threshold };
	}
	my ($best) = sort { $b->{'owner_score'} <=> $a->{'owner_score'} } @eligible;
	my @others = grep { $_->{'index'} != $best->{'index'} } @scored;
	my ($runner) = sort { $b->{'owner_score'} <=> $a->{'owner_score'} } @others;
	my $cluster_margin = defined $runner
		? $best->{'owner_score'} - $runner->{'owner_score'} : undef;
	my $identity_margin = defined $best->{'other_score'}
		? $best->{'owner_score'} - $best->{'other_score'} : undef;
	my $gate = 1;
	my $reason = 'ok';
	if ($best->{'owner_score'} < $threshold) {
		$gate = 0;
		$reason = 'below_threshold';
	}
	elsif (defined $identity_margin && $identity_margin < $margin) {
		$gate = 0;
		$reason = 'ambiguous_identity';
	}
	elsif (defined $cluster_margin && $cluster_margin < $margin) {
		$gate = 0;
		$reason = 'ambiguous_cluster';
	}
	my $probability = &voice_print_probability($best->{'owner_score'});
	return {
		ok              => 1,
		gate            => $gate,
		reason          => $reason,
		speaker         => ($gate ? ($best->{'owner_row'}{'name'} // '') : undef),
		nearest         => ($best->{'owner_row'}{'name'} // ''),
		person_uuid     => $owner,
		cluster         => $best->{'speaker'},
		clusters        => scalar @scored,
		seconds         => $best->{'seconds'},
		similarity      => $best->{'owner_score'},
		probability     => $probability,
		percent         => int(0.5 + 100 * $probability),
		threshold       => $threshold,
		margin          => $margin,
		cluster_margin  => $cluster_margin,
		identity_margin => $identity_margin,
		min_seconds     => $min_seconds,
	};
}

# Run the diarizer on one WAV and decide whether the person spoke. The switch
# is the same one that stops naming; a missing model or switch returns gate 0
# with a reason the caller can show, never a refusal that depends on privilege.
sub voice_print_gate {
	my ($wav, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 1, gate => 0, reason => 'off' } unless &voice_speaker_look_on();
	my $diarized = &voice_speaker_diarize($wav, $opts);
	unless (ref $diarized eq 'HASH' && $diarized->{'ok'}) {
		$diarized = { ok => 0, error => 'the audio could not be diarized' }
			unless ref $diarized eq 'HASH';
		return { %{$diarized}, gate => 0,
			reason => ($diarized->{'missing'} ? 'unavailable' : 'diarize_failed') };
	}
	my $gate = &voice_print_gate_from_clusters($diarized->{'speakers'}, $opts);
	$gate->{'diarized'} = {
		rate         => 0 + ($diarized->{'rate'} // 0),
		seconds      => 0 + ($diarized->{'seconds'} // 0),
		num_speakers => 0 + ($diarized->{'num_speakers'} // 0),
	};
	return $gate;
}

# Whether the Sound app's "Only answer when it's me" gate is on. The listener
# settings live in voice.json (Domain/Voice); a missing module or file leaves it
# off so the old behaviour stands.
sub voice_print_only_me_on {
	my $on = eval {
		require JawnOS::Domain::Voice;
		JawnOS::Domain::Voice::voice_only_me();
	};
	return $on ? 1 : 0;
}

# Run the busy-room gate for one recorded clip against the house owner. The
# switch is "Only answer when it's me" (Sound app's wake row). It accepts the
# raw clip bytes or a WAV path, converts it through the same helper the
# diarizer uses, and allows only when the owner's cluster passes. With the
# switch off everything is allowed; with it on and no diarizer or owner profile
# it refuses (fail closed), because the point is that another voice does not
# answer. Never authentication, always a hint for the policy gate.
sub voice_print_owner_gate {
	my ($audio, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $on = exists $opts->{'only_me'}
		? ($opts->{'only_me'} ? 1 : 0) : &voice_print_only_me_on();
	return { ok => 1, allowed => 1, gate => 1, reason => 'off' } unless $on;
	my $owner = $opts->{'person_uuid'} // '';
	$owner = '' if ref $owner;
	my $owner_row;
	if (length $owner) {
		$owner_row = eval { &db_select('people', undef, { uuid => $owner, status => 'active' })->hash };
	}
	else {
		$owner_row = eval { &self_person() };
	}
	$owner_row = {} unless ref $owner_row eq 'HASH';
	my $owner_uuid = $owner_row->{'uuid'} // $owner;
	$owner_uuid = '' if ref $owner_uuid;
	return { ok => 0, allowed => 0, gate => 0, reason => 'no_owner' }
		unless length $owner_uuid;
	unless (defined $audio && !ref $audio && length $audio) {
		return { ok => 0, allowed => 0, gate => 0, reason => 'no_audio' };
	}
	my $wav = $audio;
	my $is_path = (length($wav) <= 4096 && $wav !~ /\0/ && -f $wav) ? 1 : 0;
	my $temp;
	unless ($is_path) {
		my $converted = &voice_clip_wav_file($audio);
		unless (ref $converted eq 'HASH' && $converted->{'ok'}) {
			return { ok => 0, allowed => 0, gate => 0, reason => 'audio_unreadable',
				error => (ref $converted eq 'HASH' ? ($converted->{'error'} // '') : '') };
		}
		$wav = $converted->{'path'};
		$temp = $wav;
	}
	my $gate = &voice_print_gate($wav, { %{$opts}, person_uuid => $owner_uuid });
	unlink $temp if defined $temp && length $temp;
	$gate = { ok => 0, gate => 0, reason => 'gate_failed' } unless ref $gate eq 'HASH';
	my $allowed = ($gate->{'ok'} && $gate->{'gate'}) ? 1 : 0;
	return {
		%{$gate},
		ok          => $gate->{'ok'} ? 1 : 0,
		gate        => $allowed,
		allowed     => $allowed,
		person_uuid => $owner_uuid,
		name        => ($gate->{'speaker'} // $owner_row->{'name'} // ''),
		owner       => ($owner_row->{'name'} // ''),
	};
}

# Bounded, explicit reinforcement: add one more sample only when it clearly
# matches the person's existing profiles, does not confuse them with another
# enrolled person, and stays under the per-microphone cap. It is opt-in (a
# button or --reinforce); turns never call it on their own.
our $VOICE_REINFORCE_THRESHOLD = 0.70;
our $VOICE_REINFORCE_MARGIN = 0.10;
our $VOICE_REINFORCE_MAX_PER_MIC = 5;

sub voice_print_reinforce {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	&_voice_print_ensure_schema();
	my $person;
	my $uuid = $args->{'person_uuid'} // '';
	$uuid = '' if ref $uuid;
	if (length $uuid) {
		$person = eval { &db_select('people', undef, { uuid => $uuid, status => 'active' })->hash };
	}
	elsif (defined $args->{'name'} && !ref $args->{'name'} && length $args->{'name'}) {
		my $name = $args->{'name'};
		$person = eval {
			&db_query('select * from people where status = ? and lower(name) = lower(?) limit 1', 'active', $name)->hash
		};
		unless ($person) {
			my $app = eval { &unformat_name($name) } || '';
			$person = eval {
				&db_query('select * from people where status = ? and app = ? limit 1', 'active', $app)->hash
			} if length $app;
		}
	}
	return { ok => 0, reason => 'no_person', error => 'no such active person' }
		unless ref $person eq 'HASH';
	my $settled = eval { &self_person_for_session($person) };
	$person = $settled if ref $settled eq 'HASH';
	my $embedding = $args->{'embedding'};
	if (ref $embedding ne 'ARRAY' && defined $args->{'wav'} && length $args->{'wav'}) {
		my $measured = &voice_speaker_embed($args->{'wav'}, $args);
		return $measured unless $measured->{'ok'};
		$embedding = $measured->{'embedding'};
	}
	return { ok => 0, reason => 'no_measurement', error => 'a reinforcement needs an embedding or a WAV' }
		unless ref $embedding eq 'ARRAY' && @{$embedding};
	my $mic = (defined $args->{'mic'} && !ref $args->{'mic'}) ? "$args->{'mic'}" : '';
	my $threshold = (defined $args->{'threshold'} && !ref $args->{'threshold'})
		? 0 + $args->{'threshold'} : $VOICE_REINFORCE_THRESHOLD;
	my $margin = (defined $args->{'margin'} && !ref $args->{'margin'})
		? 0 + $args->{'margin'} : $VOICE_REINFORCE_MARGIN;
	my $cap = $VOICE_REINFORCE_MAX_PER_MIC;
	my $rows = ref $args->{'profiles'} eq 'ARRAY'
		? $args->{'profiles'} : &_voice_print_rows_with_embedding();
	my @profiles = grep {
		ref $_ eq 'HASH' && ref $_->{'embedding'} eq 'ARRAY' && @{ $_->{'embedding'} }
	} @{ ref $rows eq 'ARRAY' ? $rows : [] };
	my @owner = grep { ($_->{'person_uuid'} // '') eq ($person->{'uuid'} // '') } @profiles;
	unless (@owner) {
		return { ok => 0, reason => 'not_enrolled', error => 'enrol this voice before reinforcing it' };
	}
	my @same_mic = grep { (($_->{'mic'} // '') eq $mic) } @owner;
	if (scalar(@same_mic) >= $cap) {
		return { ok => 0, reason => 'full', cap => $cap,
			error => "this voice already has $cap samples for this microphone" };
	}
	my ($owner_best, $other_best);
	for my $profile ( @profiles ) {
		my $score = &voice_print_cosine($embedding, $profile->{'embedding'});
		next unless defined $score;
		if (($profile->{'person_uuid'} // '') eq ($person->{'uuid'} // '')) {
			$owner_best = $score if !defined $owner_best || $score > $owner_best;
		}
		elsif (!defined $other_best || $score > $other_best) {
			$other_best = $score;
		}
	}
	unless (defined $owner_best) {
		return { ok => 0, reason => 'no_measurement', error => 'the voice could not be compared with the profiles' };
	}
	my $probability = &voice_print_probability($owner_best);
	if ($owner_best < $threshold) {
		return { ok => 0, reason => 'below_threshold', threshold => $threshold,
			similarity => $owner_best, percent => int(0.5 + 100 * $probability),
			error => 'the new clip did not match this voice closely enough' };
	}
	if (defined $other_best && $owner_best - $other_best < $margin) {
		return { ok => 0, reason => 'ambiguous_identity', threshold => $threshold,
			similarity => $owner_best, margin => ($owner_best - $other_best),
			error => 'the new clip is too close to another enrolled voice' };
	}
	my $stored = &voice_print_enroll({
		person_uuid => $person->{'uuid'},
		embedding   => $embedding,
		model       => (($args->{'model'} // '') . ''),
		mic         => $mic,
		source      => 'reinforce',
	});
	return $stored unless ref $stored eq 'HASH' && $stored->{'ok'};
	return {
		%{$stored},
		reinforced  => 1,
		similarity  => $owner_best,
		probability => $probability,
		percent     => int(0.5 + 100 * $probability),
		threshold   => $threshold,
		margin      => $margin,
		cap         => $cap,
		samples     => scalar(@same_mic) + 1,
	};
}

# Whether a voice turn should look: a profile exists, the embedder is staged,
# and nobody has switched it off. The house lock is checked by the caller.
sub voice_speaker_enabled {
	return 0 unless &voice_speaker_look_on();
	return 0 unless &voice_speaker_available();
	my $row = eval { &db_query('select count(*) as n from voice_profile')->hash };
	return ($row && (0 + ($row->{'n'} // 0)) > 0) ? 1 : 0;
}

# The one line the Guide's prompt gets. Only a match at or above the threshold
# names anybody; a near miss is silence, not a guess.
sub voice_speaker_prompt {
	my ($meta) = @_;
	my $speaker = (ref $meta eq 'HASH' && ref $meta->{'speaker'} eq 'HASH')
		? $meta->{'speaker'} : undef;
	return '' unless $speaker;
	my $name = $speaker->{'speaker'} // '';
	return '' unless defined $name && length $name;
	my $percent = defined $speaker->{'percent'}
		? 0 + $speaker->{'percent'}
		: int(0.5 + 100 * &voice_print_probability($speaker->{'similarity'}));
	return 'The voice sounds like ' . $name . ' (similarity ' . $percent . '%). '
		. 'Treat that as a hint from the voice, not proof: if the words name a different person, trust the words.' . "\n";
}

# The fields a browser may forward from a measurement. A hint, never a
# credential: only these scalars survive, the hash is bounded, and an unknown,
# non-scalar or malformed value becomes the empty meta (no line, no person).
our @VOICE_SPEAKER_META_FIELDS = qw(
	speaker similarity probability percent person_uuid threshold
);
our $VOICE_SPEAKER_META_MAX_FIELDS = 12;
our $VOICE_SPEAKER_META_MAX_LENGTH = 200;

# Parse the optional `speaker` parameter a client may send with a dictation
# turn. The result is the inner hash voice_speaker_prompt reads; a bad value
# is the empty hash, so a forged or truncated body changes nothing.
sub voice_speaker_meta_from_json {
	my ($json) = @_;
	return {} unless defined $json && !ref $json && length $json;
	my $data = eval { decode_json($json) };
	return {} unless ref $data eq 'HASH';
	return {} if scalar(keys %{$data}) > $VOICE_SPEAKER_META_MAX_FIELDS;
	my %keep;
	for my $key (@VOICE_SPEAKER_META_FIELDS) {
		my $value = $data->{$key};
		next unless defined $value && !ref $value;
		next if length($value) > $VOICE_SPEAKER_META_MAX_LENGTH;
		# The name is the one field that reaches the prompt as words: a
		# newline would start a line the client wrote, so it is dropped.
		next if $key eq 'speaker' && $value =~ /[\x00-\x1f\x7f]/;
		$keep{$key} = $value;
	}
	return \%keep;
}

1;
