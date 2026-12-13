package subs;

# The app host: the character the Guide wears when an app is in front. It is a
# house-wide map from app id to character id, with a default for every app the
# house knows and Alien for anything unmapped. A person changes it from the
# Guide ("Scarapy is in charge of controllers") or from the Health panel; both
# write the same one row. When no app is in front the house choice applies, so
# the desktop companion keeps the character (or Shuffle) the picker chose.
#
# The defaults are explicit on purpose: an app added later still falls through
# to Alien, which is a face and a voice, rather than to a blank rig.
use strict;
use warnings;
use JSON::PP ();

# The map the house ships with. Controllers (the roster) is Scarapy; controller
# (the handheld's own home) is Alien. Budget and Market are both Strawbeery.
my $GUIDE_APP_HOST_DEFAULTS = {
	help => 'jawn', assistant => 'jawn', agents => 'jawn', handbook => 'jawn',
	home => 'jawn', configure => 'jawn', appearance => 'jawn', ide => 'jawn',
	office_app => 'jawn', editor => 'jawn', keyboard => 'jawn',

	internet => 'leonard', web => 'leonard', search => 'leonard',
	terminal => 'leonard', network => 'leonard', intelligence => 'leonard',
	embedded => 'leonard', crypto => 'leonard', camera => 'leonard',
	scan => 'leonard', remote => 'leonard', window_share => 'leonard',

	cards => 'scarapy', twirl => 'scarapy', pipedream => 'scarapy',
	minesweeper => 'scarapy', games => 'scarapy', controllers => 'scarapy',

	people => 'president', relational => 'president', mailbox => 'president',
	email => 'president', box_office => 'president', appointments => 'president',

	chat => 'lilys_boyfriend', phone => 'lilys_boyfriend', pen => 'lilys_boyfriend',

	notes => 'froggoli', tasks => 'froggoli', calculator => 'froggoli',

	health => 'doctor',
	measures => 'disoriented_cat',
	clock => 'pillow',
	weather => 'sun', display => 'sun',

	music => 'canary', video => 'canary', sound => 'canary', studio => 'canary',
	synth => 'canary', stage => 'canary', notifications => 'canary',
	security => 'canary', process_monitor => 'canary',

	folders => 'shrobbes', warehouse => 'shrobbes', packages => 'shrobbes',
	backup => 'squirrelly', gallery => 'squirrelly',

	store => 'strawbeery', market => 'strawbeery', budget => 'strawbeery',

	power => 'madam_withdrawal',

	travel => 'alien', controller => 'alien',
};

# A person says "the office app" for Office and "the browser" for the web. The
# alias is only a spelling of the same app id, never a second mapping: the
# canonical id is what gets stored and what the map is keyed by.
my $GUIDE_APP_HOST_ALIAS = {
	office => 'office_app',
	browser => 'internet',
	web_browser => 'internet',
	game => 'games',
	appointment => 'appointments',
	calendar => 'people',
	controller_roster => 'controllers',
	accounting => 'budget',
	accountant => 'budget',
	shopping => 'market',
	shop => 'store',
	mail => 'mailbox',
	files => 'folders',
	photos => 'gallery',
};

# The house rows. Both are house-wide (device => 'all'), like the character
# choice itself, so every screen and every peer agrees on the face in front.
my $GUIDE_APP_HOST_SETTING = 'guide_app_host_map';
my $GUIDE_APP_HOSTS_SETTING = 'guide_app_hosts';

sub guide_app_host_defaults {
	return { %{$GUIDE_APP_HOST_DEFAULTS} };
}

# The apps the house can name: the shipped map, its spellings, and the apps the
# live gb registry knows (a custom app added to known_appts can be hosted even
# before it has a default, because it falls through to Alien).
sub _guide_app_host_known {
	my %known = map { $_ => 1 } keys %{$GUIDE_APP_HOST_DEFAULTS};
	$known{$_} = 1 for keys %{$GUIDE_APP_HOST_ALIAS};
	my $gb = eval {
		no warnings 'once';
		$gb::known_appts;
	};
	$known{$_} = 1 for keys %{ (ref $gb eq 'HASH') ? $gb : {} };
	return \%known;
}

# A spoken or typed app name -> the app id the map uses, or '' when it is not
# an app the house knows. "the health app", "Health" and "health" are one id.
sub guide_app_host_normalize_app {
	my ($app) = @_;
	$app = '' unless defined $app && !ref $app;
	$app = lc "$app";
	$app =~ s/[^a-z0-9]+/_/g;
	$app =~ s/^_+|_+$//g;
	# "the health app" -> "health_app" -> "health"; an id that really ends in
	# _app (office_app) is already known and is kept as itself.
	$app =~ s/^the_// if $app =~ /^the_/;
	return '' unless length $app;
	my $known = _guide_app_host_known();
	if (!$known->{$app} && $app =~ /_app\z/) {
		(my $base = $app) =~ s/_app\z//;
		$app = $base if length $base && $known->{$base};
	}
	$app = $GUIDE_APP_HOST_ALIAS->{$app} if exists $GUIDE_APP_HOST_ALIAS->{$app};
	return '' unless $known->{$app};
	return $app;
}

