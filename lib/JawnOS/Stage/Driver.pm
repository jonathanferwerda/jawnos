package JawnOS::Stage::Driver;

# Stage's closed driver contract and its real drivers: IR, sound, network,
# video, pin/relay/light.
#
# A scene step names a device and a capability, never a protocol:
#
#   { type => 'device' | 'ir' | 'pin',
#     device => 'living-room-tv',
#     set    => { power => 'on' } }
#
# The resolver calls stage_apply_step() from the runner. It looks the device up
# in JawnOS::Stage::Devices and dispatches on the device's `driver`:
#
#   ir       map the capability (and, when needed, its value) to a learned
#            remote name and ask the board to replay it through
#            subs::remote_send().
#   sound    a machine's Sound output/input: volume and mute through the Sound
#            app's own writers, subs::sound_set() and subs::sound_mute().
#   network  a data-only HTTP command map (`commands`) on the device record: a
#            short-timeout Mojo::UserAgent request against `address` (:port).
#            When the device's `protocol` is `yamaha`, the vendor adapter talks
#            YXC to the receiver and reads Basic_Status back after a write; a
#            `denon` or `marantz` protocol uses Denon's HTTP IP control API with
#            the same readback-after-write contract.
#   video    the JawnOS picture on a screen: the `screen` capability arms the
#            named host's on/off (and, when declared, its quality cap) in
#            Music's own `mvo` map. Physical power and input stay IR.
#   pin      one digital output on an embedded board: the device names the pin
#   relay    and component (a relay or an LED), and subs::embedded_toggle()
#   light    sends the on/off command. `light` defaults to the board's LED.
#
# A device with `dsp => 'receiver'` maps a mode to its own preset name and
# sends it through the network driver (`presets` on the record); it never uses
# the engine's master rack.
#
# IR and pin/relay/light are one-way: a successful send is reported as applied
# => 1 and assumed => 1. Sound is two-way: a successful write is applied => 1
# and assumed => 0. The generic network command map has a 2xx answer but no
# state readback, so it is applied => 1 and assumed => 1; the Yamaha adapter
# reads Basic_Status and can confirm the requested value (assumed => 0) or say
# why it did not. A missing device, an undeclared capability, a missing address
# or a writer that refused returns ok => 0 with a named error.
#
# Only the IR, sound, network, video, pin/relay/light and pwm drivers are
# implemented. A device may be registered with music, cec or DMX, but a
# step that reaches one of those returns unsupported rather than pretending to
# run it. The driver name is the closed vocabulary; a new protocol is code and
# follows the proposal path, not a scene write.
#
# A `pwm` device (or any pin device declaring the `pwm` capability) takes a
# level from 0 to 100 (a bare number or with `%`) and sends it as the numeric
# state through the same embedded board toggle path; like a digital pin it is
# one-way and reports applied => 1, assumed => 1.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);

require JawnOS::Stage::Devices;
require JawnOS::Stage::Dsp;

my %STEP_TYPE = map { $_ => 1 } qw(device ir pin light);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _key {
	my ($name) = @_;
	return '' if !defined $name || ref $name;
	my $key = eval { &subs::unformat_name($name) };
	return $key if defined $key && !ref $key;
	$name = "$name";
	$name = lc $name;
	$name =~ s/\s+/_/g;
	$name =~ s/_+/_/g;
	$name =~ s/^_+|_+$//g;
	return $name;
}

sub _driver_key {
	my ($driver) = @_;
	$driver = _text($driver);
	return '' unless length $driver;
	$driver = lc $driver;
	$driver =~ s/[\s_]+/-/g;
	$driver =~ s/-+/-/g;
	$driver =~ s/^-+|-+$//g;
	return $driver;
}

# The network driver accepts GET/POST/PUT only. A command map is data, never
# code: the method is a closed word and the rest of the command is a path and
# an optional body.
my %NETWORK_METHOD = map { $_ => 1 } qw(GET POST PUT);

# The Yamaha YXC input names the adapter knows how to reach without guessing.
# The keys are the house spellings (after _key()); anything else must be named
# in the device's `input_map`, or the step is refused as unsupported.
my %YAMAHA_INPUT = (
	'hdmi1'    => 'HDMI1', 'hdmi_1' => 'HDMI1',
	'hdmi2'    => 'HDMI2', 'hdmi_2' => 'HDMI2',
	'hdmi3'    => 'HDMI3', 'hdmi_3' => 'HDMI3',
	'hdmi4'    => 'HDMI4', 'hdmi_4' => 'HDMI4',
	'optical'  => 'OPTICAL1', 'optical1' => 'OPTICAL1', 'optical_1' => 'OPTICAL1',
	'opt'      => 'OPTICAL1', 'opt1' => 'OPTICAL1',
	'optical2' => 'OPTICAL2', 'optical_2' => 'OPTICAL2', 'opt2' => 'OPTICAL2',
	'coaxial'  => 'COAXIAL1', 'coaxial1' => 'COAXIAL1', 'coaxial_1' => 'COAXIAL1',
	'coax'     => 'COAXIAL1', 'coax1' => 'COAXIAL1',
	'stream'   => 'NET', 'streaming' => 'NET', 'net' => 'NET', 'network' => 'NET',
	'aux'      => 'AV1', 'av1' => 'AV1',
	'usb'      => 'USB',
	'bluetooth' => 'Bluetooth',
	'tuner'    => 'TUNER',
	'phono'    => 'PHONO',
);

# YXC's Val is a dB level from -80.0 to +16.0 in 0.5 dB steps.
my $YAMAHA_DB_FLOOR = -80;
my $YAMAHA_DB_CEIL  = 16;

# Denon/Marantz IP control: volume is dB from -80.0 to +18.0 in 0.5 dB steps.
my $DENON_DB_FLOOR = -80;
my $DENON_DB_CEIL  = 18;

# The Denon/Marantz input names the adapter knows without guessing. Keys are the
# house spelling (after _key()); anything else must be named in the device's
# `input_map`, or the step is refused as unsupported rather than guessed.
my %DENON_INPUT = (
	'hdmi1' => 'HDMI1', 'hdmi_1' => 'HDMI1',
	'hdmi2' => 'HDMI2', 'hdmi_2' => 'HDMI2',
	'hdmi3' => 'HDMI3', 'hdmi_3' => 'HDMI3',
	'hdmi4' => 'HDMI4', 'hdmi_4' => 'HDMI4',
	'hdmi5' => 'HDMI5', 'hdmi_5' => 'HDMI5',
	'hdmi6' => 'HDMI6', 'hdmi_6' => 'HDMI6',
	'hdmi7' => 'HDMI7', 'hdmi_7' => 'HDMI7',
	'hdmi8' => 'HDMI8', 'hdmi_8' => 'HDMI8',
	'optical' => 'OPT1', 'optical1' => 'OPT1', 'optical_1' => 'OPT1', 'opt' => 'OPT1', 'opt1' => 'OPT1',
	'optical2' => 'OPT2', 'optical_2' => 'OPT2', 'opt2' => 'OPT2',
	'coaxial' => 'COAX1', 'coaxial1' => 'COAX1', 'coaxial_1' => 'COAX1', 'coax' => 'COAX1', 'coax1' => 'COAX1',
	'coaxial2' => 'COAX2', 'coaxial_2' => 'COAX2', 'coax2' => 'COAX2',
	'stream' => 'NET', 'streaming' => 'NET', 'net' => 'NET', 'network' => 'NET',
	'bluetooth' => 'BT',
	'aux' => 'AUX1', 'aux1' => 'AUX1', 'aux2' => 'AUX2',
	'tv' => 'TV', 'tv_audio' => 'TV',
	'cd' => 'CD', 'tuner' => 'TUNER', 'phono' => 'PHONO',
	'usb' => 'USB', 'dvd' => 'DVD', 'game' => 'GAME',
	'bluray' => 'BD', 'blu_ray' => 'BD', 'bd' => 'BD',
	'media_player' => 'MEDIA PLAYER', 'heos' => 'HEOS',
);

# A value put into a URL path is percent-encoded; a value put into a body is
# left as the person wrote it, because the command body is a template for the
# device, not a URL.
sub _url_value {
	my ($value) = @_;
	$value = _text($value);
	$value =~ s/([^A-Za-z0-9._~-])/sprintf('%%%02X', ord $1)/ge;
	return $value;
}

