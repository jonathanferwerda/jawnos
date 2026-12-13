package subs;

# Wave 3, errands and the house: market needs, wish lists, reception, the
# clothesline, laundry and room state. The fast path calls this after the life
# resolver; a question it cannot answer confidently returns undef and the Guide
# keeps the turn.
#
# This is a natural-language funnel, not a command parser. Several phrasings
# reach each intent, and a question that names no room, no door, no list or no
# call is left to the Guide rather than guessed. A write is proposed through the
# same declared app action the Guide uses, so it still asks before it runs.
#
# The house's own state is small and honest. Laundry, a room's temperature and a
# door's lock are written by a sensor or a person through /manager/house/*, in
# the house settings row, and read back here. Nothing invents an appliance: with
# no reading, the laundry says there is no state yet and a door says it does not
# know. A room with no reading declines, because "I have no reading for the
# kitchen" is the Guide's sentence, not a temperature.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json encode_json);

# ---- the spoken errand resolver -------------------------------------------

sub voice_errand_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = &_errand_flat($text);
	return undef unless length $low;

	my $answer = &_errand_market_answer($low, $meta);
	return $answer if $answer;
	$answer = &_errand_reception_answer($low, $meta);
	return $answer if $answer;
	$answer = &_errand_clothesline_answer($low, $meta);
	return $answer if $answer;
	$answer = &_errand_laundry_answer($low, $meta);
	return $answer if $answer;
	$answer = &_errand_climate_answer($low, $meta);
	return $answer if $answer;
	$answer = &_errand_door_answer($low, $meta);
	return $answer if $answer;
	return undef;
}

