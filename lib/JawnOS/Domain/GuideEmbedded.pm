package subs;

# The Guide's embedded answers: the boards, watches and decks the Embedded
# panel shows, as the panel reads them - which ones there are and whether
# they are online, each one's battery (and the lowest), how many rooms a
# watch or deck shows, and what firmware each runs against the image this
# machine has staged. Read-only and bounded: nothing here dials a board,
# probes the network or sends anything. A live /device_query probe stays
# the panel's own refresh; these answers read the house's last sightings,
# exactly as the panel's presence route and the System levels card do.
#
# Sources, the same ones the panel and its routes read, read directly
# because a Domain sub may not call Manager helpers (t/49):
# - the device list, battery, online state, link and last-seen time come
#   from the levels caches embedded_levels_cache and levels_snapshot read
#   (app '__president', context 'levels', subcontexts 'embedded' and
#   'current' - the current snapshot's devices are levels_devices'
#   deduplicated merge of every machine's sightings, host included);
#   the panel's device_query route falls back to that same snapshot when
#   a board cannot answer live;
# - room_count, the firmware version a device reported and its auto-OTA
#   flag come from the device's own operator_door setting row
#   (app = its purpose, setting 'operator_door', subsetting = chip_id,
#   JSON __specs), which embedded_grabber and firmware_status read; the
#   panel's room_count fallback (the 'me' room_count setting) is honoured
#   the same way;
# - the staged firmware image, its version and whether it is provably
#   current come from firmware_staged (Domain/Firmware.pm), the check
#   the OTA route itself makes before it may push.
#
# Boundaries, by construction: these are the house's boards, watches and
# decks. The host computer's own battery is the power app's (the levels
# snapshot's machines are never listed here), a person's whereabouts are
# people's/travel's, and a house room's climate or lights are the house
# app's - a board's "rooms" here are only the room grids a watch or deck
# shows, never physical rooms being occupied. The phone torch and the
# NFC reader are one-shot phone acts with no held state anywhere: their
# modes say so rather than inventing a reading. Firmware is status only:
# sending an update by words is out of scope (see embedded_intent_plan),
# and no mode here triggers OTA, Now Me or any other write.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_embedded_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_embedded_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_embedded_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/ && $ms > 0;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y at %I:%M%P');
}

sub _guide_embedded_norm {
	my ($v) = @_;
	my $s = lc _guide_embedded_clean($v);
	$s =~ s/[^a-z0-9]+//g;
	return $s;
}

# The word a person uses for a purpose: a teletype is a deck, a
# microcontroller is a board.
sub _guide_embedded_purpose_word {
	my ($purpose) = @_;
	my $p = lc(_guide_embedded_clean($purpose));
	return 'watch' if $p eq 'watch';
	return 'deck' if $p eq 'teletype' || $p eq 'deck';
	return 'board' if $p eq 'microcontroller' || $p eq 'board';
	return $p if length $p;
	return 'device';
}

sub _guide_embedded_purpose_of {
	my ($word) = @_;
	my $w = lc _guide_embedded_clean($word);
	return 'watch' if $w eq 'watch';
	return 'teletype' if $w eq 'teletype' || $w eq 'deck' || $w eq 't-deck';
	return 'microcontroller'
		if $w eq 'microcontroller' || $w eq 'board' || $w eq 'pico' || $w eq 'alarmclock';
	return '';
}