# The device's base URL. `address` may carry a scheme or be a bare host; a bare
# host gets http://. `port` is appended only when the address has no port of its
# own. Whitespace and control characters are refused rather than handed to the
# user agent. Returns { base => ... } or { error => ... }.
sub _network_base {
	my ($device) = @_;
	my $raw = _text($device->{'address'});
	return { error => 'names no address for the network driver' } unless length $raw;
	return { error => 'names an invalid network address' }
		if $raw =~ /[\x00-\x20\x7f]/;

	my $protocol = lc _text($device->{'protocol'});
	$protocol = 'http' unless length $protocol;
	return { error => "names unsupported network protocol '$protocol'" }
		unless $protocol eq 'http';

	my ($scheme) = $raw =~ m{^([A-Za-z][A-Za-z0-9+.\-]*)://};
	if (defined $scheme) {
		my $lower = lc $scheme;
		return { error => 'names an invalid network address' }
			unless $lower eq 'http' || $lower eq 'https';
	}
	else {
		$raw = "http://$raw";
	}

	my $port = _text($device->{'port'});
	if (length $port) {
		return { error => "names an invalid port '$port'" }
			unless $port =~ /^\d+$/ && $port + 0 >= 1 && $port + 0 <= 65535;

		my ($authority) = $raw =~ m{^[A-Za-z][A-Za-z0-9+.\-]*://([^/]*)};
		my $has_port = 0;
		if (defined $authority) {
			if ($authority =~ /^\[/) {
				$has_port = $authority =~ /\]:\d+$/ ? 1 : 0;
			}
			else {
				$has_port = $authority =~ /:\d+$/ ? 1 : 0;
			}
		}
		unless ($has_port) {
			$raw =~ s{^([A-Za-z][A-Za-z0-9+.\-]*://[^/]*)}{${1}:${port}};
		}
	}

	return { base => $raw };
}

# The device's non-secret headers, as data. Header names are restricted to a
# token and values lose control characters, so a hand-edited row cannot inject
# a second header. A body gets application/json unless the row names its own
# content type.
sub _network_headers {
	my ($device, $body) = @_;
	my %headers;
	my $given = ref $device->{'headers'} eq 'HASH' ? $device->{'headers'} : {};
	for my $name ( sort keys %{ $given } ) {
		next if ref $name || $name !~ /^[A-Za-z0-9_-]+$/;
		my $value = $given->{$name};
		next if ref $value;
		$value = _text($value);
		$value =~ s/[\x00-\x1f\x7f]+/ /g;
		$headers{$name} = $value if length $value;
	}
	if (defined $body && length $body) {
		my ($has_content_type) = grep { lc $_ eq 'content-type' } keys %headers;
		$headers{'Content-Type'} = 'application/json' unless $has_content_type;
	}
	return \%headers;
}

# Find the command for a capability. A value-specific key wins over the bare
# capability (`input_hdmi1` before `input`), the same spelling the IR driver's
# remotes use. Returns ($command_name, $command) or ().
sub _network_command {
	my ($commands, $capability, $value) = @_;
	my $value_key = _key($value);
	my @want = ($capability);
	unshift @want, $capability . '_' . $value_key if length $value_key;

	for my $name (@want) {
		my $command = $commands->{$name};
		return ($name, $command) if ref $command eq 'HASH';
	}

	# A hand-edited or older row may not use the stored key spelling.
	for my $raw ( sort keys %{ $commands } ) {
		my $key = _key($raw);
		next unless grep { $_ eq $key } @want;
		my $command = $commands->{$raw};
		return ($raw, $command) if ref $command eq 'HASH';
	}

	return ();
}

# One outbound HTTP request. Named so the test can localize it and so the
# timeout policy has one home. Returns { ok => 1, status => 2xx } on an answer,
# or { ok => 0, error => ... } with the status when there was one.
sub _http_request {
	my ($method, $url, $body, $headers) = @_;
	$headers = {} unless ref $headers eq 'HASH';

	my $ua = eval {
		require Mojo::UserAgent;
		my $ua = Mojo::UserAgent->new;
		$ua->connect_timeout(1);
		$ua->inactivity_timeout(3);
		$ua;
	};
	unless ($ua) {
		my $error = $@ || 'no HTTP client';
		$error =~ s/\s+\z//;
		return { ok => 0, error => "the network client is unavailable: $error" };
	}

	my $tx = eval { $ua->build_tx($method => $url => $headers) };
	unless ($tx) {
		my $error = $@ || 'the request could not be built';
		$error =~ s/\s+\z//;
		return { ok => 0, error => "the network request could not be built: $error" };
	}

	if (defined $body && length $body) {
		$tx->req->body($body);
		$tx->req->headers->content_type('application/json')
			unless defined $tx->req->headers->content_type;
	}

	my $started = eval { $ua->start($tx); 1 };
	unless ($started) {
		my $error = $@ || 'the request failed';
		$error =~ s/\s+\z//;
		return { ok => 0, error => "the network request to '$url' failed: $error" };
	}

	my $res = $tx->res;
	my $code = $res ? $res->code : 0;
	if (defined $code && $code) {
		my $ok = $code >= 200 && $code <= 299;
		my %answer = (ok => $ok ? 1 : 0, code => $code, status => $code);
		# A vendor adapter (Yamaha YXC) reads the answer body; the generic
		# command map ignores it.
		my $body = eval { $res->body };
		$answer{'body'} = $body if defined $body && !ref $body;
		$answer{'error'} = "the network device answered $code" unless $ok;
		return \%answer;
	}

	my $error = $tx->error;
	my $message = ref $error eq 'HASH' ? _text($error->{'message'}) : _text($error);
	$message = 'no answer' unless length $message;
	return { ok => 0, error => "the network request to '$url' failed: $message" };
}

# The learned remote that carries a capability. A device may carry a `remotes`
# hash keyed by the capability (`power`) or by the capability and value
# (`input_hdmi1`), and may name one default `remote` for every capability. The
# `ir` capability's own value is a remote name, the roadmap's escape hatch.
sub _learned_remote {
	my ($device, $capability, $value) = @_;
	my $remotes = ref $device->{'remotes'} eq 'HASH' ? $device->{'remotes'} : {};
	my $value_key = _key($value);

	my @want = ($capability);
	push @want, $capability . '_' . $value_key if length $value_key;
	push @want, $capability . ':' . $value_key if length $value_key;

	for my $want (@want) {
		my $remote = $remotes->{$want};
		return _text($remote) if defined $remote && !ref $remote && length _text($remote);
	}

	# A hand-edited or older row may not use the stored key spelling.
	for my $raw ( sort keys %{ $remotes } ) {
		my $key = _key($raw);
		next unless grep { $_ eq $key } @want;
		my $remote = $remotes->{$raw};
		return _text($remote) if defined $remote && !ref $remote && length _text($remote);
	}

	return _text($value) if $capability eq 'ir';

	my $default = _text($device->{'remote'});
	return $default if length $default;
	return '';
}

sub _fail {
	my ($type, $device, $capability, $value, $remote, $applied_count, $error, $driver) = @_;
	$applied_count = 0 unless defined $applied_count && $applied_count > 0;
	$driver = 'ir' unless defined $driver && length $driver;
	return {
		type       => 'device',
		step_type  => $type,
		ok         => 0,
		applied    => $applied_count,
		assumed    => (($driver eq 'ir' || $driver eq 'network') && $applied_count) ? 1 : 0,
		skipped    => 0,
		device     => $device,
		capability => $capability,
		value      => $value,
		remote     => $remote,
		driver     => $driver,
		error      => $error,
		speech     => $error,
	};
}

# The Sound app reads a device `sound_kind`: an output sink by default, or an
# input source. Anything else is refused rather than guessed.
sub _sound_kind {
	my ($device) = @_;
	my $raw = _text($device->{'sound_kind'});
	return 'output' unless length $raw;
	my $kind = eval { &subs::sound_kind_normalize($raw) };
	return $kind if defined $kind && !ref $kind && length $kind;
	$raw = lc $raw;
	return 'output' if $raw =~ /^(?:output|sink|speaker|out)$/;
	return 'input'  if $raw =~ /^(?:input|source|microphone|mic|in)$/;
	return '';
}

# `dsp => 'engine'` opts a sound device into the JawnOS audio engine's master
# rack; `receiver` lets a network device use its own preset map. Everything
# else keeps the mode record-only.
sub _dsp_key {
	my ($device) = @_;
	my $dsp = lc _text($device->{'dsp'});
	return $dsp if $dsp eq 'engine' || $dsp eq 'receiver';
	return 'none';
}

# A receiver that owns its own mode: map the house mode to the device's preset
# and return a copy of the step with that preset as the value. The network or
# Yamaha driver sends it as `mode`; this adapter only translates, and the
# result names both the mode and the preset. Undef means the device is not a
# receiver or the step has no mode.
sub _receiver_mode {
	my ($device, $step, $opts) = @_;
	return undef unless _dsp_key($device) eq 'receiver';

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my ($key) = grep { _key($_) eq 'mode' } sort keys %{ $set };
	return undef unless defined $key;

	my $mode = _text($set->{$key});
	$mode = _text($opts->{'resolved_mode'}) unless length $mode;
	unless (length $mode) {
		return { error => "device '" . _text($device->{'name'})
			. "' needs a mode for dsp receiver" };
	}

	my $presets = ref $device->{'presets'} eq 'HASH' ? $device->{'presets'} : {};
	my $wanted = _key($mode);
	my $preset;
	for my $raw ( sort keys %{ $presets } ) {
		next if ref $raw;
		next unless _key($raw) eq $wanted;
		my $value = $presets->{$raw};
		next if ref $value;
		$preset = _text($value);
		last if length $preset;
	}
	unless (defined $preset && length $preset) {
		my @known = sort grep { length } map { _key($_) } grep { !ref $_ } keys %{ $presets };
		return { error => "device '" . _text($device->{'name'})
			. "' has no preset for mode '" . $mode . "'"
			. (@known ? ' (it has: ' . join(', ', @known) . ')' : ' (it has no presets)') };
	}

	my %copy = %{ $step };
	my %next = %{ $set };
	$next{$key} = $preset;
	$copy{'set'} = \%next;
	return { step => \%copy, mode => $mode, preset => $preset };
}

# One sound step. The device's `address` is the Sound output id (or input id
# when `sound_kind` is input). Volume and mute go through Sound's own writers.
# A mode is recorded by default; a device with `dsp => 'engine'` has its mode
# mapped to master-rack controls through JawnOS::Stage::Dsp and written with
# audio_engine_param(undef, $name, $value, 'master').
sub _sound_step {
	my ($type, $device, $step, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $stored_name = _text($device->{'name'});
	my $address = _text($device->{'address'});
	my $sound_kind = _sound_kind($device);
	return _fail($type, $stored_name, '', '', '', undef,
		"device '$stored_name' names an unknown sound_kind", 'sound')
		unless length $sound_kind;

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef,
		'the step names no capability', 'sound')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my (@applied, @recorded, $dsp);
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				scalar @applied,
				"device '$stored_name' does not declare capability '$capability'", 'sound');
		}

		my $value = _text($set->{$raw_cap});

		if ($capability eq 'mode') {
			if (_dsp_key($device) eq 'engine') {
				my $mode = length $value ? $value : _text($opts->{'resolved_mode'});
				my $values = ref $opts->{'values'} eq 'HASH' ? $opts->{'values'} : {};
				my $plan = eval {
					JawnOS::Stage::Dsp::stage_mode_dsp({ mode => $mode, values => $values })
				};
				if (ref $plan eq 'HASH' && $plan->{'ok'}) {
					# The plan is remembered for this machine on every mode step,
					# live engine or not: the next Music/Studio transport arms the
					# master rack from it. A neutral plan is remembered too, so a
					# recall clears an older one instead of leaving it armed.
					my $remembered = eval {
						JawnOS::Stage::Dsp::stage_dsp_remember($plan, $opts)
					};
					# The live rack gets the neutral reset: the bands and dynamics
					# this mode does not name return to neutral, so the previous
					# scene does not linger on a running patch. The remembered plan
					# stays without it, so a transport's own master settings are
					# never overwritten by a neutral scene.
					my $live = eval {
						JawnOS::Stage::Dsp::stage_mode_dsp({
							mode    => $mode,
							values  => $values,
							neutral => 1,
						})
					};
					$live = $plan unless ref $live eq 'HASH' && $live->{'ok'};
					if (ref $live->{'controls'} eq 'ARRAY' && @{ $live->{'controls'} }) {
						$dsp = {
							plan       => $plan,
							live       => $live,
							mode       => $mode,
							value      => $value,
							remembered => $remembered,
						};
						next;
					}
				}
			}
			push @recorded, { capability => 'mode', value => $value };
			next;
		}

		if ($capability ne 'volume' && $capability ne 'mute') {
			my %result = %{ _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"the sound driver does not implement capability '$capability' on device '$stored_name'",
				'sound') };
			$result{'unsupported'} = 1;
			return \%result;
		}

		unless (length $address) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"device '$stored_name' names no address for the sound driver", 'sound');
		}

		my $reply;
		if ($capability eq 'volume') {
			$reply = eval { &subs::sound_set($sound_kind, $address, $value) };
		}
		else {
			$reply = eval { &subs::sound_mute($sound_kind, $address, $value) };
		}
		if (my $error = $@) {
			$error =~ s/\s+\z//;
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, "the Sound app failed: $error", 'sound');
		}
		unless (ref $reply eq 'HASH') {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, 'the Sound app did not answer', 'sound');
		}
		unless ($reply->{'ok'}) {
			my $error = _text($reply->{'error'})
				|| "the Sound app refused to set $capability on '$stored_name'";
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, $error, 'sound');
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			sound_kind => $sound_kind,
			address    => $address,
		};
	}

	if ($dsp) {
		return _sound_dsp_result($type, $device, $stored_name, $sound_kind, $address,
			$dsp, \@applied, \@recorded);
	}

	my $mode_speech = @recorded
		? 'the mode' . (length $recorded[0]{'value'} ? " '$recorded[0]{'value'}'" : '')
			. ' is recorded; no DSP mapping exists yet'
		: '';

	unless (@applied || @recorded) {
		return _fail($type, $stored_name, '', '', '', undef,
			'the step names no capability', 'sound');
	}

	unless (@applied) {
		my $first = $recorded[0];
		my %result = (
			type       => 'device',
			step_type  => $type,
			ok         => 1,
			applied    => 0,
			assumed    => 0,
			skipped    => 1,
			device     => $stored_name,
			capability => 'mode',
			value      => $first ? $first->{'value'} : '',
			mode       => $first ? $first->{'value'} : '',
			sound_kind => $sound_kind,
			recorded   => [ @recorded ],
			driver     => 'sound',
			speech     => "the mode" . ($first && length $first->{'value'}
				? " '$first->{'value'}'" : '')
				. " is recorded for '$stored_name'; no DSP mapping exists yet",
		);
		$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
		return \%result;
	}

	my @phrase = map {
		$_->{'capability'} eq 'mute'
			? "mute $_->{'value'}"
			: "volume to $_->{'value'}"
	} @applied;
	my $speech = "set '$stored_name' " . join(', ', @phrase) . ' through Sound';
	$speech .= "; $mode_speech" if length $mode_speech;

	my $first = $applied[0];
	my %result = (
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => 0,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		sound_kind   => $sound_kind,
		address      => $address,
		capabilities => [ @applied ],
		driver       => 'sound',
		speech       => $speech,
	);
	$result{'recorded'} = [ @recorded ] if @recorded;
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	return \%result;
}

