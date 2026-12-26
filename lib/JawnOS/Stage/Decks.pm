package JawnOS::Stage::Decks;

# Stage's console deck read model: one stored reading of the Audio, Video and
# Lights decks plus the show cue row. It adds no store and writes nothing; each
# deck reads the owning app's existing record:
#
#   audio   the house patch plan and its switch from JawnOS::Domain::Audio
#           (`audio_plan_read`, `audio_manage_read`, `audio_uplink_read`), the
#           Music routing map (`music/mao`) and the player cache's transport.
#   video   Music's per-screen on/off and quality-cap map (`music/mvo`), the
#           `music/video` producer choice, and the screens it names.
#   lights  the Stage devices whose driver drives a light or pin; the lighting
#           engine itself is not built, so the deck says engine => 0 rather
#           than inventing a look.
#   cue     the stored show cue lists and this machine's cue position and held
#           flag from JawnOS::Stage::Show.
#
# A missing settings row or cache row is an empty reading, not an error. The
# read never probes a live engine, board or speaker. `stage_deck_read()` returns
# one hash the `/manager/stage/state` route and a test can read.

use strict;
use warnings;

use Mojo::JSON qw(decode_json);

require JawnOS::Stage::Devices;
require JawnOS::Stage::Store;
require JawnOS::Stage::Show;