# Every board the levels caches hold, deduplicated by chip (the current
# snapshot already merged every machine's sightings; the embedded cache
# is this machine's own scan). Newest sighting wins, as levels_devices
# keeps it. Rows with no chip and no name are not devices.
sub _guide_embedded_devices {
	my (%by_chip, @order);
	my $take = sub {
		my ($d) = @_;
		return unless ref $d eq 'HASH';
		my $chip = _guide_embedded_clean($d->{'chip_id'});
		my $key = length $chip ? 'c:' . $chip : 'n:' . lc(_guide_embedded_clean($d->{'name'}));
		return unless length $key && $key ne 'n:';
		my $cur = $by_chip{$key};
		if (!$cur) {
			$by_chip{$key} = $d;
			push @order, $key;
			return;
		}
		my $better = (defined $d->{'battery'} && !defined $cur->{'battery'})
			|| (($d->{'seen'} || 0) > ($cur->{'seen'} || 0));
		$by_chip{$key} = $d if $better;
	};
	foreach my $subcontext ('current', 'embedded') {
		my $snap = eval {
			&subs::cache_get({ app => '__president', context => 'levels', subcontext => $subcontext });
		};
		next unless ref $snap eq 'HASH' && ref $snap->{'devices'} eq 'ARRAY';
		$take->($_) foreach @{ $snap->{'devices'} };
	}
	my @devices = map { $by_chip{$_} } @order;
	@devices = sort {
		lc($a->{'name'} || $a->{'chip_id'} || '') cmp lc($b->{'name'} || $b->{'chip_id'} || '')
	} @devices;
	return \@devices;
}

sub _guide_embedded_label {
	my ($d) = @_;
	my $name = _guide_embedded_clean($d->{'name'});
	$name = _guide_embedded_clean($d->{'model'}) unless length $name;
	$name = _guide_embedded_purpose_word($d->{'purpose'}) unless length $name;
	return $name;
}

# A device's operator_door specs (room_count, fw_version, auto_ota) as
# embedded_grabber reads them; {} when there is no door on record.
sub _guide_embedded_specs {
	my ($d) = @_;
	my $purpose = $d->{'purpose'} // '';
	my $chip = $d->{'chip_id'} // '';
	return {} unless length $purpose && length $chip;
	my $raw = eval {
		&subs::setting_grabber({ app => $purpose, setting => 'operator_door', subsetting => $chip });
	};
	my $door = (defined $raw && length "$raw") ? (eval { decode_json("$raw") } || {}) : {};
	return {} unless ref $door eq 'HASH' && ref $door->{'__specs'} eq 'HASH';
	return $door->{'__specs'};
}