# Apply a mode's master-rack plan. The engine's own answer is the truth: a
# refusal, or an engine that is not running, is reported as a skip with the
# engine's reason, never as an applied DSP change. The plan was already written
# to the machine's pending row by _sound_step, so the same result reports
# `armed => 1`: the next Music/Studio transport can arm the rack from cold.
sub _sound_dsp_result {
	my ($type, $device, $stored_name, $sound_kind, $address, $dsp, $applied, $recorded) = @_;
	my $live = ref $dsp->{'live'} eq 'HASH' ? $dsp->{'live'} : $dsp->{'plan'};
	my @controls = @{ $live->{'controls'} || [] };
	my (@attempted, @done);
	my $engine_error = '';

	my $engine_ready = eval { require JawnOS::Audio::Engine; 1 };
	my $available = $engine_ready
		&& eval { JawnOS::Audio::Engine::audio_engine_available() ? 1 : 0 };

	if (!$available) {
		$engine_error = 'the JawnOS audio engine is not running';
		@attempted = map { { name => $_->{'name'}, value => $_->{'value'} } } @controls;
	}
	else {
		for my $control (@controls) {
			my $name = _text($control->{'name'});
			my $value = $control->{'value'};
			push @attempted, { name => $name, value => $value };

			my $reply = eval {
				JawnOS::Audio::Engine::audio_engine_param(undef, $name, $value, 'master')
			};
			if (my $error = $@) {
				$error =~ s/\s+\z//;
				$engine_error = "the JawnOS audio engine failed: $error";
				last;
			}
			unless (ref $reply eq 'HASH' && $reply->{'ok'}) {
				my $reason = ref $reply eq 'HASH' ? _text($reply->{'error'}) : '';
				$engine_error = length $reason
					? $reason
					: "the JawnOS audio engine refused '$name'";
				last;
			}
			push @done, { name => $name, value => $value };
		}
	}

	my $mode = defined $dsp->{'mode'} ? $dsp->{'mode'} : '';
	my $mode_text = length $mode ? "'$mode'" : 'the mode';
	my $armed = (ref $dsp->{'remembered'} eq 'HASH' && $dsp->{'remembered'}{'ok'}) ? 1 : 0;
	my %result = (
		type       => 'device',
		step_type  => $type,
		device     => $stored_name,
		capability => 'mode',
		value      => $dsp->{'value'},
		mode       => $dsp->{'mode'},
		sound_kind => $sound_kind,
		dsp        => 'engine',
		driver     => 'sound',
		assumed    => 0,
		armed      => $armed,
	);
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	$result{'address'} = $address if length $address;
	$result{'recorded'} = [ @{ $recorded } ] if @{ $recorded };
	$result{'capabilities'} = [ @{ $applied } ] if @{ $applied };

	if ($engine_error) {
		$result{'ok'} = 1;
		$result{'applied'} = scalar @{ $applied };
		$result{'skipped'} = 1;
		$result{'controls'} = [ @attempted ];
		$result{'controls_applied'} = [ @done ] if @done;
		$result{'error'} = $engine_error;
		$result{'speech'} = "recorded $mode_text for '$stored_name'; $engine_error, "
			. ($armed
				? 'so the DSP was not applied; the mode is armed for the next playback'
				: 'so the DSP was not applied');
		return \%result;
	}

	$result{'ok'} = 1;
	$result{'applied'} = scalar @{ $applied } + 1;
	$result{'skipped'} = 0;
	$result{'controls'} = [ @done ];
	my $speech = (ref $dsp->{'plan'}{'controls'} eq 'ARRAY' && @{ $dsp->{'plan'}{'controls'} })
		? "set $mode_text DSP on '$stored_name' through the JawnOS audio engine ("
			. scalar(@done) . ' controls)'
		: "cleared $mode_text DSP on '$stored_name' through the JawnOS audio engine ("
			. scalar(@done) . ' neutral controls)';
	$speech .= "; " . scalar(@{ $applied }) . ' other capability applied' if @{ $applied } == 1;
	$speech .= "; " . scalar(@{ $applied }) . ' other capabilities applied' if @{ $applied } > 1;
	$result{'speech'} = $speech;
	return \%result;
}

# ----------------------------------------------------------------------- video
#
# The video driver is the JawnOS picture on a screen, not the screen's power or
# input: those stay IR and a separate device. Music already keeps one `mvo` map
# of every screen's on/off and quality cap, keyed by the peer's fqdn/ip and by
# 'me' for this machine. A `screen` step writes that map through Music's own
# setting, so the Remote video toggle and a scene agree about what is on. The
# step arms the picture and is reported as armed, not applied: nothing here can
# prove the panel lit up.

# The quality caps Music understands. A device only gets a `cap` step when it
# declares the capability; the list is the same closed ladder the engine uses.
my %VIDEO_CAP = map { $_ => 1 } qw(auto high medium low lowest);

# The on/off spellings a step may use. Anything else is refused rather than
# guessed, so `screen => 'maybe'` cannot quietly leave a screen off.
sub _video_on {
	my ($value) = @_;
	my $v = lc _text($value);
	return 1 if $v eq 'on' || $v eq 'true' || $v eq '1';
	return 0 if $v eq 'off' || $v eq 'false' || $v eq '0';
	return undef;
}

# An `mvo` entry read the way Music reads it: the legacy 'on'/'off' string or
# the { on => 0|1, cap => ... } object. A missing entry is off.
sub _video_entry {
	my ($value) = @_;
	my ($enabled, $cap) = (0, 'auto');
	if (ref $value eq 'HASH') {
		my $on = $value->{'on'};
		$enabled = ($on && $on ne 'off' && $on ne '0') ? 1 : 0;
		$cap = $value->{'cap'}
			if defined $value->{'cap'} && !ref $value->{'cap'} && $VIDEO_CAP{ $value->{'cap'} };
	}
	elsif (defined $value && !ref $value) {
		$enabled = ($value eq 'on') ? 1 : 0;
	}
	return ($enabled, $cap);
}

# The value written back to `mvo`, built by Music's own helper when it is loaded
# (`Manager::music_video_entry_value`, installed by Music.pl at Manager start),
# with a local copy of the same shape as the fallback for a caller without the
# Manager. `can` is safe here because this sub is a real one, not one of the
# lazy helpers AUTOLOAD installs on first call.
sub _video_entry_value {
	my ($on, $cap) = @_;
	$cap = 'auto' unless defined $cap && !ref $cap && $VIDEO_CAP{$cap};
	my $builder = Manager->can('music_video_entry_value');
	my $value = $builder ? eval { $builder->($on ? 1 : 0, $cap) } : undef;
	return $value if defined $value && (!ref $value || ref $value eq 'HASH');
	return $cap eq 'auto' ? ($on ? 'on' : 'off') : { on => ($on ? 1 : 0), cap => $cap };
}

# Empty or this machine is the local screen, keyed 'me'. The hostname read goes
# through the lazy domain loader, so it is in eval.
sub _video_is_local {
	my ($host) = @_;
	$host = _text($host);
	return 1 unless length $host;
	return 1 if lc($host) eq 'me';
	my $own = eval { &subs::machine_hostname() };
	$own = _text($own);
	return length $own && lc($host) eq lc($own) ? 1 : 0;
}

# The peer row a `host` names, matched the way Manager::remote_machine_by_words
# matches: the machine's hostname, fqdn or ip, with a leading "the"/"my" and a
# domain suffix allowed. Both lookups go through lazy loaders, so they are in
# eval; the direct match below is the fallback when the Manager helper is not
# loaded.
sub _video_peer_row {
	my ($host) = @_;
	my $rows = eval { &subs::remote_machine_lister() };
	# The domain lister answers a Mojo::Collection (a blessed arrayref) for a
	# whole list, and a plain hash for `limit => 1`. `ref eq 'ARRAY'` is false
	# for the collection, which emptied this list and made every peer host look
	# unknown in a live worker.
	my @rows;
	if (ref $rows eq 'HASH') { @rows = ($rows) }
	elsif (ref $rows) { @rows = eval { @{$rows} } }
	return undef unless @rows;

	my $uuid = eval { &Manager::remote_machine_by_words($host) };
	$uuid = _text($uuid);
	if (length $uuid) {
		for my $rm ( @rows ) {
			next unless ref $rm eq 'HASH';
			return $rm if _text($rm->{'uuid'}) eq $uuid;
		}
	}

	my $want = lc _text($host);
	$want =~ s/^\s*(?:the|my|a|an)\s+//;
	$want =~ s/\s+$//;
	return undef unless length $want;
	my $fuzzy;
	for my $rm ( @rows ) {
		next unless ref $rm eq 'HASH';
		my @names = grep { defined && length }
			( lc($rm->{'hostname'} // ''), lc($rm->{'fqdn'} // ''), lc($rm->{'ip'} // '') );
		my @labels = map { my $x = $_; $x =~ s/\s*\(mirror\)$//; $x =~ s/\..*$//; $x } @names;
		return $rm if grep { $_ eq $want } (@names, @labels);
		$fuzzy ||= $rm if !$fuzzy && grep { index($_, $want) >= 0 || index($want, $_) >= 0 } @labels;
	}
	return $fuzzy;
}

# One video step. A `screen` capability names on/off; a declared `cap` narrows
# the quality. The map is keyed for the peer under every alias Music's reader
# checks (uuid, fqdn || ip, ip, hostname), deduplicated and skipping empties,
# so a stale uuid entry cannot override a write to the address keys while a row
# whose address moved is still found. 'me' is this machine. Every other key in
# the map is kept.
sub _video_step {
	my ($type, $device, $step, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $stored_name = _text($device->{'name'});

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef,
		'the step names no capability', 'video')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my ($screen_given, $on, $cap_given, $cap);
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				undef,
				"device '$stored_name' does not declare capability '$capability'", 'video');
		}

		if ($capability eq 'screen') {
			my $value = _text($set->{$raw_cap});
			my $parsed = _video_on($value);
			unless (defined $parsed) {
				return _fail($type, $stored_name, 'screen', $value, '', undef,
					"device '$stored_name' needs on or off for capability 'screen'", 'video');
			}
			$screen_given = 1;
			$on = $parsed;
			next;
		}

		if ($capability eq 'cap') {
			my $value = lc _text($set->{$raw_cap});
			unless ($VIDEO_CAP{$value}) {
				return _fail($type, $stored_name, 'cap', $value, '', undef,
					"device '$stored_name' needs auto, high, medium, low or lowest for capability 'cap'",
					'video');
			}
			$cap_given = 1;
			$cap = $value;
			next;
		}

		my %result = %{ _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
			undef,
			"the video driver does not implement capability '$capability' on device '$stored_name'",
			'video') };
		$result{'unsupported'} = 1;
		return \%result;
	}

	my $host = _text($device->{'host'});
	my $local = _video_is_local($host);
	my ($row, $primary, @entry_keys);
	if ($local) {
		@entry_keys = ('me');
	}
	else {
		$row = _video_peer_row($host);
		unless ($row) {
			return _fail($type, $stored_name, '', '', '', undef,
				"device '$stored_name' names host '$host', which is not in remote_machines",
				'video');
		}
		$primary = _text($row->{'fqdn'}) || _text($row->{'ip'});
		unless (length $primary) {
			return _fail($type, $stored_name, '', '', '', undef,
				"device '$stored_name' names host '$host', whose machine row has no fqdn or ip",
				'video');
		}
		my %seen;
		for my $alias ( $row->{'uuid'}, $primary, $row->{'ip'}, $row->{'hostname'} ) {
			my $key = _text($alias);
			next unless length $key;
			next if $seen{$key}++;
			push @entry_keys, $key;
		}
	}
	my $host_key = $local ? 'me' : $primary;

	my $raw_mvo = eval { &subs::setting_grabber({ app => 'music', setting => 'mvo' }) };
	my $mvo = (defined $raw_mvo && !ref $raw_mvo && length $raw_mvo)
		? eval { decode_json($raw_mvo) } : {};
	$mvo = {} unless ref $mvo eq 'HASH';

	# A step that names only a cap keeps the screen where it is; a step that
	# names only on/off keeps the cap the screen already had, so turning a screen
	# off does not quietly widen its quality on the next run.
	my $current;
	for my $key (@entry_keys) {
		next unless defined $mvo->{$key};
		$current = $mvo->{$key};
		last;
	}
	my ($was_on, $was_cap) = _video_entry($current);
	$on = $was_on unless $screen_given;
	$cap = $was_cap unless $cap_given;

	my $entry = _video_entry_value($on, $cap);
	$mvo->{$_} = $entry for @entry_keys;
	my $encoded = encode_json($mvo);

	my ($written, $write_error);
	eval { $written = &subs::setting_setter({ app => 'music', setting => 'mvo', value => $encoded }); 1 }
		or $write_error = $@;
	my $refused = ref $written eq 'HASH' ? $written->{'refused'} : !$written;
	if ($write_error || $refused) {
		$write_error =~ s/\s+\z// if defined $write_error;
		my $error = "device '$stored_name' could not arm the screen on '"
			. ($local ? 'me' : $host_key) . "': the Music mvo setting was not written"
			. ($write_error ? " ($write_error)" : '');
		return _fail($type, $stored_name, 'screen', _text($set->{'screen'}), '', undef,
			$error, 'video');
	}

	my $target = $local ? 'this machine'
		: (_text($row->{'hostname'}) || _text($row->{'fqdn'}) || _text($row->{'ip'}) || $host);
	my $speech = 'armed the screen ' . ($on ? 'on' : 'off') . " on $target";
	$speech .= " with a $cap quality cap" if $cap ne 'auto';
	$speech .= '; power and input stay with IR';

	my %result = (
		type       => 'device',
		step_type  => $type,
		ok         => 1,
		applied    => 0,
		armed      => 1,
		assumed    => 0,
		skipped    => 0,
		device     => $stored_name,
		capability => 'screen',
		value      => $entry,
		host       => $host_key,
		cap        => $cap,
		driver     => 'video',
		mvo        => $encoded,
		speech     => $speech,
	);
	$result{'keys'} = [ @entry_keys ] if @entry_keys > 1;
	return \%result;
}