# Lowercase and strip the punctuation that would split a word, keeping the
# apostrophe so "what's" and "caller's" stay one token.
sub _errand_flat($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/\x{2018}|\x{2019}/'/g;
	$s =~ s/[^\p{L}\p{N}'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# Run one declared app action through the same bridge the Guide uses. A voice
# turn is marked so a write is held for the next utterance; a read runs now.
sub _errand_app_action($app, $do, $params, $meta) {
	my $c = eval { &subs::controller_builder() };
	return undef unless $c;
	my $r = eval {
		&Manager::app_action_execute($c, {
			action => 'app',
			app    => $app,
			do     => $do,
			params => (ref $params eq 'HASH' ? $params : {}),
		}, {
			voice   => 1,
			chip_id => (defined $meta && ref $meta eq 'HASH' ? ($meta->{'chip_id'} // '') : ''),
		});
	};
	return ref $r eq 'HASH' ? $r : undef;
}

# A handled read or a staged write is worth speaking; an error with no confirm
# step is not (the house may simply not hold the record), so the Guide keeps it.
sub _errand_spoken($r, $kind) {
	return undef unless ref $r eq 'HASH';
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	if ($r->{'ok'} || $r->{'confirm'}) {
		return { handled => 1, kind => $kind, speech => $speech,
			($r->{'staged'} ? (staged => $r->{'staged'}) : ()) };
	}
	return undef;
}

# ---- Market: needs, wishes, and moving one to the wish list ----------------

sub _errand_market_answer($low, $meta) {
	# A move is a write, and a move that finds no row or several rows must not
	# fall through to the wish-list read: the person asked to change the list,
	# not to hear it. Detect the intent here, then let the move answer or decline.
	if ($low =~ /\b(?:move|put|add|switch|change|make|mark)\b/
		&& $low =~ /\b(?:wish\s*list|wishlist|wants?|want)\b/) {
		return &_errand_market_move_answer($low, $meta);
	}
	# Add or remove one item, staged through the same executor. The parsed
	# item is echoed before the executor's confirm speech, so a yes is
	# never given to an unnamed change.
	if ($low =~ /\b(?:add|put)\b/ && $low =~ /\blist\b/ && $low !~ /\bwish\b/) {
		return &_errand_market_add_answer($low, $meta);
	}
	if ($low =~ /\b(?:remove|delete|take)\b/ && $low =~ /\blist\b/) {
		return &_errand_market_remove_answer($low, $meta);
	}
	# The wish list is the wants on the same Market list.
	if ($low =~ /\b(?:wish\s*list|wishlist|want\s+list)\b/
		|| $low =~ /\bwhat\b.*\bwant\b.*\b(?:buy|store|shop)\b/) {
		my $r = &_errand_app_action('market', 'wants', {}, $meta);
		return &_errand_spoken($r, 'market_wants');
	}
	# The store needs: what the person has to buy, not what they merely wish
	# for. A bare "what do I need" is about anything, so a shop word has to be
	# there too.
	if ($low =~ /\bneed\b/ && $low =~ /\b(?:store|shop|shopping|buy|grocer|list)\b/) {
		my $r = &_errand_app_action('market', 'needs', {}, $meta);
		return &_errand_spoken($r, 'market_needs');
	}
	if ($low =~ /\bwhat\s+(?:should|shall|do|does)\s+(?:i|we)\s+(?:buy|get)\b/) {
		my $r = &_errand_app_action('market', 'needs', {}, $meta);
		return &_errand_spoken($r, 'market_needs');
	}
	return undef;
}

sub _errand_market_add_answer($low, $meta) {
	my $item;
	my $list;
	if ($low =~ /\b(?:add|put)\s+(?:the\s+|my\s+|a\s+|an\s+)?(.+?)\s+(?:to|on|onto)\s+(?:my\s+|the\s+)?(.+?)\s+list\b/) {
		$item = $1;
		$list = $2;
	}
	elsif ($low =~ /\b(?:add|put)\s+(?:the\s+|my\s+|a\s+|an\s+)?(.+?)\s+(?:to|on|onto)\s+(?:my\s+|the\s+)?(?:shopping\s+)?list\b/) {
		$item = $1;
	}
	return undef unless defined $item;
	$item =~ s/\s+/ /g;
	$item =~ s/^\s+|\s+$//g;
	$item =~ s/\s+(?:please|now|today)$//;
	return undef unless length $item;
	return undef if $item =~ /^(?:it|them|that|this|these|those)\b/;
	my %params = (text => $item);
	if (defined $list && $list =~ /\S/ && $list ne 'shopping' && $list ne 'wish') {
		my $key = eval { &subs::unformat_name($list) };
		$params{'list'} = $key if defined $key && length $key;
	}
	my $r = _errand_app_action('market', 'add_item', \%params, $meta);
	return undef unless ref $r eq 'HASH' && ($r->{'ok'} || $r->{'confirm'});
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	return {
		handled => 1, kind => 'market_add',
		speech => 'Add ' . $item . ' to the shopping list: ' . $speech,
		($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
	};
}

sub _errand_market_remove_answer($low, $meta) {
	my $item;
	if ($low =~ /\b(?:remove|delete|take)\s+(?:the\s+|my\s+|a\s+|an\s+)?(.+?)\s+(?:from|off)\s+(?:my\s+|the\s+)?(?:shopping\s+)?(?:\w+\s+)?list\b/) {
		$item = $1;
	}
	return undef unless defined $item;
	$item =~ s/\s+/ /g;
	$item =~ s/^\s+|\s+$//g;
	return undef unless length $item;
	return undef if $item =~ /^(?:it|them|that|this|these|those)\b/;
	my $r = _errand_app_action('market', 'remove_item', { text => $item }, $meta);
	return undef unless ref $r eq 'HASH' && ($r->{'ok'} || $r->{'confirm'});
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	return {
		handled => 1, kind => 'market_remove',
		speech => 'Remove ' . $item . ' from the shopping list: ' . $speech,
		($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
	};
}

sub _errand_market_move_answer($low, $meta) {
	my $item;
	if ($low =~ /\b(?:move|put|add|switch|change)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:to|onto|on)\s+(?:my\s+|the\s+|our\s+)?(?:wish\s*list|wishlist|wants?|want\s+list)\b/) {
		$item = $1;
	}
	elsif ($low =~ /\b(?:make|mark)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:a|as\s+a|as)\s+want\b/) {
		$item = $1;
	}
	return undef unless defined $item;
	$item =~ s/\s+/ /g;
	$item =~ s/^\s+|\s+$//g;
	return undef unless length $item;
	return undef if $item =~ /^(?:it|them|that|this|these|those)\b/;
	my $key = lc $item;
	my $want = eval { &subs::unformat_name($item) } || '';
	my $list = eval { &Manager::market_list() };
	return undef unless ref $list eq 'ARRAY';
	my @match = grep {
		ref $_ eq 'HASH'
		&& ((lc($_->{'text'} // '') eq $key)
			|| (length $want && ((eval { &subs::unformat_name($_->{'text'} // '') } || '') eq $want)))
	} @{$list};
	# Two rows with the same name are an ambiguity, and no row is no data; the
	# Guide keeps the turn for both rather than moving the wrong thing.
	return undef unless scalar @match == 1;
	my $row = $match[0];
	my $text = $row->{'text'} // $item;
	if (lc($row->{'kind'} // '') eq 'want') {
		return { handled => 1, kind => 'market_move',
			speech => $text . ' is already on your wish list.' };
	}
	my $r = &_errand_app_action('market', 'set_kind', { text => $text, kind => 'want' }, $meta);
	return &_errand_spoken($r, 'market_move');
}

# ---- Reception: screen a call, read the caller, or pick it up --------------

sub _errand_reception_answer($low, $meta) {
	# "Screen my calls" arms the receptionist for the next call.
	if (($low =~ /\bscreen(?:ing)?\b/ && $low =~ /\b(?:calls?|phone)\b/)
		|| ($low =~ /\breceptionist\b/ && $low =~ /\b(?:arm|turn on|start|enable|answer)\b/)) {
		return undef if $low =~ /\b(?:movie|film|video|show|door|window)\b/;
		my $r = &_errand_app_action('phone', 'screen_calls', {}, $meta);
		return &_errand_spoken($r, 'screen_calls');
	}
	# "What's the caller saying?" reads the live transcript. A question about
	# the caller's name, number or the time is a different turn.
	if ($low =~ /\b(?:caller|call|screening|transcript|phone)\b/
		&& $low =~ /\b(?:saying|said|say|words|transcript|being said|talking about)\b/
		&& $low !~ /\b(?:who|name|number|when|how long)\b/) {
		my $r = &_errand_app_action('phone', 'caller_words', {}, $meta);
		return &_errand_spoken($r, 'caller_words');
	}
	# "Let me talk to them" connects this device to the screened call.
	if ($low =~ /\b(?:connect me|let me talk|i want to talk|put me on the phone|put me through|talk to them|talk to the caller)\b/
		|| ($low =~ /\b(?:connect|talk)\b/ && $low =~ /\b(?:them|caller)\b/)) {
		return undef if $low =~ /\b(?:hang up|disconnect|voicemail|reject|decline)\b/;
		my $r = &_errand_app_action('phone', 'talk', {}, $meta);
		return &_errand_spoken($r, 'talk');
	}
	return undef;
}

# ---- the clothesline's next step -------------------------------------------

sub _errand_clothesline_answer($low, $meta) {
	return undef unless $low =~ /\b(?:clothesline|line)\b/;
	return undef unless $low =~ /\b(?:next|coming up|then)\b/;
	# "What's next" alone is the calendar or the tasks; only the line is ours.
	return undef if $low =~ /\b(?:calendar|appointment|agenda|schedule|task|todo|to-do|weather)\b/;
	my $r = &_errand_app_action('clothesline', 'next', {}, $meta);
	return &_errand_spoken($r, 'clothesline_next');
}

# ---- the gaps: laundry, a room's temperature, a door's lock ----------------
# A sensor or a person writes these through /manager/house/*; the resolver only
# reads. The house settings row is the store, keyed by app=house and the kind.

sub _errand_state_read($kind) {
	return {} unless defined $kind && length $kind;
	my $raw = eval { &subs::setting_grabber({ app => 'house', setting => $kind, device => 'all' }) };
	return {} unless defined $raw && length $raw;
	my $data = eval { decode_json($raw) };
	return ref $data eq 'HASH' ? $data : {};
}

sub _errand_state_write($kind, $data) {
	my $state = &_errand_state_read($kind);
	my $now = eval { &subs::rightNow() } || 0;
	if (ref $data eq 'HASH') {
		foreach my $k (keys %{$data}) { $state->{$k} = $data->{$k}; }
	}
	$state->{'updated'} = $now;
	eval {
		&subs::setting_setter({
			app => 'house', setting => $kind,
			value => encode_json($state), device => 'all', timestamp => $now,
		});
	};
	return $state;
}

# A room or a door is a key in the state: lowercase, no article, spaces as
# underscores. A door's own word is not part of its key, so "front door" and
# "front" are the same door.
sub _errand_key($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^\p{L}\p{N}'\s]+/ /g;
	$s =~ s/\b(?:the|my|our|a|an)\b//g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/_/g;
	return $s;
}

sub _errand_door_key($text) {
	my $key = &_errand_key($text);
	$key =~ s/(?:^|_)doors?$//;
	$key =~ s/^_+|_+$//g;
	return $key;
}

sub _errand_laundry_answer($low, $meta) {
	return undef unless $low =~ /\b(?:laundry|washing|clothes|clothing)\b/;
	return undef unless $low =~ /\b(?:dry|dried|drying)\b/;
	# "Is the laundry clean" is a different question, and the dishwasher is not
	# the laundry.
	return undef if $low =~ /\b(?:clean|dirty|fold|folded|put away|washer|machine|detergent|dishwasher)\b/;
	my $state = &_errand_state_read('laundry');
	my $s = lc($state->{'state'} // '');
	unless (length $s) {
		return { handled => 1, kind => 'laundry', state => '', no_state => 1,
			speech => 'There is no laundry state yet.' };
	}
	return { handled => 1, kind => 'laundry', state => $s,
		speech => 'Yes, the laundry is dry.' } if $s eq 'dry';
	return { handled => 1, kind => 'laundry', state => $s,
		speech => 'No, the laundry is still ' . $s . '.' } if $s eq 'wet' || $s eq 'damp';
	return { handled => 1, kind => 'laundry', state => $s,
		speech => 'The laundry was last reported ' . $s . '.' };
}

sub _errand_climate_answer($low, $meta) {
	# The forecast is the weather resolver's; a room is ours.
	return undef if $low =~ /\b(?:outside|outdoors|weather|forecast|yard|porch)\b/;
	return undef unless $low =~ /\b(?:temperature|temp|how warm|how cold|how hot|degrees)\b/;
	my $room = '';
	if ($low =~ /\b(?:in|inside|throughout)\s+(?:the\s+|my\s+|our\s+)?([a-z][a-z' ]*?)\s*(?:right now|now|today|please)?\s*$/) {
		$room = $1;
	}
	elsif ($low =~ /\b(?:the\s+|my\s+|our\s+)([a-z][a-z' ]*?)\s+(?:temperature|temp)\b/) {
		$room = $1;
	}
	elsif ($low =~ /\bhow\s+(?:warm|cold|hot)\s+is\s+(?:it\s+)?(?:in\s+)?(?:the\s+|my\s+|our\s+)?([a-z][a-z' ]*?)\s*(?:right now|now|today|please)?\s*$/) {
		$room = $1;
	}
	$room = &_errand_key($room);
	$room = '' if $room eq 'here' || $room eq 'this_room';
	my $state = &_errand_state_read('room_climate');
	my $rooms = (ref $state->{'rooms'} eq 'HASH') ? $state->{'rooms'} : {};
	if (!length $room) {
		my @keys = sort keys %{$rooms};
		# More than one room and no room named is ambiguous; no room at all is
		# no data. Both keep the turn.
		return undef unless scalar @keys == 1;
		$room = $keys[0];
	}
	my $row = $rooms->{$room};
	return undef unless ref $row eq 'HASH';
	my $t = $row->{'temperature'};
	return undef unless defined $t && $t =~ /^-?\d+(?:\.\d+)?$/;
	my $unit = $row->{'unit'} || 'C';
	my $label = $row->{'label'} || join(' ', split /_+/, $room);
	my $scale = $unit =~ /^f/i ? 'Fahrenheit' : 'Celsius';
	return {
		handled => 1, kind => 'room_climate', room => $room,
		temperature => $t + 0, unit => $unit,
		speech => 'The ' . $label . ' is ' . $t . ' degrees ' . $scale . '.',
	};
}

sub _errand_door_answer($low, $meta) {
	return undef unless $low =~ /\bdoors?\b/;
	return undef unless $low =~ /\b(?:lock|locked|locking|unlocked)\b/;
	# Only a question; "lock the front door" is a command the Guide owns.
	return undef unless $low =~ /^(?:is|are|was|were|did|does|do|have|has)\b/;
	# A door's being open is not its being locked; the state store keeps locks.
	return undef if $low =~ /\b(?:open|closed|shut|ajar)\b/;
	my $door = '';
	if ($low =~ /\b(?:the|my|our)\s+([a-z]+(?:\s+[a-z]+)?)\s+doors?\b/) {
		$door = $1;
	}
	elsif ($low =~ /\b([a-z]+)\s+doors?\b/) {
		my $candidate = $1;
		$door = $candidate unless $candidate =~ /^(?:the|my|our|a|an)$/;
	}
	$door = &_errand_door_key($door);
	my $state = &_errand_state_read('door');
	my $doors = (ref $state->{'doors'} eq 'HASH') ? $state->{'doors'} : {};
	if (!length $door) {
		my @keys = sort keys %{$doors};
		return undef unless @keys;
		my @values = map {
			(ref $doors->{$_} eq 'HASH' && exists $doors->{$_}->{'locked'})
				? ($doors->{$_}->{'locked'} ? 1 : 0) : undef
		} @keys;
		my $answer = $values[0];
		foreach my $v (@values) {
			return undef unless defined $answer && defined $v && $v == $answer;
		}
		return undef unless defined $answer;
		return { handled => 1, kind => 'door', doors => \@keys, locked => $answer,
			speech => 'All the doors are ' . ($answer ? 'locked' : 'unlocked') . '.' };
	}
	my $row = $doors->{$door};
	my $label = join(' ', split /_+/, $door);
	unless (ref $row eq 'HASH' && exists $row->{'locked'}) {
		# A door the house has never heard from is not a door it may guess at.
		return { handled => 1, kind => 'door', door => $door, known => 0,
			speech => 'I do not know whether the ' . $label . ' door is locked.' };
	}
	my $locked = $row->{'locked'} ? 1 : 0;
	return { handled => 1, kind => 'door', door => $door, locked => $locked,
		speech => 'The ' . $label . ' door is ' . ($locked ? 'locked' : 'unlocked') . '.' };
}

1;
