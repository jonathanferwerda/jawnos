# tests-for: lib/JawnOS/Domain/Sound.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Routes/manager_sound.pm
# covers:    The Guide's volume targets: the default output, the house channels,
#            app profiles, playback and recording streams, and the other sinks
#            and sources; the one write (volume, delta, mute, channel, app level,
#            stream) with its refusals; the two routes and their actions; and the
#            Android bridge, where mute is read-only and volume maps onto a
#            stream's own maximum.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
my $scratch = tempdir(CLEANUP => 1);
my $log = "$scratch/writes.log";
write_file($log, '');

# A PATH with none of the real mixers: the backend is discovered by scanning
# PATH, so a real pactl beside a fake one would change which test ran.
my $os_bin = "$scratch/os";
make_path($os_bin);
symlink('/bin/cat', "$os_bin/cat") if -x '/bin/cat' && !-e "$os_bin/cat";

sub write_exe {
	my ($path, $body) = @_;
	write_file($path, "#!/bin/sh\n$body\n");
	chmod 0755, $path;
}

my $fixture = "$scratch/fixture";
make_path($fixture);

write_file("$fixture/sink-inputs.json", <<'JSON');
[
  {
    "index": 12,
    "state": "RUNNING",
    "mute": false,
    "corked": false,
    "sink": 0,
    "volume": { "front-left": { "value": 32768, "value_percent": "50%" } },
    "properties": {
      "application.name": "Firefox",
      "media.name": "Night Drive",
      "application.process.binary": "firefox"
    }
  },
  {
    "index": 13,
    "state": "IDLE",
    "mute": true,
    "corked": true,
    "sink": 2,
    "volume": { "mono": { "value": 65536, "value_percent": "100%" } },
    "properties": {
      "application.name": "mpv",
      "media.name": "Clip",
      "application.process.binary": "mpv"
    }
  }
]
JSON

write_file("$fixture/source-outputs.json", <<'JSON');
[
  {
    "index": 21,
    "state": "RUNNING",
    "mute": false,
    "source": 5,
    "volume": { "mono": { "value": 45875, "value_percent": "70%" } },
    "properties": {
      "application.name": "Chromium",
      "media.name": "Voice note",
      "application.process.binary": "chromium"
    }
  }
]
JSON

# --- fake pactl --------------------------------------------------------------
my $pactl_bin = "$scratch/pactl";
make_path($pactl_bin);
write_exe("$pactl_bin/pactl", <<'SH');
case "$1" in
	info) echo "Server Name: fake"; exit 0 ;;
	get-default-sink) echo "fake_sink"; exit 0 ;;
	get-default-source) echo "fake_source"; exit 0 ;;
	get-sink-volume) echo "Volume: front-left: 36044 / 55% / -10.00 dB"; exit 0 ;;
	get-source-volume) echo "Volume: mono: 45875 / 70% / -7.00 dB"; exit 0 ;;
	get-sink-mute) echo "Mute: no"; exit 0 ;;
	get-source-mute) echo "Mute: yes"; exit 0 ;;
	set-sink-volume|set-source-volume|set-sink-mute|set-source-mute|set-sink-input-volume|set-sink-input-mute|set-source-output-volume|set-source-output-mute)
		printf '%s\n' "$*" >> "$SOUND_LOG"; exit 0 ;;
	-f)
		if [ "$2" = "json" ] && [ "$3" = "list" ]; then
			case "$4" in
				sink-inputs) /bin/cat "$SOUND_FIXTURE/sink-inputs.json"; exit 0 ;;
				source-outputs) /bin/cat "$SOUND_FIXTURE/source-outputs.json"; exit 0 ;;
			esac
		fi
		exit 1 ;;
	list)
		if [ "$2" = "sinks" ]; then cat <<'OUT'
Sink #0
	State: RUNNING
	Name: fake_sink
	Description: Fake Speaker
	Mute: no
	Volume: front-left: 36044 / 55% / -10.00 dB

Sink #1
	State: SUSPENDED
	Name: other_sink
	Description: Other Speaker
	Mute: yes
	Volume: front-left: 65536 / 100% / 0.00 dB
OUT
			exit 0
		fi
		if [ "$2" = "sources" ]; then cat <<'OUT'
Source #0
	State: RUNNING
	Name: fake_source
	Description: Fake Microphone
	Mute: yes
	Volume: mono: 45875 / 70% / -7.00 dB