# ---------------------------------------------------------------- pin / relay
#
# A device whose `driver` is `pin`, `relay` or `light` is one digital output on
# an embedded board. The board owns the wire: `pin` is its 0..29 number,
# `component` names what is switched (`relay` by default, `led` for a light),
# and `chip_id`/`edt` name the board. The step says on/off; `toggle` inverts the
# device's last reported state. The send is asynchronous, so a successful call
# is applied but assumed: the board's own state is the confirmation, not this
# reply.
sub _pin_step {
	my ($type, $device, $step) = @_;
	my $stored_name = _text($device->{'name'});
	my $driver = _driver_key($device->{'driver'});
	$driver = 'pin' unless length $driver;

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef,
		'the step names no capability', $driver)
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my $pin = _text($device->{'pin'});
	unless ($pin =~ /^\d+$/ && $pin <= 29) {
		return _fail($type, $stored_name, '', '', '', undef,
			"device '$stored_name' names no board pin from 0 to 29", $driver);
	}
	my $chip_id = _text($device->{'chip_id'}) || _text($device->{'address'});
	unless (length $chip_id) {
		return _fail($type, $stored_name, '', '', '', undef,
			"device '$stored_name' names no board chip for the $driver driver", $driver);
	}
	my $edt = _text($device->{'edt'}) || 'microcontroller';
	my $component = lc _text($device->{'component'});
	$component = ($driver eq 'light' || $driver eq 'pwm') ? 'led' : 'relay' unless length $component;
	unless ($component =~ /^(?:relay|led|servo)$/) {
		return _fail($type, $stored_name, '', '', '', undef,
			"device '$stored_name' names an unknown component '$component'", $driver);
	}

	my @applied;
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;
		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				scalar @applied,
				"device '$stored_name' does not declare capability '$capability'", $driver);
		}

		my $value = _text($set->{$raw_cap});
		my $pwm = $capability eq 'pwm'
			|| ($driver eq 'pwm' && ($capability eq 'level' || $capability eq 'brightness' || $capability eq 'pwm'));
		my ($state, $level);
		if ($pwm) {
			$level = _pwm_level($value);
			unless (defined $level) {
				return _fail($type, $stored_name, $capability, $value, '',
					scalar @applied,
					"the $driver driver does not understand '$value' as a PWM level on '$stored_name' "
						. '(use 0 to 100)', $driver);
			}
			$state = $level;
		}
		else {
			$state = _pin_state($value, $device);
			unless (defined $state) {
				return _fail($type, $stored_name, $capability, $value, '',
					scalar @applied,
					"the $driver driver does not understand '$value' on '$stored_name' "
						. '(use on, off or toggle)', $driver);
			}
		}

		my $reply = eval {
			&subs::embedded_toggle({
				app       => 'stage',
				pin       => $pin,
				chip_id   => $chip_id,
				edt       => $edt,
				component => $component,
				state     => $state,
				when      => 'now',
				timestamp => &subs::rightNow(),
			});
		};
		if (my $error = $@) {
			$error =~ s/\s+\z//;
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, "the embedded board send failed: $error", $driver);
		}
		unless (ref $reply eq 'HASH') {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, 'the embedded board send did not answer', $driver);
		}

		my $sent = _text($reply->{'formatted_state'});
		$sent = $state unless length $sent;
		my %done = (
			capability => $capability,
			value      => $value,
			pin        => $pin,
			component  => $component,
			state      => $sent,
		);
		$done{'pwm'} = $level if defined $level;
		push @applied, \%done;
	}

	my $first = $applied[0];
	my $speech = defined $first->{'pwm'}
		? "set '$stored_name' to $first->{'pwm'}% on pin $first->{'pin'} "
			. "(sent to the board; the board's own state is the confirmation)"
		: "set '$stored_name' $first->{'state'} on pin $first->{'pin'} "
			. "(sent to the board; the board's own state is the confirmation)";
	my %result = (
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => 1,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		pin          => $first->{'pin'},
		component    => $first->{'component'},
		chip_id      => $chip_id,
		edt          => $edt,
		state        => $first->{'state'},
		capabilities => [ @applied ],
		driver       => $driver,
		speech       => $speech,
	);
	$result{'pwm'} = $first->{'pwm'} if defined $first->{'pwm'};
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	return \%result;
}

# The physical state a pin step asks for. The board's own inversion is applied
# inside embedded_toggle, so this only translates the house's words; `toggle`
# inverts the state the device last reported.
sub _pin_state {
	my ($value, $device) = @_;
	my $word = lc _text($value);
	return 'on'  if $word =~ /^(?:on|true|yes|1)$/;
	return 'off' if $word =~ /^(?:off|standby|stand-by|false|no|0)$/;
	return undef unless $word eq 'toggle';
	my $state = ref $device->{'state'} eq 'HASH' ? $device->{'state'} : {};
	my $was = lc _text($state->{'formatted_state'} || $state->{'state'});
	return $was eq 'on' ? 'off' : 'on';
}

# A PWM light level as a number from 0 to 100 (percent). A bare number or a
# trailing percent sign is accepted; anything else is refused so a bad level
# never reaches the board.
sub _pwm_level {
	my ($value) = @_;
	my $text = lc _text($value);
	return undef unless length $text;
	$text =~ s/\s+//g;
	$text =~ s/%$//;
	return undef unless $text =~ /^\d+(?:\.\d+)?$/;
	my $level = 0 + $text;
	return undef if $level < 0 || $level > 100;
	return $level;
}

# One network step. The device's `address` is the base URL; `commands` is a
# data-only map from a capability (or capability_value) to
# { method, path, body }. `{value}` in the path and body is the step's value.
# The request is short-lived and the device's non-secret `headers` ride along.
# A 2xx answer means the device accepted the request, not that it reached the
# requested state: there is no readback yet, so the step is assumed.
sub _network_step {
	my ($type, $device, $step) = @_;
	my $stored_name = _text($device->{'name'});

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef,
		'the step names no capability', 'network')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my $commands = ref $device->{'commands'} eq 'HASH' ? $device->{'commands'} : undef;
	unless ($commands) {
		# A network row with no command map has nothing the driver can do. The
		# closed contract keeps that refusal marked unsupported, as it was before
		# the driver landed, rather than guessing a protocol request.
		my $error = "the 'network' driver is not implemented for '$stored_name' "
			. '(the device has no command map)';
		return {
			type => 'device', step_type => $type, ok => 0, applied => 0,
			assumed => 0, skipped => 0, unsupported => 1,
			device => $stored_name, driver => 'network',
			error => $error, speech => $error,
		};
	}

	my $built = _network_base($device);
	if (my $error = $built->{'error'}) {
		return _fail($type, $stored_name, '', '', '', undef,
			"device '$stored_name' $error", 'network');
	}
	my $base = $built->{'base'};
	$base =~ s{/+\z}{};

	my @applied;
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				scalar @applied,
				"device '$stored_name' does not declare capability '$capability'",
				'network');
		}

		my $value = _text($set->{$raw_cap});
		my ($command_name, $command) = _network_command($commands, $capability, $value);
		unless ($command) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"no network command for capability '$capability' on device '$stored_name'",
				'network');
		}

		my $method = uc _text($command->{'method'});
		$method = 'GET' unless length $method;
		unless ($NETWORK_METHOD{$method}) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"network command '$command_name' on device '$stored_name' uses unsupported method '$method'",
				'network');
		}

		my $path = _text($command->{'path'});
		unless (length $path) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied,
				"network command '$command_name' on device '$stored_name' names no path",
				'network');
		}
		$path = "/$path" unless $path =~ m{^/};
		$path =~ s/\Q{value}\E/_url_value($value)/ge;

		my $body;
		if (defined $command->{'body'} && !ref $command->{'body'}) {
			$body = "$command->{'body'}";
			$body =~ s/\Q{value}\E/$value/g;
		}

		my $url = $base . $path;
		my $reply = _http_request($method, $url, $body, _network_headers($device, $body));
		unless (ref $reply eq 'HASH') {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, 'the network request did not answer', 'network');
		}

		my $code = $reply->{'status'};
		$code = $reply->{'code'} unless defined $code;
		unless ($reply->{'ok'}) {
			my $error = _text($reply->{'error'})
				|| "the network device '$stored_name' refused $method $path";
			my %result = %{ _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, $error, 'network') };
			$result{'method'} = $method;
			$result{'path'} = $path;
			$result{'url'} = $url;
			$result{'code'} = $code if defined $code;
			$result{'status'} = $code if defined $code;
			return \%result;
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			method     => $method,
			path       => $path,
			url        => $url,
			code       => defined $code ? $code : 0,
			status     => defined $code ? $code : 0,
		};
	}

	my $first = $applied[0];
	my $speech = @applied == 1
		? "sent $first->{'method'} $first->{'path'} to '$stored_name' (network accepted; state not read back)"
		: 'sent ' . join(', ', map { "$_->{'method'} $_->{'path'}" } @applied)
			. " to '$stored_name' (network accepted; state not read back)";

	my %result = (
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => 1,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		method       => $first->{'method'},
		path         => $first->{'path'},
		url          => $first->{'url'},
		code         => $first->{'code'},
		status       => $first->{'status'},
		capabilities => [ @applied ],
		driver       => 'network',
		speech       => $speech,
	);
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	return \%result;
}

# ---------------------------------------------------------------- Yamaha YXC
#
# A network device whose `protocol` is `yamaha` is a Yamaha receiver or amp
# reachable over the YXC (Yamaha Extended Control) XML-over-HTTP API. The
# adapter keeps the driver contract: it maps the house capability to one YXC
# command, sends it to /YamahaRemoteControl/ctrl, and reads Basic_Status back
# so a write can be confirmed rather than assumed.

