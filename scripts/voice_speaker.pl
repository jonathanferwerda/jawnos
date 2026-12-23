#!/usr/bin/env perl
# voice_speaker.pl - enrol or measure a voice, from the command line.
#
#   perl scripts/voice_speaker.pl --wav clip.wav
#   perl scripts/voice_speaker.pl --wav clip.wav --profiles /tmp/voices.json
#   perl scripts/voice_speaker.pl --list
#   perl scripts/voice_speaker.pl --enroll --name "Jon Ferwerda" --wav clip.wav
#   perl scripts/voice_speaker.pl --delete --person-uuid UUID
#
# One JSON object is printed. A measurement names a speaker only at or above
# the threshold and always reports the nearest score:
#
#   {"ok":1,"speaker":"Jon Ferwerda","nearest":"Jon Ferwerda",
#    "person_uuid":"...","similarity":0.78,"probability":0.78,"percent":78,
#    "threshold":0.55,"profiles":3,"dim":512,"seconds":3.2}
#
# --profiles FILE keeps the measurement self-contained: the file is a JSON
# array of {name, person_uuid, embedding, mic}, read and (with --enroll)
# appended without touching the house database. Without it, profiles are the
# sealed rows in voice_profile. --enroll without --profiles writes the house
# row, which is the explicit opt-in a biometric template needs. Measuring is a
# hint and never raises privilege; docs/voice-speaker.md.
use strict;
use warnings;
use FindBin;
use Getopt::Long qw(GetOptions);
use Mojo::JSON qw(encode_json decode_json);
use File::Slurp qw(read_file write_file);

my %opt = (threshold => 0.55);
GetOptions(\%opt,
	'wav=s', 'model=s', 'profiles=s', 'seg-model=s',
	'name=s', 'person-uuid=s', 'mic=s', 'threshold=f',
	'num-speakers=i', 'cluster-threshold=f',
	'min-seconds=f', 'margin=f',
	'enroll', 'diarize', 'gate', 'reinforce', 'list', 'delete', 'uuid=s',
	'json', 'help|h',
) or usage(1);
usage(0) if $opt{'help'};

