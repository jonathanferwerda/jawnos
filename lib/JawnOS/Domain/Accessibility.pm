package subs;

# Accessibility settings, kept per machine in the JawnOS settings blob at
# app __president, setting accessibility, keyed by signatorial. The phone's
# Android accessibility service is the source of truth for this machine and is
# reached through the device bridge; other machines keep their settings here
# until their own service arrives (Linux later). The JSON shape is the same one
# the Android service reads:
#   { enabled, paused, capture_text, screenshot_fallback, redact_fields,
#     debounce_ms, max_nodes, keep_snapshots, retention_minutes, audit_keep,
#     blocked_packages => [], apps => [ { package, label, mode, account } ] }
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
			my $account = defined $app->{'account'} && !ref $app->{'account'} ? $app->{'account'} : '';
			$account =~ s/^\s+|\s+$//g;
			$account =~ s/[\x00-\x1f]//g;
			$account = substr($account, 0, 200);
			push @apps, { package => $package, label => $label, mode => $mode, account => $account };
		}
	}
	my (@blocked, %seen_blocked);
	my $raw_blocked = $data->{'blocked_packages'};
	my @blocked_in = ref $raw_blocked eq 'ARRAY' ? @{$raw_blocked}
		: (defined $raw_blocked && !ref $raw_blocked ? split(/[\s,]+/, $raw_blocked) : ());
	foreach my $pkg ( @blocked_in ) {
		next if ref $pkg;
		$pkg = "$pkg";
		$pkg =~ s/^\s+|\s+$//g;
		$pkg =~ s/[\x00-\x1f]//g;
		next if $pkg eq '';
		$pkg = substr($pkg, 0, 200);
		next if $seen_blocked{$pkg}++;
		push @blocked, $pkg;
		last if @blocked >= 100;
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

# --- Libro accessibility snapshot -> bank lines ------------------------------
# The Libro app screen prints each row as "<description><amount><balance>"
# with no separators (e.g. "EFTPOS Flash Purchase; Dairy Mart Wyoming
# Onca-$53.10$22.94"), grouped under "Mon DD, YYYY" headings. The last two
# currency tokens on a row are the amount and the running balance; anything
# earlier is part of the description (Libro puts a service charge inside an
# e-transfer row's description).
sub accessibility_libro_lines($text) {
	require Time::Local;
	my %month = (
		jan => 1, feb => 2, mar => 3, apr => 4, may => 5, jun => 6,
		jul => 7, aug => 8, sep => 9, oct => 10, nov => 11, dec => 12,
	);
	my ($date_ts, @lines, $file_balance);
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
		push @lines, {
			timestamp   => $date_ts,
			amount      => $amt->{'value'},
			balance     => $bal->{'value'},
			description => $description,
			type        => ($description =~ /\be[\s-]?transfer\b/i ? 'Transfer' : ''),
		};
	}
	# The screenshot lists newest rows first. Pick the balance of the newest
	# dated row for the closing figure, then return lines oldest-first for the
	# same matcher the CSV/OFX importer uses.
	if (scalar @lines) {
		my ($newest) = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @lines;
		$file_balance = $newest->{'balance'};
	}
	@lines = sort { $a->{'timestamp'} <=> $b->{'timestamp'} || $a->{'description'} cmp $b->{'description'} } @lines;
	return (\@lines, $file_balance);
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

1;