sub _yamaha_base {
	my ($device) = @_;
	# YXC is HTTP; `yamaha` names the adapter, not a URL scheme. Let the generic
	# base builder do the address and port work on a shallow copy.
	my %copy = %{ $device };
	$copy{'protocol'} = 'http';
	return _network_base(\%copy);
}

# The YXC dB range. Defaults to -80 dB (silence) to 0 dB (reference). A range
# outside YXC's own -80.0..+16.0 is unsafe, not clamped.
sub _yamaha_range {
	my ($device) = @_;
	my $min = _text($device->{'volume_db_min'});
	my $max = _text($device->{'volume_db_max'});
	$min = $YAMAHA_DB_FLOOR unless length $min;
	$max = 0 unless length $max;

	for my $pair ( [ 'volume_db_min', $min ], [ 'volume_db_max', $max ] ) {
		my ($name, $value) = @{ $pair };
		return { error => "names an invalid $name '$value'" }
			unless $value =~ /^-?\d+(?:\.\d+)?$/;
	}

	$min += 0;
	$max += 0;
	return { error => "names an unsafe volume mapping ($min dB to $max dB)" }
		unless $max > $min;
	return { error => "names an unsafe volume mapping ($min dB to $max dB): "
			. "Yamaha Val is $YAMAHA_DB_FLOOR.0 to +$YAMAHA_DB_CEIL.0 dB" }
		unless $min >= $YAMAHA_DB_FLOOR && $max <= $YAMAHA_DB_CEIL;

	return { min => $min, max => $max };
}

# The house volume (0..100) mapped linearly onto the configured dB range and
# rounded to YXC's 0.5 dB step. `Exp` is the same 0..100 position; `pct` is the
# integer used for readback comparison.
sub _yamaha_volume {
	my ($value, $min, $max) = @_;
	return { error => "volume '$value' is not a whole number from 0 to 100" }
		unless defined $value && $value =~ /^\d+$/ && $value + 0 <= 100;

	my $pct = $value + 0;
	my $db = $min + ($max - $min) * $pct / 100;
	$db = int($db * 2 + ($db < 0 ? -0.5 : 0.5)) / 2;

	return {
		pct   => $pct,
		db    => $db,
		text  => sprintf('%.1f', $db),
		exp   => $pct,
	};
}

sub _yamaha_volume_pct {
	my ($db, $min, $max) = @_;
	return undef unless defined $db && $db =~ /^-?\d+(?:\.\d+)?$/;
	return undef unless $max > $min;
	my $pct = ($db + 0 - $min) / ($max - $min) * 100;
	$pct = 0   if $pct < 0;
	$pct = 100 if $pct > 100;
	return int($pct + 0.5);
}

# On/Standby for power, On/Off for mute, and the common house spellings a
# person may write in a scene. Empty means the value is not understood.
sub _yamaha_switch {
	my ($raw) = @_;
	my $value = lc _text($raw);
	return '' unless length $value;
	return 'on'  if $value =~ /^(?:on|true|yes|1)$/;
	return 'off' if $value =~ /^(?:off|standby|stand-by|false|no|0)$/;
	return '';
}

# The YXC input name for a house input value. A device `input_map` (keyed by the
# house spelling) wins; otherwise only the table above is trusted. An empty
# answer is a named unsupported error at the caller, never a guess.
sub _yamaha_input {
	my ($device, $value) = @_;
	my $key = _key($value);
	return '' unless length $key;

	my $map = $device->{'input_map'};
	if (ref $map eq 'HASH') {
		for my $raw ( sort keys %{ $map } ) {
			next if ref $raw;
			next unless _key($raw) eq $key;
			my $mapped = $map->{$raw};
			next if ref $mapped;
			my $name = _text($mapped);
			return $name if length $name;
		}
	}

	return $YAMAHA_INPUT{$key} // '';
}

sub _xml_text {
	my ($value) = @_;
	$value = _text($value);
	$value =~ s/&/&amp;/g;
	$value =~ s/</&lt;/g;
	$value =~ s/>/&gt;/g;
	$value =~ s/"/&quot;/g;
	$value =~ s/'/&apos;/g;
	return $value;
}

sub _yamaha_body {
	my ($zone, $inner) = @_;
	return '<?xml version="1.0" encoding="utf-8"?>' . "\n"
		. '<YAMAHA_AV cmd="PUT"><' . $zone . '>' . $inner
		. '</' . $zone . '></YAMAHA_AV>';
}

# Parse a Basic_Status answer with a small, closed set of element matches. A
# missing Power value or a non-numeric Val is refused: an unreadable answer is
# never reported as a state. Zone names and XML are not assumed beyond this.
sub _yamaha_parse_status {
	my ($xml, $min, $max) = @_;
	$xml = '' if !defined $xml || ref $xml;
	return { error => 'the Yamaha device answered no status body' }
		unless length $xml;

	my ($power_raw) = $xml =~ m{<Power>\s*([^<]*?)\s*</Power>}s;
	return { error => 'the Yamaha status carries no Power value' }
		unless defined $power_raw && length _text($power_raw);
	my $power = _yamaha_switch($power_raw);
	return { error => "the Yamaha status carries an unknown Power value '$power_raw'" }
		unless length $power;

	my %state = ( power => $power );

	my ($input) = $xml =~ m{<Input_Sel>\s*([^<]*?)\s*</Input_Sel>}s;
	$state{'input'} = _text($input) if defined $input && length _text($input);

	# A receiver that owns its mode reports the DSP program it is running. It
	# is optional: a model that does not expose it is confirmed by the write
	# alone and the caller reports that honestly.
	my ($dsp) = $xml =~ m{<DSP_Program>\s*<Param>\s*([^<]*?)\s*</Param>}s;
	$state{'dsp'} = _text($dsp) if defined $dsp && length _text($dsp);

	my ($mute_raw) = $xml =~ m{<Mute>\s*([^<]*?)\s*</Mute>}s;
	if (defined $mute_raw && length _text($mute_raw)) {
		my $mute = _yamaha_switch($mute_raw);
		return { error => "the Yamaha status carries an unknown Mute value '$mute_raw'" }
			unless length $mute;
		$state{'mute'} = $mute;
	}

	my ($val) = $xml =~ m{<Lvl>.*?<Val>\s*([^<]*?)\s*</Val>}s;
	if (defined $val && length _text($val)) {
		$val = _text($val);
		return { error => "the Yamaha status carries a non-numeric volume '$val'" }
			unless $val =~ /^-?\d+(?:\.\d+)?$/;
		$state{'volume_db'} = $val + 0;
		my $pct = _yamaha_volume_pct($state{'volume_db'}, $min, $max);
		$state{'volume'} = $pct if defined $pct;
	}

	return { state => \%state };
}

# One Basic_Status GET. Returns the parsed `state` on a 2xx with a readable
# body, or a named error. The caller decides whether that failure fails the
# step (an explicit status read) or only keeps the write assumed.
sub _yamaha_read {
	my ($base, $zone, $min, $max) = @_;
	my $path = '/YamahaRemoteControl/ctrl';
	my $url = $base . $path;
	my $body = '<?xml version="1.0" encoding="utf-8"?>' . "\n"
		. '<YAMAHA_AV cmd="GET"><' . $zone
		. '><Basic_Status>GetParam</Basic_Status></' . $zone . '></YAMAHA_AV>';

	my $reply = _http_request('POST', $url, $body,
		{ 'Content-Type' => 'text/xml; charset=utf-8' });
	my %answer = ( method => 'POST', path => $path, url => $url );

	unless (ref $reply eq 'HASH') {
		$answer{'error'} = 'the Yamaha status request did not answer';
		return \%answer;
	}

	my $code = $reply->{'status'};
	$code = $reply->{'code'} unless defined $code;
	$answer{'code'} = $code if defined $code;
	$answer{'status'} = $code if defined $code;

	unless ($reply->{'ok'}) {
		$answer{'error'} = _text($reply->{'error'})
			|| 'the Yamaha status request failed';
		return \%answer;
	}

	my $parsed = _yamaha_parse_status($reply->{'body'}, $min, $max);
	if (my $error = $parsed->{'error'}) {
		$answer{'error'} = $error;
		return \%answer;
	}

	$answer{'ok'} = 1;
	$answer{'state'} = $parsed->{'state'};
	return \%answer;
}

sub _yamaha_state_speech {
	my ($state) = @_;
	return 'no readable state' unless ref $state eq 'HASH';
	my @parts;
	push @parts, "power $state->{'power'}" if defined $state->{'power'};
	push @parts, "input $state->{'input'}" if defined $state->{'input'};
	push @parts, "mode $state->{'dsp'}" if defined $state->{'dsp'};
	push @parts, "mute $state->{'mute'}" if defined $state->{'mute'};
	push @parts, "volume $state->{'volume'}" if defined $state->{'volume'};
	return @parts ? join(', ', @parts) : 'no readable state';
}

# Compare each requested value with the readback. A read that failed is not a
# confirmation. Returns ($assumed, $why).
sub _yamaha_confirm {
	my ($readback, $applied) = @_;
	unless (ref $readback eq 'HASH' && $readback->{'ok'}) {
		my $error = ref $readback eq 'HASH' ? _text($readback->{'error'}) : '';
		$error = 'no answer' unless length $error;
		return (1, "state not confirmed: the status read failed ($error)");
	}

	my $state = $readback->{'state'};
	my @wrong;
	for my $write ( @{ $applied } ) {
		my $capability = $write->{'capability'};
		my $yxc = $write->{'yxc'};

		if ($capability eq 'power') {
			my $expected = $yxc eq 'On' ? 'on' : 'off';
			my $seen = defined $state->{'power'} ? $state->{'power'} : 'unknown';
			push @wrong, "power is '$seen', not '$expected'"
				unless defined $state->{'power'} && $state->{'power'} eq $expected;
		}
		elsif ($capability eq 'input') {
			my $seen = defined $state->{'input'} ? $state->{'input'} : 'unknown';
			push @wrong, "input is '$seen', not '$yxc'"
				unless defined $state->{'input'} && lc $state->{'input'} eq lc $yxc;
		}
		elsif ($capability eq 'mute') {
			my $expected = $yxc eq 'On' ? 'on' : 'off';
			my $seen = defined $state->{'mute'} ? $state->{'mute'} : 'unknown';
			push @wrong, "mute is '$seen', not '$expected'"
				unless defined $state->{'mute'} && $state->{'mute'} eq $expected;
		}
		elsif ($capability eq 'volume') {
			my $seen = defined $state->{'volume'} ? $state->{'volume'} : 'unknown';
			push @wrong, "volume is '$seen', not '$yxc'"
				unless defined $state->{'volume'} && abs($state->{'volume'} - $yxc) <= 1;
		}
		elsif ($capability eq 'mode') {
			my $seen = defined $state->{'dsp'} ? $state->{'dsp'} : '';
			push @wrong, length $seen
				? "the DSP program is '$seen', not '$yxc'"
				: 'the status did not report a DSP program'
				unless length $seen && lc $seen eq lc $yxc;
		}
	}

	return (0, '') unless @wrong;
	return (1, 'state not confirmed: ' . join('; ', @wrong));
}

sub _yamaha_fail {
	my ($type, $stored_name, $capability, $value, $applied_count, $error) = @_;
	my $result = _fail($type, $stored_name, $capability, $value, '',
		$applied_count, $error, 'network');
	$result->{'protocol'} = 'yamaha';
	$result->{'vendor'} = 'yamaha';
	return $result;
}

