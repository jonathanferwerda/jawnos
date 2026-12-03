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
# "Add Brian as a friend", "make Brian my friend" and "Brian is my friend" name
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
	return undef unless length $rest;
	my %params = (vendor => $rest);
	$params{'account'} = $account if length $account;
	$params{'amount'} = $amount if length $amount;
	my $r = _daily_app_action('budget', 'pay_bill', \%params, $meta);
	return _daily_spoken($r, 'pay');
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
	$r = _daily_purchases($text, $meta);
	return $r if $r;
	$r = _daily_window($text, $meta);
	return $r if $r;
	return undef;
}

1;