Source #1
	State: IDLE
	Name: other_source
	Description: Other Microphone
	Mute: no
	Volume: mono: 19661 / 30% / -20.00 dB
OUT
			exit 0
		fi
		exit 1 ;;
esac
exit 1
SH

# --- fake wpctl --------------------------------------------------------------
my $wpctl_bin = "$scratch/wpctl";
make_path($wpctl_bin);
write_exe("$wpctl_bin/wpctl", <<'SH');
case "$1" in
	status) cat <<'OUT'
Audio
 ├─ Devices:
 │      42. Built-in Audio Analog Stereo    [vol: 1.00]
 │
 ├─ Sinks:
 │  *   45. Built-in Audio Analog Stereo    [vol: 0.70]
 │      46. USB Speaker                     [vol: 0.25 MUTED]
 │
 ├─ Sources:
 │  *   47. Built-in Audio Analog Stereo    [vol: 0.90]
 │
 ├─ Filters:
 │
 └─ Streams:
OUT
		exit 0 ;;
	set-volume|set-mute|set-default)
		printf '%s\n' "$*" >> "$SOUND_LOG"; exit 0 ;;
esac
exit 1
SH

# --- fake amixer -------------------------------------------------------------
my $amixer_bin = "$scratch/amixer";
make_path($amixer_bin);
write_exe("$amixer_bin/amixer", <<'SH');
case "$1 $2" in
	"sget Master"|"sget Master Playback Volume") cat <<'OUT'
Simple mixer control 'Master',0
  Capabilities: pvolume pswitch
  Playback channels: Front Left - Front Right
  Limits: Playback 0 - 65536
  Front Left: Playback 45875 [70%] [-10.00dB] [on]
  Front Right: Playback 45875 [70%] [-10.00dB] [on]
OUT
		exit 0 ;;
	"sget Capture") cat <<'OUT'
Simple mixer control 'Capture',0
  Capabilities: cvolume cswitch
  Capture channels: Front Left - Front Right
  Front Left: Capture 39322 [60%] [-12.00dB] [off]
  Front Right: Capture 39322 [60%] [-12.00dB] [off]
OUT
		exit 0 ;;
	"sget PCM"|"sget Speaker"|"sget Mic") exit 1 ;;
	"sset Master"|"sset Master Playback Volume"|"sset Capture"|"sset PCM"|"sset Speaker"|"sset Mic")
		printf '%s\n' "$*" >> "$SOUND_LOG"; exit 0 ;;
esac
exit 1
SH

require "$root/lib/JawnOS/Platform/Audio.pm";
require "$root/lib/JawnOS/Domain/Sound.pm";

no warnings 'redefine';
*subs::device_setter = sub { 'computer' };
*subs::format_name = sub {
	my $word = shift || '';
	$word =~ s/_/ /g;
	return ucfirst $word;
};

# The settings and profile helpers live in other domains; these stubs keep the
# store in memory and give each app the profile level the reading expects.
my (%store, %levels);
*subs::setting_grabber = sub {
	my ($settings) = @_;
	return $store{ $settings->{'setting'} };
};
*subs::setting_setter = sub {
	my ($settings) = @_;
	$store{ $settings->{'setting'} } = $settings->{'value'};
	return 1;
};
*subs::sound_app_level_write = sub {
	my ($app, $level) = @_;
	return 0 unless defined $app && length $app;
	$levels{$app} = $level;
	return 1;
};
*subs::sound_open_window_apps = sub { return [ 'Music' ] };
*subs::sound_profile_rows = sub {
	return { profile => { Music => ($levels{'Music'} || 'quiet') }, legacy => {} };
};
*subs::sound_profile_rows_level = sub {
	my ($rows, $app) = @_;
	return $rows->{'profile'}{$app} || 'passive';
};

{ package FakeRows; sub hashes { return [] } }
*subs::db_select = sub { return bless {}, 'FakeRows' };

{ package FakeCtl;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef }, $class;
	}
	sub param { my ($self, $key) = @_; return $self->{'params'}{$key}; }
	sub render {
		my ($self, @args) = @_;
		my %args = @args;
		$self->{'json'} = ref $args{'json'} eq 'HASH' ? $args{'json'} : undef;
		return;
	}
}
package main;