# One Yamaha YXC step. `address` is the receiver's host (or URL); `port` defaults
# to 80 through the http scheme. `zone` defaults to Main_Zone. A state-setting
# capability is one PUT; after the writes the adapter GETs Basic_Status and
# compares the answer with what was asked for. An explicit `status` capability
# reads without writing.
sub _yamaha_step {
	my ($type, $device, $step) = @_;
	my $stored_name = _text($device->{'name'});

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _yamaha_fail($type, $stored_name, '', '', undef,
		'the step names no capability')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	# The dB range matters only to a volume write or a status read, which maps
	# Val back to 0..100. A power-only step does not fail on an unrelated typo.
	my $needs_volume = 0;
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		$needs_volume = 1 if $capability eq 'volume' || $capability eq 'status';
	}
	my $range = $needs_volume
		? _yamaha_range($device)
		: { min => $YAMAHA_DB_FLOOR, max => 0 };
	if (my $error = $range->{'error'}) {
		my %result = %{ _yamaha_fail($type, $stored_name, '', '', undef,
			"device '$stored_name' $error") };
		$result{'unsupported'} = 1;
		return \%result;
	}
	my ($min, $max) = ( $range->{'min'}, $range->{'max'} );

	my $zone = _text($device->{'zone'});
	$zone = 'Main_Zone' unless length $zone;
	unless ($zone =~ /^[A-Za-z][A-Za-z0-9_]*$/) {
		return _yamaha_fail($type, $stored_name, '', '', undef,
			"device '$stored_name' names an invalid zone '$zone'");
	}

	my $built = _yamaha_base($device);
	if (my $error = $built->{'error'}) {
		return _yamaha_fail($type, $stored_name, '', '', undef,
			"device '$stored_name' $error");
	}
	my $base = $built->{'base'};
	$base =~ s{/+\z}{};

	my @applied;
	my $want_status = 0;

	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		my $value = _text($set->{$raw_cap});

		unless ($declared{$capability}) {
			return _yamaha_fail($type, $stored_name, $capability, $value,
				scalar @applied,
				"device '$stored_name' does not declare capability '$capability'");
		}

		if ($capability eq 'status') {
			$want_status = 1;
			next;
		}

		my ($inner, $yxc);
		if ($capability eq 'power') {
			my $switch = _yamaha_switch($value);
			unless (length $switch) {
				return _yamaha_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Yamaha driver does not understand power '$value' on '$stored_name'");
			}
			$yxc = $switch eq 'on' ? 'On' : 'Standby';
			$inner = '<Power_Control><Power>' . $yxc . '</Power></Power_Control>';
		}
		elsif ($capability eq 'input') {
			$yxc = _yamaha_input($device, $value);
			unless (length $yxc) {
				my %result = %{ _yamaha_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Yamaha driver has no safe mapping for input '$value' on '$stored_name'; "
						. 'name it in the device input_map') };
				$result{'unsupported'} = 1;
				return \%result;
			}
			$inner = '<Input><Input_Sel>' . _xml_text($yxc) . '</Input_Sel></Input>';
		}
		elsif ($capability eq 'mute') {
			my $switch = _yamaha_switch($value);
			unless (length $switch) {
				return _yamaha_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Yamaha driver does not understand mute '$value' on '$stored_name'");
			}
			$yxc = $switch eq 'on' ? 'On' : 'Off';
			$inner = '<Volume><Mute>' . $yxc . '</Mute></Volume>';
		}
		elsif ($capability eq 'volume') {
			my $mapped = _yamaha_volume($value, $min, $max);
			if (my $error = $mapped->{'error'}) {
				return _yamaha_fail($type, $stored_name, $capability, $value,
					scalar @applied, $error);
			}
			$yxc = $mapped->{'pct'};
			$inner = '<Volume><Lvl><Val>' . $mapped->{'text'} . '</Val>'
				. '<Exp>' . $mapped->{'exp'} . '</Exp><Unit>dB</Unit></Lvl></Volume>';
		}
		elsif ($capability eq 'mode') {
			$yxc = _text($value);
			unless (length $yxc) {
				return _yamaha_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Yamaha driver needs a DSP program for mode on '$stored_name'");
			}
			$inner = '<DSP><DSP_Program><Param>' . _xml_text($yxc)
				. '</Param></DSP_Program></DSP>';
		}
		else {
			my %result = %{ _yamaha_fail($type, $stored_name, $capability, $value,
				scalar @applied,
				"the Yamaha driver does not implement capability '$capability' on '$stored_name'") };
			$result{'unsupported'} = 1;
			return \%result;
		}

		my $path = '/YamahaRemoteControl/ctrl';
		my $url = $base . $path;
		my $body = _yamaha_body($zone, $inner);
		my $reply = _http_request('POST', $url, $body,
			{ 'Content-Type' => 'text/xml; charset=utf-8' });
		unless (ref $reply eq 'HASH') {
			return _yamaha_fail($type, $stored_name, $capability, $value,
				scalar @applied, 'the Yamaha request did not answer');
		}

		my $code = $reply->{'status'};
		$code = $reply->{'code'} unless defined $code;
		unless ($reply->{'ok'}) {
			my %result = %{ _yamaha_fail($type, $stored_name, $capability, $value,
				scalar @applied,
				_text($reply->{'error'})
					|| "the Yamaha device '$stored_name' refused to set $capability") };
			$result{'method'} = 'POST';
			$result{'path'} = $path;
			$result{'url'} = $url;
			$result{'code'} = $code if defined $code;
			$result{'status'} = $code if defined $code;
			return \%result;
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			yxc        => $yxc,
			method     => 'POST',
			path       => $path,
			url        => $url,
			code       => defined $code ? $code : 0,
			status     => defined $code ? $code : 0,
		};
	}

	unless (@applied || $want_status) {
		return _yamaha_fail($type, $stored_name, '', '', undef,
			'the step names no capability');
	}

	my $readback = _yamaha_read($base, $zone, $min, $max);

	# A read-only status step reports what it read; nothing was written.
	unless (@applied) {
		unless ($readback->{'ok'}) {
			my %result = %{ _yamaha_fail($type, $stored_name, 'status', '', undef,
				$readback->{'error'}) };
			for my $field (qw(method path url code status)) {
				$result{$field} = $readback->{$field} if defined $readback->{$field};
			}
			return \%result;
		}

		my $speech = "read '$stored_name' through Yamaha YXC: "
			. _yamaha_state_speech($readback->{'state'});
		my %result = (
			type       => 'device',
			step_type  => $type,
			ok         => 1,
			applied    => 0,
			assumed    => 0,
			skipped    => 0,
			device     => $stored_name,
			capability => 'status',
			value      => '',
			driver     => 'network',
			protocol   => 'yamaha',
			vendor     => 'yamaha',
			zone       => $zone,
			read       => 1,
			state      => $readback->{'state'},
			readback   => { ok => 1 },
			speech     => $speech,
		);
		$result{'readback'}{'code'} = $readback->{'code'} if defined $readback->{'code'};
		$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
		return \%result;
	}

	my ($assumed, $why) = _yamaha_confirm($readback, \@applied);

	my @phrase = map {
		$_->{'capability'} eq 'input'  ? "input $_->{'value'}"
		: $_->{'capability'} eq 'volume' ? "volume to $_->{'value'}"
		: $_->{'capability'} eq 'mute'   ? "mute $_->{'value'}"
		: $_->{'capability'} eq 'mode'   ? "DSP program $_->{'value'}"
		: "power $_->{'value'}"
	} @applied;
	my $speech = "set '$stored_name' " . join(', ', @phrase) . ' through Yamaha YXC';
	if ($assumed) {
		my $reason = $why;
		$reason =~ s/^state not confirmed:\s*//;
		$speech .= " (state not confirmed: $reason)";
	}
	else {
		$speech .= ' (state read back)';
	}

	my $first = $applied[0];
	my %result = (
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => $assumed,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		method       => 'POST',
		path         => $first->{'path'},
		url          => $first->{'url'},
		code         => $first->{'code'},
		status       => $first->{'status'},
		driver       => 'network',
		protocol     => 'yamaha',
		vendor       => 'yamaha',
		zone         => $zone,
		capabilities => [ map { { %{ $_ } } } @applied ],
		readback     => $readback->{'ok'}
			? { ok => 1 }
			: { ok => 0, error => $readback->{'error'} },
		speech       => $speech,
	);
	$result{'readback'}{'code'} = $readback->{'code'} if defined $readback->{'code'};
	$result{'state'} = $readback->{'state'} if $readback->{'ok'};
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	return \%result;
}

# ------------------------------------------------------- Denon / Marantz IP
#
# A network device whose `protocol` is `denon` or `marantz` speaks Denon's HTTP
# IP control API: GET /goform/form<Zone>_<Zone>Xml.xml reads the zone status and
# GET /<Zone>/index.put.asp?cmd0=... writes one value, then the adapter reads the
# status back to confirm it. It keeps the driver contract: capabilities only, a
# validated zone, a closed set of cmd0 shapes, and an honest assumed result when
# the device does not confirm.

sub _denon_base {
	my ($device) = @_;
	my %copy = %{ $device };
	$copy{'protocol'} = 'http';
	return _network_base(\%copy);
}

sub _denon_range {
	my ($device) = @_;
	my $min = _text($device->{'volume_db_min'});
	my $max = _text($device->{'volume_db_max'});
	$min = $DENON_DB_FLOOR unless length $min;
	$max = 0 unless length $max;
	for my $pair ( [ 'volume_db_min', $min ], [ 'volume_db_max', $max ] ) {
		my ($name, $value) = @{ $pair };
		return { error => "names an invalid $name '$value'" }
			unless $value =~ /^-?\d+(?:\.\d+)?$/;
	}
	$min += 0;
	$max += 0;
	return { error => "names an unsafe volume mapping ($min dB to $max dB)" }
		unless $max > $min;
	return { error => "names an unsafe volume mapping ($min dB to $max dB): "
			. "Denon volume is $DENON_DB_FLOOR.0 to +$DENON_DB_CEIL.0 dB" }
		unless $min >= $DENON_DB_FLOOR && $max <= $DENON_DB_CEIL;
	return { min => $min, max => $max };
}

sub _denon_input {
	my ($device, $value) = @_;
	my $key = _key($value);
	return '' unless length $key;
	my $map = $device->{'input_map'};
	if (ref $map eq 'HASH') {
		for my $raw ( sort keys %{ $map } ) {
			next if ref $raw;
			next unless _key($raw) eq $key;
			my $mapped = $map->{$raw};
			next if ref $mapped;
			my $name = _text($mapped);
			return $name if length $name;
		}
	}
	return $DENON_INPUT{$key} // '';
}

sub _denon_status_path {
	my ($zone) = @_;
	return "/goform/form${zone}_${zone}Xml.xml";
}

sub _denon_write_path {
	my ($zone) = @_;
	return "/$zone/index.put.asp";
}

sub _denon_parse_status {
	my ($xml, $min, $max) = @_;
	$xml = '' if !defined $xml || ref $xml;
	return { error => 'the Denon device answered no status body' }
		unless length $xml;

	my $read = sub {
		my ($tag) = @_;
		my ($raw) = $xml =~ m{<$tag\b[^>]*>\s*<value\b[^>]*>\s*([^<]*?)\s*</value>}si;
		if (!defined $raw) {
			($raw) = $xml =~ m{<$tag\b[^>]*>\s*([^<]*?)\s*</$tag>}si;
		}
		return defined $raw ? _text($raw) : undef;
	};

	my $power_raw = $read->('Power');
	return { error => 'the Denon status carries no Power value' }
		unless defined $power_raw && length $power_raw;
	my $power = _yamaha_switch($power_raw);
	return { error => "the Denon status carries an unknown Power value '$power_raw'" }
		unless length $power;
	my %state = ( power => $power );

	my $input = $read->('InputFuncSelect');
	$state{'input'} = $input if defined $input && length $input;
	my $sound_mode = $read->('SoundMode');
	$state{'sound_mode'} = $sound_mode if defined $sound_mode && length $sound_mode;
	my $mute_raw = $read->('Mute');
	if (defined $mute_raw && length $mute_raw) {
		my $mute = _yamaha_switch($mute_raw);
		return { error => "the Denon status carries an unknown Mute value '$mute_raw'" }
			unless length $mute;
		$state{'mute'} = $mute;
	}

	my $vol_raw = $read->('MasterVolume');
	if (defined $vol_raw && length $vol_raw) {
		my $text = $vol_raw;
		$text =~ s/\s*dB\s*\z//i;
		$text =~ s/^\s+|\s+\z//g;
		if ($text =~ /^-?\d+(?:\.\d+)?$/) {
			$state{'volume_db'} = $text + 0;
			my $pct = _yamaha_volume_pct($state{'volume_db'}, $min, $max);
			$state{'volume'} = $pct if defined $pct;
		}
	}
	return { state => \%state };
}

