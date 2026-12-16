package subs;

# Accessibility settings, kept per machine in the JawnOS settings blob at
# app __president, setting accessibility, keyed by signatorial. The phone's
# Android accessibility service is the source of truth for this machine and is
# reached through the device bridge; other machines keep their settings here
# until their own service arrives (Linux later). The JSON shape is the same one
# the Android service reads:
#   { enabled, capture_text, screenshot_fallback, debounce_ms, max_nodes,
#     keep_snapshots, apps => [ { package, label, mode } ] }
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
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
		capture_text        => Mojo::JSON::true(),
		screenshot_fallback => Mojo::JSON::false(),
		debounce_ms         => 600,
		max_nodes           => 400,
		keep_snapshots      => 10,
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
			push @apps, { package => $package, label => $label, mode => $mode };
		}
	}
	return {
		enabled             => _accessibility_bool($data->{'enabled'}, 1),
		capture_text        => _accessibility_bool($data->{'capture_text'}, 1),
		screenshot_fallback => _accessibility_bool($data->{'screenshot_fallback'}, 0),
		debounce_ms         => _accessibility_int($data->{'debounce_ms'}, 600, 100, 10000),
		max_nodes           => _accessibility_int($data->{'max_nodes'}, 400, 50, 2000),
		keep_snapshots      => _accessibility_int($data->{'keep_snapshots'}, 10, 1, 100),
		apps                => \@apps,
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

1;