# How many rooms a watch or deck shows: its door's room_count, then the
# panel's 'me' fallback setting, then the panel's default of 2. A board
# (microcontroller) shows pins instead and has no rooms.
sub _guide_embedded_room_count {
	my ($d, $specs) = @_;
	return undef if ($d->{'purpose'} // '') eq 'microcontroller';
	my $n = _guide_embedded_num($specs->{'room_count'});
	if (!defined $n) {
		my $chip = $d->{'chip_id'} // '';
		if (length $chip) {
			my $fallback = eval {
				&subs::setting_grabber({ app => 'me', setting => 'room_count', subsetting => $chip });
			};
			$n = _guide_embedded_num($fallback);
		}
	}
	$n = 2 unless defined $n && $n >= 0 && $n <= 100;
	return int($n);
}

sub _guide_embedded_battery {
	my ($d) = @_;
	my $pct = _guide_embedded_num($d->{'battery'});
	$pct = _guide_embedded_num($d->{'percentage'}) unless defined $pct;
	my $mv = _guide_embedded_num($d->{'battery_mv'});
	$mv = _guide_embedded_num($d->{'mv'}) unless defined $mv;
	return ($pct, $mv);
}

sub _guide_embedded_battery_phrase {
	my ($d) = @_;
	my ($pct, $mv) = _guide_embedded_battery($d);
	my @bits;
	push @bits, int($pct + ($pct >= 0 ? 0.5 : -0.5)) . '%' . (defined $mv ? ' (' . int($mv) . ' mV)' : '') if defined $pct;
	push @bits, int($mv) . ' mV' if !defined $pct && defined $mv;
	my $status = lc _guide_embedded_clean($d->{'status'});
	push @bits, $status if length $status && $status =~ /^(?:charging|discharging|full|charged)$/;
	return join(' ', @bits);
}

sub _guide_embedded_line {
	my ($d) = @_;
	my $line = _guide_embedded_label($d) . ' (' . _guide_embedded_purpose_word($d->{'purpose'});
	$line .= ', online' if $d->{'online'};
	$line .= ', offline' unless $d->{'online'};
	my $bp = _guide_embedded_battery_phrase($d);
	$line .= ', ' . $bp if length $bp;
	my $link = _guide_embedded_clean($d->{'link'});
	$line .= ', ' . $link if $d->{'online'} && length $link;
	my $host = _guide_embedded_clean($d->{'host'});
	$line .= ', seen by ' . $host if length $host;
	$line .= ')';
	return $line;
}

# The names a device settles on: exact by name, model, chip or purpose
# word first, then by name substring - the presence route's resolution.
# Returns (unique_or_undef, \@candidates).
sub _guide_embedded_resolve {
	my ($want, $devices) = @_;
	$want = _guide_embedded_clean($want);
	return (undef, []) unless length $want;
	my $wkey = _guide_embedded_norm($want);
	my $purpose = _guide_embedded_purpose_of($want);
	my @exact;
	foreach my $d (@{$devices}) {
		my $hit = 0;
		$hit = 1 if length $wkey && _guide_embedded_norm($d->{'name'}) eq $wkey;
		$hit = 1 if length $wkey && _guide_embedded_norm($d->{'model'}) eq $wkey;
		$hit = 1 if length $wkey && _guide_embedded_norm($d->{'chip_id'}) eq $wkey;
		$hit = 1 if length $purpose && ($d->{'purpose'} // '') eq $purpose;
		push @exact, $d if $hit;
	}
	return ($exact[0], \@exact) if @exact == 1;
	return (undef, \@exact) if @exact > 1;
	my @loose;
	foreach my $d (@{$devices}) {
		my $hay = _guide_embedded_norm($d->{'name'} . ' ' . $d->{'model'});
		push @loose, $d if length $wkey && index($hay, $wkey) >= 0;
	}
	return ($loose[0], \@loose) if @loose == 1;
	return (undef, \@loose);
}

sub _guide_embedded_lowest {
	my ($devices) = @_;
	my ($best, $best_pct);
	foreach my $d (@{$devices}) {
		my ($pct) = _guide_embedded_battery($d);
		next unless defined $pct;
		if (!defined $best_pct || $pct < $best_pct) {
			$best = $d;
			$best_pct = $pct;
		}
	}
	return $best;
}

# The staged image for a purpose, asked once per answer: the same check
# the OTA route makes, memoized so an all-boards answer hashes it once.
sub _guide_embedded_staged {
	my ($memo, $purpose) = @_;
	return $memo->{$purpose} if exists $memo->{$purpose};
	my $staged = eval { &subs::firmware_staged($purpose) };
	$staged = {} unless ref $staged eq 'HASH';
	$memo->{$purpose} = $staged;
	return $staged;
}

sub _guide_embedded_fw_phrase {
	my ($d, $specs, $memo) = @_;
	my $label = _guide_embedded_label($d);
	my $staged = _guide_embedded_staged($memo, $d->{'purpose'} // '');
	my $running = _guide_embedded_clean($specs->{'fw_version'});
	$running = _guide_embedded_clean($d->{'version'}) unless length $running;
	my $latest = _guide_embedded_clean($staged->{'staged_version'});
	$latest = _guide_embedded_clean($staged->{'version'}) unless length $latest && $staged->{'sidecar'};
	my $phrase = $label . ' firmware: ';
	$phrase .= length $running ? 'running v' . $running : 'no version on record';
	if ($staged->{'exists'}) {
		if (length $running && length $latest && $running eq $latest) {
			$phrase .= '; up to date';
		}
		elsif (length $latest) {
			$phrase .= '; staged v' . $latest . ($running ne $latest ? ' is newer' : '');
		}
		if ($staged->{'current'}) {
			$phrase .= ' and provably current';
		}
		elsif ($staged->{'reason'}) {
			my $reason = _guide_embedded_clean($staged->{'reason'});
			$phrase .= '; the staged image is not current (' . $reason . ')';
		}
	}
	else {
		$phrase .= '; no image is staged on this machine'
			. (length $running ? '' : ' - run stage_firmware');
	}
	my $auto = lc _guide_embedded_clean($specs->{'auto_ota'});
	$phrase .= '; automatic updates ' . ($auto eq 'on' ? 'on' : 'off') if length $auto;
	return $phrase;
}

sub _guide_embedded_detail {
	my ($d) = @_;
	my $specs = _guide_embedded_specs($d);
	my $memo = {};
	my @bits = _guide_embedded_line($d);
	my $rooms = _guide_embedded_room_count($d, $specs);
	push @bits, defined $rooms ? "shows $rooms rooms" : 'has no rooms to show';
	push @bits, _guide_embedded_fw_phrase($d, $specs, $memo);
	my $seen = _guide_embedded_when($d->{'seen'});
	$seen = 'seen ' . $seen if ($d->{'seen'} // '') =~ /^[0-9]+$/ && $d->{'seen'} > 0;
	return join('; ', @bits) . '.';
}

sub guide_embedded_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_embedded_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'list' if $mode eq 'boards' || $mode eq 'devices' || $mode eq 'all';
	$mode = 'battery' if $mode eq 'batteries' || $mode eq 'charge' || $mode eq 'levels';
	$mode = 'lowest' if $mode eq 'lowest_battery';
	$mode = 'presence' if $mode eq 'online' || $mode eq 'who_is_online' || $mode eq 'seen';
	$mode = 'rooms' if $mode eq 'room_count' || $mode eq 'room_counts';
	$mode = 'ota' if $mode eq 'firmware' || $mode eq 'updates' || $mode eq 'update_status' || $mode eq 'versions';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'one' if $mode eq 'device' || $mode eq 'detail' || $mode eq 'read';
	$mode = 'status' if $mode eq 'summary';
	my %known = map { $_ => 1 } qw(status list battery lowest presence rooms ota flashlight nfc counts one);
	return { ok => 0, error => 'I could not read that embedded question.' } unless $known{$mode};

	if ($mode eq 'flashlight') {
		my $device = eval { &subs::device_setter() } || '';
		my $mobile = ($device // '') eq 'mobile';
		return { ok => 1, speech => 'I do not hold a reading of the phone torch\'s state: nothing records whether the flashlight is on. '
			. ($mobile
				? 'This machine is a phone, so its flashlight can be turned on or off as a staged action for confirmation.'
				. ' Ask me to turn the flashlight on or off and I will stage it; I will not guess its state.'
				: 'This machine is not a phone, so it has no flashlight to turn on.') };
	}
	if ($mode eq 'nfc') {
		return { ok => 1, speech => 'NFC here is one-shot: a scan arms the phone reader for a single tag, and nothing holds a standing on/off state to read. '
			. 'Ask me to start an NFC scan and I will stage it for confirmation.' };
	}

	my $devices = _guide_embedded_devices();
	my $want = _guide_embedded_clean($args->{'name'} // $args->{'device'} // $args->{'q'} // $args->{'search'} // '');
	$want = _guide_embedded_clean($args->{'chip_id'}) unless length $want;
	my $edt = _guide_embedded_clean($args->{'edt'} // $args->{'purpose'} // $args->{'type'} // '');
	if (length $edt) {
		my $purpose = _guide_embedded_purpose_of($edt);
		$purpose = lc $edt unless length $purpose;
		$devices = [ grep { ($_->{'purpose'} // '') eq $purpose } @{$devices} ] if length $purpose;
	}

	my $count = _guide_embedded_num($args->{'count'});
	$count = 10 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	if ($mode eq 'counts') {
		my %by_purpose;
		my ($online, $with_battery) = (0, 0);
		foreach my $d (@{$devices}) {
			$by_purpose{ _guide_embedded_purpose_word($d->{'purpose'}) }++;
			$online++ if $d->{'online'};
			my ($pct) = _guide_embedded_battery($d);
			$with_battery++ if defined $pct;
		}
		my $total = scalar @{$devices};
		return { ok => 1, speech => 'No boards, watches or decks are known to this machine.' } unless $total;
		my @parts;
		foreach my $word (sort keys %by_purpose) {
			my $n = $by_purpose{$word};
			my $w = $word;
			$w = 'watches' if $w eq 'watch' && $n != 1;
			$w .= 's' if $w ne 'watches' && $n != 1 && $w !~ /s$/;
			push @parts, "$n $w";
		}
		my $offline = $total - $online;
		return { ok => 1, speech => "$total boards (" . join(', ', @parts) . "); $online online, $offline offline; "
			. "$with_battery with a battery reading." };
	}

	unless (@{$devices}) {
		return { ok => 1, speech => 'No boards, watches or decks are known to this machine.'
			. (length $want ? ' I do not know one called ' . $want . '.' : '') };
	}

	# A named device settles uniquely or not at all; guessing between two
	# boards that share a word would read the wrong battery aloud.
	my $named;
	if (length $want) {
		my ($one, $candidates) = _guide_embedded_resolve($want, $devices);
		if (!$one && @{$candidates}) {
			my @names = map { _guide_embedded_label($_) . ' (' . _guide_embedded_purpose_word($_->{'purpose'}) . ')' } @{$candidates};
			return { ok => 1, speech => 'That name matches more than one device: ' . join(', ', @names) . '. Name the watch, deck or board you mean.' };
		}
		if (!$one) {
			return { ok => 1, speech => 'I do not know a watch, deck or board called ' . $want . '.' };
		}
		$named = $one;
	}

	if ($mode eq 'status') {
		my ($online) = (0);
		my %by_purpose;
		foreach my $d (@{$devices}) {
			$by_purpose{ _guide_embedded_purpose_word($d->{'purpose'}) }++;
			$online++ if $d->{'online'};
		}
		my $total = scalar @{$devices};
		my @parts;
		foreach my $word (sort keys %by_purpose) {
			my $w = $word;
			$w = 'watches' if $w eq 'watch' && $by_purpose{$word} != 1;
			$w .= 's' if $w ne 'watches' && $by_purpose{$word} != 1 && $w !~ /s$/;
			push @parts, "$by_purpose{$word} $w";
		}
		my $speech = "Boards ($total): $online online, " . ($total - $online) . ' offline'
			. (@parts ? '; ' . join(', ', @parts) : '') . '.';
		my $lowest = _guide_embedded_lowest($devices);
		if ($lowest) {
			my ($pct) = _guide_embedded_battery($lowest);
			$speech .= ' Lowest battery: ' . _guide_embedded_label($lowest) . ', ' . int($pct) . '%'
				. (length _guide_embedded_clean($lowest->{'status'}) ? ' and ' . lc(_guide_embedded_clean($lowest->{'status'})) : '')
				. ($lowest->{'online'} ? '' : ' (offline)') . '.';
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'list') {
		my @shown = @{$devices}[0 .. (@{$devices} > $count ? $count - 1 : $#{$devices})];
		my $speech = 'Boards (' . scalar(@{$devices}) . '): ' . join('; ', map { _guide_embedded_line($_) } @shown);
		$speech .= '; and ' . (@{$devices} - $count) . ' more' if @{$devices} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'battery' || $mode eq 'lowest') {
		if ($named) {
			my ($pct, $mv) = _guide_embedded_battery($named);
			my $speech = _guide_embedded_label($named) . ' battery: ';
			if (defined $pct) {
				$speech .= int($pct) . '%';
				$speech .= ' (' . int($mv) . ' mV)' if defined $mv;
				my $status = lc _guide_embedded_clean($named->{'status'});
				$speech .= ', ' . $status if length $status;
			}
			else {
				$speech .= 'no reading is held';
			}
			$speech .= $named->{'online'}
				? ', online' . (length _guide_embedded_clean($named->{'link'}) ? ' over ' . _guide_embedded_clean($named->{'link'}) : '')
				: ', offline, last seen ' . _guide_embedded_when($named->{'seen'});
			return { ok => 1, speech => $speech . '.' };
		}
		my @known = grep { my ($pct) = _guide_embedded_battery($_); defined $pct } @{$devices};
		return { ok => 1, speech => 'No board battery readings are held.' } unless @known;
		@known = sort {
			my ($ap) = _guide_embedded_battery($a);
			my ($bp) = _guide_embedded_battery($b);
			$ap <=> $bp
		} @known;
		if ($mode eq 'lowest') {
			my $d = $known[0];
			my ($pct) = _guide_embedded_battery($d);
			my $speech = 'Lowest battery: ' . _guide_embedded_label($d) . ' (' . _guide_embedded_purpose_word($d->{'purpose'})
				. '), ' . int($pct) . '%' . (length _guide_embedded_clean($d->{'status'}) ? ' and ' . lc _guide_embedded_clean($d->{'status'}) : '')
				. ($d->{'online'} ? ', online' : ', offline, last seen ' . _guide_embedded_when($d->{'seen'})) . '.';
			return { ok => 1, speech => $speech };
		}
		my @shown = @known[0 .. (@known > $count ? $count - 1 : $#known)];
		my $speech = 'Batteries, lowest first: ' . join('; ', map {
			my ($pct) = _guide_embedded_battery($_);
			_guide_embedded_label($_) . ' ' . int($pct) . '%'
				. (length _guide_embedded_clean($_->{'status'}) ? ' ' . lc _guide_embedded_clean($_->{'status'}) : '')
				. ($_->{'online'} ? '' : ' (offline)')
		} @shown);
		$speech .= '; and ' . (@known - $count) . ' more' if @known > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'presence') {
		if ($named) {
			my $speech = _guide_embedded_label($named) . ' (' . _guide_embedded_purpose_word($named->{'purpose'}) . ') ';
			if ($named->{'online'}) {
				$speech .= 'is online';
				$speech .= ' over ' . _guide_embedded_clean($named->{'link'}) if length _guide_embedded_clean($named->{'link'});
				$speech .= ', seen ' . _guide_embedded_when($named->{'seen'})
					if ($named->{'seen'} // '') =~ /^[0-9]+$/ && $named->{'seen'} > 0;
			}
			else {
				$speech .= 'is offline, last seen ' . _guide_embedded_when($named->{'seen'});
			}
			$speech .= '.';
			return { ok => 1, speech => $speech };
		}
		my @online = grep { $_->{'online'} } @{$devices};
		my @offline = grep { !$_->{'online'} } @{$devices};
		my $speech = @online
			? 'Online now: ' . join('; ', map { _guide_embedded_line($_) } @online) . '.'
			: 'No boards are online now.';
		$speech .= ' Offline: ' . join('; ', map {
			_guide_embedded_label($_) . ' (last seen ' . _guide_embedded_when($_->{'seen'}) . ')'
		} @offline) . '.' if @offline;
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'rooms') {
		my $one_rooms = sub {
			my ($d) = @_;
			my $rooms = _guide_embedded_room_count($d, _guide_embedded_specs($d));
			return _guide_embedded_label($d) . ' has no rooms to show (a board shows pins, not rooms)'
				unless defined $rooms;
			return _guide_embedded_label($d) . ' shows ' . $rooms . ($rooms == 1 ? ' room' : ' rooms');
		};
		if ($named) {
			return { ok => 1, speech => $one_rooms->($named) . '.' };
		}
		my @shown = @{$devices}[0 .. (@{$devices} > $count ? $count - 1 : $#{$devices})];
		my $speech = 'Rooms shown: ' . join('; ', map { $one_rooms->($_) } @shown);
		$speech .= '; and ' . (@{$devices} - $count) . ' more' if @{$devices} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'ota') {
		my $memo = {};
		my $tail = ' I only report firmware here: sending an update from words is out of scope, so use the Embedded panel\'s OTA button when you mean to send one.';
		if ($named) {
			return { ok => 1, speech => _guide_embedded_fw_phrase($named, _guide_embedded_specs($named), $memo) . '.' . $tail };
		}
		my @shown = @{$devices}[0 .. (@{$devices} > $count ? $count - 1 : $#{$devices})];
		my $speech = 'Firmware: ' . join('; ', map {
			_guide_embedded_fw_phrase($_, _guide_embedded_specs($_), $memo)
		} @shown);
		$speech .= '; and ' . (@{$devices} - $count) . ' more' if @{$devices} > $count;
		return { ok => 1, speech => $speech . '.' . $tail };
	}

	if ($mode eq 'one') {
		return { ok => 1, speech => 'Name a watch, deck or board to read.' } unless $named;
		return { ok => 1, speech => _guide_embedded_detail($named) };
	}

	return { ok => 0, error => 'I could not read that embedded question.' };
}

1;