# A character name or id -> its id, or '' for Shuffle and anything unknown.
# Display names are matched through the same cast list the picker uses, so
# "The Doctor", "doctor" and "Doctor" are one id.
sub guide_app_host_normalize_character {
	my ($value) = @_;
	$value = '' unless defined $value && !ref $value;
	$value = lc "$value";
	$value =~ s/[^a-z0-9]+/_/g;
	$value =~ s/^_+|_+$//g;
	$value =~ s/^the_// if $value =~ /^the_/;
	return '' unless length $value && $value ne 'shuffle';
	my $list = eval { &subs::guide_characters_list() } || [];
	for my $row ( @{$list} ) {
		next unless ref $row eq 'HASH';
		my $id = $row->{'id'} // '';
		next unless defined $id && !ref $id && length $id && $id ne 'shuffle';
		return $id if $id eq $value;
		my $name = $row->{'name'} // '';
		next unless defined $name && !ref $name && length $name;
		my $key = lc $name;
		$key =~ s/[^a-z0-9]+/_/g;
		$key =~ s/^_+|_+$//g;
		return $id if length $key && $key eq $value;
	}
	return '';
}

# The saved overrides only, cleaned to canonical app -> valid character. An
# unreadable row is an empty map: a broken setting never changes a face.
sub _guide_app_host_overrides {
	my $raw = eval {
		&subs::setting_grabber({ app => 'health', setting => $GUIDE_APP_HOST_SETTING, device => 'all' })
	};
	return {} unless defined $raw && !ref $raw && length $raw;
	my $map = eval { JSON::PP::decode_json($raw) };
	return {} unless ref $map eq 'HASH';
	my %out;
	for my $app ( keys %{$map} ) {
		my $id = guide_app_host_normalize_app($app);
		next unless length $id;
		my $character = guide_app_host_normalize_character($map->{$app});
		next unless length $character;
		$out{$id} = $character;
	}
	return \%out;
}

sub _guide_app_host_save_overrides {
	my ($map) = @_;
	$map = {} unless ref $map eq 'HASH';
	my $json = eval { JSON::PP::encode_json($map) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		&subs::setting_setter({
			app => 'health', setting => $GUIDE_APP_HOST_SETTING,
			value => $json, device => 'all',
		});
	};
	return $ok ? 1 : 0;
}

# The effective map: every shipped default, then the saved overrides on top.
# An override that is removed reveals the default again.
sub guide_app_host_map {
	my $map = { %{$GUIDE_APP_HOST_DEFAULTS} };
	my $over = _guide_app_host_overrides();
	$map->{$_} = $over->{$_} for keys %{$over};
	return $map;
}

# The character in charge of an app, or '' when no app was named. Every
# non-empty app has a face: an app with no default belongs to Alien.
sub guide_app_host_for {
	my ($app) = @_;
	my $asked = (defined $app && !ref $app) ? "$app" : '';
	$asked =~ s/^\s+|\s+$//g;
	return '' unless length $asked;
	my $id = guide_app_host_normalize_app($asked);
	return 'alien' unless length $id;
	my $map = guide_app_host_map();
	my $character = $map->{$id};
	return (defined $character && !ref $character && length $character) ? $character : 'alien';
}

# Put a character in charge of an app. An empty character removes the override,
# so the app returns to its default (and eventually Alien). Returns the saved
# app and character (plus the display name) for the caller's confirmation.
sub guide_app_host_assign {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $app = guide_app_host_normalize_app($opts->{'app'});
	return { ok => 0, error => 'unknown app' } unless length $app;
	my $asked = (defined $opts->{'character'} && !ref $opts->{'character'})
		? "$opts->{'character'}" : '';
	my $character = guide_app_host_normalize_character($asked);
	if (length $asked && !length $character) {
		return { ok => 0, error => 'unknown character' };
	}
	my $over = _guide_app_host_overrides();
	if (length $character) { $over->{$app} = $character; }
	else { delete $over->{$app}; }
	return { ok => 0, error => 'the app host could not be saved' }
		unless _guide_app_host_save_overrides($over);
	my $answer = {
		ok => 1, app => $app, character => $character,
		name => length($character) ? &subs::guide_character_name($character) : '',
		enabled => guide_app_hosts_enabled(),
	};
	my $by = (defined $opts->{'by'} && !ref $opts->{'by'}) ? "$opts->{'by'}" : '';
	eval {
		&subs::log_writer('guide: app host ' . $app . ' -> '
			. (length($character) ? $character : '(default)')
			. (length($by) ? ' by ' . $by : ''));
	};
	return $answer;
}

# Whether the app-follow feature runs. On unless a person turned it off; the
# value is the one the Health rows use elsewhere ("on"/"off").
sub guide_app_hosts_enabled {
	my $raw = eval {
		&subs::setting_grabber({ app => 'health', setting => $GUIDE_APP_HOSTS_SETTING, device => 'all' })
	};
	return 0 if defined $raw && !ref $raw
		&& lc($raw) =~ /\A\s*(?:off|0|no|false|disabled)\s*\z/;
	return 1;
}

sub guide_app_host_set_enabled {
	my ($on) = @_;
	my $value = (defined $on && !ref $on
		&& "$on" =~ /\A\s*(?:1|on|yes|true|enabled)\s*\z/i) ? 'on' : 'off';
	eval {
		&subs::setting_setter({
			app => 'health', setting => $GUIDE_APP_HOSTS_SETTING,
			value => $value, device => 'all',
		});
	};
	return $value eq 'on' ? 1 : 0;
}

1;
