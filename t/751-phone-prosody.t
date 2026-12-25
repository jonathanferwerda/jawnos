# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm
# covers:    The Guide's phone clip (getUserMedia -> POST /manager/help/listen)
#            carries the acoustic half: a WAV clip is read by voice_prosody and
#            logged with the session device as chip_id, a non-WAV or a broken
#            conversion still returns the transcript, and the action is wired to
#            the prosody path.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Ai.pm');
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The smallest shape the action asks of a Mojo controller: the raw request body,
# the paired-device session keys, and the JSON reply.
{
	package PhoneProsodyReq;
	sub new { my ($class, $raw) = @_; return bless { raw => $raw }, $class }
	sub body { return $_[0]->{'raw'} }
}

{
	package PhoneProsodyController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub req { return PhoneProsodyReq->new($_[0]->{'raw'}) }
	sub param { my ($self, $key) = @_; return $self->{'param'}{$key} }
	sub session {
		my ($self, $key) = @_;
		my $device = $self->{'device'};
		return ($key eq 'app_device' || $key eq 'device_uuid') ? $device : undef;
	}
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
}

# 16-bit mono 8 kHz PCM WAV, the shape voice_prosody reads without ffmpeg.
sub wav {
	my ($data) = @_;
	my $fmt = pack('vvVVvv', 1, 1, 8000, 16000, 2, 16);
	my $body = 'WAVE' . 'fmt ' . pack('V', 16) . $fmt
		. 'data' . pack('V', length $data) . $data;
	return 'RIFF' . pack('V', length $body) . $body;
}

my $clip = wav(pack('s<*', map { $_ % 2 ? 16000 : -16000 } 1 .. 1600));

# Run the action with the subprocess and the model stubbed, so no live model or
# child process is involved.
sub run_action {
	my ($raw, %opts) = @_;
	my $c = PhoneProsodyController->new(
		raw => $raw, device => $opts{'device'} // '',
		param => { source => ($opts{'source'} // '') },
	);
	my @logged;
	no warnings 'redefine';
	local *subs::render_in_subprocess = sub {
		my ($c, $work, $render) = @_;
		my $result = $work->();
		$render->($c, $result);
	};
	local *subs::whisper_transcribe = $opts{'whisper'} || sub { return 'hello there' };
	local *subs::health_prosody_log = sub { push @logged, [ @_ ]; return 1 };
	local *subs::rightNow = sub { return 1_700_000_000_000 };
	if ($opts{'convert'}) {
		my $convert = $opts{'convert'};
		local *subs::voice_prosody_wav = sub { return $convert->(@_) };
		&Manager::action_34775($c);
	}
	else {
		&Manager::action_34775($c);
	}
	return ($c->{'rendered'}, \@logged);
}

# --- a WAV clip logs a reading with the session device -----------------------
{
	my ($reply, $logged) = run_action($clip, device => 'phone-uuid-7');
	is($reply->{'text'}, 'hello there', 'the transcript still comes back');
	is(scalar @{$logged}, 1, 'one prosody reading is logged');
	my ($p, $meta) = @{ $logged->[0] };
	ok($p->{'ok'}, 'voice_prosody read the WAV clip');
	cmp_ok($p->{'rms'}, '>', 0.4, 'the loud alternating clip carries energy');
	is($meta->{'chip_id'}, 'phone-uuid-7', 'the paired session uuid is the chip_id');
	is($meta->{'ts'}, 1_700_000_000_000, 'the reading is stamped right now');
}

# The helper itself passes a RIFF WAVE through untouched (no ffmpeg needed).
{
	my $same = &subs::voice_prosody_wav($clip);
	is($same, $clip, 'voice_prosody_wav leaves a WAV clip as it is');
}

# The producer tag chooses which source the selector gates on.
{
	my ($reply, $logged) = run_action($clip, device => 'phone-uuid-10');
	is($logged->[0][1]{'prosody_source'}, 'guide',
		'the Guide browser clip is tagged guide');
	($reply, $logged) = run_action($clip, device => 'phone-uuid-11', source => 'keyboard');
	is($logged->[0][1]{'prosody_source'}, 'keyboard',
		'a source=keyboard clip is tagged keyboard');
}

# --- a broken conversion cannot break the transcript -------------------------
{
	my ($reply, $logged) = run_action(
		'not a wav, not even close',
		device  => 'phone-uuid-8',
		convert => sub { return '' },
	);
	is($reply->{'text'}, 'hello there', 'a failed conversion keeps the words');
	is(scalar @{$logged}, 0, 'and no prosody row is written');
}

# A conversion that yields a WAV is analyzed, so a webm/ogg clip is covered too.
{
	my ($reply, $logged) = run_action(
		'webm-or-ogg bytes',
		device  => 'phone-uuid-9',
		convert => sub { return $clip },
	);
	is($reply->{'text'}, 'hello there', 'the converted clip keeps the transcript');
	is(scalar @{$logged}, 1, 'the converted clip is analyzed');
	is($logged->[0][1]{'chip_id'}, 'phone-uuid-9', 'with the session device');
}

# No words still means the old clean error, and a failed conversion does not
# turn it into a prosody failure.
{
	my ($reply, $logged) = run_action(
		'broken bytes',
		whisper => sub { return '' },
		convert => sub { return '' },
	);
	is($reply->{'error'}, "You're just mumbling — no usable words in that clip. Try again, or type it.", 'an empty transcript gets the canonical no-speech line with retry and text path');
	is(scalar @{$logged}, 0, 'and nothing is logged for it');
}

# --- the action is wired to the prosody path --------------------------------
my $root = root();
my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my ($action) = $controller =~ /(sub action_34775\b.*?)(?=\nsub |\z)/s;
ok(defined $action && length $action, 'the listen action is defined');
like($action, qr/render_in_subprocess/, 'the work runs off the request worker');
like($action, qr/voice_prosody_wav/, 'the clip goes through the conversion helper');
like($action, qr/\bvoice_prosody\(\$wav\)/, 'the WAV is read for prosody');
like($action, qr/health_prosody_log\(\$r->\{'prosody'\}/, 'the reading is logged in the parent callback');
like($action, qr/chip_id\s*=>\s*\(\$r->\{'chip'\}/, 'with the session device');
like($action, qr/session\('app_device'\)/, 'the paired device uuid is read from the session');
like($action, qr/window\.JawnRecorder/, 'the APK AudioRecord bridge is documented as carrying audio');
like($action, qr/text-only recogniser \(JawnSpeech\)/, 'and only the recogniser still sends words with no audio');

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
my ($helper) = $ai =~ /(sub voice_prosody_wav\b.*?)(?=\nsub |\z)/s;
ok(defined $helper && length $helper, 'the conversion helper is defined');
like($helper, qr/'ffmpeg'/, 'it decodes with ffmpeg, the whisper path tool');
like($helper, qr/'-ar',\s*'8000'/, 'to 8 kHz');
like($helper, qr/'-ac',\s*'1'/, 'mono');
like($helper, qr/'timeout'/, 'the conversion is bounded');
like($helper, qr/File::Temp::tempfile/, 'and writes a temp file');
like($helper, qr/SIG\{'PIPE'\}/, 'a broken pipe cannot kill the transcript child');
like($helper, qr/RIFF/, 'a WAV clip is returned untouched');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Ai' for qw\([^)]*\bvoice_prosody_wav\b/s,
	'the helper is mapped in the domain loader');

done_testing();
