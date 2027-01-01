package subs;

# Accessibility settings, kept per machine in the JawnOS settings blob at
# app __president, setting accessibility, keyed by signatorial. The phone's
# Android accessibility service is the source of truth for this machine and is
# reached through the device bridge; other machines keep their settings here
# until their own service arrives (Linux later). The JSON shape is the same one
# the Android service reads:
#   { enabled, paused, capture_text, screenshot_fallback, redact_fields,
#     debounce_ms, max_nodes, keep_snapshots, retention_minutes, audit_keep,
#     blocked_packages => [ package ], read_aloud,
#     apps => [ { package, label, mode, account } ] }
# `read_aloud` is the assistive opt-in kept on the server side; older Android
# services ignore it and the server preserves it when merging their config.
# Assistive layout prefs (text size, contrast, reduced motion) are ordinary
# per-device misc settings, read here so the pill and the Manager layout agree.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Mojo::JSON qw(decode_json encode_json);

our $accessibility_app = '__president';
our $accessibility_setting = 'accessibility';

sub accessibility_modes {
	return qw(ledger transcript selection probe);
}

# The defaults the Android service and Linux service agree on.
sub accessibility_defaults {
	return {
		enabled             => Mojo::JSON::true(),
		paused              => Mojo::JSON::false(),
		capture_text        => Mojo::JSON::true(),
		screenshot_fallback => Mojo::JSON::false(),
		redact_fields       => Mojo::JSON::true(),
		debounce_ms         => 600,
		max_nodes           => 400,
		keep_snapshots      => 10,
		retention_minutes   => 0,
		audit_keep          => 50,
		blocked_packages    => [],
		read_aloud          => Mojo::JSON::false(),
		apps                => [],
	};
}

sub _accessibility_bool($value, $default) {
	if (ref $value) {
		my $on = eval { $value ? 1 : 0 } ? 1 : 0;
		return $on ? Mojo::JSON::true() : Mojo::JSON::false();
	}
	return $default ? Mojo::JSON::true() : Mojo::JSON::false() unless defined $value;
	my $word = lc($value);
	$word =~ s/^\s+|\s+$//g;
	return Mojo::JSON::true()  if $word =~ /^(?:1|true|yes|on)$/;
	return Mojo::JSON::false() if $word =~ /^(?:0|false|no|off|)$/;
	return $default ? Mojo::JSON::true() : Mojo::JSON::false();
}

sub _accessibility_int($value, $default, $min, $max) {
	return $default unless defined $value && !ref $value && $value =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	my $n = int($value + 0);
	$n = $min if defined $min && $n < $min;
	$n = $max if defined $max && $n > $max;
	return $n;
}