sub usage {
	my ($code) = @_;
	my $text = <<'USAGE';
voice_speaker.pl - enrol or measure a speaker (docs/voice-speaker.md)

  perl scripts/voice_speaker.pl --wav FILE [--profiles FILE] [--threshold N]
  perl scripts/voice_speaker.pl --enroll --name NAME --wav FILE
  perl scripts/voice_speaker.pl --enroll --person-uuid UUID --wav FILE
  perl scripts/voice_speaker.pl --reinforce --name NAME --wav FILE
  perl scripts/voice_speaker.pl --diarize --wav FILE
  perl scripts/voice_speaker.pl --gate --person-uuid UUID --wav FILE
  perl scripts/voice_speaker.pl --list
  perl scripts/voice_speaker.pl --delete --uuid UUID | --person-uuid UUID

  --wav FILE          a mono or stereo 16-bit PCM WAV
  --profiles FILE     a JSON array of {name, person_uuid, embedding, mic};
                      enroll appends to it and measure compares against it
  --threshold N       0..1 cosine floor for naming a speaker (default 0.55)
  --model FILE        the sherpa-onnx speaker model (default: the house's)
  --seg-model FILE    the pyannote segmentation model (with --diarize/--gate)
  --mic NAME          the microphone/channel the profile was enrolled on
  --diarize           segment speakers, cluster them, embed each cluster
  --gate              diarize and say whether --person-uuid spoke (not proof)
  --num-speakers N    known speaker count for clustering (0 lets it decide)
  --cluster-threshold N  clustering distance when --num-speakers is 0
  --min-seconds N     shortest cluster the gate will accept (default 1.5)
  --margin N          margin over the runner-up the gate needs (default 0.08)
  --enroll            add the WAV's embedding for --name/--person-uuid
  --reinforce         add a sample only when it clearly matches the profile
  --list              list the enrolled house profiles (no embeddings)
  --delete            remove a profile (or every profile a person owns)
  --json              print the JSON result (it is always printed)
  --help              this text

Measuring is a hint from the voice, never proof and never an authentication
factor. A profile is a biometric template: enrolling is the opt-in, the row is
sealed with the house key, and deleting it is the way back out.
USAGE
	print $text;
	exit $code;
}

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';

sub load_profiles {
	my ($path) = @_;
	return [] unless defined $path && length $path && -f $path;
	my $data = eval { decode_json(read_file($path)) };
	return ref $data eq 'ARRAY' ? $data : [];
}

sub save_profiles {
	my ($path, $list) = @_;
	write_file($path, encode_json($list));
}

sub say_json {
	my ($data) = @_;
	print encode_json($data), "\n";
}

if ($opt{'list'}) {
	my $rows = &subs::voice_print_list();
	say_json({ ok => 1, profiles => scalar @{$rows}, people => $rows });
	exit 0;
}

if ($opt{'delete'}) {
	my $where = {};
	$where->{'uuid'} = $opt{'uuid'} if defined $opt{'uuid'} && length $opt{'uuid'};
	$where->{'person_uuid'} = $opt{'person-uuid'} if defined $opt{'person-uuid'} && length $opt{'person-uuid'};
	unless (%{$where}) {
		say_json({ ok => 0, error => '--delete needs --uuid or --person-uuid' });
		exit 2;
	}
	my $result = &subs::voice_print_delete($where);
	if (defined $opt{'profiles'} && length $opt{'profiles'} && -f $opt{'profiles'} && $where->{'person_uuid'}) {
		my $list = load_profiles($opt{'profiles'});
		my @kept = grep { ($_->{'person_uuid'} // '') ne $where->{'person_uuid'} } @{$list};
		save_profiles($opt{'profiles'}, \@kept);
	}
	say_json($result);
	exit($result->{'ok'} ? 0 : 2);
}

unless (defined $opt{'wav'} && length $opt{'wav'} && -f $opt{'wav'}) {
	say_json({ ok => 0, error => '--wav FILE is required' });
	exit 2;
}

my %measure_opts = (threshold => 0 + ($opt{'threshold'} // 0.55));
$measure_opts{'model'} = $opt{'model'} if defined $opt{'model'} && length $opt{'model'};
my $model = defined $opt{'model'} && length $opt{'model'}
	? $opt{'model'} : &subs::voice_speaker_model();

if ($opt{'diarize'} || $opt{'gate'}) {
	my %diarize = (
		threshold => 0 + ($opt{'threshold'} // 0.55),
		model     => $model,
	);
	$diarize{'seg_model'} = $opt{'seg-model'}
		if defined $opt{'seg-model'} && length $opt{'seg-model'};
	$diarize{'num_speakers'} = 0 + $opt{'num-speakers'}
		if defined $opt{'num-speakers'};
	$diarize{'cluster_threshold'} = 0 + $opt{'cluster-threshold'}
		if defined $opt{'cluster-threshold'};
	$diarize{'min_seconds'} = 0 + $opt{'min-seconds'}
		if defined $opt{'min-seconds'};
	$diarize{'margin'} = 0 + $opt{'margin'} if defined $opt{'margin'};
	if ($opt{'gate'}) {
		unless (defined $opt{'person-uuid'} && length $opt{'person-uuid'}) {
			say_json({ ok => 0, error => '--gate needs --person-uuid' });
			exit 2;
		}
		$diarize{'person_uuid'} = $opt{'person-uuid'};
		my $result = &subs::voice_print_gate($opt{'wav'}, \%diarize);
		say_json($result);
		exit($result->{'ok'} ? 0 : 2);
	}
	my $result = &subs::voice_speaker_diarize($opt{'wav'}, \%diarize);
	say_json($result);
	exit($result->{'ok'} ? 0 : 2);
}

if ($opt{'enroll'}) {
	my $embedded = &subs::voice_speaker_embed($opt{'wav'}, { %measure_opts, model => $model });
	unless ($embedded->{'ok'}) {
		say_json($embedded);
		exit 2;
	}
	if (defined $opt{'profiles'} && length $opt{'profiles'}) {
		my $name = defined $opt{'name'} && length $opt{'name'} ? $opt{'name'} : '';
		unless (length $name || (defined $opt{'person-uuid'} && length $opt{'person-uuid'})) {
			say_json({ ok => 0, error => '--enroll needs --name or --person-uuid' });
			exit 2;
		}
		my $list = load_profiles($opt{'profiles'});
		push @{$list}, {
			name        => $name,
			person_uuid => ($opt{'person-uuid'} // ''),
			mic         => ($opt{'mic'} // ''),
			embedding   => $embedded->{'embedding'},
		};
		save_profiles($opt{'profiles'}, $list);
		say_json({ ok => 1, enrolled => $name, profiles => scalar @{$list}, dim => $embedded->{'dim'} });
		exit 0;
	}
	my %enroll = (
		embedding => $embedded->{'embedding'},
		model     => $model,
		mic       => ($opt{'mic'} // ''),
		source    => 'file',
	);
	$enroll{'name'} = $opt{'name'} if defined $opt{'name'} && length $opt{'name'};
	$enroll{'person_uuid'} = $opt{'person-uuid'} if defined $opt{'person-uuid'} && length $opt{'person-uuid'};
	my $result = &subs::voice_print_enroll(\%enroll);
	say_json($result);
	exit($result->{'ok'} ? 0 : 2);
}

if ($opt{'reinforce'}) {
	my %args = (
		model => $model,
		mic   => ($opt{'mic'} // ''),
		wav   => $opt{'wav'},
	);
	$args{'name'} = $opt{'name'} if defined $opt{'name'} && length $opt{'name'};
	$args{'person_uuid'} = $opt{'person-uuid'} if defined $opt{'person-uuid'} && length $opt{'person-uuid'};
	my $result = &subs::voice_print_reinforce(\%args);
	say_json($result);
	exit($result->{'ok'} ? 0 : 2);
}

my %opts = (%measure_opts, model => $model);
$opts{'profiles'} = load_profiles($opt{'profiles'})
	if defined $opt{'profiles'} && length $opt{'profiles'};

my $result = &subs::voice_speaker_measure($opt{'wav'}, \%opts);
say_json($result);
exit($result->{'ok'} ? 0 : 2);