sub _denon_read {
	my ($base, $zone, $min, $max) = @_;
	my $path = _denon_status_path($zone);
	my $url = $base . $path;
	my $reply = _http_request('GET', $url);
	my %answer = ( method => 'GET', path => $path, url => $url );
	unless (ref $reply eq 'HASH') {
		$answer{'error'} = 'the Denon status request did not answer';
		return \%answer;
	}
	my $code = $reply->{'status'};
	$code = $reply->{'code'} unless defined $code;
	$answer{'code'} = $code if defined $code;
	$answer{'status'} = $code if defined $code;
	unless ($reply->{'ok'}) {
		$answer{'error'} = _text($reply->{'error'}) || 'the Denon status request failed';
		return \%answer;
	}
	my $parsed = _denon_parse_status($reply->{'body'}, $min, $max);
	if (my $error = $parsed->{'error'}) {
		$answer{'error'} = $error;
		return \%answer;
	}
	$answer{'ok'} = 1;
	$answer{'state'} = $parsed->{'state'};
	return \%answer;
}

sub _denon_state_speech {
	my ($state) = @_;
	return 'no readable state' unless ref $state eq 'HASH';
	my @parts;
	push @parts, "power $state->{'power'}" if defined $state->{'power'};
	push @parts, "input $state->{'input'}" if defined $state->{'input'};
	push @parts, "mode $state->{'sound_mode'}" if defined $state->{'sound_mode'};
	push @parts, "mute $state->{'mute'}" if defined $state->{'mute'};
	push @parts, "volume $state->{'volume'}" if defined $state->{'volume'};
	return @parts ? join(', ', @parts) : 'no readable state';
}

sub _denon_confirm {
	my ($readback, $applied) = @_;
	unless (ref $readback eq 'HASH' && $readback->{'ok'}) {
		my $error = ref $readback eq 'HASH' ? _text($readback->{'error'}) : '';
		$error = 'no answer' unless length $error;
		return (1, "state not confirmed: the status read failed ($error)");
	}
	my $state = $readback->{'state'};
	my @wrong;
	for my $write ( @{ $applied } ) {
		my $capability = $write->{'capability'};
		my $expected = $write->{'denon'};
		if ($capability eq 'power') {
			my $seen = defined $state->{'power'} ? $state->{'power'} : 'unknown';
			push @wrong, "power is '$seen', not '$expected'"
				unless defined $state->{'power'} && $state->{'power'} eq $expected;
		}
		elsif ($capability eq 'input') {
			my $seen = defined $state->{'input'} ? $state->{'input'} : 'unknown';
			push @wrong, "input is '$seen', not '$expected'"
				unless defined $state->{'input'} && lc $state->{'input'} eq lc $expected;
		}
		elsif ($capability eq 'mute') {
			my $seen = defined $state->{'mute'} ? $state->{'mute'} : 'unknown';
			push @wrong, "mute is '$seen', not '$expected'"
				unless defined $state->{'mute'} && $state->{'mute'} eq $expected;
		}
		elsif ($capability eq 'volume') {
			my $seen = defined $state->{'volume'} ? $state->{'volume'} : 'unknown';
			push @wrong, "volume is '$seen', not '$expected'"
				unless defined $state->{'volume'} && abs($state->{'volume'} - $expected) <= 1;
		}
		elsif ($capability eq 'mode') {
			my $seen = defined $state->{'sound_mode'} ? $state->{'sound_mode'} : '';
			if (!length $seen) {
				push @wrong, 'the status did not report a sound mode';
			}
			elsif (lc $seen ne lc $expected) {
				push @wrong, "the sound mode is '$seen', not '$expected'";
			}
		}
	}
	return (0, '') unless @wrong;
	return (1, 'state not confirmed: ' . join('; ', @wrong));
}

sub _denon_fail {
	my ($type, $stored_name, $capability, $value, $applied_count, $error, $protocol) = @_;
	$protocol = 'denon' unless defined $protocol && length $protocol;
	my $result = _fail($type, $stored_name, $capability, $value, '',
		$applied_count, $error, 'network');
	$result->{'protocol'} = $protocol;
	$result->{'vendor'} = $protocol;
	return $result;
}

# One Denon/Marantz IP step. `address` is the receiver's host (or URL); `port`
# defaults to 80 through the http scheme; `zone` defaults to MainZone. A write is
# one GET to /<Zone>/index.put.asp?cmd0=...; after the writes the adapter GETs
# the zone status and compares it. An explicit `status` capability reads only.
sub _denon_step {
	my ($type, $device, $step) = @_;
	my $stored_name = _text($device->{'name'});
	my $protocol = lc _text($device->{'protocol'});
	$protocol = 'marantz' if $protocol eq 'marantz';
	$protocol = 'denon' unless $protocol eq 'marantz';

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _denon_fail($type, $stored_name, '', '', undef,
		'the step names no capability', $protocol)
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	my $needs_volume = 0;
	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		$needs_volume = 1 if $capability eq 'volume' || $capability eq 'status';
	}
	my $range = $needs_volume
		? _denon_range($device)
		: { min => $DENON_DB_FLOOR, max => 0 };
	if (my $error = $range->{'error'}) {
		my %result = %{ _denon_fail($type, $stored_name, '', '', undef,
			"device '$stored_name' $error", $protocol) };
		$result{'unsupported'} = 1;
		return \%result;
	}
	my ($min, $max) = ( $range->{'min'}, $range->{'max'} );

	my $zone = _text($device->{'zone'});
	$zone = 'MainZone' unless length $zone;
	unless ($zone =~ /^[A-Za-z][A-Za-z0-9_]*$/) {
		return _denon_fail($type, $stored_name, '', '', undef,
			"device '$stored_name' names an invalid zone '$zone'", $protocol);
	}

	my $built = _denon_base($device);
	if (my $error = $built->{'error'}) {
		return _denon_fail($type, $stored_name, '', '', undef,
			"device '$stored_name' $error", $protocol);
	}
	my $base = $built->{'base'};
	$base =~ s{/+\z}{};
	my $write_path = _denon_write_path($zone);

	my @applied;
	my $want_status = 0;

	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;
		my $value = _text($set->{$raw_cap});
		unless ($declared{$capability}) {
			return _denon_fail($type, $stored_name, $capability, $value,
				scalar @applied,
				"device '$stored_name' does not declare capability '$capability'", $protocol);
		}
		if ($capability eq 'status') {
			$want_status = 1;
			next;
		}

		my ($cmd0, $denon_value);
		if ($capability eq 'power') {
			my $switch = _yamaha_switch($value);
			unless (length $switch) {
				return _denon_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Denon driver does not understand power '$value' on '$stored_name'", $protocol);
			}
			$denon_value = $switch;
			$cmd0 = 'PutZone_OnOff%2F' . ($switch eq 'on' ? 'ON' : 'OFF');
		}
		elsif ($capability eq 'input') {
			my $source = _denon_input($device, $value);
			unless (length $source) {
				my %result = %{ _denon_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Denon driver has no safe mapping for input '$value' on '$stored_name'; "
						. 'name it in the device input_map', $protocol) };
				$result{'unsupported'} = 1;
				return \%result;
			}
			$denon_value = $source;
			$cmd0 = 'PutZone_InputFunction%2F' . _url_value($source);
		}
		elsif ($capability eq 'mute') {
			my $switch = _yamaha_switch($value);
			unless (length $switch) {
				return _denon_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Denon driver does not understand mute '$value' on '$stored_name'", $protocol);
			}
			$denon_value = $switch;
			$cmd0 = 'PutVolumeMute%2F' . ($switch eq 'on' ? 'ON' : 'OFF');
		}
		elsif ($capability eq 'volume') {
			my $mapped = _yamaha_volume($value, $min, $max);
			if (my $error = $mapped->{'error'}) {
				return _denon_fail($type, $stored_name, $capability, $value,
					scalar @applied, $error, $protocol);
			}
			$denon_value = $mapped->{'pct'};
			$cmd0 = 'PutMasterVolumeSet%2F' . _url_value($mapped->{'text'});
		}
		elsif ($capability eq 'mode') {
			my $mode = _text($value);
			unless (length $mode) {
				return _denon_fail($type, $stored_name, $capability, $value,
					scalar @applied,
					"the Denon driver needs a sound mode for mode on '$stored_name'", $protocol);
			}
			$denon_value = $mode;
			$cmd0 = 'PutSoundMode%2F' . _url_value($mode);
		}
		else {
			my %result = %{ _denon_fail($type, $stored_name, $capability, $value,
				scalar @applied,
				"the Denon driver does not implement capability '$capability' on '$stored_name'", $protocol) };
			$result{'unsupported'} = 1;
			return \%result;
		}

		my $url = $base . $write_path . '?cmd0=' . $cmd0;
		my $reply = _http_request('GET', $url);
		unless (ref $reply eq 'HASH') {
			return _denon_fail($type, $stored_name, $capability, $value,
				scalar @applied, 'the Denon request did not answer', $protocol);
		}
		my $code = $reply->{'status'};
		$code = $reply->{'code'} unless defined $code;
		unless ($reply->{'ok'}) {
			my %result = %{ _denon_fail($type, $stored_name, $capability, $value,
				scalar @applied,
				_text($reply->{'error'}) || "the Denon device '$stored_name' refused to set $capability", $protocol) };
			$result{'method'} = 'GET';
			$result{'path'} = $write_path;
			$result{'url'} = $url;
			$result{'code'} = $code if defined $code;
			$result{'status'} = $code if defined $code;
			return \%result;
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			denon      => $denon_value,
			method     => 'GET',
			path       => $write_path,
			url        => $url,
			code       => defined $code ? $code : 0,
			status     => defined $code ? $code : 0,
		};
	}

	unless (@applied || $want_status) {
		return _denon_fail($type, $stored_name, '', '', undef,
			'the step names no capability', $protocol);
	}

	my $readback = _denon_read($base, $zone, $min, $max);

	unless (@applied) {
		unless ($readback->{'ok'}) {
			my %result = %{ _denon_fail($type, $stored_name, 'status', '', undef,
				$readback->{'error'}, $protocol) };
			for my $field (qw(method path url code status)) {
				$result{$field} = $readback->{$field} if defined $readback->{$field};
			}
			return \%result;
		}
		my $speech = "read '$stored_name' through Denon IP control: "
			. _denon_state_speech($readback->{'state'});
		my %result = (
			type       => 'device',
			step_type  => $type,
			ok         => 1,
			applied    => 0,
			assumed    => 0,
			skipped    => 0,
			device     => $stored_name,
			capability => 'status',
			value      => '',
			driver     => 'network',
			protocol   => $protocol,
			vendor     => $protocol,
			zone       => $zone,
			read       => 1,
			state      => $readback->{'state'},
			readback   => { ok => 1 },
			speech     => $speech,
		);
		$result{'readback'}{'code'} = $readback->{'code'} if defined $readback->{'code'};
		$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
		return \%result;
	}

	my ($assumed, $why) = _denon_confirm($readback, \@applied);

	my @phrase = map {
		$_->{'capability'} eq 'input'  ? "input $_->{'value'}"
			: $_->{'capability'} eq 'volume' ? "volume to $_->{'value'}"
			: $_->{'capability'} eq 'mute'   ? "mute $_->{'value'}"
			: $_->{'capability'} eq 'mode'   ? "sound mode $_->{'value'}"
			: "power $_->{'value'}"
	} @applied;
	my $speech = "set '$stored_name' " . join(', ', @phrase) . ' through Denon IP control';
	if ($assumed) {
		my $reason = $why;
		$reason =~ s/^state not confirmed:\s*//;
		$speech .= " (state not confirmed: $reason)";
	}
	else {
		$speech .= ' (state read back)';
	}

	my $first = $applied[0];
	my %result = (
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => $assumed,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		method       => 'GET',
		path         => $first->{'path'},
		url          => $first->{'url'},
		code         => $first->{'code'},
		status       => $first->{'status'},
		driver       => 'network',
		protocol     => $protocol,
		vendor       => $protocol,
		zone         => $zone,
		capabilities => [ map { { %{ $_ } } } @applied ],
		readback     => $readback->{'ok'}
			? { ok => 1 }
			: { ok => 0, error => $readback->{'error'} },
		speech       => $speech,
	);
	$result{'readback'}{'code'} = $readback->{'code'} if defined $readback->{'code'};
	$result{'state'} = $readback->{'state'} if $readback->{'ok'};
	$result{'host'} = _text($device->{'host'}) if length _text($device->{'host'});
	return \%result;
}