my %VIDEO_CAP = map { $_ => 1 } qw(auto high medium low lowest);
my %LIGHT_DRIVER = map { $_ => 1 } qw(pin relay pwm light);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _number {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

sub _setting_hash {
	my ($setting) = @_;
	my $raw = eval {
		&subs::setting_grabber({ app => 'music', setting => $setting });
	};
	return {} unless defined $raw && !ref $raw && length $raw;
	my $decoded = eval { decode_json($raw) };
	return ref $decoded eq 'HASH' ? $decoded : {};
}

# An mvo entry is either the legacy 'on'/'off' or { on => 0|1, cap => ... }.
# The reader mirrors Music's own `music_video_entry` without calling Manager.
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

sub _audio_deck {
	my $plan = eval { &subs::audio_plan_read() };
	my $plan_error = $@ || '';
	my $manage = eval { &subs::audio_manage_read() } ? 1 : 0;
	my $uplink = eval { &subs::audio_uplink_read() };
	$uplink = _text($uplink);

	my $player = eval { &subs::cache_get({ app => 'music', context => 'player' }) };
	$player = ref $player eq 'HASH' ? $player : {};
	my $current = _number($player->{'currentTime'});
	my $duration = _number($player->{'duration'});
	my $transport = {
		playing     => $player->{'state'} ? 1 : 0,
		file        => _text($player->{'file'}),
		key         => _text($player->{'key'}),
		title       => _text($player->{'title'}),
		artist      => _text($player->{'artist'}),
		album       => _text($player->{'album'}),
		currentTime => (defined $current ? $current : 0),
		duration    => (defined $duration && $duration > 0 ? $duration : 0),
	};
	my $mao = _setting_hash('mao');

	my %deck = (
		manage    => $manage,
		uplink    => $uplink,
		mao       => $mao,
		transport => $transport,
	);
	if (ref $plan eq 'HASH') {
		$plan_error =~ s/\s+\z//;
		$deck{'plan'} = $plan;
		$deck{'counts'} = {
			sources => scalar @{ ref $plan->{'sources'} eq 'ARRAY' ? $plan->{'sources'} : [] },
			buses   => scalar @{ ref $plan->{'buses'}   eq 'ARRAY' ? $plan->{'buses'}   : [] },
			sinks   => scalar @{ ref $plan->{'sinks'}   eq 'ARRAY' ? $plan->{'sinks'}   : [] },
			routes  => scalar @{ ref $plan->{'routes'}  eq 'ARRAY' ? $plan->{'routes'}  : [] },
			master  => scalar @{ ref $plan->{'master'}  eq 'ARRAY' ? $plan->{'master'}  : [] },
		};
	}
	else {
		$deck{'ok'} = 0;
		$deck{'error'} = 'the house audio plan could not be read'
			. (length $plan_error ? ": $plan_error" : '');
	}
	return \%deck;
}

sub _video_deck {
	my $mvo = _setting_hash('mvo');
	my $settings = _setting_hash('video');
	my @screens;
	for my $key ( sort keys %{ $mvo } ) {
		next if ref $key;
		my ($enabled, $cap) = _video_entry($mvo->{$key});
		push @screens, {
			key     => $key,
			label   => ($key eq 'me' ? 'this machine' : $key),
			enabled => $enabled,
			cap     => $cap,
		};
	}
	return {
		ok       => 1,
		mvo      => $mvo,
		settings => $settings,
		screens  => \@screens,
		count    => scalar @screens,
		enabled  => scalar(grep { $_->{'enabled'} } @screens),
		engine   => {
			remote => ($settings->{'remote_engine'} ? 1 : 0),
		},
	};
}

sub _lights_deck {
	my $devices = eval { &JawnOS::Stage::Devices::stage_device_list() } || [];
	my @lights;
	for my $device ( @{ ref $devices eq 'ARRAY' ? $devices : [] } ) {
		next unless ref $device eq 'HASH';
		my $driver = lc _text($device->{'driver'});
		next unless $LIGHT_DRIVER{$driver};
		my $capabilities = ref $device->{'capabilities'} eq 'ARRAY'
			? [ map { _text($_) } grep { !ref $_ } @{ $device->{'capabilities'} } ]
			: [];
		push @lights, {
			name         => _text($device->{'name'}),
			room         => _text($device->{'room'}),
			kind         => _text($device->{'kind'}),
			driver       => $driver,
			pin          => _text($device->{'pin'}),
			component    => _text($device->{'component'}),
			capabilities => $capabilities,
		};
	}
	return {
		ok       => 1,
		engine   => 0,
		devices  => \@lights,
		count    => scalar @lights,
		note     => 'the lighting engine is not built yet; the deck lists the pin, relay, pwm and light devices',
	};
}

sub _cue_deck {
	my $shows = eval { &JawnOS::Stage::Store::stage_show_list() } || [];
	my @listed;
	my %states;
	for my $show ( @{ ref $shows eq 'ARRAY' ? $shows : [] } ) {
		next unless ref $show eq 'HASH';
		my $name = _text($show->{'name'});
		next unless length $name;
		my $cues = ref $show->{'cues'} eq 'ARRAY' ? $show->{'cues'} : [];
		push @listed, {
			name  => $name,
			room  => _text($show->{'room'}),
			cues  => scalar @{ $cues },
			cue_list => [ map {
				ref $_ eq 'HASH'
					? {
						name     => _text($_->{'name'}),
						scene    => _text($_->{'scene'}),
						room     => _text($_->{'room'}),
						mode     => _text($_->{'mode'}),
						critical => (defined $_->{'critical'} && !ref $_->{'critical'}
							&& "$_->{'critical'}" =~ /^(?:0|no|off|false)$/i) ? 0 : 1,
						(defined $_->{'follow'} && ref $_->{'follow'} eq 'HASH'
							? (follow => $_->{'follow'}) : ()),
					}
					: ()
			} @{ $cues } ],
		};
		my $state = eval { &JawnOS::Stage::Show::stage_show_state($name) };
		$states{$name} = {
			last => ref $state eq 'HASH' ? 0 + ($state->{'last'} // -1) : -1,
			held => ref $state eq 'HASH' && $state->{'held'} ? 1 : 0,
		};
	}
	return {
		ok      => 1,
		shows   => \@listed,
		count   => scalar @listed,
		states  => \%states,
	};
}

sub _room_norm {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	my $name = eval { &subs::unformat_name($value) };
	$name = _text($value) if !defined $name || ref $name;
	$name = lc "$name";
	$name =~ s/[^a-z0-9]+/ /g;
	$name =~ s/^\s+|\s+$//g;
	return $name;
}

# The current state of every two-way network receiver (Yamaha YXC or
# Denon/Marantz IP), optionally narrowed to one room. A read failure is a named
# error on that entry, never a guessed state (job 00000204).
sub stage_receiver_states {
	my ($room) = @_;
	my $ready = eval {
		require JawnOS::Stage::Devices;
		require JawnOS::Stage::Driver;
		JawnOS::Stage::Driver->can('stage_device_state') ? 1 : 0;
	};
	return [] unless $ready;
	my $devices = eval { JawnOS::Stage::Devices::stage_device_list() } || [];
	my $want_room = defined $room && length _text($room) ? _room_norm($room) : '';
	my @out;
	for my $device ( @{ $devices } ) {
		next unless ref $device eq 'HASH';
		my $protocol = lc _text($device->{'protocol'});
		next unless $protocol eq 'yamaha' || $protocol eq 'denon' || $protocol eq 'marantz';
		next if length $want_room && _room_norm($device->{'room'}) ne $want_room;
		my $state = eval { JawnOS::Stage::Driver::stage_device_state($device) };
		$state = { 'ok' => 0, 'error' => 'no state readback' } unless ref $state eq 'HASH';
		push @out, {
			'name'     => _text($device->{'name'}),
			'room'     => _text($device->{'room'}),
			'protocol' => $protocol,
			'ok'       => $state->{'ok'} ? 1 : 0,
			'state'    => $state->{'state'},
			'error'    => $state->{'error'},
		};
	}
	return \@out;
}

sub stage_deck_read {
	my ($spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	return {
		ok        => 1,
		audio     => _audio_deck(),
		video     => _video_deck(),
		lights    => _lights_deck(),
		cue       => _cue_deck(),
		receivers => stage_receiver_states(),
		source    => 'stored',
	};
}

1;
