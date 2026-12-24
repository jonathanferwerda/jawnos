package subs;

# Clock: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use JawnOS::Platform::Audio ();
use JawnOS::Platform::Paths ();
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $clock_apps_memo;
our $clock_apps_memo_at;
our $clock_apps_memo_images;
our $device;
our %m;

# Write the next alarm for the app, and only broadcast when it really moved.
# The file is what survives a reboot; the broadcast is what arms it now.
sub clock_write_device_alarm {
	my ($alarms, $now) = @_;
	$now = &rightNow() unless defined $now;
	my ($next, $next_alarm);
	foreach my $alarm (@{ $alarms || [] }) {
		# A ringing alarm has already woken the phone; the next one is what the
		# app should arm now. Only an alarm this machine carries is armed here.
		next unless &clock_alarm_targets_me($alarm);
		next if $alarm->{'ringing'};
		my $candidate;
		if ($alarm->{'snooze_until'} && $alarm->{'snooze_until'} > $now) {
			$candidate = $alarm->{'snooze_until'};
		}
		elsif ($alarm->{'enabled'}) {
			$candidate = &clock_alarm_next_ms($alarm, &clock_alarm_skip_from($alarm, $now));
		}
		next unless $candidate;
		if (!$next || $candidate < $next) {
			$next = $candidate;
			$next_alarm = $alarm;
		}
	}
	my $file = &home('~/.president/clock_alarm.json');
	my $payload;
	if ($next && $next_alarm) {
		my $sound = &clock_valid_alarm_sound($next_alarm->{'sound'}) || 'notifications/ring.mp3';
		$payload = {
			at => $next,
			uuid => ($next_alarm->{'uuid'} || ''),
			label => ($next_alarm->{'label'} || ''),
			app => ($next_alarm->{'app'} || ''),
			# The phone plays this itself on the alarm channel; the kind of
			# sound and its ramp ride along so a reboot or an exact wake has
			# them without another broadcast.
			file => 'public/sounds/' . $sound,
			volume => (defined $next_alarm->{'volume'} ? int($next_alarm->{'volume'}) : 70),
			ramp => int($next_alarm->{'ramp'} || 0),
			# Every alarm sound repeats now: a long recording loops at the alarm's
			# volume, a chime loops on the alarm channel. Dismiss, Snooze or the
			# five-minute guard is what ends it.
			loop => 1,
			snooze => int($next_alarm->{'snooze'} || 5),
			play => ($next_alarm->{'play'} || ''),
			nfc => (($next_alarm->{'nfc'} || 0) && &clock_app_has_nfc_start($next_alarm->{'app'})) ? 1 : 0,
			nfc_action => ($next_alarm->{'nfc_action'} || 'snooze'),
			guard => &clock_alarm_ring_length($next_alarm),
		};
	}
	my $json = $payload ? encode_json($payload) : '';
	my $old = -e $file ? (eval { read_file($file) } // '') : '';
	return 0 if $old eq $json;
	if (length $json) {
		eval { write_file($file, $json); };
	}
	else {
		unlink $file;
	}
	&clock_device_broadcast(&app_action('JAWN_CLOCK_SYNC'), %{ $payload || {} });
	return 1;
}

sub clock_device_ring {
	my ($alarm, $fire_at, %opts) = @_;
	return 0 unless $alarm;
	return 0 if eval { &subs::silence_active() };
	my $sound = &clock_valid_alarm_sound($alarm->{'sound'}) || 'notifications/ring.mp3';
	# A caller may send the ring's own file instead of the alarm's chime: a
	# voice-only alarm renders its words and plays them on this same channel.
	my $file = $opts{'file'} || 'public/sounds/' . $sound;
	my $volume = defined $opts{'volume'} ? int($opts{'volume'}) : (defined $alarm->{'volume'} ? int($alarm->{'volume'}) : 70);
	my $loop = defined $opts{'loop'} ? ($opts{'loop'} ? 1 : 0) : 1;
	# The phone plays this itself, on the alarm channel: the chosen sound loops
	# until Dismiss, Snooze or the five-minute guard, so a ring that nobody
	# answers still falls silent rather than sounding all day.
	&clock_device_broadcast(&app_action('JAWN_CLOCK_RING'),
		uuid => ($alarm->{'uuid'} || ''),
		label => ($alarm->{'label'} || ''),
		app => ($alarm->{'app'} || ''),
		at => ($fire_at || &rightNow()),
		file => $file,
		volume => $volume,
		ramp => int($alarm->{'ramp'} || 0),
		loop => $loop,
		snooze => int($alarm->{'snooze'} || 5),
		play => ($alarm->{'play'} || ''),
		nfc => (($alarm->{'nfc'} || 0) && &clock_app_has_nfc_start($alarm->{'app'})) ? 1 : 0,
		nfc_action => ($alarm->{'nfc_action'} || 'snooze'),
		guard => &clock_alarm_ring_length($alarm),
	);
	return 1;
}

# A timer's chime is the same promise as an alarm's; it goes through the same
# alarm channel on a phone rather than the notification stream.
sub clock_device_timer {
	my ($timer, %opts) = @_;
	return 0 unless $timer;
	return 0 if eval { &subs::silence_active() };
	my $sound = &clock_valid_timer_sound($timer->{'sound'});
	# A caller may send its own file (a rendered voice) and a level; the
	# defaults are the timer's chime and volume.
	my $file = $opts{'file'} || 'public/sounds/' . $sound;
	my $volume = defined $opts{'volume'} ? int($opts{'volume'}) : int($timer->{'volume'} || 70);
	my $loop = defined $opts{'loop'} ? ($opts{'loop'} ? 1 : 0) : 0;
	&clock_device_broadcast(&app_action('JAWN_CLOCK_TIMER'),
		uuid => ($timer->{'uuid'} || ''),
		label => ($timer->{'label'} || ''),
		app => ($timer->{'app'} || ''),
		at => ($timer->{'ends_at'} || &rightNow()),
		file => $file,
		volume => $volume,
		ramp => 0,
		loop => $loop,
		guard => 60000,
	);
	return 1;
}

sub clock_device_dismissed {
	my $uuid = shift;
	&clock_device_broadcast(&app_action('JAWN_CLOCK_DISMISSED'), uuid => ($uuid || ''));
	return 1;
}

sub clock_lock_path {
	my $dir = &home('~/.president');
	unless (-d $dir) {
		eval { File::Path::make_path($dir); };
	}
	$dir = JawnOS::Platform::Paths::tmp_dir() unless -d $dir;
	return $dir . '/.clock_lock';
}

sub clock_lock_take {
	my $path = &clock_lock_path();
	my $fh;
	open($fh, '>>', $path) or return undef;
	flock($fh, LOCK_EX) or do { close($fh); return undef; };
	return $fh;
}

sub clock_lock_drop {
	my $fh = shift;
	return unless $fh;
	flock($fh, LOCK_UN);
	close($fh);
}

sub clock_normalize_alarm {
	my $in = shift;
	$in = {} unless ref $in eq 'HASH';
	my @raw_days = ref $in->{'days'} eq 'ARRAY' ? @{ $in->{'days'} } : split /,/, ($in->{'days'} // '');
	my (@days, %seen);
	foreach my $d (@raw_days) {
		next unless defined $d && "$d" =~ /^\d+$/;
		$d = int($d);
		next if $d < 0 || $d > 6 || $seen{$d}++;
		push @days, $d;
	}
	@days = sort { $a <=> $b } @days;
	my $hour = (defined $in->{'hour'} && "$in->{'hour'}" =~ /^\d+$/) ? int($in->{'hour'}) : 7;
	my $minute = (defined $in->{'minute'} && "$in->{'minute'}" =~ /^\d+$/) ? int($in->{'minute'}) : 0;
	$hour = 23 if $hour > 23;
	$minute = 59 if $minute > 59;
	my $volume = (defined $in->{'volume'} && "$in->{'volume'}" =~ /^\d+$/) ? int($in->{'volume'}) : 70;
	# Zero is a mute, not a missing value: an alarm may be set silent and still
	# repeat, buzz, and wake the linked appointment.
	$volume = 0 if $volume < 0;
	$volume = 100 if $volume > 100;
	my $ramp = (defined $in->{'ramp'} && "$in->{'ramp'}" =~ /^\d+$/) ? int($in->{'ramp'}) : 60;
	$ramp = 0 if $ramp < 0;
	$ramp = 600 if $ramp > 600;
	my $label = defined $in->{'label'} ? "$in->{'label'}" : 'Alarm';
	$label =~ s/^\s+//;
	$label =~ s/\s+$//;
	# The name sits beside a wide time field; twenty characters is all the row
	# can show, and nobody needs a sentence here.
	$label = substr($label, 0, 20);
	$label = 'Alarm' unless length $label;
	my $sound = &clock_valid_alarm_sound($in->{'sound'}) || 'notifications/ring.mp3';
	# How long Snooze waits. Each alarm carries its own length so a morning alarm
	# and a nap alarm can differ; five minutes is the old fixed behaviour.
	my $snooze = (defined $in->{'snooze'} && "$in->{'snooze'}" =~ /^\d+$/) ? int($in->{'snooze'}) : 5;
	$snooze = 1 if $snooze < 1;
	$snooze = 60 if $snooze > 60;
	# Play mode is the first step towards a wake-up game. Only math exists now;
	# an unknown value reads as none so an old client cannot arm a puzzle the
	# alarm screen does not know how to draw.
	my $play = (($in->{'play'} // '') eq 'math') ? 'math' : '';
	# NFC requires a tag assigned to the linked app. The action is what the tag
	# does when it is scanned; snooze is the old default and dismiss is the
	# Tasker-style "get out of bed" choice.
	my $nfc = ($in->{'nfc'} && $in->{'nfc'} ne '0' && $in->{'nfc'} ne 'off') ? 1 : 0;
	my $nfc_action = (($in->{'nfc_action'} // '') eq 'dismiss') ? 'dismiss' : 'snooze';
	my $enabled = defined $in->{'enabled'} ? (($in->{'enabled'} && $in->{'enabled'} ne '0' && $in->{'enabled'} ne 'off') ? 1 : 0) : 1;
	# Chime and speak are independent switches: an alarm may sound without a
	# voice or speak without a chime. An alarm's volume of zero stays its own mute
	# and is never folded into these flags.
	my $chime = defined $in->{'chime'} ? (($in->{'chime'} && $in->{'chime'} ne '0' && $in->{'chime'} ne 'off') ? 1 : 0) : 1;
	my $speak = defined $in->{'speak'} ? (($in->{'speak'} && $in->{'speak'} ne '0' && $in->{'speak'} ne 'off') ? 1 : 0) : 1;
	# A one-off alarm names the day it fires: the exact moment when the row
	# carries one, otherwise a calendar date with the alarm's own time. Either
	# makes it a single firing, so a dated alarm never keeps weekly days.
	my $date = defined $in->{'date'} ? "$in->{'date'}" : '';
	$date =~ s/^\s+|\s+$//g;
	$date = '' unless $date =~ /^\d{4}-\d{2}-\d{2}$/;
	my $at = (defined $in->{'at'} && "$in->{'at'}" =~ /^\d+$/) ? int($in->{'at'}) : 0;
	@days = () if $date ne '' || $at > 0;
	my $self = &signatorial_designer() || '';
	my @raw_machines = ref $in->{'machines'} eq 'ARRAY' ? @{ $in->{'machines'} } : split /,/, ($in->{'machines'} // '');
	my (@machines, %seen_machine);
	foreach my $m (@raw_machines) {
		next unless defined $m;
		$m =~ s/^\s+|\s+$//g;
		next unless length $m && $m =~ /^[A-Za-z0-9_\-]{1,64}$/;
		$m = $self if $m eq 'me' && length $self;
		next if $seen_machine{$m}++;
		push @machines, $m;
	}
	return {
		uuid => ($in->{'uuid'} // ''),
		hour => $hour,
		minute => $minute,
		days => \@days,
		enabled => $enabled,
		label => $label,
		app => ($in->{'app'} // ''),
		sound => $sound,
		volume => $volume,
		ramp => $ramp,
		snooze => $snooze,
		play => $play,
		chime => $chime,
		speak => $speak,
		nfc => $nfc,
		nfc_action => $nfc_action,
		machines => \@machines,
		date => $date,
		at => $at,
		# An alarm written from a future appointment points back at it, so the next
		# appointment replaces the same Clock row instead of adding another one.
		appt_uuid => ($in->{'appt_uuid'} // ''),
		source => ($in->{'source'} // ''),
		updated => int($in->{'updated'} || 0),
		last_fire => int($in->{'last_fire'} || 0),
		snooze_until => int($in->{'snooze_until'} || 0),
		skip_fire => int($in->{'skip_fire'} || 0),
		stop_at => int($in->{'stop_at'} || 0),
		ringing => ($in->{'ringing'} ? 1 : 0),
		ring_started => int($in->{'ring_started'} || 0),
		ring_last => int($in->{'ring_last'} || 0),
		created => int($in->{'created'} || 0),
	};
}

sub clock_normalize_timer {
	my $t = shift;
	$t = {} unless ref $t eq 'HASH';
	my $seconds = (defined $t->{'seconds'} && "$t->{'seconds'}" =~ /^\d+$/) ? int($t->{'seconds'}) : 300;
	$seconds = 1 if $seconds < 1;
	$seconds = 359999 if $seconds > 359999;
	my $label = defined $t->{'label'} ? "$t->{'label'}" : 'Timer';
	$label =~ s/^\s+//;
	$label =~ s/\s+$//;
	$label = substr($label, 0, 120);
	$label = 'Timer' unless length $label;
	my $state = $t->{'state'} // 'running';
	$state = 'running' unless grep { $_ eq $state } qw/running done cancelled/;
	my $volume = (defined $t->{'volume'} && "$t->{'volume'}" =~ /^\d+$/) ? int($t->{'volume'}) : 70;
	$volume = 5 if $volume < 5;
	$volume = 100 if $volume > 100;
	# A silent timer still notices, it just makes no sound; a notification is a
	# reminder-style notice rather than a finished countdown.
	my $silent = $t->{'silent'} ? 1 : 0;
	# A silent notice is silent both ways. Otherwise chime and speak stand alone,
	# so a reminder can sound without a voice or speak without a chime.
	my $chime = $silent ? 0 : (defined $t->{'chime'} ? (($t->{'chime'} && $t->{'chime'} ne '0' && $t->{'chime'} ne 'off') ? 1 : 0) : 1);
	my $speak = $silent ? 0 : (defined $t->{'speak'} ? (($t->{'speak'} && $t->{'speak'} ne '0' && $t->{'speak'} ne 'off') ? 1 : 0) : 1);
	my $kind = (defined $t->{'kind'} && "$t->{'kind'}" eq 'notification') ? 'notification' : 'timer';
	# A repeating notification carries the moments it fires, in local time as the
	# caller resolved them, and its last allowed moment. Only epoch milliseconds
	# of a plausible length are kept, sorted and deduped; a thousand events is
	# far beyond any real reminder and keeps the row small.
	my $repeat;
	if (ref $t->{'repeat'} eq 'HASH') {
		my (@repeat_dates, %seen_repeat);
		foreach my $d ( @{ ref $t->{'repeat'}{'dates'} eq 'ARRAY' ? $t->{'repeat'}{'dates'} : [] } ) {
			next unless defined $d && !ref $d && "$d" =~ /^\d{12,}$/;
			my $ts = $d + 0;
			next if $seen_repeat{$ts}++;
			push @repeat_dates, $ts;
		}
		@repeat_dates = sort { $a <=> $b } @repeat_dates;
		splice(@repeat_dates, 1000) if @repeat_dates > 1000;
		$repeat = {
			dates => \@repeat_dates,
			until => int($t->{'repeat'}{'until'} || 0),
		};
	}
	# A notification may be shared like an alarm: the row names the machines
	# that should see it. A timer is a countdown in one hand, so it stays local
	# and keeps an empty list even if an old client sends machines.
	my @raw_machines = ref $t->{'machines'} eq 'ARRAY' ? @{ $t->{'machines'} } : split /[,;]/, ($t->{'machines'} // '');
	my $self = ($kind eq 'notification' || grep { defined && "$_" =~ /^\s*me\s*$/ } @raw_machines)
		? (&signatorial_designer() || '') : '';
	my (@machines, %seen_machine);
	if ($kind eq 'notification') {
		foreach my $m (@raw_machines) {
			next unless defined $m && !ref $m;
			$m =~ s/^\s+|\s+$//g;
			next unless length $m && $m =~ /^[A-Za-z0-9_\-]{1,64}$/;
			$m = $self if $m eq 'me' && length $self;
			next if $seen_machine{$m}++;
			push @machines, $m;
		}
		# No machine named is this machine: a notification made here is for here.
		@machines = ($self) if !scalar @machines && length $self;
	}
	my $out = {
		uuid => ($t->{'uuid'} // ''),
		label => $label,
		seconds => $seconds,
		started_at => int($t->{'started_at'} || 0),
		ends_at => int($t->{'ends_at'} || 0),
		ended_at => int($t->{'ended_at'} || 0),
		state => $state,
		app => ($t->{'app'} // ''),
		appt_uuid => ($t->{'appt_uuid'} // ''),
		sound => &clock_valid_timer_sound($t->{'sound'}),
		volume => $volume,
		silent => $silent,
		chime => $chime,
		speak => $speak,
		kind => $kind,
		machines => \@machines,
		created => int($t->{'created'} || 0),
	};
	$out->{'repeat'} = $repeat if $repeat;
	return $out;
}

# The house alarm list. Before sharing, each machine kept its own row under its
# device type; a new install would see only its own. The first read moves every
# such row into the single house row, and those alarms are addressed to the
# machine doing the moving ("Me").
sub clock_alarms_migrate {
	my $store = &clock_alarm_store_device();
	my $rows = eval { &db_query('select value, device, server_time from settings where app = ? and setting = ? and device != ? order by cast(server_time as integer) asc', 'clock', 'alarms', $store)->hashes } || [];
	my $self = &signatorial_designer() || '';
	my (@out, %seen);
	foreach my $r (@{ $rows || [] }) {
		my $list = eval { decode_json($r->{'value'} || '') } || [];
		next unless ref $list eq 'ARRAY';
		foreach my $a (@{ $list }) {
			next unless ref $a eq 'HASH';
			my $alarm = &clock_normalize_alarm($a);
			next unless length($alarm->{'uuid'} || '');
			next if $seen{$alarm->{'uuid'}}++;
			$alarm->{'machines'} = [ $self ] if (!scalar @{ $alarm->{'machines'} || [] }) && length $self;
			push @out, $alarm;
		}
	}
	my $json = encode_json(\@out);
	eval { &setting_setter({ app => 'clock', setting => 'alarms', value => $json, device => $store }) };
	return $json;
}

sub clock_alarms_read {
	my $raw = eval { &setting_grabber({ app => 'clock', setting => 'alarms', device => &clock_alarm_store_device() }) };
	unless (defined $raw && length $raw) {
		$raw = eval { &clock_alarms_migrate() };
	}
	my $list = (defined $raw && length $raw) ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	return [ map { &clock_normalize_alarm($_) } @{$list} ];
}

sub clock_timers_read {
	my $raw = eval { &setting_grabber({ app => 'clock', setting => 'timers', device => &clock_device() }) };
	my $list = (defined $raw && length $raw) ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	return [ map { &clock_normalize_timer($_) } @{$list} ];
}

sub clock_alarms_write {
	my $alarms = shift;
	my $json = encode_json($alarms || []);
	&setting_setter({ app => 'clock', setting => 'alarms', value => $json, device => &clock_alarm_store_device() });
	return $alarms;
}

sub clock_timers_write {
	my $timers = shift;
	my $json = encode_json($timers || []);
	&setting_setter({ app => 'clock', setting => 'timers', value => $json, device => &clock_device() });
	return $timers;
}

# Notifications are the house's, like alarms: one row every machine reads, and
# each notification names the machines that should see it. A timer still lives
# on the machine that started it.
sub clock_notifications_read {
	my $raw = eval { &setting_grabber({ app => 'clock', setting => 'notifications', device => 'house' }) };
	my $list = (defined $raw && length $raw) ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	return [ map { &clock_normalize_timer($_) } @{$list} ];
}

sub clock_notifications_write {
	my $notifications = shift;
	my $json = encode_json($notifications || []);
	&setting_setter({ app => 'clock', setting => 'notifications', value => $json, device => 'house' });
	return $notifications;
}

# The next moment an alarm is due, strictly after $from. A dated alarm is one
# shot at its own day and time (or its exact moment); a day list of none is a
# one-shot at the next such time, whatever day it lands on. The caller decides
# what to do with a moment that has just gone by (the firing loop allows two
# minutes).
sub clock_alarm_next_ms {
	my ($alarm, $from) = @_;
	my $hour = int($alarm->{'hour'} || 0);
	my $minute = int($alarm->{'minute'} || 0);
	$from = &rightNow() unless defined $from;
	# An exact moment is the most faithful one: it does not depend on the day the
	# worker reads its own clock in. A date alone uses the alarm's time that day.
	my $at = int($alarm->{'at'} || 0);
	return $at > $from ? $at : undef if $at > 0;
	my $date = ($alarm->{'date'} // '');
	if ($date =~ /^(\d{4})-(\d{2})-(\d{2})$/) {
		my $candidate = POSIX::mktime(0, $minute, $hour, $3, $2 - 1, $1 - 1900) * 1000;
		return $candidate > $from ? $candidate : undef;
	}
	my @days = @{ $alarm->{'days'} || [] };
	my @lt = localtime(int($from / 1000));
	my ($mday, $mon, $year) = @lt[3, 4, 5];
	for my $offset (0 .. 8) {
		# POSIX::mktime normalises a day past the end of the month (Oct 31 + 1
		# is Nov 1). Time::Local::timelocal croaks on day 32, which made the
		# whole Clock state 500 for the last week of every month.
		my $candidate = POSIX::mktime(0, $minute, $hour, $mday + $offset, $mon, $year) * 1000;
		next if $candidate <= $from;
		if (!scalar @days) { return $candidate; }
		my @d = localtime(int($candidate / 1000));
		return $candidate if grep { $_ == $d[6] } @days;
	}
	return undef;
}

sub clock_next_wake {
	my ($alarms, $timers, $now, $rings) = @_;
	$now = &rightNow() unless defined $now;
	my $next;
	foreach my $a (@{ $alarms || [] }) {
		next unless &clock_alarm_targets_me($a);
		my $candidate;
		if ($a->{'ringing'}) {
			# A chime repeats every fifteen seconds; a long track plays once and
			# only needs a wake when its guard runs out. The machine's own ring
			# record says when it last sounded, since the shared row is not
			# rewritten on every repetition. A ring with no guard (zero) wakes
			# once a minute, so a stop that reached no other machine is still
			# noticed here.
			my $ring = ref $rings eq 'HASH' ? $rings->{ $a->{'uuid'} } : undef;
			my $started = (ref $ring eq 'HASH' && $ring->{'started'}) ? $ring->{'started'} : ($a->{'ring_started'} || $now);
			my $last = (ref $ring eq 'HASH' && $ring->{'last'}) ? $ring->{'last'} : ($a->{'ring_last'} || $now);
			my $guard = &clock_alarm_ring_length($a);
			my $end = $guard > 0 ? $started + $guard : 0;
			if (&clock_sound_is_long($a->{'sound'})) {
				$candidate = $end || ($now + 60000);
			}
			else {
				$candidate = $last + 15000;
				$candidate = $end if $end && $end < $candidate;
			}
			$candidate = $now + 1000 if $candidate <= $now;
			$next = $candidate if $candidate && (!$next || $candidate < $next);
			next;
		}
		if ($a->{'snooze_until'} && $a->{'snooze_until'} > $now) {
			$candidate = $a->{'snooze_until'};
		}
		elsif ($a->{'enabled'}) {
			$candidate = &clock_alarm_next_ms($a, &clock_alarm_skip_from($a, $now));
		}
		$next = $candidate if $candidate && (!$next || $candidate < $next);
	}
	foreach my $t (@{ $timers || [] }) {
		next unless &clock_timer_targets_me($t);
		next unless ($t->{'state'} || '') eq 'running';
		my $candidate = $t->{'ends_at'};
		$next = $candidate if $candidate && (!$next || $candidate < $next);
	}
	return $next;
}

# Nudge the alarm worker so a save, a start or a cancel is reflected at once
# rather than at the appointment it was already sleeping toward.
sub clock_poke {
	my $timestamp = shift;
	$timestamp = &rightNow() unless defined $timestamp;
	eval { &appt_alarm_setter({ uuid => 'clock', timestamp => $timestamp }) };
	return 1;
}

sub clock_apps {
	my $now = &rightNow();
	my $memo = ($clock_apps_memo && $clock_apps_memo_at && ($now - $clock_apps_memo_at) < 60000) ? $clock_apps_memo : undef;
	my (@out, %seen);
	foreach my $name (qw/me misc music_folder_toggle teletype __president __DEBRIEFING__/) { $seen{$name} = 1; }
	if ($memo) {
		@out = @{ $memo };
		foreach my $row (@out) { $seen{$row->{'value'}} = 1; }
	}
	else {
		# A hidden appointment must not be offered for linking. Visibility is a
		# setting per app ("visible" = unchecked is hidden) and this machine's own
		# row wins over the person's.
		my $device = &clock_device();
		my %visible;
		my $vis_rows = eval { &db_query("select app, device, value from settings where setting = 'visible' and device in (?, 'me')", $device)->hashes } || [];
		foreach my $v (@{ $vis_rows || [] }) {
			my $a = $v->{'app'};
			next unless defined $a && length $a;
			if (($v->{'device'} || '') eq $device) { $visible{$a} = $v->{'value'}; }
			elsif (!exists $visible{$a}) { $visible{$a} = $v->{'value'}; }
		}
		# One query for the album art the icon maker would otherwise ask for
		# app by app.
		my %main_image;
		my $img_rows = eval { &db_query("select app, device, value from settings where setting = 'main_image' and device in (?, 'me')", $device)->hashes } || [];
		foreach my $v (@{ $img_rows || [] }) {
			my $a = $v->{'app'};
			next unless defined $a && length $a && length($v->{'value'} || '');
			if (($v->{'device'} || '') eq $device) { $main_image{$a} = $v->{'value'}; }
			elsif (!exists $main_image{$a}) { $main_image{$a} = $v->{'value'}; }
		}
		# The most recently used appointments make a useful picker without
		# shipping the whole history: a house can name thousands of things and
		# only the last hundred and fifty are likely to be linked to a clock.
		my $rows = eval {
			return &db_query('select app, max(timestamp) as last from appointments where app is not null and app != ? group by app order by last desc limit 150', '')->hashes;
		} || [];
		foreach my $r (@{ $rows || [] }) {
			my $a = $r->{'app'};
			next unless defined $a && length $a;
			next if $a =~ /^__/;
			next if &app_hidden_now($a);
			next if $seen{$a}++;
			push @out, { value => $a, label => &format_name($a) };
		}
		@out = sort { lc($a->{'label'}) cmp lc($b->{'label'}) } @out;
		$clock_apps_memo = [ @out ];
		$clock_apps_memo_at = $now;
		$clock_apps_memo_images = { %main_image };
	}
	my $images = $clock_apps_memo_images || {};
	# a link already on an alarm or timer stays offered even before that app has
	# written an appointment of its own
	foreach my $row (@{ &clock_alarms_read() }, @{ &clock_timers_read() }) {
		my $a = $row->{'app'};
		next unless defined $a && length $a;
		next if $seen{$a}++;
		push @out, { value => $a, label => &format_name($a) };
	}
	@out = sort { lc($a->{'label'}) cmp lc($b->{'label'}) } @out;
	# The picker is a list of rows, not a datalist: each one carries the icon the
	# app wears elsewhere in the house, so a person recognises it at a glance.
	my $n = 0;
	foreach my $row (@out) {
		$n++;
		next if defined $row->{'icon'} && length $row->{'icon'};
		$row->{'icon'} = &main_icon_maker({
			app => $row->{'value'},
			timestamp => $now + $n,
			size => 'little',
			action => 'none',
			hint => $row->{'label'},
			settings => { main_image => ($images->{$row->{'value'}} || '') },
		});
	}
	return \@out;
}

# The moment an alarm will next run, for the row's countdown. A snooze is the
# next run; a skipped occurrence is not, so the search starts past it.
sub clock_alarm_next_at {
	my ($alarm, $now) = @_;
	$now = &rightNow() unless defined $now;
	return $alarm->{'snooze_until'} if $alarm->{'snooze_until'} && $alarm->{'snooze_until'} > $now;
	return 0 unless $alarm->{'enabled'};
	return &clock_alarm_next_ms($alarm, &clock_alarm_skip_from($alarm, $now)) || 0;
}

# A skip is one local day, not "everything before this moment". The moment in
# skip_fire names the occurrence the person skipped; any other time the alarm
# is edited to on that same day is skipped too, and the identical time on the
# next day rings normally.
sub clock_alarm_skip_day {
	my ($ms) = @_;
	return unless $ms;
	my @lt = localtime(int($ms / 1000));
	return ($lt[5], $lt[4], $lt[3]);
}

sub clock_alarm_skip_covers {
	my ($alarm, $fire_at) = @_;
	my $skip = int($alarm->{'skip_fire'} || 0);
	return 0 unless $skip && $fire_at;
	my ($sy, $sm, $sd) = &clock_alarm_skip_day($skip);
	my ($fy, $fm, $fd) = &clock_alarm_skip_day($fire_at);
	return 0 unless defined $sy && defined $fy;
	return ($sy == $fy && $sm == $fm && $sd == $fd) ? 1 : 0;
}

# Where the next-occurrence search starts. A skipped day resumes at the next
# local midnight (minus a millisecond, so a 00:00 alarm is not lost); a skip
# named for a later day resumes after that occurrence; an old skip is spent.
sub clock_alarm_skip_from {
	my ($alarm, $now) = @_;
	$now = &rightNow() unless defined $now;
	my $skip = int($alarm->{'skip_fire'} || 0);
	return $now unless $skip;
	my ($sy, $sm, $sd) = &clock_alarm_skip_day($skip);
	my @n = localtime(int($now / 1000));
	if (defined $sy && $sy == $n[5] && $sm == $n[4] && $sd == $n[3]) {
		return POSIX::mktime(0, 0, 0, $n[3] + 1, $n[4], $n[5]) * 1000 - 1;
	}
	return $skip if $skip > $now;
	return $now;
}

# The occurrence a skip request names. A request from the phone carries the
# moment its notice was posted; a schedule that moved since then, or a value
# that is not one of this alarm's times, must not skip the wrong day. The
# ringing occurrence wins over "the next one" so Skip while it sounds leaves
# tomorrow alone.
sub clock_alarm_skip_target {
	my ($alarm, $at, $now) = @_;
	$at = int($at || 0);
	$now = &rightNow() unless defined $now;
	my $hour = int($alarm->{'hour'} || 0);
	my $minute = int($alarm->{'minute'} || 0);
	my @days = @{ $alarm->{'days'} || [] };
	if ($at > 0 && $at >= $now - 120000 && $at <= $now + 8 * 86400000) {
		my @lt = localtime(int($at / 1000));
		my $time_ok = ($lt[2] == $hour && $lt[1] == $minute);
		my $day_ok = !scalar @days || grep { $_ == $lt[6] } @days;
		return $at if $time_ok && $day_ok;
	}
	my $recent = &clock_alarm_next_ms($alarm, $now - 120000);
	return $recent if $recent && $recent <= $now;
	my $snooze = int($alarm->{'snooze_until'} || 0);
	return $snooze if $snooze && $snooze > $now;
	return &clock_alarm_next_ms($alarm, $now) || $at;
}

# The phone's "Skip today" button cannot call the manager, so it writes this
# little file; the alarm worker picks it up and applies the same skip the
# browser button does.
sub clock_skip_file {
	my $dir = &home('~/.president');
	eval { File::Path::make_path($dir); } unless -d $dir;
	$dir = JawnOS::Platform::Paths::tmp_dir() unless -d $dir;
	return $dir . '/clock_skip.json';
}

# One file per tap. Two Skips a moment apart used to overwrite the same
# clock_skip.json, losing the first; a unique name in this directory keeps both.
sub clock_skip_dir {
	my $dir = &home('~/.president');
	$dir = JawnOS::Platform::Paths::tmp_dir() unless -d $dir;
	return $dir . '/clock_skip.d';
}

# The legacy single file first, then the queue in name order. The caller renames
# each before reading it, so a request written during a pass is left for the next
# one instead of being unlinked unseen.
sub _clock_skip_requests {
	my @out;
	my $legacy = &clock_skip_file();
	push @out, $legacy if -e $legacy;
	my $dir = &clock_skip_dir();
	if (opendir(my $dh, $dir)) {
		push @out, map { "$dir/$_" } sort grep { /\.json\z/ } readdir($dh);
		closedir($dh);
	}
	return @out;
}

sub clock_skip_apply {
	my @files = &_clock_skip_requests();
	return 0 unless @files;
	my $now = &rightNow();
	my $applied = 0;
	foreach my $file (@files) {
		my $work = $file . '.reading';
		next unless rename($file, $work);
		my $raw = eval { read_file($work) } // '';
		unlink $work;
		my $data = eval { decode_json($raw) };
		next unless ref $data eq 'HASH';
		my $uuid = $data->{'uuid'} || '';
		next unless length $uuid;
		my $lock = &clock_lock_take();
		my $alarms = &clock_alarms_read();
		my ($alarm) = grep { ($_->{'uuid'} || '') eq $uuid } @{ $alarms };
		if (!$alarm) {
			&clock_lock_drop($lock);
			next;
		}
		my $at = &clock_alarm_skip_target($alarm, $data->{'at'}, $now);
		$alarm->{'skip_fire'} = $at || 0;
		$alarm->{'snooze_until'} = 0;
		$alarm->{'ringing'} = 0;
		$alarm->{'ring_started'} = 0;
		$alarm->{'ring_last'} = 0;
		$alarm->{'updated'} = $now;
		&clock_alarms_write($alarms);
		&clock_lock_drop($lock);
		&clock_alarm_stop_sound($uuid);
		&clock_write_device_alarm($alarms, $now);
		$applied++;
	}
	if ($applied) {
		&clock_poke($now);
		return 1;
	}
	return 0;
}

# Every NFC tag row for an app, across devices. A tag is written from the phone
# that owns the reader, so its settings row may sit under that machine; the
# alarm has to find it whichever machine is editing the Clock.
sub clock_app_nfc_tags {
	my ($app) = @_;
	return [] unless defined $app && length $app;
	my $rows = eval { &db_query("select device, value from settings where app = ? and setting = 'nfc'", $app)->hashes } || [];
	my @tags;
	foreach my $r (@{ $rows || [] }) {
		my $list = eval { decode_json($r->{'value'} || '') } || [];
		next unless ref $list eq 'ARRAY';
		foreach my $t (@{$list}) {
			next unless ref $t eq 'HASH' && length($t->{'uuid'} || '');
			$t->{'device'} = $r->{'device'};
			push @tags, $t;
		}
	}
	return \@tags;
}

# The controls that start an app. A tag assigned for any of these can answer the
# linked alarm; a tag that only records or commands does not count as the
# waking-up tag.
sub clock_nfc_control_starts {
	my ($control) = @_;
	return 0 unless defined $control && length $control;
	return $control =~ /^(?:start|record|usual)$/ ? 1 : 0;
}

sub clock_app_has_nfc_start {
	my ($app) = @_;
	my $tags = &clock_app_nfc_tags($app);
	return scalar grep { &clock_nfc_control_starts($_->{'control'}) } @{ $tags || [] };
}

# app => 1 for every app with a start tag; the alarm editor uses this to offer
# the "Use NFC to snooze" box only where a tag really exists.
sub clock_nfc_start_apps {
	my $rows = eval { &db_query("select app, value from settings where setting = 'nfc'")->hashes } || [];
	my %out;
	foreach my $r (@{ $rows || [] }) {
		my $app = $r->{'app'} || '';
		next unless length $app;
		my $list = eval { decode_json($r->{'value'} || '') } || [];
		next unless ref $list eq 'ARRAY';
		foreach my $t (@{$list}) {
			next unless ref $t eq 'HASH';
			if (&clock_nfc_control_starts($t->{'control'})) { $out{$app} = 1; last; }
		}
	}
	return \%out;
}

sub clock_state {
	my $now = &rightNow();
	my $me = &signatorial_designer() || '';
	my $alarms = &clock_alarms_read();
	my $acks = &clock_alarm_acks_read();
	my $nfc_apps = &clock_nfc_start_apps();
	foreach my $alarm (@{ $alarms }) {
		$alarm->{'next_at'} = &clock_alarm_next_at($alarm, $now);
		# A stale NFC flag on an alarm whose app no longer has a start tag must
		# not leave the phone asking for a tag that cannot answer.
		$alarm->{'nfc_ready'} = ($alarm->{'nfc'} && $nfc_apps->{$alarm->{'app'}}) ? 1 : 0;
		my $delivered = {};
		if (ref $acks->{ $alarm->{'uuid'} } eq 'HASH') {
			# Keep only confirmations of the row as it stands now: an ack from a
			# previous edit is not a confirmation that the new edit arrived.
			my $updated = int($alarm->{'updated'} || 0);
			foreach my $sig ( keys %{ $acks->{ $alarm->{'uuid'} } } ) {
				my $at = int($acks->{ $alarm->{'uuid'} }->{$sig} || 0);
				next if !$at || ($updated && $at < $updated);
				$delivered->{$sig} = $at;
			}
		}
		# This machine holds the row it is showing, so its own pill is always
		# confirmed; the check marks are for the machines the push reached.
		$delivered->{$me} = $now if length $me && &clock_alarm_targets_me($alarm);
		$alarm->{'delivered'} = $delivered;
	}
	my $timers = &clock_timers_read();
	my $notifications = &clock_notifications_read();
	return {
		now => $now,
		alarms => $alarms,
		timers => [ @{$timers}, @{$notifications} ],
		apps => &clock_apps(),
		sounds => &clock_sounds(),
		alarm_sounds => &clock_alarm_sounds(),
		machines => &clock_machines(),
		nfc_apps => $nfc_apps,
		me => $me,
		max => 10,
	};
}

sub clock_send_console {
	my $console = shift;
	return unless ref $console eq 'HASH';
	eval { &Websocket::send('tab', { console => $console, timestamp => &rightNow() }); };
	return 1;
}

# How loud the OS alarm is at a moment in its ring: a little above silence at
# the start, then the alarm's own volume by the end of its ramp. The browser
# draws the ring card, but the sound belongs to the machine. A Volume of zero
# is a mute, so the ring's first step is silence too.
sub clock_alarm_volume_at {
	my ($alarm, $elapsed, $system_set) = @_;
	# When the machine's sink already carries the chosen level, the player only
	# adds the ramp; scaling by the percentage again would square it.
	my $target = $system_set ? 1 : ((defined $alarm->{'volume'} ? $alarm->{'volume'} : 70) / 100);
	my $ramp = ($alarm->{'ramp'} || 0) * 1000;
	my $progress = 1;
	if ($ramp > 0) {
		$progress = $elapsed / $ramp;
		$progress = 1 if $progress > 1;
		$progress = 0 if $progress < 0;
		$progress = 0.15 + (0.85 * $progress);
	}
	my $level = $target * $progress;
	# A quiet alarm still starts a hair above silence; a muted one (target 0)
	# stays silent from the first moment.
	$level = 0.02 if $target > 0 && $level < 0.02;
	# The launcher's alarm channel scales every alarm the house plays. A machine
	# with no setting row keeps the default (1), so today's level is unchanged;
	# a muted channel is silence.
	$level *= eval { &subs::sound_channel_gain('alarm') } // 1;
	return sprintf('%.2f', $level);
}

# How long one ring may last before the house gives up on it. Five minutes is
# the backstop for an alarm nobody answers: the sound stops and the card and the
# phone's face come down, so a forgotten alarm cannot ring all day. Dismiss or
# Snooze still ends it at once, and the face stays until one of those or this
# guard. Zero means no limit, which the wake search still understands. A
# long-form track loops through the operating-system player and its pid file
# lets Dismiss stop it.
sub clock_alarm_ring_length {
	my $alarm = shift;
	return 300000;
}

# The command the OS player runs for this alarm. A long track is played once,
# at the alarm's volume, with the ramp as its fade-in, and its pid is written so
# Dismiss can stop it. A chime is played at the moment's ramped volume.
sub clock_alarm_play_command {
	my ($alarm, $elapsed, $system_set) = @_;
	$elapsed ||= 0;
	my $sound = &clock_valid_alarm_sound($alarm->{'sound'}) || 'notifications/ring.mp3';
	my $file = &clock_sound_file($sound);
	if (&clock_sound_is_long($sound)) {
		my $target = $system_set ? 1 : ((defined $alarm->{'volume'} ? $alarm->{'volume'} : 70) / 100);
		# the launcher's alarm channel scales the track as it does the chime
		$target *= eval { &subs::sound_channel_gain('alarm') } // 1;
		$target = sprintf('%.2f', $target);
		my $ramp = int($alarm->{'ramp'} || 0);
		$ramp = 1 if $ramp < 1;
		my @play = JawnOS::Platform::Audio::player_argv($file, $target);
		my $play = join(' ', @play[0 .. 3], &subs::shell_quote($play[4]));
		return $play . ' fade t ' . $ramp . ' repeat 1000 & echo $! > ' . &clock_alarm_pidfile($alarm->{'uuid'});
	}
	my $level = &clock_alarm_volume_at($alarm, $elapsed, $system_set);
	my @play = JawnOS::Platform::Audio::player_argv($file, $level);
	return join(' ', @play[0 .. 3], &subs::shell_quote($play[4])) . ' fade t 1';
}

# Play one repetition of a short chime through the operating system. The
# notification at the first ring carries the first sound; later rings use this
# one directly, so the volume climbs across the ramp and no notification row is
# written each time. A long-form track is never repeated this way.
sub clock_alarm_sound {
	my ($alarm, $elapsed) = @_;
	$elapsed ||= 0;
	my $sound = &clock_valid_alarm_sound($alarm->{'sound'}) || 'notifications/ring.mp3';
	return '' if &clock_sound_is_long($sound);
	# On a phone the app owns the sound: it loops the chime on the alarm channel
	# and stops it on Dismiss. A Perl player here would sound on the media
	# stream beside it.
	return '' if &device_setter() eq 'mobile';
	my $command = &clock_alarm_play_command($alarm, $elapsed, &clock_alarm_volume_saved($alarm->{'uuid'} || ''));
	eval {
		&subprocessor(sub { &run_command('clock', $command); }, { name => 'clock alarm sound' });
	};
	return $command;
}

# ---- the house's time zone -------------------------------------------------
# One zone is read by every surface that speaks a clock: the taskbar, the
# handheld's launcher and its Time page, and the evaluation agent. It is kept in
# `misc clock_timezone` (per device, falling back to the person's own machine), so
# the picker in Configure -> Me writes the same setting the others already read.
# Saving it also sets the operating system's zone, through the machine's own
# timedatectl (or the /etc/localtime link when that is absent); a refusal is
# reported to the caller rather than hidden, because a page that says "saved"
# while the box stayed on UTC is the bug this helper exists to stop.

# The zones the picker always offers, and the ones a machine that keeps its
# zone database in one tzdata file (Android) can still resolve by name.
my @CLOCK_ZONE_FALLBACK = qw(
	America/New_York America/Chicago America/Denver America/Los_Angeles
	America/Anchorage Pacific/Honolulu America/Toronto America/Phoenix
	Europe/London Europe/Paris Europe/Berlin Asia/Tokyo Australia/Sydney UTC
);

# Every zone this machine's tz database names, for a picker. zone.tab is the
# canonical list; a machine without it gets the house's usual choices.
sub clock_zone_list {
	my @zones;
	if (open(my $fh, '<', '/usr/share/zoneinfo/zone.tab')) {
		while (my $line = <$fh>) {
			next if $line =~ /^\s*#/ || $line !~ /\S/;
			my (undef, undef, $zone) = split /\t/, $line;
			push @zones, $zone if defined $zone && $zone =~ m{^[A-Za-z0-9_+\-/]+$};
		}
		close $fh;
	}
	unless (scalar @zones) {
		@zones = @CLOCK_ZONE_FALLBACK;
	}
	push @zones, 'UTC' unless grep { $_ eq 'UTC' } @zones;
	my %seen;
	return [ sort { lc $a cmp lc $b } grep { !$seen{$_}++ } @zones ];
}

# A standard zone name the house picker offers. It is valid even on a machine
# whose zoneinfo lives in one tzdata file (Android) rather than one file per
# zone: the C library still resolves the name, and clock_zone_adopt uses it.
sub clock_zone_known {
	my ($zone) = @_;
	return 0 unless defined $zone && length $zone;
	return 1 if $zone eq 'UTC';
	return 0 unless $zone =~ m{^[A-Za-z0-9_+\-/]+$} && $zone !~ m{\.\.};
	return (grep { $_ eq $zone } @CLOCK_ZONE_FALLBACK) ? 1 : 0;
}

# A zone is a name in the tz database, not a path: no dots, no traversal. A
# standard name is accepted without its file (Android's tzdata); anything else
# must really exist on this machine.
sub clock_zone_valid {
	my ($zone) = @_;
	return 0 unless defined $zone && length $zone;
	return 1 if &clock_zone_known($zone);
	return 0 unless $zone =~ m{^[A-Za-z0-9_+\-/]+$} && $zone !~ m{\.\.};
	return -e "/usr/share/zoneinfo/$zone" ? 1 : 0;
}

# What the operating system itself is set to, read from /etc/timezone first and
# the /etc/localtime link when that file is absent (as on many Arch machines).
sub clock_zone_system {
	my $zone = '';
	if (open(my $fh, '<', '/etc/timezone')) {
		$zone = <$fh> // '';
		close $fh;
		$zone =~ s/\s+$//;
	}
	unless (length $zone) {
		my $link = readlink('/etc/localtime');
		($zone) = ($link // '') =~ m{zoneinfo/(.+)$};
		$zone = '' unless defined $zone;
	}
	return $zone;
}

# The zone the house reads: the chosen setting, then the house's Eastern default
# (the same default the handheld's clock uses). The box's own zone is not the
# fallback: the house keeps its clock on UTC on purpose, and a report that
# inherited that would be the UTC report this helper exists to replace.
sub clock_zone_house {
	my $zone = &misc_setting('clock_timezone');
	$zone = '' if defined $zone && $zone eq 'local';
	$zone = 'America/New_York' unless defined $zone && length $zone;
	$zone = 'America/New_York' unless &clock_zone_valid($zone);
	return $zone;
}

# Format a moment (milliseconds) in a named zone, without trusting the worker's
# own TZ. The zone is made current for the call and put back afterwards, so a
# report can be read in the person's clock while the rest of the process keeps
# the zone it started with.
sub clock_zone_text {
	my ($ms, $zone, $format) = @_;
	$ms = 0 unless defined $ms && $ms =~ /^\s*\d+(?:\.\d+)?\s*$/;
	$zone = &clock_zone_house() unless defined $zone && length $zone;
	$format = '%A, %B %d %Y, %I:%M%P %Z' unless defined $format && length $format;
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = $zone;
	POSIX::tzset();
	my $t = localtime(int($ms / 1000));
	my $text = ref $t ? $t->strftime($format) : '';
	if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
	POSIX::tzset();
	return $text;
}

# The authoritative time/zone sentence for agent prompts. The box may keep UTC
# and the LLM provider may be hosted on another continent; the house setting is
# the wall clock the person reads, while stored rows are epoch milliseconds.
# Callers that keep a stable system prefix should put this in the volatile tail
# or final user instruction, not at the head of the cached prefix.
sub clock_agent_time_line {
	my ($ms) = @_;
	$ms = &rightNow() unless defined $ms && $ms =~ /^\d+$/;
	$ms = time * 1000 unless defined $ms && $ms =~ /^\d+$/;
	my $zone = eval { &clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	$zone = 'America/New_York' unless &clock_zone_valid($zone);
	my $stamp = eval { &clock_zone_text($ms, $zone, '%A, %B %d %Y, %I:%M%P %Z') };
	unless (defined $stamp && length $stamp) {
		my $had = exists $ENV{'TZ'};
		my $old = $ENV{'TZ'};
		$ENV{'TZ'} = $zone;
		POSIX::tzset();
		$stamp = POSIX::strftime('%A, %B %d %Y, %I:%M%P %Z', localtime(int($ms / 1000)));
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		POSIX::tzset();
	}
	return "Right now it is $stamp in $zone (epoch $ms ms)."
		. " Stored timestamps are epoch milliseconds (an absolute UTC instant)."
		. " Read and write house times in $zone, not the model host, browser or provider location.";
}

# Make one zone the process's own for the work that follows - SQLite's
# `localtime` buckets and every Perl localtime included - and return a coderef
# that puts the old zone back. The caller decides how long the work lasts.
sub clock_zone_adopt {
	my ($zone) = @_;
	return undef unless defined $zone && length $zone;
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = $zone;
	POSIX::tzset();
	return sub {
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		POSIX::tzset();
	};
}

# Write the zone into the operating system. Direct first (a user-owned system or
# a container), then the same command through `sudo -n`; a password prompt is
# never shown, so a refusal returns at once. JAWNOS_TIMEZONE_DRY_RUN answers the
# command without running it, the way the power helper does for its tests.
sub clock_zone_apply {
	my ($zone) = @_;
	return { ok => 0, zone => ($zone // ''), error => 'That is not a time zone this machine knows.' }
		unless &clock_zone_valid($zone);
	my $current = &clock_zone_system();
	if ($current eq $zone) {
		POSIX::tzset() unless exists $ENV{'TZ'} && length $ENV{'TZ'};
		return { ok => 1, zone => $zone, system => $current, applied => 'already' };
	}
	# A machine that keeps its zones in one tzdata file (Android) has no per-zone
	# file to link. The app still uses the name (clock_zone_adopt resolves it),
	# but the system clock is left alone; say so rather than linking nothing.
	my $zoneinfo = "/usr/share/zoneinfo/$zone";
	unless (-e $zoneinfo) {
		return { ok => 0, zone => $zone, system => $current,
			error => 'this machine keeps its time zone database in one file; the app will use ' . $zone . ' and the system clock was left alone' };
	}
	my @attempts;
	my $timedatectl = `command -v timedatectl 2>/dev/null`;
	chomp $timedatectl;
	push @attempts, [ $timedatectl, 'set-timezone', $zone ] if length $timedatectl;
	# The files are the floor every Linux has: a link and a line. They also cover
	# a box where timedatectl exists but systemd is not running it.
	push @attempts, [ 'sh', '-c', 'ln -sfn "$0" /etc/localtime && printf "%s\n" "$1" > /etc/timezone', $zoneinfo, $zone ];
	if ($ENV{'JAWNOS_TIMEZONE_DRY_RUN'}) {
		return { ok => 1, dry_run => 1, zone => $zone, system => $current, command => $attempts[0] };
	}
	my ($ok, $sudo_used, $last_error) = (0, 0, '');
	foreach my $command ( @attempts ) {
		my $rc = system(@{$command});
		if ($rc == 0) { $ok = 1; last; }
		my $sudo = `command -v sudo 2>/dev/null`;
		chomp $sudo;
		if (length $sudo) {
			$rc = system($sudo, '-n', @{$command});
			if ($rc == 0) { $ok = 1; $sudo_used = 1; last; }
			$last_error = 'sudo -n was refused';
		}
		else {
			$last_error = 'it needs root';
		}
	}
	unless ($ok) {
		return { ok => 0, zone => $zone, system => $current,
			error => 'the machine clock could not be changed' . (length $last_error ? " ($last_error)" : '') };
	}
	# This worker keeps the zone it read at start; re-read it so it agrees with
	# the rest of the machine without waiting for a restart.
	POSIX::tzset() unless exists $ENV{'TZ'} && length $ENV{'TZ'};
	return { ok => 1, zone => $zone, system => (&clock_zone_system() || $zone), applied => 'set',
		($sudo_used ? (sudo => 1) : ()) };
}

1;
