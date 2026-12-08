package JawnOS::Stage::Driver;

# Stage's closed driver contract and its real drivers: IR, sound and network.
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
#
# IR is one-way: a successful send is reported as applied => 1 and assumed => 1.
# The driver never claims the device reached the requested state. Sound is
# two-way: a successful write is applied => 1 and assumed => 0. Network has a
# 2xx answer but no state readback yet, so it is applied => 1 and assumed => 1.
# A missing device, an undeclared capability, a missing address or a writer that
# refused returns ok => 0 with a named error.
#
# Only the IR, sound and network drivers are implemented. A device may be
# registered with pin, relay, PWM, music, video, light or CEC, but a step that
# reaches one of those returns unsupported rather than pretending to run it.
# The driver name is the closed vocabulary; a new protocol is code and follows
# the proposal path, not a scene write.

use strict;
use warnings;

require JawnOS::Stage::Devices;

my %STEP_TYPE = map { $_ => 1 } qw(device ir pin);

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

# One sound step. The device's `address` is the Sound output id (or input id
# when `sound_kind` is input). Volume and mute go through Sound's own writers;
# a mode is recorded but not mapped to a DSP preset yet.
sub _sound_step {
	my ($type, $device, $step) = @_;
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

	my (@applied, @recorded);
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

	my $stored_name = _text($device->{'name'}) || $name;
	my $driver = _driver_key($device->{'driver'});
	$driver = 'ir' unless length $driver;
	return _network_step($type, $device, $step) if $driver eq 'network';
	return _sound_step($type, $device, $step) if $driver eq 'sound';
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

	my $edt = _text($device->{'edt'}) || 'microcontroller';
	my $chip_id = _text($device->{'chip_id'}) || _text($device->{'address'});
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
			return _fail($type, $stored_name, $capability, $value, $remote,
				scalar @applied, "device '$stored_name' names no board chip for the IR driver");
		}

		my $reply = eval {
			&subs::remote_send({
				edt     => $edt,
				chip_id => $chip_id,
				name    => $remote,
			});
		};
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
