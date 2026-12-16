package gb;
use strict;
use warnings;
no warnings 'once';

# Wave 3 app actions: market needs/wish lists, reception and the clothesline,
# and the house's small state store. Same shape as perl/gb/03: an app whose help
# topic names it, a "do" the model may pick, a real route that answers JSON, the
# exact parameters that route reads, and a speech sub that reads only that JSON.
# A write carries a confirm, because the bridge proposes it before anything runs.
#
# The house actions are the honest gaps: laundry, a room's temperature and a
# door's lock are written by a sensor or a person through /manager/home/*. With
# no reading the speech says so; it never invents an appliance.

# A room or door label for speech: underscores to spaces, "the" only when the
# label is not already one of the house's own words.
sub _errand_action_the {
	my ($label) = @_;
	$label = defined $label && length $label ? $label : 'that room';
	$label =~ s/_/ /g;
	return $label =~ /^(?:the|my|our|this|that)\b/ ? $label : 'the ' . $label;
}

# A short spoken list: "Milk, Eggs and Bread", capped at four names.
sub _errand_action_names {
	my ($items, $max) = @_;
	$items = [] unless ref $items eq 'ARRAY';
	$max = 4 unless defined $max && $max > 0;
	my @names = grep { defined $_ && length } @{$items};
	return '' unless @names;
	my $extra = @names > $max ? @names - $max : 0;
	@names = @names[0 .. $max - 1] if $extra;
	my $said = @names == 1 ? $names[0]
		: @names == 2 ? $names[0] . ' and ' . $names[1]
		: join(', ', @names[0 .. $#names - 1]) . ' and ' . $names[-1];
	$said .= ', plus ' . $extra . ' more' if $extra;
	return $said;
}

push @gb::app_actions_fallback, (

	# ---- Market ----------------------------------------------------------
	{
		app => 'market', do => 'needs', kind => 'read',
		method => 'get', route => '/manager/market/needs',
		params => {},
		desc => 'read what you need from the store',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $items = ref $d->{'items'} eq 'ARRAY'
				? [ map { ref $_ eq 'HASH' ? ($_->{'text'} // '') : '' } @{ $d->{'items'} } ]
				: [];
			my $n = 0 + ($d->{'count'} // scalar @{$items});
			return 'You do not need anything from the store.' unless $n;
			my $names = &_errand_action_names($items);
			return 'You need ' . $n . ' thing' . ($n == 1 ? '' : 's') . ' from the store'
				. (length $names ? ': ' . $names : '') . '.';
		},
	},
	{
		app => 'market', do => 'wants', kind => 'read',
		method => 'get', route => '/manager/market/wants',
		params => {},
		desc => 'read your wish list',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $items = ref $d->{'items'} eq 'ARRAY'
				? [ map { ref $_ eq 'HASH' ? ($_->{'text'} // '') : '' } @{ $d->{'items'} } ]
				: [];
			my $n = 0 + ($d->{'count'} // scalar @{$items});
			return 'Your wish list is empty.' unless $n;
			my $names = &_errand_action_names($items);
			return 'Your wish list has ' . $n . ' thing' . ($n == 1 ? '' : 's')
				. (length $names ? ': ' . $names : '') . '.';
		},
	},
	{
		app => 'market', do => 'set_kind', kind => 'write',
		method => 'post', route => '/manager/market/item_kind',
		params => {
			text => 'the item on the list, in the person\'s words',
			kind => 'need or want, the list to move it to',
			uuid => 'the item\'s uuid when it is known, optional',
		},
		required => {
			text => 'the item to move',
			kind => 'the list to move it to',
		},
		confirm => 'I can move that item between the needs and the wish list. Confirm it and I will.',
		desc => 'move a shopping item to the need list or the wish list',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $text = ($d->{'text'} // '') ne '' ? $d->{'text'}
				: (($p->{'text'} // '') ne '' ? $p->{'text'} : 'that item');
			my $kind = (($d->{'kind'} // '') eq 'need' || ($p->{'kind'} // '') eq 'need') ? 'need' : 'want';
			my $found = defined $d->{'found'} ? (0 + $d->{'found'}) : 1;
			return 'I could not find ' . $text . ' on your list.' unless $found;
			my $list = $kind eq 'need' ? 'need list' : 'wish list';
			return 'Moved ' . $found . ' matching items to your ' . $list . '.' if $found > 1;
			return 'Moved ' . $text . ' to your ' . $list . '.';
		},
	},

	# ---- Phone / reception -----------------------------------------------
	{
		app => 'phone', do => 'screen_calls', kind => 'write',
		method => 'post', route => '/manager/sco/arm',
		params => {
			machine => 'the gateway machine, optional; the saved gateway is used otherwise',
		},
		required => {},
		confirm => 'I can arm the receptionist to screen the next call. Confirm it and I will.',
		desc => 'arm the receptionist so the next call is screened',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not arm the reception: ' . $err . '.' if length $err;
			return 'I armed the receptionist for the next call.';
		},
	},
	{
		app => 'phone', do => 'caller_words', kind => 'read',
		method => 'get', route => '/manager/sco/status',
		params => {
			machine => 'the gateway machine, optional',
		},
		desc => 'read what the caller is saying on a screened call',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $state = lc($d->{'state'} // '');
			return 'I could not reach the call gateway.' if $state eq 'unreachable';
			if ($state eq 'in_call' || $state eq 'waiting' || $state eq 'starting') {
				my $partial = $d->{'partial'} // '';
				$partial =~ s/\s+/ /g;
				$partial =~ s/^\s+|\s+$//g;
				return 'The caller is saying: ' . $partial . '.' if length $partial;
				my $transcript = ref $d->{'transcript'} eq 'ARRAY' ? $d->{'transcript'} : [];
				my @lines;
				foreach my $line ( @{$transcript} ) {
					next unless ref $line eq 'HASH';
					next if lc($line->{'who'} // 'caller') eq 'house';
					my $text = $line->{'text'} // '';
					$text =~ s/\s+/ /g;
					$text =~ s/^\s+|\s+$//g;
					push @lines, $text if length $text;
				}
				my $last = @lines ? $lines[-1] : '';
				return 'The caller said: ' . $last . '.' if length $last;
				return 'The call is up, but the caller has not said anything yet.';
			}
			return 'There is no call to listen to right now.';
		},
	},
	{
		app => 'phone', do => 'talk', kind => 'write',
		method => 'post', route => '/manager/sco/talk',
		params => {
			machine => 'the gateway machine, optional',
		},
		required => {},
		confirm => 'I can connect you to the call being screened. Confirm it and I will.',
		desc => 'connect you to the call the receptionist is screening',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not connect you to the call: ' . $err . '.' if length $err;
			my $state = lc($d->{'state'} // '');
			return 'You are connected to the call.' if $state eq 'starting' || $state eq 'connected' || $d->{'ok'};
			return 'I could not connect you to the call.';
		},
	},

	# ---- Clothesline -----------------------------------------------------
	{
		app => 'clothesline', do => 'next', kind => 'read',
		method => 'get', route => '/manager/clothesline/next',
		params => {},
		desc => 'read the next step on the clothesline',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return 'I could not read the clothesline right now.' if length($d->{'error'} // '');
			my $n = 0 + ($d->{'count'} // 0);
			return 'There is nothing next on the clothesline right now.' unless $n;
			my $next = $d->{'next'} // '';
			if (!length $next && ref $d->{'items'} eq 'ARRAY' && ref $d->{'items'}[0] eq 'HASH') {
				$next = $d->{'items'}[0]{'name'} // '';
			}
			return length $next ? 'Next on the clothesline is ' . $next . '.'
				: 'The clothesline has ' . $n . ' steps coming up.';
		},
	},

	# ---- The house's small state store -----------------------------------
	{
		app => 'house', do => 'laundry', kind => 'read',
		method => 'get', route => '/manager/home/laundry',
		params => {},
		desc => 'read whether the laundry is dry',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return 'There is no laundry state yet.' unless $d->{'known'};
			my $s = lc($d->{'state'} // '');
			return 'The laundry is dry.' if $s eq 'dry';
			return 'The laundry is still ' . $s . '.' if length $s;
			return 'There is no laundry state yet.';
		},
	},
	{
		app => 'house', do => 'set_laundry', kind => 'write',
		method => 'post', route => '/manager/home/laundry',
		params => {
			state => 'dry, wet or damp',
			dry => '1 for dry, 0 for wet, optional instead of state',
		},
		required => {
			state => 'the laundry state, dry, wet or damp',
		},
		confirm => 'I can record the laundry state. Confirm it and I will.',
		desc => 'record whether the laundry is dry',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $s = ($d->{'state'} // '') ne '' ? $d->{'state'} : (($p->{'state'} // '') ne '' ? $p->{'state'} : '');
			$s = (($p->{'dry'} // '') =~ /^(?:1|true|yes|on)$/i ? 'dry' : '') unless length $s;
			return 'The laundry is now marked ' . $s . '.' if length $s;
			return 'I could not set the laundry state.';
		},
	},
	{
		app => 'house', do => 'room_climate', kind => 'read',
		method => 'get', route => '/manager/home/room_climate',
		params => {
			room => 'the room, optional when only one room has a reading',
		},
		desc => 'read a room\'s temperature',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $label = &_errand_action_the(($d->{'label'} // '') ne '' ? $d->{'label'}
				: (($d->{'room'} // '') ne '' ? $d->{'room'} : 'that room'));
			return 'I have no room climate reading for ' . $label . '.' unless $d->{'known'};
			my $t = $d->{'temperature'};
			return 'I have no room climate reading for ' . $label . '.' unless defined $t && "$t" =~ /^-?\d/;
			my $unit = ($d->{'unit'} // 'C') =~ /^f/i ? 'Fahrenheit' : 'Celsius';
			return ucfirst($label) . ' is ' . $t . ' degrees ' . $unit . '.';
		},
	},
	{
		app => 'house', do => 'set_room_climate', kind => 'write',
		method => 'post', route => '/manager/home/room_climate',
		params => {
			room => 'the room, as the person names it',
			temperature => 'the temperature in degrees',
			unit => 'C or F, C unless given',
		},
		required => {
			room => 'the room',
			temperature => 'the temperature',
		},
		confirm => 'I can record that room temperature. Confirm it and I will.',
		desc => 'record a room\'s temperature from a sensor or a person',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $label = &_errand_action_the(($d->{'label'} // '') ne '' ? $d->{'label'}
				: (($d->{'room'} // '') ne '' ? $d->{'room'}
				: (($p->{'room'} // '') ne '' ? $p->{'room'} : 'that room')));
			my $t = defined $d->{'temperature'} ? $d->{'temperature'} : $p->{'temperature'};
			return 'I could not set the room climate.' unless defined $t && "$t" =~ /^-?\d/;
			my $unit = (($d->{'unit'} // '') ne '' ? $d->{'unit'}
				: (($p->{'unit'} // '') ne '' ? $p->{'unit'} : 'C')) =~ /^f/i ? 'Fahrenheit' : 'Celsius';
			return 'I have set ' . $label . ' to ' . $t . ' degrees ' . $unit . '.';
		},
	},
	{
		app => 'house', do => 'door', kind => 'read',
		method => 'get', route => '/manager/home/door',
		params => {
			door => 'the door, front unless given',
		},
		desc => 'read whether a door is locked',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $label = ($d->{'label'} // '') ne '' ? $d->{'label'}
				: (($d->{'door'} // '') ne '' ? $d->{'door'} : 'front');
			$label =~ s/_/ /g;
			return 'I do not know whether the ' . $label . ' door is locked.' unless $d->{'known'};
			return 'The ' . $label . ' door is ' . ($d->{'locked'} ? 'locked' : 'unlocked') . '.';
		},
	},
	{
		app => 'house', do => 'set_door', kind => 'write',
		method => 'post', route => '/manager/home/door',
		params => {
			door => 'the door, front unless given',
			locked => '1 for locked, 0 for unlocked',
		},
		required => {
			door => 'the door',
			locked => 'whether it is locked',
		},
		confirm => 'I can record the door state. Confirm it and I will.',
		desc => 'record whether a door is locked from a sensor or a person',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $label = ($d->{'label'} // '') ne '' ? $d->{'label'}
				: (($p->{'door'} // '') ne '' ? $p->{'door'} : 'front');
			$label =~ s/_/ /g;
			my $locked;
			if (exists $d->{'locked'}) { $locked = $d->{'locked'} ? 1 : 0; }
			elsif (defined $p->{'locked'}) { $locked = ($p->{'locked'} =~ /^(?:1|true|yes|locked|on)$/i) ? 1 : 0; }
			return 'I could not set the door state.' unless defined $locked;
			return 'The ' . $label . ' door is now ' . ($locked ? 'locked' : 'unlocked') . '.';
		},
	},
	{
		app => 'house', do => 'sensors', kind => 'read',
		method => 'get', route => '/manager/home/sensors',
		params => {},
		desc => 'read the phone\'s light, pressure and step sensors as the house keeps them',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			# The route answers one sentence over the same JSON; speak it rather
			# than repeat the reading logic here.
			my $speech = $d->{'speech'} // '';
			return $speech if length $speech;
			return 'There is no sensor reading yet.' unless $d->{'known'};
			my $env = ref $d->{'environment'} eq 'HASH' ? $d->{'environment'} : {};
			my @parts;
			push @parts, ($env->{'light_lux'} + 0) . ' lux' if defined $env->{'light_lux'};
			push @parts, ($env->{'pressure_hpa'} + 0) . ' hectopascals' if defined $env->{'pressure_hpa'};
			push @parts, ($env->{'temperature_c'} + 0) . ' degrees Celsius' if defined $env->{'temperature_c'};
			push @parts, ($env->{'humidity_pct'} + 0) . ' percent humidity' if defined $env->{'humidity_pct'};
			return &subs::ui('The sensors read ' . join(', ', @parts) . '.') if @parts;
			my $act = ref $d->{'activity'} eq 'HASH' ? $d->{'activity'} : {};
			return &subs::ui('The step counter reads ' . int($act->{'steps'}) . ' steps.') if defined $act->{'steps'};
			return 'There is no sensor reading yet.';
		},
	},

);

1;