# ============================================================================
# the targets reading
# ============================================================================
{
	local $ENV{PATH} = "$pactl_bin:$os_bin";
	local $ENV{SOUND_FIXTURE} = $fixture;
	local $ENV{SOUND_LOG} = $log;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;

	my $targets = subs::sound_targets();
	is($targets->{ok}, 1, 'the targets read succeeds');
	is($targets->{device}, 'local', 'the default device is local');
	is($targets->{backend}, 'pactl', 'the backend is pactl');
	is_deeply($targets->{defaults},
		{ device => 'local', channel => 'master', kind => 'master' },
		'a request with no target means the default speaker');

	my %by;
	for my $row ( @{ $targets->{targets} } ) {
		$by{ ($row->{'kind'} || '') . ':' . ($row->{'id'} // '') } = $row;
	}

	my $master = $by{'master:fake_sink'};
	ok($master, 'the default output is a master target');
	is($master->{channel}, 'master', 'the master target is the master channel');
	is($master->{volume}, 55, 'its volume is read');
	is($master->{muted}, 0, 'its mute state is read');
	is($master->{default}, 1, 'and it is the default');
	is($master->{volume_supported}, 1, 'the master volume is writable');
	is($master->{mute_supported}, 1, 'and so is its mute');

	for my $name (qw(music phone alarm)) {
		my $channel = $by{"channel:$name"};
		ok($channel, "the $name house channel is a target");
		is($channel->{channel}, $name, "the $name target names its channel");
		is($channel->{kind}, 'channel', "the $name target is a channel");
	}
	is($by{'channel:music'}{volume}, 70, 'the music channel keeps its default volume');

	my $app = $by{'app:Music'};
	ok($app, 'the app profile is a target');
	is($app->{level}, 'quiet', 'the app carries its profile level');
	is($app->{volume}, 50, 'the level names its nearest stop volume');
	is($app->{continuous}, 0, 'the profile is five stops, not continuous');
	is($app->{mute_supported}, 0, 'an app is set by level, not a mute flag');

	my $play = $by{'playback:12'};
	ok($play, 'a playback stream is a target');
	is($play->{label}, 'Firefox', 'the stream label is its app');
	is($play->{volume}, 50, 'the stream volume is read');
	is($play->{muted}, 0, 'the stream mute state is read');

	my $recording = $by{'recording:21'};
	ok($recording, 'a recording stream is a target');
	is($recording->{label}, 'Chromium', 'the recording label is its app');
	is($recording->{volume}, 70, 'the recording volume is read');

	my $sink = $by{'sink:other_sink'};
	ok($sink, 'another sink is a target');
	is($sink->{volume}, 100, 'the other sink volume is read');
	is($sink->{muted}, 1, 'and its mute state');

	my $source = $by{'source:other_source'};
	ok($source, 'another source is a target');
	is($source->{volume}, 30, 'the other source volume is read');

	my ($local) = grep { $_->{'name'} eq 'local' } @{ $targets->{devices} };
	ok($local, 'this machine is a device');
	is($local->{here}, 1, 'it is here');
	is($local->{reachable}, 1, 'and reachable');

	my ($phone) = grep { $_->{'name'} eq 'phone' } @{ $targets->{devices} };
	ok($phone, 'the phone is a device');
	is($phone->{reachable}, 0, 'a desktop cannot reach the phone bridge');
	ok($phone->{reason}, 'and says why');
}

# ============================================================================
# the master writes: volume, delta, mute
# ============================================================================
{
	local $ENV{PATH} = "$pactl_bin:$os_bin";
	local $ENV{SOUND_FIXTURE} = $fixture;
	local $ENV{SOUND_LOG} = $log;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;
	write_file($log, '');

	my $answer = subs::sound_target_set({ volume => 40 });
	is($answer->{ok}, 1, 'the master volume is set');
	is($answer->{changed}{kind}, 'master', 'the change names the master');
	is($answer->{changed}{id}, 'fake_sink', 'and the default output');
	is($answer->{changed}{volume}, 40, 'and the new volume');
	is($answer->{changed}{muted}, 0, 'with the mute state it kept');
	like(read_file($log), qr/^set-sink-volume fake_sink 40%$/m, 'the master volume verb ran');

	write_file($log, '');
	$answer = subs::sound_target_set({ delta => -10 });
	is($answer->{ok}, 1, 'a delta is applied');
	is($answer->{changed}{volume}, 45, 'to the current volume');
	like(read_file($log), qr/^set-sink-volume fake_sink 45%$/m, 'the delta reached the backend');

	write_file($log, '');
	$answer = subs::sound_target_set({ delta => -100 });
	is($answer->{changed}{volume}, 5, 'the master floors at five');
	like(read_file($log), qr/^set-sink-volume fake_sink 5%$/m, 'the floor reached the backend');

	write_file($log, '');
	$answer = subs::sound_target_set({ muted => '0' });
	is($answer->{ok}, 1, 'zero is a valid unmute, not a missing value');
	is($answer->{changed}{muted}, 0, 'and the answer says unmuted');
	like(read_file($log), qr/^set-sink-mute fake_sink 0$/m, 'the unmute verb ran');
}

# ============================================================================
# the channel, app, stream, sink and source writes
# ============================================================================
{
	local $ENV{PATH} = "$pactl_bin:$os_bin";
	local $ENV{SOUND_FIXTURE} = $fixture;
	local $ENV{SOUND_LOG} = $log;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;
	write_file($log, '');

	my $answer = subs::sound_target_set({ channel => 'music', volume => 40 });
	is($answer->{ok}, 1, 'a house channel is set');
	is($answer->{changed}{kind}, 'channel', 'the change names a channel');
	is($answer->{changed}{channel}, 'music', 'and which channel');
	is($answer->{changed}{volume}, 40, 'and the new volume');
	is(subs::sound_channels()->{music}{volume}, 40, 'the channel setting is written');

	$answer = subs::sound_target_set({ channel => 'alarm', muted => '0' });
	is($answer->{ok}, 1, 'a channel unmute is set');
	is($answer->{changed}{muted}, 0, 'and reads back');

	$answer = subs::sound_target_set({ kind => 'app', id => 'Music', level => 'mute' });
	is($answer->{ok}, 1, 'an app level is set');
	is($answer->{changed}{kind}, 'app', 'the change names the app');
	is($answer->{changed}{level}, 'mute', 'and the level');
	is($answer->{changed}{volume}, 75, 'the app volume is the mute stop');
	is($answer->{changed}{muted}, 1, 'the mute level reads as muted');
	is($levels{'Music'}, 'mute', 'the profile store receives the level');

	$answer = subs::sound_target_set({ kind => 'app', id => 'Music', volume => 50 });
	is($answer->{ok}, 1, 'an app volume is set');
	is($answer->{changed}{level}, 'quiet', 'the nearest profile stop is chosen');

	write_file($log, '');
	$answer = subs::sound_target_set({ kind => 'playback', id => 12, volume => 40 });
	is($answer->{ok}, 1, 'a playback stream volume is set');
	is($answer->{changed}{volume}, 40, 'and named');
	like(read_file($log), qr/^set-sink-input-volume 12 40%$/m, 'the playback volume verb ran');

	write_file($log, '');
	$answer = subs::sound_target_set({ kind => 'playback', id => 12, delta => -10 });
	is($answer->{changed}{volume}, 40, 'a playback delta applies to its current volume');
	like(read_file($log), qr/^set-sink-input-volume 12 40%$/m, 'the playback delta reached the backend');

	write_file($log, '');
	$answer = subs::sound_target_set({ kind => 'playback', id => 12, muted => 1 });
	is($answer->{ok}, 1, 'a playback mute is set');
	like(read_file($log), qr/^set-sink-input-mute 12 1$/m, 'the playback mute verb ran');

	write_file($log, '');
	$answer = subs::sound_target_set({ kind => 'recording', id => 21, volume => 55 });
	is($answer->{ok}, 1, 'a recording stream volume is set');
	like(read_file($log), qr/^set-source-output-volume 21 55%$/m, 'the recording volume verb ran');

	write_file($log, '');
	$answer = subs::sound_target_set({ kind => 'sink', id => 'other_sink', volume => 30 });
	is($answer->{ok}, 1, 'another sink volume is set');
	like(read_file($log), qr/^set-sink-volume other_sink 30%$/m, 'the sink verb ran');

	write_file($log, '');
	$answer = subs::sound_target_set({ kind => 'source', id => 'other_source', volume => 20 });
	is($answer->{ok}, 1, 'another source volume is set');
	like(read_file($log), qr/^set-source-volume other_source 20%$/m, 'the source verb ran');
}

# ============================================================================
# refusals
# ============================================================================
{
	local $ENV{PATH} = "$pactl_bin:$os_bin";
	local $ENV{SOUND_FIXTURE} = $fixture;
	local $ENV{SOUND_LOG} = $log;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;

	is(subs::sound_target_set({})->{ok}, 0, 'no change is refused');
	is(subs::sound_target_set({ volume => 40, muted => 1 })->{ok}, 0,
		'two changes at once are refused');
	is(subs::sound_target_set({ volume => 101 })->{ok}, 0,
		'an out-of-range volume is refused');
	is(subs::sound_target_set({ delta => '10x' })->{ok}, 0,
		'a non-integer delta is refused');
	is(subs::sound_target_set({ kind => 'master', id => 'fake_sink', level => 'quiet' })->{ok}, 0,
		'a level on the master is refused');
	is(subs::sound_target_set({ kind => 'app', id => 'NoSuch', level => 'quiet' })->{ok}, 0,
		'an unknown app falls through to the master and refuses a level');
	is(subs::sound_target_set({ muted => 'maybe' })->{ok}, 0,
		'an unknown mute state is refused');

	my $answer = subs::sound_target_set({ device => 'phone', volume => 40 });
	is($answer->{ok}, 0, 'the phone bridge is refused from a desktop');
	is($answer->{supported}, 0, 'and marked unsupported');
}

# ============================================================================
# other backends and a machine with none
# ============================================================================
{
	local $ENV{PATH} = "$wpctl_bin:$os_bin";
	local $ENV{SOUND_LOG} = $log;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;
	write_file($log, '');

	my $targets = subs::sound_targets();
	is($targets->{backend}, 'wpctl', 'the wireplumber backend is read');
	my ($master) = grep { $_->{'kind'} eq 'master' } @{ $targets->{targets} };
	is($master->{id}, '45', 'the starred sink is the master');
	is($master->{volume}, 70, 'its volume is read');

	my $answer = subs::sound_target_set({ volume => 35 });
	is($answer->{ok}, 1, 'a wpctl master volume is set');
	like(read_file($log), qr/^set-volume 45 35%$/m, 'the wpctl verb ran');
}

{
	local $ENV{PATH} = "$amixer_bin:$os_bin";
	local $ENV{SOUND_LOG} = $log;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;
	write_file($log, '');

	my $targets = subs::sound_targets();
	is($targets->{backend}, 'amixer', 'the amixer backend is read');
	my ($master) = grep { $_->{'kind'} eq 'master' } @{ $targets->{targets} };
	is($master->{id}, 'Master', 'the master control is the default');
	is($master->{volume}, 70, 'its volume is read');

	my $answer = subs::sound_target_set({ volume => 35 });
	is($answer->{ok}, 1, 'an amixer master volume is set');
	like(read_file($log), qr/^sset Master 35%$/m, 'the amixer verb ran');
}

{
	my $empty = "$scratch/empty";
	make_path($empty);
	local $ENV{PATH} = $empty;
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;

	my $targets = subs::sound_targets();
	is($targets->{ok}, 0, 'a machine with no backend has no targets');
	is($targets->{supported}, 0, 'and says it is unsupported');
	is($targets->{error}, 'no sound backend', 'with the reason');
	is_deeply($targets->{targets}, [], 'and an empty target list');
	ok(scalar @{ $targets->{devices} } >= 2, 'but still lists the devices it knows');
}

# ============================================================================
# the Android bridge
# ============================================================================
{
	my $music = { stream => 'music', volume => 9, max_volume => 15, muted => 0 };
	my $ring  = { stream => 'ring',  volume => 3, max_volume => 7,  muted => 0 };
	*subs::device_call = sub {
		my ($method, $args) = @_;
		return undef unless $method eq 'audio.volume';
		if (ref $args eq 'HASH' && defined $args->{'stream'} && defined $args->{'volume'}) {
			$music->{'volume'} = $args->{'volume'} if $args->{'stream'} eq 'music';
			$ring->{'volume'}  = $args->{'volume'} if $args->{'stream'} eq 'ring';
		}
		return { streams => [ $music, $ring ] };
	};
	*subs::device_setter = sub { 'mobile' };
	local $ENV{PATH} = "$os_bin";
	JawnOS::Platform::Audio::reset_backend();
	$subs::sound_backend_memo = undef;

	my $targets = subs::sound_targets();
	is($targets->{ok}, 1, 'the Android bridge gives a reading');
	is($targets->{backend}, 'android', 'the backend is android');

	my ($master) = grep { $_->{'kind'} eq 'master' } @{ $targets->{targets} };
	is($master->{id}, 'music', 'the media stream is the default');
	is($master->{volume}, 60, 'the level is a percentage of the stream maximum');
	is($master->{mute_supported}, 0, 'the bridge cannot set mute');

	my ($ring_row) = grep { $_->{'kind'} eq 'sink' && $_->{'id'} eq 'ring' } @{ $targets->{targets} };
	ok($ring_row, 'the ringtone is another sink');
	is($ring_row->{volume}, 43, 'the ringtone level is its own percentage');
	is($ring_row->{mute_supported}, 0, 'and mute is read-only there too');

	my ($phone) = grep { $_->{'name'} eq 'phone' } @{ $targets->{devices} };
	is($phone->{here}, 1, 'on a phone the bridge is this machine');
	is($phone->{reachable}, 1, 'and reachable');

	my $answer = subs::sound_target_set({ volume => 80 });
	is($answer->{ok}, 1, 'the Android volume is set');
	is($answer->{changed}{volume}, 80, 'the answer names the percentage');
	is($music->{volume}, 12, '80 percent maps onto the stream maximum of 15');

	$answer = subs::sound_target_set({ muted => 1 });
	is($answer->{ok}, 0, 'the Android mute is refused');
	is($answer->{supported}, 0, 'and marked unsupported');

	$answer = subs::sound_target_set({ kind => 'sink', id => 'ring', volume => 100 });
	is($answer->{ok}, 1, 'the ringtone volume is set');
	is($ring->{volume}, 7, 'full percentage maps onto its own maximum');

	is(subs::sound_target_set({ device => 'phone', volume => 50 })->{ok}, 1,
		'the phone names itself as a reachable device');

	*subs::device_setter = sub { 'computer' };
}

# ============================================================================
# routes, controller and loader
# ============================================================================
{
	my $routes = read_file("$root/lib/JawnOS/Routes/manager_sound.pm");
	like($routes, qr/\[\s*53038\s*,\s*'get'\s*,\s*'\/manager\/sound\/targets'\s*,\s*'action_53038'\s*\]/,
		'the targets read route exists');
	like($routes, qr/\[\s*53039\s*,\s*'post'\s*,\s*'\/manager\/sound\/target'\s*,\s*'action_53039'\s*\]/,
		'the target write route exists');

	require "$root/lib/JawnOS/Controller/manager_sound.pm";

	my $read = FakeCtl->new({ device => 'local' });
	local *subs::sound_targets = sub {
		return { ok => 1, targets => [], devices => [], defaults => {} };
	};
	Manager::action_53038($read);
	is($read->{'json'}{'ok'}, 1, 'action_53038 answers the targets as JSON');

	my @calls;
	my $write = FakeCtl->new({ device => 'local', channel => 'music', volume => '40' });
	{
		local *subs::sound_target_set = sub {
			my ($request) = @_;
			push @calls, $request;
			return { ok => 1, changed => { volume => 40 } };
		};
		local *subs::sound_targets = sub {
			return { ok => 1, targets => [ { kind => 'master' } ], devices => [], defaults => {} };
		};
		Manager::action_53039($write);
	}
	is($calls[0]{'channel'}, 'music', 'action_53039 passes the channel through');
	is($calls[0]{'volume'}, 40, 'and the volume');
	is($write->{'json'}{'ok'}, 1, 'a successful write is JSON');
	is($write->{'json'}{'changed'}{'volume'}, 40, 'with the change');
	ok(exists $write->{'json'}{'targets'}, 'and a fresh targets list');

	my $fail = FakeCtl->new({ volume => '101' });
	{
		local *subs::sound_target_set = sub {
			return { ok => 0, error => 'volume must be between 0 and 100' };
		};
		Manager::action_53039($fail);
	}
	is($fail->{'json'}{'ok'}, 0, 'a failure is still JSON');
	is($fail->{'json'}{'error'}, 'volume must be between 0 and 100', 'and names the reason');

	my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
	like($loader, qr/JawnOS::Domain::Sound' for qw\([^)]*\bsound_targets\b/,
		'sound_targets is mapped in the loader');
	like($loader, qr/JawnOS::Domain::Sound' for qw\([^)]*\bsound_target_set\b/,
		'sound_target_set is mapped in the loader');
}

done_testing();
