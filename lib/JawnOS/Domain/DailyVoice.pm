package subs;

# Daily life: the world clock, adding a friend, paying a bill, what was bought
# at a shop, repeating the last answer, and bringing a window forward. These are
# small shapes that do not belong to one app family; the fast path calls them
# after recall and media and before weather/history. A shape it cannot answer
# confidently returns undef and the Guide keeps the turn.
#
# This is a natural-language funnel, not a command parser: each helper accepts
# the phrasings a person actually uses, resolves the name or the app through the
# house's own resolver, and declines (undef) when the words are ambiguous or the
# house holds no data. A write still runs through the app's declared action and
# its own route; a voice turn stages it for the next "yes".
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

# A city the world clock can answer for. The zone names are IANA names the house
# already validates against /usr/share/zoneinfo (clock_zone_valid), so the
# offset comes from the system tz database, never from a number typed here.
my %DAILY_CITY_ZONE = (
	tokyo        => 'Asia/Tokyo',
	osaka        => 'Asia/Tokyo',
	london       => 'Europe/London',
	'new york'   => 'America/New_York',
	nyc          => 'America/New_York',
	manhattan    => 'America/New_York',
	'los angeles' => 'America/Los_Angeles',
	la           => 'America/Los_Angeles',
	'san francisco' => 'America/Los_Angeles',
	sf           => 'America/Los_Angeles',
	seattle      => 'America/Los_Angeles',
	chicago      => 'America/Chicago',
	dallas       => 'America/Chicago',
	houston      => 'America/Chicago',
	denver       => 'America/Denver',
	phoenix      => 'America/Phoenix',
	toronto      => 'America/Toronto',
	montreal     => 'America/Toronto',
	ottawa       => 'America/Toronto',
	vancouver    => 'America/Vancouver',
	calgary      => 'America/Edmonton',
	edmonton     => 'America/Edmonton',
	winnipeg     => 'America/Winnipeg',
	halifax      => 'America/Halifax',
	'mexico city' => 'America/Mexico_City',
	'sao paulo'  => 'America/Sao_Paulo',
	'rio de janeiro' => 'America/Sao_Paulo',
	paris        => 'Europe/Paris',
	berlin       => 'Europe/Berlin',
	madrid       => 'Europe/Madrid',
	rome         => 'Europe/Rome',
	amsterdam    => 'Europe/Amsterdam',
	brussels     => 'Europe/Brussels',
	vienna       => 'Europe/Vienna',
	stockholm    => 'Europe/Stockholm',
	oslo         => 'Europe/Oslo',
	copenhagen   => 'Europe/Copenhagen',
	zurich       => 'Europe/Zurich',
	moscow       => 'Europe/Moscow',
	istanbul     => 'Europe/Istanbul',
	athens       => 'Europe/Athens',
	lisbon       => 'Europe/Lisbon',
	dublin       => 'Europe/Dublin',
	dubai        => 'Asia/Dubai',
	'hong kong'  => 'Asia/Hong_Kong',
	singapore    => 'Asia/Singapore',
	beijing      => 'Asia/Shanghai',
	shanghai     => 'Asia/Shanghai',
	seoul        => 'Asia/Seoul',
	mumbai       => 'Asia/Kolkata',
	delhi        => 'Asia/Kolkata',
	'new delhi'  => 'Asia/Kolkata',
	bangkok      => 'Asia/Bangkok',
	jakarta      => 'Asia/Jakarta',
	manila       => 'Asia/Manila',
	'tel aviv'   => 'Asia/Jerusalem',
	cairo        => 'Africa/Cairo',
	'cape town'  => 'Africa/Johannesburg',
	johannesburg => 'Africa/Johannesburg',
	nairobi      => 'Africa/Nairobi',
	sydney       => 'Australia/Sydney',
	melbourne    => 'Australia/Melbourne',
	brisbane     => 'Australia/Brisbane',
	perth        => 'Australia/Perth',
	auckland     => 'Pacific/Auckland',
	honolulu     => 'Pacific/Honolulu',
	anchorage    => 'America/Anchorage',
	reykjavik    => 'Atlantic/Reykjavik',
);