# Merge the defaults over the stored JSON and sanitize the fields the service
# reads. Accepts a hashref, JSON text, or nothing. Unknown fields are dropped so
# a later service version can add one without old machines rewriting it wrongly.
sub accessibility_config_normalize($raw) {
	my $data = $raw;
	if (!ref $data) {
		$data = eval { decode_json($data // '') } || {};
	}
	$data = {} unless ref $data eq 'HASH';
	my %allowed_mode = map { $_ => 1 } accessibility_modes();
	my (@blocked, %seen_blocked);
	if (ref $data->{'blocked_packages'} eq 'ARRAY') {
		foreach my $item ( @{ $data->{'blocked_packages'} } ) {
			next if ref $item;
			my $package = defined $item ? $item : '';
			$package =~ s/^\s+|\s+$//g;
			$package =~ s/[\x00-\x1f]//g;
			next if $package eq '';
			$package = substr($package, 0, 200);
			next if $seen_blocked{$package}++;
			push @blocked, $package;
			last if scalar @blocked >= 200;
		}
	}
	my (@apps, %seen);
	if (ref $data->{'apps'} eq 'ARRAY') {
		foreach my $app ( @{ $data->{'apps'} } ) {
			next unless ref $app eq 'HASH';
			my $package = defined $app->{'package'} && !ref $app->{'package'} ? $app->{'package'} : '';
			$package =~ s/^\s+|\s+$//g;
			$package =~ s/[\x00-\x1f]//g;
			next if $package eq '';
			$package = substr($package, 0, 200);
			next if $seen{$package}++;
			my $label = defined $app->{'label'} && !ref $app->{'label'} ? $app->{'label'} : '';
			$label =~ s/^\s+|\s+$//g;
			$label = $package if $label eq '';
			$label = substr($label, 0, 200);
			my $mode = defined $app->{'mode'} && !ref $app->{'mode'} ? lc($app->{'mode'}) : '';
			$mode =~ s/^\s+|\s+$//g;
			$mode = 'ledger' unless $allowed_mode{$mode};
			my $account = defined $app->{'account'} && !ref $app->{'account'} ? $app->{'account'} : '';
			$account =~ s/^\s+|\s+$//g;
			$account =~ s/[\x00-\x1f]//g;
			$account = substr($account, 0, 200);
			push @apps, { package => $package, label => $label, mode => $mode, account => $account };
		}
	}
	return {
		enabled             => _accessibility_bool($data->{'enabled'}, 1),
		paused              => _accessibility_bool($data->{'paused'}, 0),
		capture_text        => _accessibility_bool($data->{'capture_text'}, 1),
		screenshot_fallback => _accessibility_bool($data->{'screenshot_fallback'}, 0),
		redact_fields       => _accessibility_bool($data->{'redact_fields'}, 1),
		debounce_ms         => _accessibility_int($data->{'debounce_ms'}, 600, 100, 10000),
		max_nodes           => _accessibility_int($data->{'max_nodes'}, 400, 50, 2000),
		keep_snapshots      => _accessibility_int($data->{'keep_snapshots'}, 10, 1, 100),
		retention_minutes   => _accessibility_int($data->{'retention_minutes'}, 0, 0, 10080),
		audit_keep          => _accessibility_int($data->{'audit_keep'}, 50, 1, 500),
		blocked_packages    => \@blocked,
		read_aloud          => _accessibility_bool($data->{'read_aloud'}, 0),
		apps                => \@apps,
	};
}

# Merge the service's answer over the manager's stored copy. The service owns how
# capture runs, but an older Android build may not know a field added later and
# answers with an empty list, which would erase what the manager just saved. When
# the service reports no apps or blocked packages, keep the stored list; when it
# reports any, its answer wins. Read aloud stays the manager-side opt-in it always
# was, because the service does not own it.
sub accessibility_config_merge($stored, $service) {
	my $stored_norm = accessibility_config_normalize($stored);
	my $service_norm = accessibility_config_normalize($service);
	$service_norm->{'read_aloud'} = $stored_norm->{'read_aloud'};
	foreach my $field ( qw(apps blocked_packages) ) {
		my $stored_list = $stored_norm->{$field};
		next unless ref $stored_list eq 'ARRAY' && scalar @{$stored_list};
		my $service_list = $service_norm->{$field};
		$service_norm->{$field} = $stored_list
			unless ref $service_list eq 'ARRAY' && scalar @{$service_list};
	}
	return $service_norm;
}

# --- assistive display preferences -------------------------------------------
# These are Manager-UI preferences (not Android service config): a larger text
# preset that rides the existing --jawnos-font-size/heading/small tokens, a high
# contrast palette and a reduced-motion switch. They are misc settings on the
# machine's own row, like cursor_size and ui_zoom, so the layout and pill read the
# same answer.

sub accessibility_assist_defaults {
	return {
		text_size      => 'normal',
		contrast       => 'off',
		reduced_motion => 'off',
	};
}

sub accessibility_assist_normalize($raw) {
	my $data = $raw;
	if (!ref $data) {
		$data = eval { decode_json($data // '') } || {};
	}
	$data = {} unless ref $data eq 'HASH';
	my $text = defined $data->{'text_size'} && !ref $data->{'text_size'}
		? lc($data->{'text_size'}) : '';
	$text =~ s/^\s+|\s+$//g;
	$text = 'normal' unless $text eq 'large' || $text eq 'larger';
	my $contrast = defined $data->{'contrast'} && !ref $data->{'contrast'}
		? lc($data->{'contrast'}) : '';
	$contrast =~ s/^\s+|\s+$//g;
	$contrast = $contrast eq 'high' ? 'high' : 'off';
	my $motion = defined $data->{'reduced_motion'} && !ref $data->{'reduced_motion'}
		? lc($data->{'reduced_motion'}) : '';
	$motion =~ s/^\s+|\s+$//g;
	$motion = ($motion eq 'on' || $motion eq '1' || $motion eq 'true' || $motion eq 'yes') ? 'on' : 'off';
	return {
		text_size      => $text,
		contrast       => $contrast,
		reduced_motion => $motion,
	};
}

sub accessibility_assist_for($device) {
	my $text = eval { &subs::misc_setting('assist_text_size', $device) };
	my $contrast = eval { &subs::misc_setting('assist_contrast', $device) };
	my $motion = eval { &subs::misc_setting('assist_reduced_motion', $device) };
	return accessibility_assist_normalize({
		text_size      => $text,
		contrast       => $contrast,
		reduced_motion => $motion,
	});
}

sub accessibility_assist_apply {
	my (%arg) = @_ == 1 && ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	my $device = $arg{'device'} // '';
	return { ok => 0, error => 'bad device' } unless $device =~ /^[0-9a-f]{32}$/i;
	my $assist = accessibility_assist_normalize($arg{'assist'});
	my $stamp = ($arg{'change_time'} // '') =~ /^\s*\d+\s*$/ ? ($arg{'change_time'} + 0) : &rightNow();
	my @rows = (
		[ 'assist_text_size', $assist->{'text_size'} ],
		[ 'assist_contrast', $assist->{'contrast'} ],
		[ 'assist_reduced_motion', $assist->{'reduced_motion'} ],
	);
	foreach my $row ( @rows ) {
		eval {
			&subs::setting_setter({
				app       => 'misc',
				setting   => $row->[0],
				value     => $row->[1],
				device    => $device,
				timestamp => $stamp,
			});
		};
	}
	return {
		ok          => 1,
		device      => $device,
		saved       => $assist,
		assist      => $assist,
		change_time => $stamp,
	};
}

# --- Read aloud (assistive spoken screen text) --------------------------------
# Resolve what to speak: explicit selected/pasted text first, else a recent
# selection snapshot from the phone's accessibility service, else the current
# screen through the same probe the Configure pill uses. The words are spoken
# through the house voice (say_it) and never logged. A missing bridge or empty
# screen returns a clear error instead of pretending. Callers enforce the
# read_aloud opt-in.
our $accessibility_read_aloud_cap = 12000;

sub accessibility_read_aloud_text_clean($raw) {
	my $text = defined $raw && !ref $raw ? $raw : '';
	$text =~ s/\r\n?/\n/g;
	$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
	$text =~ s/^\s+|\s+$//g;
	$text = substr($text, 0, $accessibility_read_aloud_cap) if length($text) > $accessibility_read_aloud_cap;
	return $text;
}

sub accessibility_read_aloud($arg) {
	$arg = {} unless ref $arg eq 'HASH';
	my $text = accessibility_read_aloud_text_clean($arg->{'text'});
	my $source = 'selection';
	my $bridge = $arg->{'bridge'} ? 1 : 0;
	if (!length $text) {
		unless ($bridge) {
			return {
				ok    => 0,
				error => &subs::ui('There is no selected text to read aloud, and this machine has no screen reader bridge.'),
			};
		}
		my $snap = &accessibility_bridge_call('accessibility.snapshot', { mode => 'selection' }, 5);
		if ($snap->{'ok'} && ref $snap->{'result'} eq 'HASH'
			&& $snap->{'result'}->{'found'}
			&& ref $snap->{'result'}->{'snapshot'} eq 'HASH') {
			my $picked = accessibility_read_aloud_text_clean($snap->{'result'}->{'snapshot'}->{'text'});
			$text = $picked if length $picked;
		}
	}
	if (!length $text && $bridge) {
		my $probe = &accessibility_bridge_call('accessibility.probe', { capture_text => 1 }, 8);
		unless ($probe->{'ok'} && ref $probe->{'result'} eq 'HASH') {
			return {
				ok    => 0,
				error => &subs::ui('The Android accessibility service did not answer.'),
			};
		}
		my $result = $probe->{'result'};
		my $connected = ref $result->{'service_connected'}
			? ($result->{'service_connected'} ? 1 : 0)
			: (defined $result->{'service_connected'}
				&& $result->{'service_connected'} =~ /^(?:1|true|yes|on)$/i ? 1 : 0);
		unless ($connected) {
			return {
				ok    => 0,
				error => &subs::ui('The Android accessibility service is not connected. Enable it in Settings > Accessibility.'),
			};
		}
		my $err = defined $result->{'error'} && !ref $result->{'error'} ? $result->{'error'} : '';
		if (length $err) {
			return {
				ok    => 0,
				error => $err eq 'no_active_window'
					? &subs::ui('There is no active window to read aloud.')
					: &subs::ui('The accessibility service could not read the screen.'),
			};
		}
		my $picked = accessibility_read_aloud_text_clean($result->{'text'});
		if (length $picked) {
			$text = $picked;
			$source = 'screen';
		}
	}
	if (!length $text) {
		return {
			ok    => 0,
			error => &subs::ui('There is no selected text or screen text to read aloud.'),
		};
	}
	my $words = scalar( split /\s+/, $text );
	&subs::say_it($text);
	return {
		ok     => 1,
		spoke  => 1,
		source => $source,
		chars  => length($text),
		words  => $words,
	};
}

# The whole per-machine blob, keyed by signatorial. A missing or malformed row
# reads as empty rather than an error.
sub accessibility_blob {
	my $raw = eval { &setting_grabber({ app => $accessibility_app, setting => $accessibility_setting }) };
	return { %{ $raw } } if ref $raw eq 'HASH';
	my $blob = eval { decode_json($raw // '') } || {};
	$blob = {} unless ref $blob eq 'HASH';
	return $blob;
}

# One machine's normalized settings; a machine with no row gets the defaults.
sub accessibility_for($device) {
	my $blob = accessibility_blob();
	my $row = (defined $device && length $device) ? $blob->{$device} : undef;
	return accessibility_config_normalize($row);
}

# Save one machine's settings and return the normalized copy that was stored.
sub accessibility_apply {
	my (%arg) = @_ == 1 && ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	my $device = $arg{'device'} // '';
	return { ok => 0, error => 'bad device' } unless $device =~ /^[0-9a-f]{32}$/i;
	my $config = accessibility_config_normalize($arg{'config'});
	my $now = ($arg{'change_time'} // '') =~ /^\s*\d+\s*$/ ? ($arg{'change_time'} + 0) : &rightNow();
	my $blob = accessibility_blob();
	$blob->{$device} = $config;
	&setting_setter({
		app     => $accessibility_app,
		setting => $accessibility_setting,
		value   => encode_json($blob),
	});
	return {
		ok          => 1,
		device      => $device,
		saved       => $config,
		config      => $config,
		change_time => $now,
	};
}

# One device bridge call, wrapped so an old app, a missing socket or a bridge
# error degrades to a note instead of crashing the Configure page. Returns
# { ok => 1, result => {...} } or { ok => 0, error => 'Android bridge did not answer' }.
sub accessibility_bridge_call($method, $args = undef, $wait = undef) {
	return { ok => 0, error => 'Android bridge did not answer' }
		unless defined $method && length $method;
	my $result = eval { &subs::device_call($method, ref $args eq 'HASH' ? $args : {}, $wait) };
	return { ok => 0, error => 'Android bridge did not answer' } unless ref $result eq 'HASH';
	return { ok => 1, result => $result };
}

# --- Linux AT-SPI2 accessibility service ------------------------------------
# The desktop counterpart to the Android bridge: scripts/accessibility_linux.pl
# reads the focused window's accessible tree through the AT-SPI2 bus and prints
# one JSON object. Run it without a shell, with a timeout and an output cap, so
# a broken bus or missing helper can never hang or crash the Configure panel.
our $accessibility_linux_script = $ENV{'JAWNOS_ACCESSIBILITY_LINUX_SCRIPT'} || 'scripts/accessibility_linux.pl';
our $sensors_linux_script = $ENV{'JAWNOS_SENSORS_LINUX_SCRIPT'} || 'scripts/sensors_linux.pl';
our $accessibility_linux_timeout = 8;
our $accessibility_linux_max_bytes = 131072;

sub accessibility_linux_supported {
	return $^O eq 'linux' ? 1 : 0;
}

# Start one command and read both pipes up to a deadline and a byte cap.
sub accessibility_linux_capture($argv, $timeout = undef, $max_bytes = undef) {
	$argv = [] unless ref $argv eq 'ARRAY';
	$timeout = $accessibility_linux_timeout unless defined $timeout && $timeout > 0;
	$max_bytes = $accessibility_linux_max_bytes unless defined $max_bytes && $max_bytes > 0;
	require IPC::Open3;
	require IO::Select;
	require Symbol;
	my $err = Symbol::gensym();
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @{$argv}) };
	return { ok => 0, error => 'could not start ' . ($argv->[0] // 'the Linux accessibility helper') . ': ' . ($@ || 'open failed') }
		unless $pid;
	close $in;
	my $select = IO::Select->new($out, $err);
	my ($stdout, $stderr, $truncated) = ('', '', 0);
	my $deadline = time + $timeout;
	while ($select->count) {
		my $left = $deadline - time;
		last if $left <= 0;
		my @ready = $select->can_read($left > 0.2 ? 0.2 : $left);
		foreach my $fh ( @ready ) {
			my $chunk;
			my $n = sysread($fh, $chunk, 65536);
			if (!defined $n || !$n) { $select->remove($fh); next; }
			if ($fh == $out) {
				$stdout .= $chunk;
				if (length($stdout) > $max_bytes) {
					$stdout = substr($stdout, 0, $max_bytes);
					$truncated = 1;
				}
			}
			else {
				$stderr .= $chunk;
				$stderr = substr($stderr, 0, 4096) if length($stderr) > 4096;
			}
		}
	}
	my $timed_out = 0;
	if ($select->count) {
		$timed_out = 1;
		kill 'TERM', $pid;
		kill 'KILL', $pid;
	}
	close $out;
	close $err;
	waitpid($pid, 0);
	my $status = $? == -1 ? 127 : ($? & 127 ? 128 + ($? & 127) : ($? >> 8));
	return {
		ok        => 1,
		stdout    => $stdout,
		stderr    => $stderr,
		status    => $status,
		timed_out => $timed_out,
		truncated => $truncated,
	};
}

sub accessibility_linux_argv($opts) {
	$opts ||= {};
	my $mode = defined $opts->{'mode'} && length $opts->{'mode'} ? $opts->{'mode'} : 'probe';
	my @argv = ($^X, $accessibility_linux_script);
	push @argv, $mode eq 'snapshot' ? '--snapshot'
		: $mode eq 'status' ? '--status'
		: '--probe';
	foreach my $pair ( [ package => $opts->{'package'} ], [ mode => $opts->{'app_mode'} ],
		[ fixture => $opts->{'fixture'} ], [ 'config-json' => $opts->{'config_json'} ],
		[ device => $opts->{'device'} ] ) {
		my ($flag, $value) = @{$pair};
		next unless defined $value && !ref $value && length $value;
		push @argv, "--$flag", $value;
	}
	push @argv, '--timeout', int($opts->{'timeout'}) if defined $opts->{'timeout'} && $opts->{'timeout'} > 0;
	return \@argv;
}

# Run the helper and decode its one JSON object. Every failure is a hash with
# ok => 0 and a readable error, never a die.
sub accessibility_linux_run($opts) {
	$opts ||= {};
	my $argv = ref $opts->{'argv'} eq 'ARRAY' ? $opts->{'argv'}
		: defined $opts->{'mode'} || defined $opts->{'package'} || defined $opts->{'app_mode'}
			? &accessibility_linux_argv($opts)
			: $opts->{'argv'};
	$argv ||= [];
	my $timeout = defined $opts->{'timeout'} && $opts->{'timeout'} > 0 ? $opts->{'timeout'} : $accessibility_linux_timeout;
	my $cap = &accessibility_linux_capture($argv, $timeout, $opts->{'max_bytes'} || $accessibility_linux_max_bytes);
	unless (ref $cap eq 'HASH' && $cap->{'ok'}) {
		return { ok => 0, supported => 1, service_connected => 0, error => (ref $cap eq 'HASH' ? $cap->{'error'} : '') || 'The Linux accessibility helper did not answer.' };
	}
	if ($cap->{'timed_out'}) {
		return { ok => 0, supported => 1, service_connected => 0, error => 'The Linux accessibility helper timed out.' };
	}
	if ($cap->{'truncated'}) {
		return { ok => 0, supported => 1, service_connected => 0, error => 'The Linux accessibility helper returned too much output.' };
	}
	my $data = eval { decode_json($cap->{'stdout'} // '') };
	unless (ref $data eq 'HASH') {
		return { ok => 0, supported => 1, service_connected => 0, error => 'The Linux accessibility helper returned invalid JSON.' };
	}
	$data->{'supported'} = 1;
	return $data;
}

sub accessibility_linux_status($opts) {
	$opts ||= {};
	return { ok => 0, supported => 0, available => 0, service_connected => 0, error => 'The Linux accessibility service is Linux only.' }
		unless &accessibility_linux_supported();
	my %run = (
		mode    => 'status',
		timeout => defined $opts->{'timeout'} ? $opts->{'timeout'} : 3,
	);
	$run{'device'} = $opts->{'device'} if defined $opts->{'device'} && !ref $opts->{'device'} && length $opts->{'device'};
	my $result = &accessibility_linux_run({
		argv => &accessibility_linux_argv(\%run),
		timeout => $run{'timeout'},
	});
	$result->{'supported'} = 1;
	$result->{'ok'} = $result->{'ok'} ? 1 : 0;
	$result->{'service_connected'} = $result->{'service_connected'} ? 1 : 0;
	return $result;
}

sub accessibility_linux_probe($opts) {
	$opts ||= {};
	my %run = (
		mode    => 'probe',
		timeout => defined $opts->{'timeout'} ? $opts->{'timeout'} : $accessibility_linux_timeout,
	);
	foreach my $key ( qw(package device fixture config_json) ) {
		$run{$key} = $opts->{$key} if defined $opts->{$key} && !ref $opts->{$key} && length $opts->{$key};
	}
	my $result = &accessibility_linux_run({
		argv => &accessibility_linux_argv(\%run),
		timeout => $run{'timeout'},
	});
	$result->{'ok'} = $result->{'ok'} ? 1 : 0;
	$result->{'service_connected'} = $result->{'service_connected'} ? 1 : 0;
	return $result;
}

sub accessibility_linux_snapshot($opts) {
	$opts ||= {};
	my %run = (
		mode    => 'snapshot',
		timeout => defined $opts->{'timeout'} ? $opts->{'timeout'} : $accessibility_linux_timeout,
	);
	foreach my $key ( qw(package device fixture config_json) ) {
		$run{$key} = $opts->{$key} if defined $opts->{$key} && !ref $opts->{$key} && length $opts->{$key};
	}
	$run{'app_mode'} = $opts->{'app_mode'} if defined $opts->{'app_mode'} && !ref $opts->{'app_mode'} && length $opts->{'app_mode'};
	my $result = &accessibility_linux_run({
		argv => &accessibility_linux_argv(\%run),
		timeout => $run{'timeout'},
	});
	$result->{'ok'} = $result->{'ok'} ? 1 : 0;
	$result->{'service_connected'} = $result->{'service_connected'} ? 1 : 0;
	return $result;
}

# Real sensors on a Linux computer (or a peer over ssh). The sensor reader is a
# separate script because it reads kernel surfaces, not the accessibility bus;
# it still prints one JSON object and still fails as a note rather than a die.
# A host must be a simple name so the local ssh config decides the address and
# port; the manager never passes an arbitrary command line through.
sub accessibility_linux_sensors($opts) {
	$opts ||= {};
	return { ok => 0, supported => 0, error => 'The Linux sensor reader is Linux only.' }
		unless &accessibility_linux_supported();
	my $host = defined $opts->{'host'} && !ref $opts->{'host'} ? "$opts->{'host'}" : '';
	$host =~ s/^\s+|\s+$//g;
	return { ok => 0, supported => 1, error => 'That is not a simple host name.' }
		if length($host) && $host !~ /^[A-Za-z0-9._-]{1,255}$/;
	my $timeout = defined $opts->{'timeout'} && $opts->{'timeout'} =~ /^\d+$/ ? int($opts->{'timeout'}) : 20;
	$timeout = 2 if $timeout < 2;
	$timeout = 45 if $timeout > 45;
	my @argv = ($^X, $sensors_linux_script, '--json', '--timeout', $timeout);
	push @argv, '--host', $host if length $host;
	push @argv, '--root', $opts->{'root'} if defined $opts->{'root'} && !ref $opts->{'root'} && length $opts->{'root'};
	push @argv, '--no-tools' if $opts->{'no_tools'};
	my $result = &accessibility_linux_run({ argv => \@argv, timeout => $timeout + 5 });
	$result->{'ok'} = $result->{'ok'} ? 1 : 0;
	$result->{'host'} = length($host) ? $host : 'local' unless defined $result->{'host'};
	return $result;
}

# --- Guide screen context and actions ----------------------------------------
# The Guide may read the phone's active screen on demand for one answer and
# perform one accessibility action. Neither helper stores a snapshot, status or
# screen text in a setting, database row or log: the bridge returns the current
# screen (or runs the action) and the caller keeps the text ephemeral.
#
# accessibility.context bridge args: { package?, screenshot? }
# accessibility.action  bridge args: { action, text?, resource_id?, direction?, amount? }

my @accessibility_actions = qw(click set_text scroll_forward scroll_backward back home recents minimize maximize unmaximize restore activate close_window);

sub accessibility_action_names {
	return @accessibility_actions;
}

sub accessibility_error_message($code) {
	my $raw = defined $code && !ref $code ? "$code" : '';
	$raw =~ s/^\s+|\s+$//g;
	return 'The accessibility service is not available on this machine.'
		unless length $raw;
	return 'The accessibility service is not enabled on the phone. Turn it on in Settings > Accessibility.'
		if $raw eq 'service_not_enabled';
	return 'I could not find an active window on the phone.'
		if $raw eq 'no_active_window';
	return 'That app is blocked from accessibility capture.'
		if $raw eq 'blocked_package';
	return "The phone's accessibility bridge did not answer. Make sure the phone app is open and the accessibility service is enabled."
		if $raw eq 'Android bridge did not answer' || $raw eq 'bridge_unavailable' || $raw eq 'not_built';
	return 'I do not know that screen action.'
		if $raw eq 'unsupported_action';
	return 'I need a screen node id to click.'
		if $raw eq 'missing_resource_id';
	return 'I need the text to type.'
		if $raw eq 'missing_text';
	return 'I need a scroll amount between 1 and 60.'
		if $raw eq 'invalid_amount';
	return 'That screen node is no longer on the phone\'s screen.'
		if $raw eq 'node_not_found' || $raw eq 'node_missing';
	# A bridge failure that already reads like a sentence is passed through;
	# a bare error code is named so it can be acted on.
	return $raw if $raw =~ /\s/;
	return 'The phone could not do that (' . $raw . ').';
}

sub accessibility_screen_context($args = undef) {
	$args = {} unless ref $args eq 'HASH';
	my %call;
	my $package = defined $args->{'package'} && !ref $args->{'package'} ? "$args->{'package'}" : '';
	$package =~ s/^\s+|\s+$//g;
	$package =~ s/[\x00-\x1f]//g;
	$package = substr($package, 0, 200);
	$call{'package'} = $package if length $package;
	$call{'screenshot'} = 1 if $args->{'screenshot'};
	my $bridge = accessibility_bridge_call('accessibility.context', \%call, 8);
	unless ($bridge->{'ok'}) {
		return { ok => 0, error => ($bridge->{'error'} // 'Android bridge did not answer') };
	}
	my $ctx = ref $bridge->{'result'} eq 'HASH' ? $bridge->{'result'} : {};
	if (defined $ctx->{'error'} && !ref $ctx->{'error'} && length "$ctx->{'error'}") {
		return { ok => 0, error => "$ctx->{'error'}", context => $ctx };
	}
	if (exists $ctx->{'service_connected'} && !$ctx->{'service_connected'}) {
		return { ok => 0, error => 'service_not_enabled', context => $ctx };
	}
	return { ok => 1, context => $ctx };
}

sub accessibility_screen_context_summary($ctx) {
	$ctx = {} unless ref $ctx eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = defined $v && !ref $v ? "$v" : '';
		$v =~ s/[\r\n\t]+/ /g;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/\s+/ /g;
		return $v;
	};
	my $package = $clean->($ctx->{'package'});
	my $title = $clean->($ctx->{'window_title'});
	my $raw = defined $ctx->{'text'} && !ref $ctx->{'text'} ? "$ctx->{'text'}" : '';
	$raw =~ s/\r\n?/\n/g;
	$raw =~ s/^\s+|\s+$//g;
	my $text = $raw;
	$text = substr($text, 0, 4000) . '…' if length($text) > 4000;
	my $head = 'On the phone\'s screen';
	$head .= ': ' . $title if length $title;
	$head .= ' (' . $package . ')' if length $package;
	$head .= '.';
	my $lines = defined $ctx->{'line_count'} && !ref $ctx->{'line_count'} ? $ctx->{'line_count'} : undef;
	my $out = $head;
	$out .= ' ' . $lines . ' line' . ($lines == 1 ? '' : 's') . ' visible.' if defined $lines && $lines =~ /^\d+$/;
	$out .= "\n" . $text if length $text;
	# The bridge's node list carries the ids an action needs (click, set_text).
	# Offer each visible node with its id, role and own label so the Guide can
	# name the control it read about instead of guessing a resource id. Bounded
	# like the text above and volatile with it: nothing here is stored or logged.
	my $nodes = ref $ctx->{'nodes'} eq 'ARRAY' ? $ctx->{'nodes'} : [];
	my (@node_lines, %node_seen);
	foreach my $node (@{$nodes}) {
		next unless ref $node eq 'HASH';
		my $id = $clean->($node->{'id'} // $node->{'resource_id'});
		$id =~ s/\s+//g;
		next unless length $id;
		my $role = $clean->($node->{'role'});
		my $label = $clean->($node->{'text'} // $node->{'name'} // $node->{'desc'} // $node->{'description'} // $node->{'content_description'} // $node->{'content_desc'});
		$label = substr($label, 0, 120) if length($label) > 120;
		next unless length $label || length $role;
		my $line = '[' . $id . ']';
		$line .= ' ' . $role if length $role;
		$line .= ' "' . $label . '"' if length $label;
		next if $node_seen{$line}++;
		push @node_lines, $line;
		last if @node_lines >= 60;
	}
	if (@node_lines) {
		$out .= "\nScreen nodes (use the id as the action target):\n" . join("\n", @node_lines);
	}
	# Libro and Koho spend screens already have a dated parser. Give the Guide
	# their rows with explicit signs (Koho prints bare spending, credits with +)
	# so it can read an account, date, fee or Pay Later amount off the screen
	# instead of guessing. Volatile context only: nothing here is saved or logged.
	if (length $package && (lc($package) =~ /^ca\.(?:libro|koho)(?:\.|$)/)) {
		my $rows;
		if (lc($package) =~ /^ca\.libro(?:\.|$)/) {
			($rows) = &accessibility_libro_lines($raw);
		}
		else {
			($rows) = &accessibility_koho_lines($raw);
		}
		if (ref $rows eq 'ARRAY' && @$rows) {
			my @use = @$rows;
			@use = @use[ $#use - 19 .. $#use ] if @use > 20;
			my (@ledger, $chars);
			$chars = 0;
			foreach my $row (@use) {
				next unless ref $row eq 'HASH';
				my $ts = $row->{'timestamp'};
				next unless defined $ts && !ref $ts && $ts =~ /^\d+$/;
				my @t = localtime(int($ts / 1000));
				my $date = sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
				my $desc = defined $row->{'description'} && !ref $row->{'description'}
					? "$row->{'description'}" : '';
				$desc =~ s/\s+/ /g;
				$desc =~ s/^\s+|\s+$//g;
				$desc = substr($desc, 0, 140) . '…' if length($desc) > 140;
				my $amount = defined $row->{'amount'} && !ref $row->{'amount'} ? $row->{'amount'} + 0 : 0;
				my $type = defined $row->{'type'} && !ref $row->{'type'} ? "$row->{'type'}" : '';
				my $line = $date . ' ' . $desc . ' ' . sprintf('%+.2f', $amount);
				$line .= ' (' . $type . ')' if length $type;
				$chars += length($line) + 1;
				last if $chars > 2400;
				push @ledger, $line;
			}
			if (@ledger) {
				$out .= "\nLedger rows read from this screen (bare \$ on Koho is money out; +\$ is money in):\n"
					. join("\n", @ledger);
			}
		}
	}
	return $out;
}

sub accessibility_action_validate($args = undef) {
	$args = {} unless ref $args eq 'HASH';
	my %allowed = map { $_ => 1 } @accessibility_actions;
	my $act = defined $args->{'action'} && !ref $args->{'action'} ? lc("$args->{'action'}") : '';
	$act =~ s/^\s+|\s+$//g;
	$act =~ s/[\s-]+/_/g;
	my %alias = (
		down => 'scroll_forward', scroll_down => 'scroll_forward', forward => 'scroll_forward', scroll => 'scroll_forward',
		up => 'scroll_backward', scroll_up => 'scroll_backward', backward => 'scroll_backward', back_scroll => 'scroll_backward',
		minimise => 'minimize', hide_window => 'minimize', minimize_window => 'minimize',
		maximise => 'maximize', maximize_window => 'maximize', max => 'maximize',
		unmaximise => 'unmaximize', unmaximize_window => 'unmaximize', demaximize => 'unmaximize',
		unminimize => 'restore', restore_window => 'restore', unhide => 'restore',
		focus => 'activate', bring_to_front => 'activate', raise => 'activate',
		close => 'close_window', closewindow => 'close_window',
	);
	$act = $alias{$act} if exists $alias{$act};
	if ($act eq 'scroll_forward' || $act eq 'scroll_backward') {
		my $dir = defined $args->{'direction'} && !ref $args->{'direction'} ? lc("$args->{'direction'}") : '';
		$dir =~ s/^\s+|\s+$//g;
		$act = 'scroll_backward' if $dir =~ /^(?:up|backward|back)$/;
	}
	return { ok => 0, error => 'unsupported_action' } unless $allowed{$act};
	my %call = (action => $act);
	if ($act eq 'scroll_forward' || $act eq 'scroll_backward') {
		my $raw;
		foreach my $k (qw(amount count steps percent)) {
			next unless exists $args->{$k} && defined $args->{$k}
				&& !ref $args->{$k} && length "$args->{$k}";
			$raw = "$args->{$k}";
			last;
		}
		if (defined $raw) {
			$raw =~ s/^\s+|\s+$//g;
			my $steps;
			if ($raw =~ /^(\d{1,3})\s*(?:%|percent)$/) {
				$steps = int(3 * $1 / 100 + 0.5);
			}
			elsif ($raw =~ /^(\d{1,3})$/) {
				$steps = int($1);
			}
			else {
				return { ok => 0, error => 'invalid_amount' };
			}
			$steps = 1 if $steps < 1;
			$steps = 60 if $steps > 60;
			$call{'amount'} = $steps;
		}
	}
	foreach my $k (qw(resource_id direction)) {
		next unless exists $args->{$k} && defined $args->{$k};
		return { ok => 0, error => 'invalid_' . $k } if ref $args->{$k};
		my $v = "$args->{$k}";
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/[\x00-\x1f]//g;
		return { ok => 0, error => 'invalid_' . $k } if length($v) > 500;
		$call{$k} = $v if length $v;
	}
	if ($act eq 'set_text') {
		return { ok => 0, error => 'missing_text' }
			unless exists $args->{'text'} && defined $args->{'text'} && !ref $args->{'text'};
		my $t = "$args->{'text'}";
		return { ok => 0, error => 'text_too_long' } if length($t) > 4000;
		$call{'text'} = $t;
	}
	elsif (exists $args->{'text'} && defined $args->{'text'}
		&& !ref $args->{'text'} && length "$args->{'text'}") {
		my $t = "$args->{'text'}";
		return { ok => 0, error => 'text_too_long' } if length($t) > 4000;
		$call{'text'} = $t;
	}
	return { ok => 0, error => 'missing_resource_id' }
		if $act eq 'click' && !length($call{'resource_id'} // '');
	return { ok => 1, args => \%call };
}

sub accessibility_action($args = undef) {
	my $valid = accessibility_action_validate($args);
	return $valid unless $valid->{'ok'};
	my $bridge = accessibility_bridge_call('accessibility.action', $valid->{'args'}, 8);
	unless ($bridge->{'ok'}) {
		return { ok => 0, error => ($bridge->{'error'} // 'Android bridge did not answer') };
	}
	my $res = ref $bridge->{'result'} eq 'HASH' ? $bridge->{'result'} : {};
	if ((exists $res->{'ok'} && !$res->{'ok'})
		|| (defined $res->{'error'} && !ref $res->{'error'} && length "$res->{'error'}")) {
		return { ok => 0, error => ($res->{'error'} // 'action_failed'), result => $res };
	}
	return {
		ok     => 1,
		action => (defined $res->{'action'} && !ref $res->{'action'} ? $res->{'action'} : $valid->{'args'}{'action'}),
		(defined $res->{'matched'} ? (matched => $res->{'matched'}) : ()),
		result => $res,
	};
}

# --- Libro accessibility snapshot -> bank lines ------------------------------
# The Libro app screen prints each row as "<description><amount><balance>"
# with no separators (e.g. "EFTPOS Flash Purchase; Dairy Mart Wyoming
# Onca-$53.10$22.94"), grouped under "Mon DD, YYYY" headings. The last two
# currency tokens on a row are the amount and the running balance; anything
# earlier is part of the description (Libro puts a service charge inside an
# e-transfer row's description).
sub accessibility_libro_lines($text) {
	require Time::Local;
	# Screen dates are the person's clock: adopt the house zone (Eastern by
	# default) so noon lands on noon Eastern even when the server runs UTC.
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my %month = (
		jan => 1, feb => 2, mar => 3, apr => 4, may => 5, jun => 6,
		jul => 7, aug => 8, sep => 9, oct => 10, nov => 11, dec => 12,
	);
	my ($date_ts, @lines, $file_balance, $file_balance_ts);
	foreach my $raw ( split /\n/, (defined $text ? $text : '') ) {
		my $line = $raw;
		$line =~ s/\r$//;
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		if ($line =~ /^([A-Za-z]{3,9})\.?\s+(\d{1,2}),\s*(\d{4})$/) {
			my $m = $month{lc(substr($1, 0, 3))};
			next unless $m;
			my $ts = eval { Time::Local::timelocal(0, 0, 12, $2 + 0, $m - 1, $3 + 0) };
			$date_ts = defined $ts ? $ts * 1000 : undef;
			next;
		}
		next unless defined $date_ts;
		my @amounts;
		while ($line =~ /(-?\$\s?[0-9][0-9,]*\.[0-9]{2})/g) {
			my ($token, $start, $len) = ($1, $-[1], $+[1] - $-[1]);
			my $value = $token;
			$value =~ s/[^\d.,\-]//g;
			$value =~ s/,//g;
			push @amounts, { token => $token, value => $value + 0, start => $start, len => $len };
		}
		next unless scalar @amounts >= 2;
		my $bal = $amounts[-1];
		my $amt = $amounts[-2];
		my $description = substr($line, 0, $amt->{'start'});
		$description =~ s/\s+$//g;
		next unless length $description;
		# Libro folds the e-transfer charge into the description ("Service Charge
		# of $-1.50"); keep the magnitude so the matcher can reserve that exact
		# remainder instead of pairing an unrelated small row.
		my $service_charge;
		if ($description =~ /service\s+charge\s+of\s+\$?\s*-?\s*\$?\s*([0-9][0-9,]*\.[0-9]{2})/i) {
			my $fee = $1;
			$fee =~ s/,//g;
			$fee += 0;
			$service_charge = abs($fee) if $fee != 0;
		}
		push @lines, {
			timestamp   => $date_ts,
			amount      => $amt->{'value'},
			balance     => $bal->{'value'},
			description => $description,
			type        => ($description =~ /\be[\s-]?transfer\b/i ? 'Transfer' : ''),
			(defined $service_charge ? (service_charge => $service_charge) : ()),
		};
		# The screen lists newest rows first, so the first row of the newest date
		# is its closing balance. Comparing the date keeps same-day rows in screen
		# order rather than depending on how the sort breaks a noon tie.
		if (!defined $file_balance_ts || $date_ts > $file_balance_ts) {
			$file_balance = $bal->{'value'};
			$file_balance_ts = $date_ts;
		}
	}
	# Return lines oldest-first for the same matcher the CSV/OFX importer uses.
	@lines = sort { $a->{'timestamp'} <=> $b->{'timestamp'} || $a->{'description'} cmp $b->{'description'} } @lines;
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return (\@lines, $file_balance);
}

# --- Koho accessibility snapshot -> bank lines --------------------------------
# The Koho Spend Activity screen prints a dated heading ("December 18, 2026")
# above rows shaped "<description> <time> pm • <category> <amount>", with an
# optional trailing "Pay Later" tag on a purchase. Koho prints a credit with a
# leading "+" and prints ordinary spending bare, without a minus, so a bare
# amount is money out. The description is the text before the time/category
# separator; the amount is the trailing currency token.
sub accessibility_koho_lines($text) {
	require Time::Local;
	my %month = (
		jan => 1, feb => 2, mar => 3, apr => 4, may => 5, jun => 6,
		jul => 7, aug => 8, sep => 9, oct => 10, nov => 11, dec => 12,
	);
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my ($date_day, $date_mon, $date_year, @lines);
	foreach my $raw ( split /\n/, (defined $text ? $text : '') ) {
		my $line = $raw;
		$line =~ s/\r$//;
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		if ($line =~ /^([A-Za-z]{3,9})\.?\s+(\d{1,2}),?\s+(\d{4})$/) {
			my $m = $month{lc(substr($1, 0, 3))};
			my $day = $2 + 0;
			my $year = $3 + 0;
			next unless $m && $day >= 1 && $day <= 31 && $year >= 1970;
			($date_day, $date_mon, $date_year) = ($day, $m - 1, $year);
			next;
		}
		next unless defined $date_day;
		my $body = $line;
		$body =~ s/\s+Pay\s+Later\s*$//i;
		next unless $body =~ /([+-]?)\s*\$\s*([0-9][0-9,]*\.[0-9]{2})\s*$/;
		my ($sign, $digits) = ($1 // '', $2);
		my $amount_start = $-[0];
		$digits =~ s/,//g;
		my $amount = $digits + 0;
		# Credits carry "+"; bare amounts are spending and leave the account.
		$amount = -$amount if $sign eq '' || $sign eq '-';
		$body = substr($body, 0, $amount_start);
		$body =~ s/\s+$//g;
		# The row carries its own clock ("9:08 pm"); keep it instead of stamping
		# the whole day at noon. A row without a readable time still gets noon.
		my ($hour, $min) = (12, 0);
		if ($body =~ /\b(\d{1,2}):(\d{2})\s*([AaPp])\.?[Mm]\.?\b/) {
			my ($h, $mi, $ap) = ($1 + 0, $2 + 0, lc $3);
			if ($h >= 1 && $h <= 12 && $mi >= 0 && $mi <= 59) {
				$hour = $h % 12;
				$hour += 12 if $ap eq 'p';
				$min = $mi;
			}
		}
		my $ts = eval { Time::Local::timelocal(0, $min, $hour, $date_day, $date_mon, $date_year) };
		next unless defined $ts;
		my $row_ts = $ts * 1000;
		my $description = $body;
		if ($description =~ /^(.*)\s+\d{1,2}:\d{2}\s*(?:[AaPp]\.?[Mm]\.?)?\s+.*$/) {
			$description = $1;
		}
		elsif ($description =~ /^(.*?)\s*[•·]\s*.*$/) {
			$description = $1;
		}
		$description =~ s/^\s+|\s+$//g;
		next unless length $description;
		push @lines, {
			timestamp   => $row_ts,
			amount      => $amount,
			description => $description,
			type        => ($description =~ /\be[\s-]?transfer\b|\btransfer\b/i ? 'Transfer' : ''),
		};
	}
	@lines = sort { $a->{'timestamp'} <=> $b->{'timestamp'} || $a->{'description'} cmp $b->{'description'} } @lines;
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return (\@lines, undef);
}

# Resolve the ledger account an accessibility tracked app belongs to: the
# entry's own `account`, else a house account setting whose app name shares a
# word with the package or label (Libro -> libro_chequing).
sub accessibility_account_for($entry) {
	$entry = {} unless ref $entry eq 'HASH';
	my $own = defined $entry->{'account'} && !ref $entry->{'account'} ? $entry->{'account'} : '';
	$own =~ s/^\s+|\s+$//g;
	return $own if length $own;
	my $hay = lc(($entry->{'label'} || '') . ' ' . ($entry->{'package'} || ''));
	my @tokens = grep { length > 2 && !/^(com|org|net|android|app|ca|the|and)$/ } split /[^a-z0-9]+/, $hay;
	my $rows = eval { &subs::db_query("select distinct app from settings where (setting='pos' or setting='mab') and value='account'")->hashes } || [];
	foreach my $tok ( @tokens ) {
		foreach my $row ( @{$rows} ) {
			my $app = lc($row->{'app'} || '');
			return $row->{'app'} if length $app && index($app, $tok) >= 0;
		}
	}
	return '';
}

our $accessibility_suggestions_setting = 'accessibility_suggestions';

sub accessibility_suggestions_read {
	my $raw = eval { &subs::setting_grabber({ app => $accessibility_app, setting => $accessibility_suggestions_setting, device => 'all' }) };
	return {} unless defined $raw && !ref $raw && length $raw;
	my $data = eval { decode_json($raw) };
	return ref $data eq 'HASH' ? $data : {};
}

sub accessibility_suggestions_write($data) {
	$data = {} unless ref $data eq 'HASH';
	my $json = eval { encode_json($data) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		&subs::setting_setter({ app => $accessibility_app, setting => $accessibility_suggestions_setting, device => 'all', value => $json });
		1;
	} ? 1 : 0;
	return $ok;
}

# A recorded money line settles the matching reconcile card. The browser and the
# Guide both record a waiting line into the ledger, so that write drops the
# record_line suggestion the phone's check made for the same account, instant
# and amount. Returns how many cards were removed.
sub accessibility_suggestions_settle($arg = undef) {
	$arg = {} unless ref $arg eq 'HASH';
	my $account = (defined $arg->{'account'} && !ref $arg->{'account'}) ? "$arg->{'account'}" : '';
	my $timestamp = (defined $arg->{'timestamp'} && !ref $arg->{'timestamp'} && "$arg->{'timestamp'}" =~ /^\d+$/) ? $arg->{'timestamp'} + 0 : 0;
	my $amount = (defined $arg->{'amount'} && !ref $arg->{'amount'} && "$arg->{'amount'}" =~ /^-?\d+(?:\.\d+)?$/) ? $arg->{'amount'} + 0 : undef;
	return 0 unless length $account && defined $amount;
	# A recorded movement that disagrees with the waiting line must not clear
	# its card: a wrong kind of row (an income for a transfer, say) has not
	# settled the line. The caller may name it; otherwise read the row that
	# was just written for this account, instant and amount.
	my $movement = lc(defined $arg->{'movement'} && !ref $arg->{'movement'} ? "$arg->{'movement'}" : '');
	if (!length $movement && $timestamp && eval { $_subs_provides->('db_query') }) {
		my $rec = eval {
			&subs::db_query("select movement from appointments where type='transaction' and account=? and abs(cast(total as real) - ?) < 0.005 and abs(cast(timestamp as integer) - ?) <= 2 * 86400000 order by cast(server_time as integer) desc limit 1", $account, $amount, $timestamp)->hashes->[0]
		};
		$movement = lc($rec->{'movement'} // '') if ref $rec eq 'HASH';
	}
	my $payload = &accessibility_suggestions_read();
	return 0 unless ref $payload eq 'HASH' && ref $payload->{'suggestions'} eq 'ARRAY';
	my $before = scalar @{ $payload->{'suggestions'} };
	my @keep;
	foreach my $s (@{ $payload->{'suggestions'} }) {
		next unless ref $s eq 'HASH';
		if (($s->{'kind'} || '') eq 'record_line') {
			my $line = ref $s->{'line'} eq 'HASH' ? $s->{'line'} : {};
			my $s_account = defined $s->{'account'} && !ref $s->{'account'} ? "$s->{'account'}" : '';
			my $s_ts = (defined $line->{'timestamp'} && "$line->{'timestamp'}" =~ /^\d+$/) ? $line->{'timestamp'} + 0 : (($s->{'timestamp'} || 0) + 0);
			my $s_amount = defined $line->{'amount'} ? $line->{'amount'} + 0 : (($s->{'amount'} || 0) + 0);
			my $s_movement = lc($line->{'movement'} || $s->{'movement'} || '');
			my $same_account = !length $s_account || $s_account eq $account;
			my $same_amount = abs($s_amount - $amount) < 0.005;
			my $same_when = !$timestamp || !$s_ts || abs($s_ts - $timestamp) <= 2 * 86400000;
			my $same_movement = !length $movement || !length $s_movement || $s_movement eq $movement;
			next if $same_account && $same_amount && $same_when && $same_movement;
		}
		push @keep, $s;
	}
	return 0 if scalar @keep == $before;
	$payload->{'suggestions'} = \@keep;
	$payload->{'count'} = scalar @keep;
	$payload->{'at'} = eval { &subs::rightNow() } || ($payload->{'at'} || 0);
	&accessibility_suggestions_write($payload);
	return $before - scalar @keep;
}

# --- Generic accessibility snapshot -> rows ----------------------------------
# The general screen reader beside the Libro-specific parser: common bank and
# receipt screens print a dated heading (or an inline date) above rows that
# carry either an amount with a running balance ("Coffee Shop  -4.50  120.30")
# or one amount ("Total $12.34"). The last money token on a row is the balance
# when two or more tokens appear (and the second-last is the amount); a single
# token is the amount. Rows without a date in their heading or on the line are
# skipped, and the return shape matches accessibility_libro_lines so the same
# statement matcher can consume either parser.
sub accessibility_generic_lines($text) {
	require Time::Local;
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my %month = (
		jan => 1, feb => 2, mar => 3, apr => 4, may => 5, jun => 6,
		jul => 7, aug => 8, sep => 9, oct => 10, nov => 11, dec => 12,
	);
	my $date_ts = sub {
		my ($s) = @_;
		return undef unless defined $s;
		$s =~ s/^\s+|\s+$//g;
		my ($y, $m, $d);
		if ($s =~ /^(\d{4})[-\/](\d{1,2})[-\/](\d{1,2})(?:\b|$)/) {
			($y, $m, $d) = ($1 + 0, $2 + 0, $3 + 0);
		}
		elsif ($s =~ /^([A-Za-z]{3,9})\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s*(\d{4})\b/) {
			$m = $month{lc(substr($1, 0, 3))}; return undef unless $m;
			$d = $2 + 0; $y = $3 + 0;
		}
		elsif ($s =~ /^(\d{1,2})(?:st|nd|rd|th)?\s+([A-Za-z]{3,9})\.?,?\s+(\d{4})\b/) {
			$d = $1 + 0; $m = $month{lc(substr($2, 0, 3))}; return undef unless $m;
			$y = $3 + 0;
		}
		elsif ($s =~ /^(\d{1,2})[-\/](\d{1,2})[-\/](\d{4})\b/) {
			my ($a, $b) = ($1 + 0, $2 + 0);
			if ($a > 12 && $b <= 12) { ($d, $m) = ($a, $b); }
			else { ($m, $d) = ($a, $b); }
			$y = $3 + 0;
		}
		else { return undef; }
		return undef unless $m >= 1 && $m <= 12 && $d >= 1 && $d <= 31 && $y >= 1970;
		my $ts = eval { Time::Local::timelocal(0, 0, 12, $d, $m - 1, $y) };
		return defined $ts ? $ts * 1000 : undef;
	};
	my $date_pat = qr{
		(?:
			\d{4}[-\/]\d{1,2}[-\/]\d{1,2}
			| (?:[A-Za-z]{3,9})\.?\s+\d{1,2}(?:st|nd|rd|th)?,?\s+\d{4}
			| \d{1,2}(?:st|nd|rd|th)?\s+(?:[A-Za-z]{3,9})\.?,?\s+\d{4}
			| \d{1,2}[-\/]\d{1,2}[-\/]\d{4}
		)
	}x;
	my ($heading_ts, @lines);
	foreach my $raw ( split /\n/, (defined $text ? $text : '') ) {
		my $line = $raw;
		$line =~ s/\r$//;
		$line =~ s/\s+$//g;
		$line =~ s/^\s+//;
		next unless length $line;
		my $head = $line;
		$head =~ s/^(?:Date|As of)\s*[:\-]?\s*//i;
		$head =~ s/^[\[\]\(\)\s]+|[\[\]\(\)\s]+$//g;
		if ($head =~ /^(?:\d{4}[-\/]\d{1,2}[-\/]\d{1,2}|[A-Za-z]{3,9}\.?\s+\d{1,2}(?:st|nd|rd|th)?,?\s+\d{4}|\d{1,2}(?:st|nd|rd|th)?\s+[A-Za-z]{3,9}\.?,?\s+\d{4}|\d{1,2}[-\/]\d{1,2}[-\/]\d{4})$/i) {
			my $ts = $date_ts->($head);
			if (defined $ts) {
				$heading_ts = $ts;
				next;
			}
		}
		my $row_ts = $heading_ts;
		my $body = $line;
		if ($body =~ s/$date_pat//) {
			my $inline = $&;
			my $ts = $date_ts->($inline);
			$row_ts = $ts if defined $ts;
			$body =~ s/^\s*[:\-|•·]\s*|\s*[:\-|•·]\s*$//g;
			$body =~ s/^\s+|\s+$//g;
		}
		next unless defined $row_ts;
		my @amounts;
		while ($body =~ /(?<![\d.,])(-?\s*(?:\$\s*-?)?)(\d[\d,]*(?:\.\d{2}))(?!\d)/g) {
			my ($prefix, $digits) = ($1 // '', $2);
			my $start = $-[0];
			my $len = $+[0] - $-[0];
			my $value = $digits;
			$value =~ s/,//g;
			$value += 0;
			$value = -$value if $prefix =~ /-/ || $prefix =~ /\$-/;
			push @amounts, { token => substr($body, $start, $len), value => $value, start => $start, len => $len };
		}
		next unless scalar @amounts;
		my ($amt, $bal);
		if (scalar @amounts >= 2) {
			$bal = $amounts[-1];
			$amt = $amounts[-2];
		}
		else {
			$amt = $amounts[0];
		}
		my $description = substr($body, 0, $amt->{'start'});
		$description =~ s/[\s\-|•·:]+$//g;
		$description =~ s/^\s+|\s+$//g;
		next unless length $description;
		push @lines, {
			timestamp   => $row_ts,
			amount      => $amt->{'value'},
			balance     => defined $bal ? $bal->{'value'} : undef,
			description => $description,
			type        => ($description =~ /\be[\s-]?transfer\b|\btransfer\b/i ? 'Transfer' : ''),
		};
	}
	my $file_balance;
	if (scalar @lines) {
		my @with_bal = grep { defined $_->{'balance'} } @lines;
		if (@with_bal) {
			my ($newest) = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @with_bal;
			$file_balance = $newest->{'balance'};
		}
	}
	@lines = sort { $a->{'timestamp'} <=> $b->{'timestamp'} || $a->{'description'} cmp $b->{'description'} } @lines;
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return (\@lines, $file_balance);
}

# --- Selection and transcript helpers ---------------------------------------
# Selected/picked text is just the snapshot's text with terminal controls
# removed and the ends trimmed; the person still has to press an action before
# anything is saved, translated or spoken.
sub accessibility_selection_text($text) {
	my $out = defined $text ? "$text" : '';
	$out =~ s/\r\n?/\n/g;
	$out =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
	$out =~ s/[ \t]+$//mg;
	$out =~ s/^\s+|\s+$//g;
	$out = substr($out, 0, 20000) if length($out) > 20000;
	return $out;
}

# The clean lines of one viewport: the status clock, the battery, the navigation
# labels and the tracked window's title are dropped, as are repeated lines. This
# is the one filter both the diff and the merge use, so a line means the same
# thing whichever one reads it.
sub accessibility_transcript_lines($text, $arg = undef) {
	$arg = {} unless ref $arg eq 'HASH';
	my %chrome;
	for my $key (qw(window_title label package)) {
		my $v = $arg->{$key};
		if (defined $v && !ref $v) {
			$v =~ s/^\s+|\s+$//g;
			$chrome{lc $v} = 1 if length $v;
		}
	}
	my (@out, %seen);
	foreach my $raw ( split /\n/, (defined $text ? "$text" : '') ) {
		my $line = $raw;
		$line =~ s/\r$//;
		$line =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
		$line =~ s/^\s+|\s+$//g;
		$line =~ s/[ \t]+/ /g;
		next unless length $line;
		next if $line =~ /^\d{1,2}:\d{2}(?:\s*[APap]\.?M\.?)?$/;
		next if $line =~ /^\d{1,3}\s*%$/;
		next if $line =~ /^(?:Back|Home|Recents|Overview|Navigate up|Menu|Close|Search)$/i;
		next if $chrome{lc $line};
		next if $seen{$line}++;
		push @out, $line;
	}
	return \@out;
}

# One viewport against the transcript so far. Scrolling up shows messages older
# than the ones stored, scrolling down shows newer ones, and the two share a run
# of lines: the longest run is the anchor, and only the lines on the far side of
# it are added. Without an anchor the viewport is appended - the honest answer
# when the person jumped and no overlap tells us where they landed.
#
# Line identity is the text. Identical rows (two "Ok"s in one thread) can make
# the anchor ambiguous; the longest run wins, and a wrong anchor costs at most a
# duplicate line, never a lost one. Per-line screen bounds would remove even
# that, and the snapshot does not carry them today.
sub accessibility_transcript_merge($transcript, $viewport, $arg = undef) {
	$arg = {} unless ref $arg eq 'HASH';
	my $max_lines = defined $arg->{'max_lines'} && $arg->{'max_lines'} =~ /^\d+$/ ? $arg->{'max_lines'} + 0 : 400;
	my $max_chars = defined $arg->{'max_chars'} && $arg->{'max_chars'} =~ /^\d+$/ ? $arg->{'max_chars'} + 0 : 8000;
	$max_lines = 400 if $max_lines < 1;
	$max_chars = 8000 if $max_chars < 80;
	my $window = defined $arg->{'anchor_window'} && $arg->{'anchor_window'} =~ /^\d+$/
		? $arg->{'anchor_window'} + 0 : 120;
	$window = 1 if $window < 1;
	my @t = ref $transcript eq 'ARRAY' ? @{$transcript} : split /\n/, (defined $transcript ? "$transcript" : '');
	my @v = ref $viewport eq 'ARRAY' ? @{$viewport} : split /\n/, (defined $viewport ? "$viewport" : '');
	my %out = (transcript => '', added => [], older => 0, newer => 0, anchored => 0);
	return \%out unless scalar @v;
	my $from = scalar @t > $window ? $#t - $window + 1 : 0;
	my ($best_t, $best_v, $best_len) = (-1, -1, 0);
	for my $vi ( 0 .. $#v ) {
		for my $ti ( $from .. $#t ) {
			next unless ($t[$ti] // '') eq ($v[$vi] // '');
			my $len = 0;
			while ($ti + $len <= $#t && $vi + $len <= $#v
				&& ($t[$ti + $len] // '') eq ($v[$vi + $len] // '')) {
				$len++;
			}
			if ($len > $best_len) {
				($best_t, $best_v, $best_len) = ($ti, $vi, $len);
			}
		}
	}
	my (@merged, @added);
	if (!$best_len) {
		# No overlap: only lines the transcript does not already hold are added,
		# on the same multiset rule the diff uses.
		my %have;
		$have{$_}++ for @t;
		foreach my $line ( @v ) {
			if (($have{$line} || 0) > 0) { $have{$line}--; next; }
			push @added, $line;
		}
		@merged = (@t, @added);
	}
	else {
		my @before = $best_v > 0 ? @v[0 .. $best_v - 1] : ();
		my @after = $best_v + $best_len <= $#v ? @v[$best_v + $best_len .. $#v] : ();
		# a run already sitting immediately before the anchor is not older news
		if (@before && $best_t >= scalar @before) {
			my $n = scalar @before;
			my $same = 1;
			for my $i ( 0 .. $n - 1 ) {
				if (($t[$best_t - $n + $i] // '') ne ($before[$i] // '')) { $same = 0; last; }
			}
			@before = () if $same;
		}
		if (@after && $best_t + $best_len + scalar(@after) - 1 <= $#t) {
			my $n = scalar @after;
			my $same = 1;
			for my $i ( 0 .. $n - 1 ) {
				if (($t[$best_t + $best_len + $i] // '') ne ($after[$i] // '')) { $same = 0; last; }
			}
			@after = () if $same;
		}
		my @tail = $best_t + $best_len <= $#t ? @t[$best_t + $best_len .. $#t] : ();
		if (@after && @tail) {
			# newer lines that the stored tail does not hold and cannot be placed
			# between it: append them rather than reorder the history
			@merged = (@t, @after);
		}
		else {
			@merged = (
				@t[0 .. $best_t - 1],
				@before,
				@t[$best_t .. $best_t + $best_len - 1],
				@after,
				@tail,
			);
		}
		@added = (@before, @after);
		$out{'anchored'} = 1;
	}
	$out{'older'} = scalar @added ? ( $best_v > 0 ? 1 : 0 ) : 0;
	$out{'newer'} = scalar @added ? ( $best_v + $best_len <= $#v ? 1 : 0 ) : 0;
	@merged = @merged[-$max_lines .. -1] if scalar @merged > $max_lines;
	my $text = join "\n", @merged;
	if (length($text) > $max_chars) {
		$text = substr($text, -$max_chars);
		$text =~ s/^[^\n]*\n// if $text =~ /\n/;
		@merged = split /\n/, $text;
	}
	$out{'transcript'} = $text;
	$out{'lines'} = scalar @merged;
	$out{'added'} = \@added;
	return \%out;
}

# Turn one changed snapshot into only the lines that were not already on the
# previous snapshot: repeated lines and window chrome (status clock, battery,
# navigation labels, the tracked window title) are dropped, and the result is
# capped so a long scrolling screen cannot grow the transcript without bound.
# Returns { lines => [...], text => "...", count => N, dropped => N, truncated => 0/1 }.
sub accessibility_transcript_diff($previous, $current, $arg = undef) {
	$arg = {} unless ref $arg eq 'HASH';
	my $max_lines = defined $arg->{'max_lines'} && $arg->{'max_lines'} =~ /^\d+$/ ? $arg->{'max_lines'} + 0 : 200;
	$max_lines = 1 if $max_lines < 1;
	$max_lines = 1000 if $max_lines > 1000;
	my $max_chars = defined $arg->{'max_chars'} && $arg->{'max_chars'} =~ /^\d+$/ ? $arg->{'max_chars'} + 0 : 8000;
	$max_chars = 80 if $max_chars < 80;
	my @prev_lines = ref $previous eq 'ARRAY' ? @{$previous} : @{ accessibility_transcript_lines($previous, $arg) };
	my %prev_count;
	for my $line (@prev_lines) { $prev_count{$line}++ if defined $line && length $line; }
	my @current = @{ accessibility_transcript_lines($current, $arg) };
	my (@new, $dropped);
	for my $line (@current) {
		if (($prev_count{$line} || 0) > 0) {
			$prev_count{$line}--;
			$dropped++;
		}
		else {
			push @new, $line;
		}
	}
	my $truncated = 0;
	if (scalar @new > $max_lines) {
		@new = @new[0 .. $max_lines - 1];
		$truncated = 1;
	}
	my $text = join "\n", @new;
	if (length($text) > $max_chars) {
		$text = substr($text, 0, $max_chars);
		$text =~ s/\n[^\n]*$// if $text =~ /\n/;
		@new = split /\n/, $text;
		$truncated = 1;
	}
	return {
		lines     => \@new,
		text      => $text,
		count     => scalar @new,
		dropped   => $dropped || 0,
		truncated => $truncated,
	};
}

# --- Conversation capture -> Chat -------------------------------------------
# A messaging app's accessibility view draws one message per line as
# "<Sender>, <text>, double tap to see sent/receive date and time, double tap
# and hold to react on message", under a "<Name>, Thread details" header and
# between date/time stamps ("2:27 PM", "WED AT 8:35 AM", "DEC 12 AT 12:27 PM").
# Turn those lines into per-conversation messages so Save this conversation can
# file them in the Chat app instead of one monolithic note. List previews, menu
# words and other chrome carry no instruction suffix and are ignored.
sub _accessibility_chat_sender($name) {
	return 0 unless defined $name && length $name;
	$name =~ s/^\s+|\s+$//g;
	return 0 unless length $name && length($name) <= 40;
	return 0 if $name =~ /[.!?;:]\s*$/;
	my @words = grep { length } split /\s+/, $name;
	return 0 unless scalar @words >= 1 && scalar @words <= 5;
	foreach my $w ( @words ) {
		return 0 unless $w =~ /^[\p{L}\p{N}][\p{L}\p{N}'\x{2019}.-]*$/;
		return 0 unless $w =~ /^[\p{Lu}\p{N}]/ || $w eq 'You' || $w eq 'I';
	}
	return 1;
}

sub _accessibility_chat_mark_time($word, $hour, $minute, $ap, $now) {
	require Time::Local;
	my $h = $hour + 0;
	my $m = $minute + 0;
	$h = 0 if $ap && uc($ap) eq 'A' && $h == 12;
	$h += 12 if $ap && uc($ap) eq 'P' && $h < 12;
	return undef unless $h >= 0 && $h <= 23 && $m >= 0 && $m <= 59;
	my ($Y, $M, $D) = (localtime($now / 1000))[5, 4, 3];
	$Y += 1900;
	$M += 1;
	my $u = uc(defined $word ? $word : '');
	$u =~ s/^\s+|\s+$//g;
	my %month = (
		jan => 1, feb => 2, mar => 3, apr => 4, may => 5, jun => 6,
		jul => 7, aug => 8, sep => 9, oct => 10, nov => 11, dec => 12,
	);
	my %weekday = (sun => 0, mon => 1, tue => 2, wed => 3, thu => 4, fri => 5, sat => 6);
	if ($u =~ /^([A-Z]{3,9})\.?\s+(\d{1,2})$/) {
		my $mon = $month{lc(substr($1, 0, 3))};
		my $day = $2 + 0;
		return undef unless $mon;
		my $year = $Y;
		my $ts = eval { Time::Local::timelocal(0, $m, $h, $day, $mon - 1, $year) };
		return undef unless defined $ts;
		if ($ts * 1000 > $now) {
			$year--;
			$ts = eval { Time::Local::timelocal(0, $m, $h, $day, $mon - 1, $year) };
		}
		return defined $ts ? $ts * 1000 : undef;
	}
	if ($u =~ /^([A-Z]{3,9})$/ && exists $weekday{lc(substr($u, 0, 3))}) {
		my $want = $weekday{lc(substr($u, 0, 3))};
		my $base = eval { Time::Local::timelocal(0, $m, $h, $D, $M - 1, $Y) };
		return undef unless defined $base;
		my $got = (localtime($base))[6];
		my $back = ($got - $want) % 7;
		$back += 7 if $back < 0;
		my $ts = $base - $back * 86400;
		$ts -= 7 * 86400 if $ts * 1000 > $now;
		return $ts * 1000;
	}
	my $ts = eval { Time::Local::timelocal(0, $m, $h, $D, $M - 1, $Y) };
	return undef unless defined $ts;
	$ts -= 86400 if $ts * 1000 > $now;
	$ts -= 86400 if $u eq 'YESTERDAY';
	return $ts * 1000;
}

# Returns an arrayref of { conversation, contact, sender, text, incoming,
# timestamp }. The conversation is the thread's display name ("Elise Dekker"),
# the contact is the house person app of that name when one exists (else the
# unformatted name) and incoming is false for the account owner's own lines.
# The account owner is whichever speaker is not the thread's partner, unless
# the caller names one.
sub accessibility_transcript_chat_messages($text, $arg = undef) {
	$arg = {} unless ref $arg eq 'HASH';
	my $now = (defined $arg->{'now'} && $arg->{'now'} =~ /^\d+$/) ? $arg->{'now'} + 0 : (eval { &subs::rightNow() } || 0);
	my $owner = '';
	if (defined $arg->{'owner'} && !ref $arg->{'owner'}) {
		$owner = lc($arg->{'owner'});
		$owner =~ s/^\s+|\s+$//g;
		$owner =~ s/^([^ ]+).*/$1/;
	}
	my %person_app;
	if (ref $arg->{'people'} eq 'HASH') {
		%person_app = %{ $arg->{'people'} };
	}
	else {
		my $index = eval { &subs::people_index() } || {};
		foreach my $app ( @{ ref $index->{'person_apps'} eq 'ARRAY' ? $index->{'person_apps'} : [] } ) {
			next unless defined $app && length $app;
			my $display = &subs::format_name($app);
			$person_app{lc($display)} = $app if length $display;
		}
	}
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my @out;
	my %seen;
	my $partner = '';
	my $at;
	my $pending;
	foreach my $raw ( split /\n/, (defined $text ? "$text" : '') ) {
		my $line = $raw;
		$line =~ s/\r$//;
		$line =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
		$line =~ s/^\s+|\s+$//g;
		$line =~ s/[ \t]+/ /g;
		next unless length $line;
		my $prev_pending = $pending;
		$pending = undef;
		if ($line =~ /^(.+?),\s*Thread details$/i) {
			$partner = $1;
			$partner =~ s/^\s+|\s+$//g;
			$at = undef;
			next;
		}
		if ($line =~ /^(.+?)\s+AT\s+(\d{1,2}):(\d{2})\s*([AP])\.?M\.?$/i) {
			my $ts = &_accessibility_chat_mark_time($1, $2, $3, $4, $now);
			$at = $ts if defined $ts;
			next;
		}
		if ($line =~ /^(\d{1,2}):(\d{2})\s*([AP])\.?M\.?$/i) {
			my $ts = &_accessibility_chat_mark_time('', $1, $2, $3, $now);
			$at = $ts if defined $ts;
			next;
		}
		unless ($line =~ /^(.*?)(?:,\s*)?double tap to see sent\/receive date and time,\s*double tap and hold to react on message$/i) {
			# a message whose text wrapped peeks out as "<Sender>, <text>" one
			# line above its instruction-suffixed tail
			if ($line =~ /^(.+?),\s*(.+)$/ && &_accessibility_chat_sender($1)) {
				my ($w, $t) = ($1, $2);
				$w =~ s/^\s+|\s+$//g;
				$t =~ s/^\s+|\s+$//g;
				$pending = [ $w, $t ] if length $t;
			}
			next;
		}
		my $head = $1;
		$head =~ s/^\s+|\s+$//g;
		next unless length $head;
		my ($who, $msg) = ('', '');
		if ($head =~ /^([^,]{1,60}),\s*(.+)$/ && &_accessibility_chat_sender($1)) {
			($who, $msg) = ($1, $2);
			$who =~ s/^\s+|\s+$//g;
			$msg =~ s/^\s+|\s+$//g;
		}
		else {
			$msg = $head;
			if ($prev_pending) {
				$who = $prev_pending->[0];
				$msg = $prev_pending->[1] . "\n" . $msg;
			}
			elsif (@out) {
				# a wrapped continuation with no captured first line continues
				# the message before it
				$out[-1]->{'text'} .= "\n" . $msg;
				next;
			}
			else { next; }
		}
		next unless length $msg && length $who;
		next unless length $partner;
		my $sf = lc($who);
		$sf =~ s/^([^ ]+).*/$1/;
		my $pf = lc($partner);
		$pf =~ s/^([^ ]+).*/$1/;
		my $incoming = ($sf eq $pf) ? 1 : 0;
		if (length $owner) {
			$incoming = ($sf eq $owner) ? 0 : 1;
		}
		my $contact = $person_app{lc($partner)} || &subs::unformat_name($partner);
		next unless length $contact;
		my $key = join "\x1f", $contact, $who, $msg;
		next if $seen{$key}++;
		push @out, {
			conversation => $partner,
			contact      => $contact,
			sender       => $who,
			text         => $msg,
			incoming     => $incoming,
			timestamp    => (defined $at ? $at : $now),
		};
	}
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return \@out;
}

1;