# ------------------------------------------------------ state readback (job 00000204)
#
# A two-way receiver (Yamaha YXC or Denon/Marantz IP) answers its current
# state. `stage_device_state` reads it without writing, and
# `stage_state_matches` compares a step's requested capability values with that
# state so the runner can skip a step that is already correct.
sub stage_device_state {
	my ($device) = @_;
	$device = {} unless ref $device eq 'HASH';
	my $protocol = lc _text($device->{'protocol'});
	unless ($protocol eq 'yamaha' || $protocol eq 'denon' || $protocol eq 'marantz') {
		return { 'ok' => 0, 'error' => 'the device has no state readback' };
	}
	my $base = $protocol eq 'yamaha' ? _yamaha_base($device) : _denon_base($device);
	return { 'ok' => 0, 'error' => $base->{'error'}, 'protocol' => $protocol }
		if $base->{'error'};
	my $range = $protocol eq 'yamaha' ? _yamaha_range($device) : _denon_range($device);
	return { 'ok' => 0, 'error' => $range->{'error'}, 'protocol' => $protocol }
		if $range->{'error'};
	my $zone = _text($device->{'zone'}) || ($protocol eq 'yamaha' ? 'Main_Zone' : 'MainZone');
	my $read = $protocol eq 'yamaha'
		? _yamaha_read($base->{'base'}, $zone, $range->{'min'}, $range->{'max'})
		: _denon_read($base->{'base'}, $zone, $range->{'min'}, $range->{'max'});
	unless (ref $read eq 'HASH' && $read->{'ok'}) {
		return {
			'ok'       => 0,
			'protocol' => $protocol,
			'error'    => _text($read->{'error'}) || 'no state readback',
		};
	}
	return {
		'ok'       => 1,
		'protocol' => $protocol,
		'zone'     => $zone,
		'state'    => $read->{'state'},
	};
}

sub _state_switch {
	my ($value) = @_;
	my $word = lc _text($value);
	return '' unless length $word;
	return 'on'  if $word =~ /^(?:on|true|yes|1)$/;
	return 'off' if $word =~ /^(?:off|standby|stand-by|false|no|0)$/;
	return $word;
}

# Whether every requested capability in `$set` already matches the receiver
# `$state`. Unknown capabilities never match, so the step is applied normally.
sub stage_state_matches {
	my ($state, $set) = @_;
	return 0 unless ref $state eq 'HASH' && ref $set eq 'HASH';
	my @keys = grep { !ref $set->{$_} } keys %{ $set };
	return 0 unless @keys;
	for my $raw (@keys) {
		my $capability = _key($raw);
		my $want = _text($set->{$raw});
		my $have;
		if ($capability eq 'power' || $capability eq 'state' || $capability eq 'output') {
			$have = $state->{'power'};
			return 0 unless defined $have && _state_switch($want) eq _state_switch($have);
		}
		elsif ($capability eq 'input' || $capability eq 'source') {
			$have = $state->{'input'};
			return 0 unless defined $have && _key($want) eq _key($have);
		}
		elsif ($capability eq 'mute') {
			$have = $state->{'mute'};
			return 0 unless defined $have && _state_switch($want) eq _state_switch($have);
		}
		elsif ($capability eq 'volume') {
			$have = $state->{'volume'};
			return 0 unless defined $have && $want =~ /^-?\d+(?:\.\d+)?$/;
			return 0 unless abs(($have + 0) - ($want + 0)) < 0.5;
		}
		elsif ($capability eq 'mode' || $capability eq 'sound_mode') {
			$have = defined $state->{'sound_mode'} ? $state->{'sound_mode'} : $state->{'mode'};
			return 0 unless defined $have && _key($want) eq _key($have);
		}
		else {
			return 0;
		}
	}
	return 1;
}

# Apply one step. The signature is fixed for the resolver:
#   stage_apply_step($c, $step, $opts)
# `$opts` may carry `room` to narrow the device lookup. The return shape is the
# per-step result the runner records and the console/Guide speak.
sub stage_apply_step {
	my ($c, $step, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$step = {} unless ref $step eq 'HASH';

	my $type = lc _text($step->{'type'});
	$type = 'device' unless length $type;
	if (!$STEP_TYPE{$type}) {
		my $error = "unsupported step type '$type'";
		return {
			type => 'device', step_type => $type, ok => 0, applied => 0,
			skipped => 0, unsupported => 1, error => $error, speech => $error,
		};
	}

	my $name = _text($step->{'device'});
	return _fail($type, '', '', '', '', undef, 'the step names no device')
		unless length $name;

	my $room = _text($step->{'room'});
	$room = _text($opts->{'room'}) unless length $room;
	my $device = JawnOS::Stage::Devices::stage_device_get($name, $room);
	unless ($device) {
		my $error = length $room
			? "no device named '$name' in '$room'"
			: "no device named '$name'";
		return _fail($type, $name, '', '', '', undef, $error);
	}

	my $stored_name = _text($device->{'name'});
	my $driver = _driver_key($device->{'driver'});
	$driver = 'ir' unless length $driver;
	if ($driver eq 'network') {
		my $receiver = _receiver_mode($device, $step, $opts);
		if (ref $receiver eq 'HASH' && $receiver->{'error'}) {
			return _fail($type, $stored_name, 'mode', '', '', undef,
				$receiver->{'error'}, 'network');
		}
		my $effective = (ref $receiver eq 'HASH' && $receiver->{'step'})
			? $receiver->{'step'} : $step;
		my $protocol = lc _text($device->{'protocol'});
		my $result = $protocol eq 'yamaha'
			? _yamaha_step($type, $device, $effective)
			: ($protocol eq 'denon' || $protocol eq 'marantz')
				? _denon_step($type, $device, $effective)
			: _network_step($type, $device, $effective);
		if (ref $receiver eq 'HASH' && $receiver->{'step'}) {
			$result->{'value'} = $receiver->{'mode'};
			$result->{'dsp'} = 'receiver';
			$result->{'mode'} = $receiver->{'mode'};
			$result->{'preset'} = $receiver->{'preset'};
		}
		return $result;
	}
	return _sound_step($type, $device, $step, $opts) if $driver eq 'sound';
	return _video_step($type, $device, $step, $opts) if $driver eq 'video';
	return _pin_step($type, $device, $step)
		if $driver eq 'pin' || $driver eq 'relay' || $driver eq 'light' || $driver eq 'pwm';
	if ($driver ne 'ir') {
		my $error = "the '$driver' driver is not implemented";
		return {
			type => 'device', step_type => $type, ok => 0, applied => 0,
			skipped => 0, unsupported => 1, device => $stored_name,
			driver => $driver, error => $error, speech => $error,
		};
	}

	my $set = ref $step->{'set'} eq 'HASH' ? $step->{'set'} : {};
	my @keys = sort keys %{ $set };
	return _fail($type, $stored_name, '', '', '', undef, 'the step names no capability')
		unless @keys;

	my %declared = map { _key($_) => 1 }
		grep { !ref $_ }
		@{ ref $device->{'capabilities'} eq 'ARRAY' ? $device->{'capabilities'} : [] };

	# A watch is an emitter with an HTTP relay, not a board socket: its record
	# names a LAN address and the relay port (3000 by default), and a learned
	# remote is replayed over that route. Stage::Remote discovers a watch the same
	# way (an `ir-blaster` kind or a watch host), so the Remote pill and a scene
	# step dial the same endpoint. A Pico keeps its `address` as the board chip id,
	# so only a watch hands `address`/`port` to remote_send() as a target.
	my $host = _text($device->{'host'});
	my $is_watch = _text($device->{'edt'}) eq 'watch'
		|| lc(_text($device->{'kind'})) eq 'ir-blaster'
		|| $host =~ /watch/i;
	my $edt = _text($device->{'edt'}) || ($is_watch ? 'watch' : 'microcontroller');
	my $chip_id = _text($device->{'chip_id'}) || _text($device->{'address'});
	my $address = $is_watch ? _text($device->{'address'}) : '';
	my $port = $is_watch ? _text($device->{'port'}) : '';
	my $relay_host = $is_watch ? _text($device->{'relay_host'}) : '';
	# The relay's default port is 3000 unless the record names one, or the address
	# already carries `host:port` (remote_send_http splits it there).
	if ($is_watch && !length $port && length $address) {
		my $authority = $address;
		$authority =~ s{^https?://}{}i;
		$authority =~ s{/.*\z}{};
		$port = '3000' unless $authority =~ /:\d+\z/;
	}
	my @applied;

	for my $raw_cap (@keys) {
		my $capability = _key($raw_cap);
		next unless length $capability;

		unless ($declared{$capability}) {
			return _fail($type, $stored_name, $capability, _text($set->{$raw_cap}), '',
				scalar @applied, "device '$stored_name' does not declare capability '$capability'");
		}

		my $value = _text($set->{$raw_cap});
		my $remote = _learned_remote($device, $capability, $value);
		unless (length $remote) {
			return _fail($type, $stored_name, $capability, $value, '',
				scalar @applied, "no learned remote for capability '$capability' on device '$stored_name'");
		}

		unless (length $chip_id) {
			my $error = $is_watch
				? "device '$stored_name' names no address or chip id for the IR driver"
				: "device '$stored_name' names no board chip for the IR driver";
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, $error);
		}

		my %request = (
			edt     => $edt,
			chip_id => $chip_id,
			name    => $remote,
		);
		# Only a watch names a LAN target; a bare chip id stays on the socket road.
		if (length $address) {
			$request{'address'} = $address;
			$request{'port'} = $port if length $port;
		}
		# When the watch is paired to a phone, the phone's bridge carries the
		# same message; the peer is named on the device record.
		$request{'relay_host'} = $relay_host if length $relay_host;
		my $reply = eval { &subs::remote_send(\%request) };
		if ($@) {
			my $error = "the IR sender failed: $@";
			$error =~ s/\s+\z//;
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, $error);
		}
		unless (ref $reply eq 'HASH') {
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, 'the IR sender did not answer');
		}
		unless ($reply->{'ok'}) {
			my $error = _text($reply->{'error'}) || "the IR sender refused '$remote'";
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, $error);
		}
		unless ($reply->{'sent'}) {
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, "the remote '$remote' was not sent");
		}

		push @applied, {
			capability => $capability,
			value      => $value,
			remote     => $remote,
		};
	}

	my $first = $applied[0];
	my $speech = @applied == 1
		? "sent '$first->{'remote'}' to '$stored_name' (one-way, so assumed)"
		: 'sent ' . join(', ', map { "'$_->{'remote'}'" } @applied)
			. " to '$stored_name' (one-way, so assumed)";

	return {
		type         => 'device',
		step_type    => $type,
		ok           => 1,
		applied      => scalar @applied,
		assumed      => 1,
		skipped      => 0,
		device       => $stored_name,
		capability   => $first->{'capability'},
		value        => $first->{'value'},
		remote       => $first->{'remote'},
		capabilities => [ @applied ],
		driver       => 'ir',
		host         => _text($device->{'host'}),
		chip_id      => $chip_id,
		speech       => $speech,
	};
}

1;