# The words this resolver understands, lowercased and stripped of punctuation
# that would otherwise split a name ("what's" keeps its apostrophe).
sub _daily_flat($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/\x{2018}|\x{2019}/'/g;
	$s =~ s/[^\p{L}\p{N}'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# Run one declared app action through the same bridge the Guide uses. A voice
# turn is marked so a write is held for the next utterance; a read runs now.
sub _daily_app_action($app, $do, $params, $meta) {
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
sub _daily_spoken($r, $kind) {
	return undef unless ref $r eq 'HASH';
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	if ($r->{'ok'} || $r->{'confirm'}) {
		return { handled => 1, kind => $kind, speech => $speech,
			($r->{'staged'} ? (staged => $r->{'staged'}) : ()) };
	}
	return undef;
}

# ---- 6. the world clock -----------------------------------------------------
# "What time is it in Tokyo?" maps a few common cities onto the IANA zones in
# the system tz database and reads the house's own clock formatter. There is no
# offset typed here, so daylight saving and half-hour zones come out right.
# DateTime::TimeZone is not installed; clock_zone_text is the house helper.
sub _daily_world_clock($text, $meta) {
	my $low = _daily_flat($text);
	my $city;
	if ($low =~ /\bwhat(?:'s| is)? the time in (.+)$/) { $city = $1; }
	elsif ($low =~ /\bwhat time is it in (.+)$/) { $city = $1; }
	elsif ($low =~ /\btime in (.+)$/) { $city = $1; }
	return undef unless defined $city;
	$city =~ s/\b(?:right now|now|please|currently|today)\b//g;
	$city =~ s/^\s+|\s+$//g;
	return undef unless length $city;
	my $zone = $DAILY_CITY_ZONE{$city};
	return undef unless defined $zone && length $zone;
	return undef unless eval { &subs::clock_zone_valid($zone) };
	my $clock = eval { &subs::clock_zone_text(&subs::rightNow(), $zone, '%I:%M%P') } // '';
	return undef unless length $clock;
	$clock =~ s/^0//;
	my $name = join(' ', map { ucfirst } split / /, $city);
	return { handled => 1, kind => 'world_clock', speech => 'It is ' . $clock . ' in ' . $name . '.' };
}

# ---- 30. add a friend -------------------------------------------------------
# "Add Casey as a friend", "make Casey my friend" and "Casey is my friend" name
# one person and one relationship. The name goes through the Guide's person
# resolver, so a shared first name or an unknown person is left to the Guide.
sub _daily_friend($text, $meta) {
	my $low = _daily_flat($text);
	my $name;
	if ($low =~ /\b(?:add|make)\s+(.+?)\s+(?:as\s+)?(?:my\s+|a\s+|an\s+)?friend\b/) { $name = $1; }
	elsif ($low =~ /^(.+?)\s+is\s+(?:my\s+|a\s+|an\s+)?friend\b/) { $name = $1; }
	return undef unless defined $name;
	$name =~ s/^\s+|\s+$//g;
	return undef unless length $name;
	return undef if $name =~ /^(?:what|who|where|when|why|how|is|are)\b/;
	my $res = eval { &subs::guide_resolve_target($name, kind => 'person') } || {};
	return undef unless ref $res eq 'HASH' && $res->{'ok'} && ref $res->{'target'} eq 'HASH';
	my $app = $res->{'target'}->{'app'} // '';
	return undef unless length $app;
	my $r = _daily_app_action('people', 'friend', {
		app => $app, value => 'friend', source => 'people',
	}, $meta);
	return _daily_spoken($r, 'friend');
}

# ---- 67. pay a bill ---------------------------------------------------------
# "Pay the hydro bill" names a vendor, not an amount: the bill already exists in
# the payables. The budget action finds the oldest open bill for that vendor and
# writes the payment through the app's own route. Without an open bill the house
# has nothing to pay, so the Guide keeps the turn.
sub _daily_pay($text, $meta) {
	my $low = _daily_flat($text);
	return undef unless $low =~ /^(?:please\s+)?pay\s+(.+)$/;
	my $rest = $1;
	my $account = '';
	if ($rest =~ /\s+(?:from|with|using)\s+(.+)$/) { $account = $1; $rest = $`; }
	$rest =~ s/\b(?:the|my|our|a|an)\s+//g;
	$rest =~ s/\b(?:bills?|invoices?)\b//g;
	$rest =~ s/\b(?:please|now|today|right away)\b//g;
	my $amount = '';
	if ($rest =~ /\b(\d+(?:\.\d+)?)\s*(?:dollars?|bucks?)?\b/) {
		$amount = $1;
		$rest =~ s/\b(?:for\s+)?\Q$1\E\s*(?:dollars?|bucks?)?\b//;
	}
	$rest =~ s/\s+/ /g;
	$rest =~ s/^\s+|\s+$//g;
	$rest =~ s/^to\s+//;
	$rest =~ s/^\s+|\s+$//g;
	return undef unless length $rest;
	my %params = (vendor => $rest);
	$params{'account'} = $account if length $account;
	$params{'amount'} = $amount if length $amount;
	my $r = _daily_app_action('budget', 'pay_bill', \%params, $meta);
	return _daily_spoken($r, 'pay');
}

# ---- record a bill ----------------------------------------------------------
# "Add a bill from hydro for $120" / "I owe the city $40" records a payable
# through the budget action, staged for the next utterance like pay. The
# spoken answer names the parsed vendor and amount before the executor's
# own confirm speech, so a yes is never given to a bill nobody named.
sub _daily_add_bill($text, $meta) {
	my $low = _daily_flat($text);
	my $rest;
	if ($low =~ /^(?:please\s+)?(?:add|record)\s+(?:a\s+|the\s+)?bill\s+(.+)$/) { $rest = $1; }
	elsif ($low =~ /^i owe\s+(.+)$/) { $rest = $1; }
	elsif ($low =~ /^(?:a\s+)?bill from\s+(.+)$/) { $rest = $1; }
	return undef unless defined $rest && length $rest;
	my $amount = '';
	if ($rest =~ /\$?\s*([0-9]+(?:\.[0-9]+)?)/) {
		$amount = $1;
		$rest =~ s/\$?\s*\Q$1\E\s*(?:dollars?|bucks?)?//;
	}
	return undef unless length $amount && $amount > 0;
	$rest =~ s/\b(?:the|my|our|a|an|please|now|bill|bills|from|to|for|due|on)\b//g;
	$rest =~ s/\s+/ /g;
	$rest =~ s/^\s+|\s+$//g;
	return undef unless length $rest;
	my %params = (vendor => $rest, total => sprintf('%.2f', $amount));
	my $app = eval { &subs::unformat_name($rest) };
	$params{'app'} = $app if defined $app && length $app;
	if ($low =~ /\b(every\s+(?:day|week|month|year)|daily|weekly|monthly|annually|yearly)\b/) {
		$params{'repeat'} = $1;
	}
	my $r = _daily_app_action('budget', 'record_payable', \%params, $meta);
	return undef unless ref $r eq 'HASH' && ($r->{'ok'} || $r->{'confirm'});
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	return {
		handled => 1, kind => 'add_bill',
		speech => 'Record a bill of $' . sprintf('%.2f', $amount) . ' from ' . $rest . ': ' . $speech,
		($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
	};
}

# ---- the till ----------------------------------------------------------------
# "Ring up testing" and "complete the sale" at the counter, spoken from the
# watch: the same settled parse the Guide screen uses (the item must settle
# on one catalogue row, or carry a spoken price), staged through the store
# app actions like pay. The parsed item is echoed before the executor's
# confirm speech, so a yes is never given to a ring nobody named.
sub _daily_store($text, $meta) {
	my $parsed = eval { &subs::_guide_store_command_parse($text) };
	return undef unless ref $parsed eq 'HASH' && length($parsed->{'do'} // '');
	my $params = ref $parsed->{'params'} eq 'HASH' ? $parsed->{'params'} : {};
	my $r = _daily_app_action('store', $parsed->{'do'}, $params, $meta);
	return undef unless ref $r eq 'HASH' && ($r->{'ok'} || $r->{'confirm'});
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	my $label = $parsed->{'label'} // ($parsed->{'do'} eq 'sale' ? 'complete the sale' : 'ring that up');
	$label = ucfirst($label);
	$label .= ' x' . $params->{'quantity'} if ($parsed->{'do'} // '') eq 'sell' && ($params->{'quantity'} // 1) != 1;
	return {
		handled => 1,
		kind => $parsed->{'do'} eq 'sale' ? 'store_sale' : 'store_sell',
		speech => $label . ': ' . $speech,
		($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
	};
}

# ---- 70. what was bought at a shop -----------------------------------------
# "What did I buy at Costco last month" reads the money ledger's expense rows for
# one vendor and period. The item is often blank on an imported receipt, so the
# answer names items only when they are there and otherwise states the total.
sub _daily_purchases($text, $meta) {
	my $low = _daily_flat($text);
	my ($vendor, $period);
	if ($low =~ /\b(?:what|which)\s+did\s+i\s+(?:buy|purchase|get)\s+(?:at|from|in)\s+(.+?)(?:\s+(today|yesterday|this\s+week|last\s+week|this\s+month|last\s+month|this\s+year|last\s+year))?\s*$/) {
		($vendor, $period) = ($1, $2);
	}
	return undef unless defined $vendor && length $vendor;
	$vendor =~ s/\b(?:the|my|our|at|from|in)\b//g;
	$vendor =~ s/^\s+|\s+$//g;
	return undef unless length $vendor;
	my %period_word = (
		'today' => 'day', 'yesterday' => 'yesterday',
		'this week' => 'week', 'last week' => 'last_week',
		'this month' => 'month', 'last month' => 'last_month',
		'this year' => 'year', 'last year' => 'last_year',
	);
	my $want = defined $period ? $period_word{$period} : 'month';
	$want = 'month' unless defined $want;
	my $r = _daily_app_action('warehouse', 'purchases', {
		vendor => $vendor, period => $want,
	}, $meta);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $data = ref $r->{'data'} eq 'HASH' ? $r->{'data'} : {};
	# No rows is no data: the Guide keeps the turn rather than inventing a shop.
	return undef unless ($data->{'count'} // 0) > 0;
	return _daily_spoken($r, 'purchases');
}

# ---- 117. bring a window forward -------------------------------------------
# "Bring the calendar to the front", "show me the mail window" and "bring the
# weather forward" name an app, not an action. The words go through the Guide's
# app resolver; an unknown window is left to the Guide. openApp is the console
# verb that puts the app's one window at the front (it reopens it, so a spoken
# bring-forward also refreshes a stale panel).
sub _daily_window($text, $meta) {
	my $low = _daily_flat($text);
	my $words;
	if ($low =~ /\b(?:bring|put|move|raise|pull)\s+(?:me\s+)?(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:window\s+)?(?:to\s+the\s+front|forward|in\s+front)\b/) { $words = $1; }
	elsif ($low =~ /\bshow\s+(?:me\s+)?(?:the\s+|my\s+|our\s+)?(.+?)\s+window\b/) { $words = $1; }
	return undef unless defined $words;
	$words =~ s/\b(?:app|application|window)\b//g;
	$words =~ s/^\s+|\s+$//g;
	return undef unless length $words;
	my $res = eval { &subs::guide_resolve_target($words, kind => 'app') } || {};
	return undef unless ref $res eq 'HASH' && $res->{'ok'} && ref $res->{'target'} eq 'HASH';
	my $app = $res->{'target'}->{'app'} // '';
	return undef unless length $app;
	eval {
		&Websocket::send('server', {
			console => &Websocket::console_command('openApp', $app),
		});
	};
	my $name = eval { &subs::format_name($app) } || $app;
	return { handled => 1, kind => 'window', speech => 'I brought ' . $name . ' to the front.' };
}

# ---- 107. where is my phone ------------------------------------------------
# "Where's my phone?", "find my phone", "have you seen my phone?" and "locate my
# phone" all name the house's own handset, not an app. A question about its
# battery, number or signal is not a location question, so it is left to the
# Guide.
#
# The handset is found from the house's own rows, not guessed: an own_phone
# setting names each line and the host that carries it, and a remote_machines
# row names a handset by its device class or its host. The place is the newest
# fix that machine itself reported (continent.signatorial), named by the nearest
# measured place. With no fix the answer is presence only, from the machine's
# last server_time or its paired_devices.last_seen - an honest "I have not heard
# from it" is better than a location the house does not know.

# Words that make the question about one part of the phone rather than where it
# is. "Where's my phone battery" and "what's my phone number" belong to the Guide.
my %DAILY_PHONE_NOT_LOCATION = map { $_ => 1 } qw(
	battery batteries charge charger charging power signal number numbers
	model warranty carrier provider plan bill screen case cover
);

# A host label or device class that names a handset rather than a server. The
# remote_machines.device column is the device class (mobile/computer/server); a
# hostname can carry 'phone', 'pixel' or 'ipad'. The words are matched as whole
# tokens so a server called 'phonebook' does not read as a handset.
my %DAILY_PHONE_GENERIC = map { $_ => 1 } qw(
	phone mobile tablet handheld cell cellphone iphone ipad android the my our
	jawnos local localhost home server device app
);

sub _daily_phone_like($rm) {
	my $device = lc($rm->{'device'} // '');
	my $host   = lc($rm->{'hostname'} // '');
	return 1 if $device =~ /\b(?:mobile|phone|tablet|handheld|cell|android)\b/;
	return 1 if $host =~ /\b(?:phone|tablet|iphone|ipad|pixel|galaxy|android|handheld)\b/;
	return 0;
}

# Does this utterance name this handset by a distinctive part of its host or
# label? Generic words ('phone', 'mobile', 'jawnos') name the whole class, not
# one handset, so they never pick a phone out of several.
sub _daily_phone_named($low, $phone) {
	my $host = lc($phone->{'host'} // '');
	foreach my $token ( split /[^a-z0-9]+/, $host ) {
		next unless length($token) >= 3;
		next if $DAILY_PHONE_GENERIC{$token};
		return 1 if $low =~ /\b\Q$token\E\b/;
	}
	my $label = lc($phone->{'label'} // '');
	return 1 if length($label) && $label !~ /^sim\d*$/ && $low =~ /\b\Q$label\E\b/;
	return 0;
}

# A handset is a phone or a tablet. The distinction comes from the host name
# first (a machine called 'Tablet' is not the phone), then the device class. The
# word a person uses picks the one they mean, so 'where is my phone' does not
# decline merely because the house also carries a tablet.
sub _daily_phone_kind($phone) {
	my $host   = lc($phone->{'host'} // '');
	my $device = lc(($phone->{'rm'} && $phone->{'rm'}->{'device'}) // '');
	return 'tablet' if $host =~ /\b(?:tablet|ipad)\b/;
	return 'phone'  if $host =~ /\b(?:phone|iphone|cellphone|handset)\b/;
	return 'tablet' if $device =~ /\btablet\b/;
	return 'phone'  if $device =~ /\b(?:mobile|phone|handset|cell)\b/;
	return 'unknown';
}

# Every handset the house can attribute a place to: the hosts named by own_phone
# settings plus any remote machine that is itself a phone or tablet. Each entry
# carries the signatorial its fixes are filed under, and the remote_machines row
# when there is one (presence lives there).
sub _daily_phones() {
	my $machines = eval {
		&subs::db_query('select signatorial, hostname, device, status, connected, server_time from remote_machines')->hashes;
	} || [];
	my (%by_sig, %by_host);
	foreach my $rm ( @{$machines} ) {
		$by_sig{ $rm->{'signatorial'} } = $rm
			if defined $rm->{'signatorial'} && length $rm->{'signatorial'};
		$by_host{ lc $rm->{'hostname'} } = $rm
			if defined $rm->{'hostname'} && length $rm->{'hostname'};
	}
	my $own = eval {
		&subs::db_query("select app, value, device from settings where setting = 'own_phone' and value is not null and value != ''")->hashes;
	} || [];
	my ($self_host, $self_sig) = ('', '');
	eval {
		$self_host = lc(&subs::machine_hostname() // '');
		$self_sig  = &subs::signatorial_designer() // '';
	};
	my (@phones, %seen);
	foreach my $row ( @{$own} ) {
		my $device = $row->{'device'} // '';
		next unless length $device;
		my $rm  = $by_sig{$device} || $by_host{ lc $device };
		my $self = ($self_host ne '' && lc($device) eq $self_host);
		# An own_phone row can carry a bare device class ('computer') or a stale
		# host that names no machine. That is a line, not a place we can attribute,
		# so it does not become a phantom handset; the remote rows find real ones.
		next unless $rm || $self || $device =~ /^[0-9a-f]{16,64}$/i;
		my $sig = ($rm && length($rm->{'signatorial'} // '')) ? $rm->{'signatorial'}
			: ($device =~ /^[0-9a-f]{16,64}$/i) ? lc $device
			: $self_sig;
		my $host = ($rm && length($rm->{'hostname'} // '')) ? $rm->{'hostname'} : $device;
		my $key = length $sig ? 'sig:' . $sig : 'host:' . lc $host;
		next if $seen{$key}++;
		push @phones, { signatorial => $sig, host => $host, label => ($row->{'app'} // ''), rm => $rm };
	}
	foreach my $rm ( @{$machines} ) {
		next unless _daily_phone_like($rm);
		my $sig  = $rm->{'signatorial'} // '';
		my $host = $rm->{'hostname'} // '';
		my $key = length $sig ? 'sig:' . $sig : 'host:' . lc $host;
		next if $seen{$key}++;
		push @phones, { signatorial => $sig, host => $host, label => '', rm => $rm };
	}
	return \@phones;
}

# When the house last heard from this handset, as a millisecond stamp: the
# machine's own server_time, else the paired device's last_seen (matched by the
# host, so a second handset's time is never read as this one's).
sub _daily_phone_heard($phone) {
	my $rm = $phone->{'rm'};
	if ($rm && defined $rm->{'server_time'} && $rm->{'server_time'} =~ /^\d{10,}$/) {
		return $rm->{'server_time'};
	}
	my $host = $phone->{'host'} // '';
	my $since;
	eval {
		my $row = &subs::db_query(
			"select last_seen from paired_devices where name = ? and last_seen is not null and last_seen != '' order by cast(last_seen as integer) desc limit 1",
			$host)->hashes->[0];
		$since = $row->{'last_seen'} if $row;
	};
	return (defined $since && $since =~ /^\d{10,}$/) ? $since : '';
}

sub _daily_phone($text, $meta) {
	my $low = _daily_flat($text);
	return undef unless length $low;
	# A handset word is what makes this a phone question at all; the cheap check
	# keeps every other turn off the database.
	return undef unless $low =~ /\b(?:phone|cellphone|cell|mobile|tablet|iphone|ipad|handset)\b/;
	return undef if grep { $DAILY_PHONE_NOT_LOCATION{$_} } split /\s+/, $low;
	my $asks_location =
		   $low =~ /\bwhere(?:'s|s| is| has| did| have)?\b/
		|| $low =~ /\bfind\b/
		|| $low =~ /\blocate\b/
		|| $low =~ /\bseen\b/
		|| $low =~ /\btrack\b/;
	return undef unless $asks_location;
	my $phones = _daily_phones();
	return undef unless ref $phones eq 'ARRAY' && scalar @{$phones};
	# A phone question means the phone, not the tablet, when the house carries
	# both. 'Mobile' names neither one exactly, and picks out no set.
	my $wants = $low =~ /\b(?:tablet|ipad)\b/ ? 'tablet'
		: $low =~ /\b(?:phone|iphone|cellphone|cell|handset)\b/ ? 'phone'
		: 'any';
	my @candidates = $wants eq 'any' ? @{$phones}
		: grep { my $kind = _daily_phone_kind($_); $kind eq $wants || $kind eq 'unknown' } @{$phones};
	return undef unless scalar @candidates;
	my $phone;
	if (scalar @candidates == 1) {
		$phone = $candidates[0];
	}
	else {
		my @named = grep { _daily_phone_named($low, $_) } @candidates;
		return undef unless scalar @named == 1;
		$phone = $named[0];
	}
	my $sig = $phone->{'signatorial'} // '';
	if (length $sig) {
		my $fix = eval {
			&subs::db_query(
				"select latitude, longitude, timestamp from continent where signatorial = ? and latitude is not null and latitude != '' order by cast(timestamp as integer) desc limit 1",
				$sig)->hashes->[0];
		};
		if ($fix
			&& defined $fix->{'latitude'}  && $fix->{'latitude'}  =~ /^-?[0-9.]+$/
			&& defined $fix->{'longitude'} && $fix->{'longitude'} =~ /^-?[0-9.]+$/
			&& defined $fix->{'timestamp'} && $fix->{'timestamp'} =~ /^\d{10,}$/) {
			my $when = &subs::_voice_funnel_when($fix->{'timestamp'});
			my $near = eval { &Manager::help_nearest_place($fix->{'latitude'}, $fix->{'longitude'}) };
			if (ref $near eq 'HASH' && defined $near->{'app'} && length $near->{'app'}) {
				my $place = eval { &subs::format_name($near->{'app'}) } || $near->{'app'};
				return { handled => 1, kind => 'phone',
					speech => 'I last saw your phone at ' . $place . ' on ' . $when . '.' };
			}
			return { handled => 1, kind => 'phone',
				speech => 'I last saw your phone report a place on ' . $when . ', but not one I can name.' };
		}
	}
	my $heard = _daily_phone_heard($phone);
	if (length $heard) {
		my $at = &subs::_voice_funnel_when($heard);
		return { handled => 1, kind => 'phone',
			speech => 'I last heard from your phone ' . $at . '; it has not reported a place.' };
	}
	return { handled => 1, kind => 'phone',
		speech => 'I know your phone, but it has not checked in.' };
}

sub voice_daily_answer($text, $meta = {}) {
	return undef unless defined $text && length $text;
	$meta = {} unless ref $meta eq 'HASH';
	my $r;
	$r = _daily_world_clock($text, $meta);
	return $r if $r;
	$r = _daily_friend($text, $meta);
	return $r if $r;
	$r = _daily_pay($text, $meta);
	return $r if $r;
	$r = _daily_add_bill($text, $meta);
	return $r if $r;
	$r = _daily_store($text, $meta);
	return $r if $r;
	$r = _daily_purchases($text, $meta);
	return $r if $r;
	$r = _daily_window($text, $meta);
	return $r if $r;
	$r = _daily_phone($text, $meta);
	return $r if $r;
	return undef;
}

1;
