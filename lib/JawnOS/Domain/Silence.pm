package subs;

# Silence: one switch for every sound a machine makes.
#
# An appointment carrying the Silence box takes the whole house quiet when it
# starts and gives it back when it stops. The state is one house-wide setting
# (app __president, setting silence_state, device all), so every machine reads
# the same answer. The
# physical mute is applied here at once and relayed to the peers on the signed
# rail; the settings sync is the slower second copy, not the only one.
#
# What to put back is a fact about this machine's mixer, never a house one, so
# the snapshot lives in the durable per-user state directory
# (JawnOS::Platform::Paths::state_dir), not in ~/.president: ./jawn wipes that
# run directory at every start, and a silence held across a restart used to
# lose its snapshot and then restore the muted mixer it found. The two sinks
# the receptionist's virtual handset owns (jawn_call_in, jawn_prompt) and the
# Bluetooth sink that carries the call are deliberately left alone: a silenced
# house still has to let the IVR speak to its caller.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json encode_json);
use Mojo::IOLoop;
use JawnOS::Platform::Paths ();

our $SILENCE_SETTING_APP = '__president';
our $SILENCE_SETTING = 'silence_state';
our $SILENCE_APP_BOX = 'silence';
# The four levels that replaced the Silence box. A profile is the answer one app
# gives; the house level is the base the Sound widget and the Sound app set. An
# app left at Passive inherits the house level.
our $SOUND_PROFILE_SETTING = 'sound_profile';
our $SOUND_HOUSE_SETTING = 'sound_level';
our @SOUND_LEVELS = qw( passive sound quiet mute silence );
# How close two starts must be to be the same press. A replayed start carries
# its original timestamp, so a twin sits within this window of the session that
# was really stopped; a second, genuinely concurrent session of the same app
# starts at its own moment and is further away. The stop paths already treat a
# start this close to a stop as a twin (session_open_near, session_twin_rows),
# so the reconciler uses the same number rather than a broader overlap test.
our $SOUND_TWIN_MS = 2000;
our $SILENCE_LOCAL_FILE;
our $SILENCE_RELEASED_FILE;
our $silence_tick_at = 0;
our $silence_native_off_at = 0;
# The full hold (channels and streams) runs every ten seconds; the sinks above
# it are re-muted on every two-second tick.
our $silence_hold_full_at = 0;
our $silence_local_checked_at = 0;
# Owners this process itself saw open. A release inferred from an owner in this
# set is this machine's own appointment closing, so it may be relayed; a peer
# that merely missed the appointment must not tell the house it is over.
our %silence_owners_seen;

# ---- the state ---------------------------------------------------------------
# One JSON row for the whole house. A malformed or missing row is an inactive
# house, never a crash: every reader of this file is a sound path that must keep
# working on a fresh machine or a pre-migration database.
sub silence_state {
	my $raw = eval {
		&subs::setting_grabber({
			app => $SILENCE_SETTING_APP,
			setting => $SILENCE_SETTING,
			device => 'all',
			benign => 1,
		});
	};
	my $state = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	$state = {} unless ref $state eq 'HASH';
	$state->{'active'} = $state->{'active'} ? 1 : 0;
	$state->{'owners'} = [] unless ref $state->{'owners'} eq 'ARRAY';
	$state->{'apps'} = {} unless ref $state->{'apps'} eq 'HASH';
	$state->{'house'} = $state->{'house'} ? 1 : 0;
	return $state;
}

sub silence_active {
	return &silence_state()->{'active'} ? 1 : 0;
}

sub silence_state_write {
	my ($state) = @_;
	$state = {} unless ref $state eq 'HASH';
	my $saved = eval {
		&subs::setting_setter({
			app => $SILENCE_SETTING_APP,
			setting => $SILENCE_SETTING,
			value => encode_json($state),
			device => 'all',
			timestamp => &subs::rightNow(),
		});
		1;
	};
	return $saved ? 1 : 0;
}

# The appointment's own box. It is stored on the house-wide row so a phone and a
# laptop agree about what that appointment does.
sub silence_app_setting {
	my ($app) = @_;
	return '' unless defined $app && length $app;
	my $value = eval {
		&subs::setting_grabber({
			app => $app,
			setting => $SILENCE_APP_BOX,
			device => 'all',
			benign => 1,
		});
	};
	if (!defined $value || !length $value) {
		$value = eval { &subs::setting_grabber({ app => $app, setting => $SILENCE_APP_BOX, benign => 1 }) };
	}
	return defined $value ? $value : '';
}

# ---- the four sound levels ---------------------------------------------------
# Passive inherits whatever the house is at; Sound is normal; Quiet softens the
# non-essential sounds; Mute keeps the alarms and a ringing call but silences the
# rest; Silence takes everything, alarms included, and sends every call to the
# receptionist. The old Silence box is a yes/no row, so a value written before
# the levels still reads: checked/on is Silence, anything else is Passive.
sub sound_profile_level {
	my ($value) = @_;
	return 'passive' unless defined $value;
	my $level = lc($value);
	$level =~ s/^\s+|\s+$//g;
	return 'silence' if $level =~ /^(?:checked|on|1|yes|true)$/;
	return 'passive' if $level =~ /^(?:unchecked|off|0|no|false|)$/;
	return $level if grep { $_ eq $level } @SOUND_LEVELS;
	return 'passive';
}

sub sound_level_label {
	my ($level) = @_;
	$level = &sound_profile_level($level);
	my %key = (
		passive => 'sound_passive',
		sound   => 'sound',
		quiet   => 'sound_quiet',
		mute    => 'sound_mute',
		silence => 'sound_silence',
	);
	return &subs::lang($key{$level});
}

# What one app asks for. The house-wide row is the shared answer (a phone and a
# laptop agree); the old Silence box is the fallback for a row written before
# the levels existed.
sub sound_app_level {
	my ($app) = @_;
	return 'passive' unless defined $app && length $app;
	my $value = eval {
		&subs::setting_grabber({
			app => $app,
			setting => $SOUND_PROFILE_SETTING,
			device => 'all',
			benign => 1,
		});
	};
	if (!defined $value || !length $value) {
		$value = eval { &subs::setting_grabber({ app => $app, setting => $SOUND_PROFILE_SETTING, benign => 1 }) };
	}
	if (!defined $value || !length $value) {
		$value = &silence_app_setting($app);
	}
	return &sound_profile_level($value);
}

# The base level the Sound widget and the Sound app set. Passive is not a house
# level - an unset or Passive row is simply ordinary sound.
sub sound_house_setting_level {
	my $value = eval {
		&subs::setting_grabber({
			app => $SILENCE_SETTING_APP,
			setting => $SOUND_HOUSE_SETTING,
			device => 'all',
			benign => 1,
		});
	};
	my $level = &sound_profile_level($value);
	return $level eq 'passive' ? 'sound' : $level;
}

# One read of every app's profile and the legacy Silence box beside it, on the
# house row and on this machine's own row. The legacy box was written per device
# before the four levels existed, and the start hook (sound_app_level) has always
# fallen back to it; the alarm pass read only the house row, so a checked box on
# the device was invisible to it and a press that only wrote an appointment never
# quieted the house. A house row wins over the device row, exactly as
# sound_app_level reads them. The alarm pass used to read the whole box in one
# query; asking per app for a level reached the same cost again, one query per
# open app.
sub sound_profile_rows {
	my $device = eval { &subs::device_setter() } || '';
	my @devices = ($device eq '' || $device eq 'all') ? ('all') : ('all', $device);
	my $marks = join ',', ('?') x scalar @devices;
	my $rows = eval {
		&subs::db_query(
			"select app, setting, value, device from settings where device in ($marks) "
			. "and setting in ('sound_profile','silence') "
			. "and substr(app,1,2) <> '__'",
			@devices
		)->hashes;
	} || [];
	my (%profile, %legacy, %profile_rank, %legacy_rank);
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $app = $row->{'app'} // '';
		next unless length $app;
		next if $app =~ /^__/;
		my $setting = $row->{'setting'} // '';
		my $rank = (($row->{'device'} // '') eq 'all') ? 0 : 1;
		if ($setting eq 'sound_profile') {
			next if exists $profile_rank{$app} && $profile_rank{$app} <= $rank;
			$profile{$app} = $row->{'value'};
			$profile_rank{$app} = $rank;
		}
		elsif ($setting eq 'silence') {
			next if exists $legacy_rank{$app} && $legacy_rank{$app} <= $rank;
			$legacy{$app} = $row->{'value'};
			$legacy_rank{$app} = $rank;
		}
	}
	return { profile => \%profile, legacy => \%legacy };
}

# The level a bulk read answers for one app. A row neither the house nor this
# device carries is Passive here; sound_app_level keeps the per-device fallback
# for the one caller that resolves a single app.
sub sound_profile_rows_level {
	my ($rows, $app) = @_;
	return 'passive' unless defined $app && length $app;
	return &sound_profile_level($rows->{'profile'}->{$app}) if exists $rows->{'profile'}->{$app};
	return &sound_profile_level($rows->{'legacy'}->{$app}) if exists $rows->{'legacy'}->{$app};
	return 'passive';
}

# The open sessions that can still own a sound level. Most are simply rows with
# no stop and a start in the past, but a merge can leave a stale copy of a start
# whose session has already ended: another machine pressed stop, that stop closed
# its own row, and this machine kept the unmatched start. A closed session of the
# same app whose start is the same press (within $SOUND_TWIN_MS) and whose stop
# is at or after that start is proof the open row is that leftover, not a session
# still running. A genuinely concurrent session of the same app starts at its own
# moment, so it is left live - the house may run more than one appointment with a
# profile, and only the leftover twin may be dropped.
sub sound_live_sessions {
	my $now = eval { &subs::rightNow() } || (time * 1000);
	my $open = eval {
		&subs::db_query(
			"select uuid, app, timestamp, server_time from appointments where stop_seen is null "
			. "and type in ('start','record') and timestamp <= ? "
			. "order by timestamp desc",
			$now
		)->hashes;
	} || [];
	return [] unless scalar @{$open};
	my @starts = map { 0 + ($_->{'timestamp'} // 0) } grep { ref $_ eq 'HASH' } @{$open};
	my $earliest = @starts ? (sort { $a <=> $b } @starts)[0] : $now;
	# The alarm runs this while any session is open - once every five seconds.
	# stop_timestamp is text, so the comparison casts it. The type is filtered in
	# Perl rather than in SQL on purpose: with "type in (...)" the planner trusts
	# idx12's statistics and walks every stop row (114k here) and sorts it, which
	# was the alarm worker's whole resting CPU bill. Without that predicate the
	# range and the order ride the partial expression index (idx16_appts), which
	# seeks only the closed rows since the oldest open start. A database that has
	# not run the migration yet still answers, just by scanning.
	my $closed = eval {
		&subs::db_query(
			"select app, type, timestamp, stop_timestamp from appointments "
			. "where stop_seen is not null and stop_timestamp is not null "
			. "and cast(stop_timestamp as integer) >= ? "
			. "order by cast(stop_timestamp as integer) desc",
			$earliest
		)->hashes;
	} || [];
	my %closed_session;
	foreach my $row ( @{$closed} ) {
		next unless ref $row eq 'HASH';
		my $closed_type = $row->{'type'} // '';
		next unless $closed_type eq 'stop' || $closed_type eq 'cancel';
		my $app = $row->{'app'} // '';
		next unless length $app;
		my $start = 0 + ($row->{'timestamp'} // 0);
		my $stop = 0 + ($row->{'stop_timestamp'} // 0);
		next unless $stop > 0;
		push @{ $closed_session{$app} }, [ $start, $stop ];
	}
	my @live;
	foreach my $row ( @{$open} ) {
		next unless ref $row eq 'HASH';
		my $app = $row->{'app'} // '';
		if (length $app && $closed_session{$app} && defined $row->{'timestamp'} && length $row->{'timestamp'}) {
			my $start = 0 + $row->{'timestamp'};
			my $twin = grep {
				abs($_->[0] - $start) <= $SOUND_TWIN_MS && $_->[1] >= $start
			} @{ $closed_session{$app} };
			next if $twin;
		}
		push @live, $row;
	}
	return \@live;
}

# Every app with a running appointment, and the level its profile asks for.
sub sound_running_levels {
	my $open = &sound_live_sessions();
	my $rows = &sound_profile_rows();
	my (%level, @order);
	foreach my $row ( @{$open} ) {
		next unless ref $row eq 'HASH';
		my $app = $row->{'app'} // '';
		next unless length $app;
		next if exists $level{$app};
		$level{$app} = &sound_profile_rows_level($rows, $app);
		push @order, $app;
	}
	return { levels => \%level, order => \@order };
}

# The level the house is actually at. An app's own non-Passive profile takes
# over while one of its appointments is running, and the most recently started
# one wins when several do; otherwise the house setting answers.
sub sound_house_level {
	my $running = &sound_running_levels();
	foreach my $app ( @{ $running->{'order'} } ) {
		my $level = $running->{'levels'}->{$app};
		return $level unless $level eq 'passive';
	}
	return &sound_house_setting_level();
}

# ---- what each level takes ---------------------------------------------------
# The kinds a sound path can ask about: a notification, speech, media or the
# interface's own noises; an alarm and a ringing call are the two Mute keeps.
# Quiet only drops the notifications. Silence takes everything, which is why the
# sound paths below still ask silence_active() first.
sub sound_level_mutes {
	my ($level, $kind) = @_;
	$level = &sound_profile_level($level);
	return 0 if $level eq 'sound' || $level eq 'passive';
	return 1 if $level eq 'silence';
	$kind = lc($kind // '');
	return 1 if $level eq 'mute' && $kind =~ /^(?:notification|speech|media|ui)$/;
	return 1 if $level eq 'quiet' && $kind eq 'notification';
	return 0;
}

# The level that governs one app: its own profile while one of its appointments
# is running, otherwise the level the most recent running profile sets, otherwise
# the house setting. This is the rule the appointment card and the profiles page
# describe.
sub sound_level_for {
	my ($app) = @_;
	my $running = &sound_running_levels();
	if (defined $app && length $app && exists $running->{'levels'}->{$app}) {
		my $own = $running->{'levels'}->{$app};
		return $own unless $own eq 'passive';
	}
	foreach my $running_app ( @{ $running->{'order'} } ) {
		my $level = $running->{'levels'}->{$running_app};
		return $level unless $level eq 'passive';
	}
	return &sound_house_setting_level();
}

# One answer for a sound path. An engaged silence is absolute; otherwise the
# asking app's level decides for that kind of sound.
sub sound_muted_for {
	my ($kind, $app) = @_;
	return 1 if &silence_active();
	return &sound_level_mutes(&sound_level_for($app), $kind);
}

# The Sound app's profiles list: every app that carries a profile, plus any app
# running right now, so the panel shows exactly what can be tuned.
sub sound_profiles_list {
	my $rows = &sound_profile_rows();
	my $profile = $rows->{'profile'};
	my $legacy = $rows->{'legacy'};
	my $running = &sound_running_levels();
	my %apps = ( %{$profile}, %{$legacy}, %{ $running->{'levels'} } );
	my @list;
	foreach my $app ( sort { lc($a) cmp lc($b) } keys %apps ) {
		my $level = defined $profile->{$app}
			? &sound_profile_level($profile->{$app})
			: &sound_profile_level($legacy->{$app});
		my $is_running = exists $running->{'levels'}->{$app} ? 1 : 0;
		next if $level eq 'passive' && !$is_running;
		push @list, { app => $app, level => $level, running => $is_running };
	}
	return \@list;
}

# The apps an override may be added for. The house's own rows are not apps.
sub sound_app_choices {
	my $rows = eval {
		&subs::db_query(
			"select distinct app from settings "
			. "where substr(app,1,2) <> '__' order by app"
		)->hashes;
	} || [];
	return [ map { $_->{'app'} }
		grep { ref $_ eq 'HASH' && defined $_->{'app'} && length $_->{'app'} && $_->{'app'} !~ /^__/ } @{$rows} ];
}

# The house level is a setting; Passive is not one, so an unset or Passive
# answer is written as ordinary sound.
sub sound_house_level_write {
	my ($level) = @_;
	$level = &sound_profile_level($level);
	$level = 'sound' if $level eq 'passive';
	my $saved = eval {
		&subs::setting_setter({
			app => $SILENCE_SETTING_APP,
			setting => $SOUND_HOUSE_SETTING,
			value => $level,
			device => 'all',
			timestamp => &subs::rightNow(),
		});
		1;
	};
	if ($saved) {
		# A level picked while a release note still covers the house is a
		# fresh choice: lift the note, then let the pass engage at once.
		&silence_release_clear(['__house__']) if $level eq 'silence';
		$silence_tick_at = 0;
		eval { &silence_tick() };
	}
	return $saved ? $level : undef;
}

sub sound_app_level_write {
	my ($app, $level) = @_;
	return 0 unless defined $app && length $app;
	$level = &sound_profile_level($level);
	my $saved = eval {
		&subs::setting_setter({
			app => $app,
			setting => $SOUND_PROFILE_SETTING,
			value => $level,
			device => 'all',
			timestamp => &subs::rightNow(),
		});
		1;
	};
	if ($saved) {
		$silence_tick_at = 0;
		eval { &silence_tick() };
	}
	return $saved ? 1 : 0;
}

sub silence_app_setting_on {
	my ($app) = @_;
	return (&sound_app_level($app) eq 'silence') ? 1 : 0;
}

# ---- the local snapshot ------------------------------------------------------
# The mixer snapshot and the peer-release note are machine configuration: they
# must outlive a restart, so they sit beside the audio engine's durable state
# rather than under ~/.president. tmp_dir is the last resort only when the
# platform cannot name a state directory at all.
sub silence_state_dir {
	my $dir = eval { JawnOS::Platform::Paths::state_dir() } || '';
	$dir = JawnOS::Platform::Paths::tmp_dir() unless length $dir;
	eval { require File::Path; File::Path::make_path($dir); } unless -d $dir;
	return $dir;
}

sub silence_local_file {
	return $SILENCE_LOCAL_FILE if defined $SILENCE_LOCAL_FILE && length $SILENCE_LOCAL_FILE;
	my $env = $ENV{'JAWNOS_SILENCE_LOCAL_FILE'};
	return $env if defined $env && length $env;
	return &silence_state_dir() . '/silence_local.json';
}

sub silence_local_read {
	my $file = &silence_local_file();
	return undef unless -e $file;
	my $raw = eval {
		open(my $fh, '<', $file) or die "open: $!";
		local $/;
		my $bytes = <$fh>;
		close $fh;
		$bytes;
	};
	return undef unless defined $raw && length $raw;
	my $snap = eval { decode_json($raw) };
	return ref $snap eq 'HASH' ? $snap : undef;
}

sub silence_local_write {
	my ($snap) = @_;
	my $file = &silence_local_file();
	return 0 unless ref $snap eq 'HASH';
	my $ok = eval {
		open(my $fh, '>', $file) or die "open: $!";
		print {$fh} encode_json($snap);
		close $fh;
		1;
	};
	return $ok ? 1 : 0;
}

sub silence_local_clear {
	my $file = &silence_local_file();
	$silence_hold_full_at = 0;
	eval { unlink $file; };
	return 1;
}

# ---- the owners a verified peer has stopped -------------------------------
# A machine's copy of an appointment row can lag the stop. The peer that ran the
# stop names the owners it released; remember them here (this machine's own file,
# never a house row) so the alarm pass does not read the lagging row as a fresh
# start and re-silence the house. The note lives until the row itself closes or
# the sync window passes, whichever comes first.
our $SILENCE_RELEASED_HOLD = 900000;

sub silence_released_file {
	return $SILENCE_RELEASED_FILE if defined $SILENCE_RELEASED_FILE && length $SILENCE_RELEASED_FILE;
	my $env = $ENV{'JAWNOS_SILENCE_RELEASED_FILE'};
	return $env if defined $env && length $env;
	return &silence_state_dir() . '/silence_released.json';
}

# Move the pair out of the run directory once. ./jawn calls this before its
# wipe, the same way it moves the audio plan and the system-mix state: a
# silence still held across the restart must keep the levels it will restore.
# An explicit override is a hand-run pin, so it never pulls a real file into it.
sub silence_files_migrate {
	return { ok => 1, migrated => 0, skipped => 'explicit state path' }
		if ( defined $ENV{'JAWNOS_SILENCE_LOCAL_FILE'} && length $ENV{'JAWNOS_SILENCE_LOCAL_FILE'} )
		|| ( defined $ENV{'JAWNOS_SILENCE_RELEASED_FILE'} && length $ENV{'JAWNOS_SILENCE_RELEASED_FILE'} );

	my $old = eval { JawnOS::Platform::Paths::data_dir() } || '';
	my $new = eval { JawnOS::Platform::Paths::state_dir() } || '';
	return { ok => 1, migrated => 0 }
		unless length $old && length $new && $old ne $new;

	eval { require File::Path; File::Path::make_path($new); } unless -d $new;
	my @moved;
	for my $name ( 'silence_local.json', 'silence_released.json' ) {
		my $from = $old . '/' . $name;
		my $to   = $new . '/' . $name;
		next unless -e $from;
		if ( -e $to ) {
			unlink $from;
			next;
		}
		my $done = rename $from, $to;
		unless ($done) {
			require File::Copy;
			$done = eval { File::Copy::copy($from, $to) && unlink $from };
		}
		push @moved, $name if $done;
	}
	return { ok => 1, migrated => scalar @moved, moved => \@moved, dir => $new };
}

sub silence_released_read {
	my $file = &silence_released_file();
	return {} unless -e $file;
	my $raw = eval {
		open(my $fh, '<', $file) or die "open: $!";
		local $/;
		my $bytes = <$fh>;
		close $fh;
		$bytes;
	};
	return {} unless defined $raw && length $raw;
	my $notes = eval { decode_json($raw) };
	return ref $notes eq 'HASH' ? $notes : {};
}

sub silence_released_write {
	my ($notes) = @_;
	return 0 unless ref $notes eq 'HASH';
	my $file = &silence_released_file();
	if (!keys %{$notes}) {
		eval { unlink $file; };
		return 1;
	}
	my $ok = eval {
		open(my $fh, '>', $file) or die "open: $!";
		print {$fh} encode_json($notes);
		close $fh;
		1;
	};
	return $ok ? 1 : 0;
}

# A verified peer's stop names the owners it released. Record each for the
# sync window; a tick that finds the row still open skips it.
sub silence_release_note {
	my ($owners, $now) = @_;
	return 0 unless ref $owners eq 'ARRAY';
	$now = eval { &subs::rightNow() } || (time * 1000)
		unless defined $now && $now =~ /^\d+$/;
	my $notes = &silence_released_read();
	my $added = 0;
	foreach my $owner ( @{$owners} ) {
		next unless defined $owner && length $owner;
		$notes->{$owner} = $now + $SILENCE_RELEASED_HOLD;
		$added++;
	}
	return 0 unless $added;
	return &silence_released_write($notes);
}

sub silence_released_active {
	my ($owner, $now) = @_;
	return 0 unless defined $owner && length $owner;
	$now = eval { &subs::rightNow() } || (time * 1000)
		unless defined $now && $now =~ /^\d+$/;
	my $notes = &silence_released_read();
	return 0 unless defined $notes->{$owner};
	return $notes->{$owner} > $now ? 1 : 0;
}

# A verified peer that starts an owner again (a navigation reopen) lifts the
# suppression the earlier stop put on it.
sub silence_release_clear {
	my ($owners) = @_;
	return 0 unless ref $owners eq 'ARRAY';
	my $notes = &silence_released_read();
	my $changed = 0;
	foreach my $owner ( @{$owners} ) {
		next unless defined $owner && length $owner;
		$changed++ if delete $notes->{$owner};
	}
	return $changed ? &silence_released_write($notes) : 0;
}

# The receptionist's virtual handset owns these sinks. Muting one would mute the
# caller's own greeting, which is the one sound silence must not take away.
sub silence_local_keep_sink {
	my ($id, $name) = @_;
	my $text = lc(($id // '') . ' ' . ($name // ''));
	return 1 if $text =~ /\bjawn_(?:call_in|prompt|ivr_mic)\b/;
	return 1 if $text =~ /(?:bluez|handsfree|hfp)/;
	return 0;
}

# On a phone the call stream is the Hands-Free link to the gateway. Its ring,
# alarm, notification and media streams are muted; the call itself is not, or
# the IVR would be talking into a closed microphone.
sub silence_android_keep_stream {
	my ($stream) = @_;
	my $id = lc($stream // '');
	return 1 if $id =~ /^(?:call|voice_call|in_call)$/;
	return 0;
}

sub silence_local_apply_on {
	my $devices = eval { &subs::sound_devices() } || {};
	my $outputs = ref $devices->{'outputs'} eq 'ARRAY' ? $devices->{'outputs'} : [];
	my @saved;
	foreach my $device ( @{$outputs} ) {
		next unless ref $device eq 'HASH';
		my $id = $device->{'id'};
		next unless defined $id && length $id;
		next if &silence_local_keep_sink($id, $device->{'name'});
		push @saved, {
			id => $id,
			volume => $device->{'volume'},
			muted => ($device->{'muted'} ? 1 : 0),
		};
		eval { &subs::sound_mute('output', $id, 1) };
	}
	my $channels = eval { &subs::sound_channels() } || {};
	my %channel_saved;
	foreach my $name ( sort keys %{$channels} ) {
		my $row = $channels->{$name};
		next unless ref $row eq 'HASH';
		$channel_saved{$name} = {
			volume => $row->{'volume'},
			muted => ($row->{'muted'} ? 1 : 0),
		};
		eval { &subs::sound_channel_set($name, $row->{'volume'}, 1) };
	}
	my @streams;
	if (($devices->{'backend'} || '') eq 'android') {
		my $list = eval { &subs::sound_android_streams() } || [];
		foreach my $stream ( @{$list} ) {
			next unless ref $stream eq 'HASH';
			my $id = $stream->{'stream'};
			next unless defined $id && length $id;
			next if &silence_android_keep_stream($id);
			push @streams, { stream => $id, volume => ($stream->{'volume'} || 0) };
			eval { &subs::device_call('audio.volume', { stream => $id, volume => 0 }) };
		}
	}
	my $now = eval { &subs::rightNow() } || (time * 1000);
	&silence_local_write({
		applied => 1,
		at => $now,
		set_at => $now,
		checked_at => $now,
		outputs => \@saved,
		channels => \%channel_saved,
		streams => \@streams,
	});
	$silence_local_checked_at = $now;
	$silence_hold_full_at = $now;
	return 1;
}

# A backend that says it has no such control (the phone's bridge has no mute
# setter) has nothing to restore; counting that as a refusal kept the snapshot
# alive, and the next pass wrote the saved levels over whatever the person set.
# Only a backend that claims the control and refuses it is worth retrying.
sub silence_restore_failed {
	my ($answer) = @_;
	return 0 unless ref $answer eq 'HASH';
	return 0 if $answer->{'ok'};
	return 0 if exists $answer->{'supported'} && !$answer->{'supported'};
	return 1;
}

sub silence_local_apply_off {
	my $snap = &silence_local_read();
	return 0 unless ref $snap eq 'HASH';
	# A mixer that refuses a restore must not cost us the record of what to put
	# back: keep the snapshot and let the next alarm pass try again, rather than
	# leave the machine muted with nothing left to unmute it from.
	my $ok = 1;
	foreach my $device ( @{ $snap->{'outputs'} || [] } ) {
		next unless ref $device eq 'HASH';
		my $id = $device->{'id'};
		next unless defined $id && length $id;
		my $muted = eval { &subs::sound_mute('output', $id, $device->{'muted'} ? 1 : 0) };
		$ok = 0 if &silence_restore_failed($muted);
		if (defined $device->{'volume'}) {
			my $set = eval { &subs::sound_set('output', $id, $device->{'volume'}) };
			$ok = 0 if &silence_restore_failed($set);
		}
	}
	foreach my $name ( sort keys %{ $snap->{'channels'} || {} } ) {
		my $row = $snap->{'channels'}->{$name};
		next unless ref $row eq 'HASH';
		my $channel = eval { &subs::sound_channel_set($name, $row->{'volume'}, $row->{'muted'}) };
		$ok = 0 if &silence_restore_failed($channel);
	}
	foreach my $stream ( @{ $snap->{'streams'} || [] } ) {
		next unless ref $stream eq 'HASH';
		my $id = $stream->{'stream'};
		next unless defined $id && length $id;
		my $answer = eval {
			&subs::device_call('audio.volume', {
				stream => $id,
				volume => int($stream->{'volume'} || 0),
			});
		};
		$ok = 0 unless ref $answer eq 'HASH';
	}
	&silence_local_clear() if $ok;
	return $ok ? 1 : 0;
}

sub silence_local_apply {
	my ($on) = @_;
	if ($on) {
		return 0 if &silence_local_read();
		return &silence_local_apply_on();
	}
	return &silence_local_apply_off();
}

# The snapshot and the state must not drift. A quiet house with no snapshot (a
# lost file, or a process that started after silence began) is silenced again;
# an audible house with a snapshot is put back and the file dropped. The
# restore is retried at most once a minute, and a backend that keeps refusing
# stops being asked, so a stale entry cannot command the mixer every pass.
our $silence_local_retry_at = 0;
our $silence_local_retry_count = 0;
our $SILENCE_RESTORE_RETRY_SECONDS = 60;
our $SILENCE_RESTORE_GIVE_UP = 2;

sub silence_local_reconcile {
	my $snap = &silence_local_read();
	if (&silence_state()->{'active'}) {
		&silence_local_touch($snap) if ref $snap eq 'HASH';
		&silence_local_apply(1) unless ref $snap eq 'HASH';
		$silence_local_retry_at = 0;
		$silence_local_retry_count = 0;
		return 1;
	}
	# A lost snapshot must not leave the channels muted for good. The hold mutes
	# `alarm`, `phone` and `music` together; a person mutes one. So the whole set
	# muted while the house is audible is a lost hold: give the three back at the
	# volumes the channels setting still holds. Without this, a hold whose
	# snapshot was lost (an old boot wipe, the give-up after a refusing mixer)
	# left the music channel at 0 and every video and track silent.
	unless (ref $snap eq 'HASH') {
		my $channels = eval { &subs::sound_channels() } || {};
		if (ref $channels eq 'HASH'
			&& $channels->{'alarm'} && $channels->{'phone'} && $channels->{'music'}
			&& $channels->{'alarm'}->{'muted'} && $channels->{'phone'}->{'muted'}
			&& $channels->{'music'}->{'muted'}) {
			foreach my $name (qw(alarm phone music)) {
				eval { &subs::sound_channel_set($name, $channels->{$name}->{'volume'}, 0) };
			}
			return 1;
		}
		return 0;
	}
	&silence_local_touch($snap);
	my $now = eval { &subs::rightNow() } || (time * 1000);
	return 0 if $silence_local_retry_at
		&& $now - $silence_local_retry_at < $SILENCE_RESTORE_RETRY_SECONDS * 1000;
	$silence_local_retry_at = $now;
	if (&silence_local_apply_off()) {
		$silence_local_retry_at = 0;
		$silence_local_retry_count = 0;
		return 1;
	}
	$silence_local_retry_count++;
	if ($silence_local_retry_count >= $SILENCE_RESTORE_GIVE_UP) {
		# The mixer has refused a restore for long enough. Drop the record so it
		# stops writing the saved levels over whatever the person sets.
		&silence_local_clear();
		$silence_local_retry_at = 0;
		$silence_local_retry_count = 0;
	}
	return 0;
}

# Record that the snapshot was looked at. The write is throttled to the same
# minute as the retry, so a two-second alarm pass does not rewrite the file.
sub silence_local_touch {
	my ($snap) = @_;
	$snap = &silence_local_read() unless ref $snap eq 'HASH';
	return 0 unless ref $snap eq 'HASH';
	my $now = eval { &subs::rightNow() } || (time * 1000);
	return 0 if $silence_local_checked_at
		&& $now - $silence_local_checked_at < $SILENCE_RESTORE_RETRY_SECONDS * 1000;
	$snap->{'checked_at'} = $now;
	$silence_local_checked_at = $now;
	return &silence_local_write($snap);
}

# ---- the two moves -----------------------------------------------------------
sub silence_engage {
	my ($owner, $app, $c) = @_;
	$owner = '__manual' unless defined $owner && length $owner;
	my $state = &silence_state();
	my %seen = map { $_ => 1 } @{ $state->{'owners'} || [] };
	my $changed = (!$seen{$owner} || !$state->{'active'}) ? 1 : 0;
	push @{ $state->{'owners'} }, $owner unless $seen{$owner};
	$state->{'apps'}->{$owner} = $app if defined $app && length $app;
	$state->{'active'} = 1;
	$state->{'since'} ||= &subs::rightNow();
	$state->{'by'} ||= (eval { &subs::signatorial_designer() } || '');
	&silence_state_write($state) if $changed;
	&silence_local_apply(1);
	&silence_native_push(1);
	if ($changed) {
		&silence_push($state);
		&silence_broadcast($c, $state);
	}
	return $state;
}

sub silence_release {
	my ($owner, $app, $c) = @_;
	my $state = &silence_state();
	my $had = scalar @{ $state->{'owners'} || [] };
	my $was_active = $state->{'active'} ? 1 : 0;
	my (@keep, @released);
	foreach my $held ( @{ $state->{'owners'} || [] } ) {
		my $drop = 0;
		if (defined $owner && length $owner) {
			$drop = 1 if $held eq $owner;
		}
		elsif (defined $app && length $app) {
			$drop = 1 if ($state->{'apps'}->{$held} // '') eq $app;
		}
		if ($drop) { push @released, $held; next; }
		push @keep, $held;
	}
	return $state if $had == scalar @keep && !$state->{'active'};
	$state->{'owners'} = \@keep;
	delete $state->{'apps'}->{$owner} if defined $owner && length $owner;
	unless (@keep) {
		$state->{'active'} = 0;
		$state->{'since'} = 0;
	}
	my $changed = ($had != scalar @keep || ($was_active && !$state->{'active'})) ? 1 : 0;
	return $state unless $changed;
	&silence_state_write($state);
	unless ($state->{'active'}) {
		&silence_local_apply(0);
		&silence_native_push(0);
	}
	# Name the owners this stop released: a peer whose own row still reads open
	# uses the list to avoid re-engaging what someone else has finished.
	$state->{'released'} = \@released if @released;
	&silence_push($state);
	&silence_broadcast($c, $state);
	return $state;
}

# A second hold, from the alarm pass, that keeps the existing snapshot and
# only makes the mixer match it again. It never re-snapshots a raised stream.
sub silence_local_hold {
	my $snap = &silence_local_read();
	return &silence_local_apply_on() unless ref $snap eq 'HASH';
	&silence_local_touch($snap);
	foreach my $device ( @{ $snap->{'outputs'} || [] } ) {
		next unless ref $device eq 'HASH' && defined $device->{'id'};
		eval { &subs::sound_mute('output', $device->{'id'}, 1) };
	}
	# A channel or a stream only comes back after a mixer restart, so this
	# full pass runs every ten seconds; the sinks above are the ones a person
	# can raise, and they are re-muted on every tick.
	my $now = eval { &subs::rightNow() } || (time * 1000);
	return 1 if $silence_hold_full_at && $now - $silence_hold_full_at < 10000;
	$silence_hold_full_at = $now;
	my $channels = eval { &subs::sound_channels() } || {};
	foreach my $name ( sort keys %{ $snap->{'channels'} || {} } ) {
		my $row = $snap->{'channels'}->{$name};
		next unless ref $row eq 'HASH';
		my $now = $channels->{$name};
		next if ref $now eq 'HASH' && $now->{'muted'};
		eval { &subs::sound_channel_set($name, $row->{'volume'}, 1) };
	}
	foreach my $stream ( @{ $snap->{'streams'} || [] } ) {
		next unless ref $stream eq 'HASH' && defined $stream->{'stream'};
		eval { &subs::device_call('audio.volume', { stream => $stream->{'stream'}, volume => 0 }) };
	}
	return 1;
}

# Tell the phone's own app, through its bridge, with no page open. A
# desktop has no native half here, so this is a no-op there.
sub silence_native_push {
	my ($on) = @_;
	my $mobile = eval { (&subs::device_setter() || '') eq 'mobile' } ? 1 : 0;
	return 0 unless $mobile;
	my $answer = eval { &subs::device_call('silence.set', { on => $on ? 1 : 0 }) };
	return ref $answer eq 'HASH' ? 1 : 0;
}

# The house is no longer quiet: drop every owner, put this machine back,
# and tell this phone's app. Peers hear about it only when the caller says the
# transition is informed (a machine that saw the session open), never when a
# peer is only guessing from an appointment it has not received yet.
sub silence_release_all {
	my ($broadcast) = @_;
	my $state = &silence_state();
	return $state unless $state->{'active'} || scalar @{ $state->{'owners'} || [] };
	my @released = @{ $state->{'owners'} || [] };
	push @released, '__house__' if $state->{'house'};
	$state->{'active'} = 0;
	$state->{'owners'} = [];
	$state->{'apps'} = {};
	$state->{'house'} = 0;
	$state->{'since'} = 0;
	&silence_state_write($state);
	&silence_local_apply(0);
	&silence_native_push(0);
	$state->{'released'} = \@released if @released;
	&silence_push($state);
	&silence_broadcast(undef, $state) if $broadcast;
	return $state;
}

# Every one of these owners has a row here, and none of them is a live open
# session: the session ended. A row not received at all is the opposite - the sync
# window exists for exactly that - so it keeps the state held. An open row that
# sound_live_sessions already dropped is a stale twin a closed stop of the same
# app covers; it is finished even though its own type still reads start.
sub silence_tick_owners_closed {
	my ($owners, $live) = @_;
	return 0 unless ref $owners eq 'ARRAY' && scalar @{$owners};
	my %want = map { $_ => 1 } grep { defined $_ && length $_ } @{$owners};
	return 0 unless scalar keys %want == scalar @{$owners};
	my $marks = join ',', ('?') x scalar @{$owners};
	my $rows = eval {
		&subs::db_query(
			"select uuid, type, stop_seen from appointments where uuid in ($marks)",
			@{ $owners }
		)->hashes;
	} || [];
	my %present;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $uuid = $row->{'uuid'} // '';
		next unless $want{$uuid};
		# A row with no type is not enough evidence to call the session over.
		my $type = lc($row->{'type'} // '');
		return 0 unless length $type;
		$present{$uuid} = $row;
	}
	foreach my $owner ( keys %want ) {
		my $row = $present{$owner};
		return 0 unless $row;
		if ($live) {
			# A row the live scan kept is still an open session; a row it dropped
			# was closed or covered by a closed stop of the same app.
			return 0 if $live->{$owner};
			next;
		}
		my $type = lc($row->{'type'} // '');
		my $open = ($type eq 'start' || $type eq 'record')
			&& !(defined $row->{'stop_seen'} && length $row->{'stop_seen'});
		return 0 if $open;
	}
	return 1;
}

# The alarm worker's reconciliation. The open silent appointment is the
# authority: while one is open, silence is on and its uuid is the owner;
# when none is open, silence comes off. A peer whose database has not yet
# received a just-started session keeps a young state for fifteen minutes
# (longer than a sync pass) so it cannot clear another machine's fresh start.
sub silence_tick {
	my $now = eval { &subs::rightNow() } || (time * 1000);
	return 0 if $silence_tick_at && $now - $silence_tick_at < 2000;
	$silence_tick_at = $now;
	my $open = &sound_live_sessions();
	my (@owners, %apps, %seen, %level);
	my %live_owner = map { ($_->{'uuid'} // '') => 1 } grep { ref $_ eq 'HASH' } @{$open};
	my $level_rows = &sound_profile_rows();
	my $released_notes = &silence_released_read();
	my $state = &silence_state();
	# A release reaches this machine two ways: the signed relay writes a local
	# note, and the shared house row names the same owners. The row is what a
	# machine that missed the relay - a peer that refuses the broadcast, a lost
	# message - still receives, so honour it too. Only an inactive row is a
	# release; an active one names the owners it is holding, and its released
	# list is the history of an earlier stop.
	my %state_released;
	if (!$state->{'active'} && ref $state->{'released'} eq 'ARRAY') {
		$state_released{$_} = 1 for grep { defined $_ && length $_ } @{ $state->{'released'} };
	}
	my %open_all;
	foreach my $row ( @{$open} ) {
		next unless ref $row eq 'HASH';
		my $uuid = $row->{'uuid'};
		next unless defined $uuid && length $uuid;
		$open_all{$uuid} = 1;
		next if $seen{$uuid}++;
		# A verified peer has already stopped this owner: the row here is the
		# lagging copy, so it must not read as a fresh start.
		next if ($released_notes->{$uuid} // 0) > $now;
		next if $state_released{$uuid};
		# Only Silence owns the house here. Mute and Quiet are applied by the
		# sound paths themselves, and a legacy Silence box reads as Silence.
		my $app = $row->{'app'} // '';
		$level{$app} = &sound_profile_rows_level($level_rows, $app) unless exists $level{$app};
		next unless $level{$app} eq 'silence';
		push @owners, $uuid;
		$apps{$uuid} = $app;
	}
	if (%{$released_notes}) {
		# Drop a note once the row is closed or the sync window has passed; a
		# row that is still open with a live note stays suppressed.
		my $changed = 0;
		foreach my $uuid ( keys %{$released_notes} ) {
			next if $uuid eq '__house__' && ($released_notes->{$uuid} // 0) > $now;
			next if $open_all{$uuid} && ($released_notes->{$uuid} // 0) > $now;
			delete $released_notes->{$uuid};
			$changed = 1;
		}
		&silence_released_write($released_notes) if $changed;
	}
	# The house level is the base every app at Passive inherits, so a house
	# set to Silence is quiet with no appointment owning it. A verified peer
	# release covers the level until this machine's own setting catches up.
	my $house_silence = (&sound_house_setting_level() eq 'silence') ? 1 : 0;
	$house_silence = 0 if ($released_notes->{'__house__'} // 0) > $now;
	if (@owners || $house_silence) {
		my %current = map { $_ => 1 } @{ $state->{'owners'} || [] };
		my $same = $state->{'active'} ? 1 : 0;
		$same = 0 unless ($state->{'house'} ? 1 : 0) == $house_silence;
		$same = 0 unless scalar(@{ $state->{'owners'} || [] }) == scalar(@owners);
		foreach my $owner ( @owners ) { $same = 0 unless $current{$owner}; }
		unless ($same) {
			$state->{'active'} = 1;
			$state->{'owners'} = \@owners;
			$state->{'apps'} = \%apps;
			$state->{'house'} = $house_silence;
			$state->{'since'} ||= $now;
			$state->{'by'} ||= (eval { &subs::signatorial_designer() } || '');
			&silence_state_write($state);
			&silence_push($state);
			# No page has to be open: the alarm pass itself hands the start to
			# the peers, exactly as the appointment route does.
			&silence_broadcast(undef, $state);
		}
		$silence_owners_seen{$_} = 1 for @owners;
		$silence_owners_seen{'__house__'} = 1 if $house_silence;
		&silence_local_hold();
		&silence_native_push(1);
		return 1;
	}
	my $since = $state->{'since'} || 0;
	if ($state->{'active'} || scalar @{ $state->{'owners'} || [] }) {
		# Owners this machine watched open are closing here: that is a real stop,
		# so release at once. Relay it too - it is the appointment ending, not a
		# missing row.
		my $informed = 0;
		$informed = 1 if delete $silence_owners_seen{'__house__'};
		foreach my $owner ( @{ $state->{'owners'} || [] } ) {
			$informed = 1 if delete $silence_owners_seen{$owner};
		}
		# A peer can receive the state on the signed rail before its own copy of
		# the appointment (the ordinary sync pass runs about every ten minutes).
		# Hold a young state it never saw owned long enough for that row to
		# arrive, so a relayed silence is not dropped before it can see what
		# owns it. A row that is already here and closed is not still arriving:
		# the session is over, so release at once rather than keep the house -
		# and a phone's Do Not Disturb - quiet for the whole sync window.
		my $closed = 0;
		if (!$informed && !$state->{'house'}) {
			my $held = $state->{'owners'} || [];
			$closed = &silence_tick_owners_closed($held, \%live_owner) if scalar @{$held};
		}
		if (!$informed && !$closed && $since && ($now - $since) < 900000) {
			return 0;
		}
		return 1 if &silence_release_all($informed);
	}
	# Nothing owns the house. Put this machine back even when the state changed
	# while this manager was down, and tell the phone's native half off: it keeps
	# its own copy of the switch, so a push that was missed must not leave the
	# phone silent forever. Both are no-ops on a machine that was never quiet.
	&silence_local_reconcile();
	if (!$silence_native_off_at || $now - $silence_native_off_at >= 60000) {
		$silence_native_off_at = $now;
		&silence_native_push(0);
	}
	return 0;
	}

# What an appointment write does. A stop always releases the owner it names,
# even when the app's box was unticked before the stop arrived; only a start
# consults the box.
sub silence_appointment_write {
	my ($app, $type, $owner, $c, $when) = @_;
	return 0 unless defined $app && length $app;
	my $movement = defined $type ? lc($type) : '';
	return 0 unless $movement eq 'start' || $movement eq 'stop';
	if ($movement eq 'stop') {
		&silence_release($owner, $app, $c);
		return 1;
	}
	return 0 unless &silence_app_setting_on($app);
	# A start written ahead of its time is not running yet: an appointment
	# scheduled for later must not quiet the house the moment it is saved. The
	# alarm pass engages it when its timestamp comes due (silence_tick).
	if (defined $when && $when =~ /^\s*\d+(?:\.\d+)?\s*$/ && $when + 0 > (&subs::rightNow() + 2000)) {
		return 0;
	}
	&silence_engage($owner, $app, $c);
	return 1;
}

# Settle the house from the row a writer just wrote. A live start or record
# engages at once and a closed session releases; the alarm pass reaches the same
# answer within five seconds, and a press should not have to wait for it.
# Reading the row rather than trusting the movement the caller named is what
# keeps a press that opened no session (a new app coerced to "add", a stop that
# closed nothing, a completed record) from moving the house.
sub silence_appointment_settle {
	my ($app, $uuid, $c, $when) = @_;
	return 0 unless defined $app && length $app;
	return 0 unless defined $uuid && length $uuid;
	my $row = eval {
		&subs::db_query('select type, stop_seen from appointments where uuid = ? limit 1', $uuid)->hashes->[0];
	};
	return 0 unless ref $row eq 'HASH';
	my $type = lc($row->{'type'} // '');
	return 0 unless length $type;
	my $open = ($type eq 'start' || $type eq 'record')
		&& !(defined $row->{'stop_seen'} && length $row->{'stop_seen'});
	return &silence_appointment_write($app, $open ? 'start' : 'stop', $uuid, $c, $when);
}

# ---- the phone ---------------------------------------------------------------
# Silence answers every call with the receptionist. The flow is returned in the
# same shape a caller match uses, so the phone and the gateway read one answer.
sub silence_phone_flow {
	my ($defs) = @_;
	return undef unless &silence_active();
	$defs = eval { &subs::phone_ivr_flow_defs() } unless ref $defs eq 'HASH';
	return undef unless ref $defs eq 'HASH' && %{$defs};
	my $key = 'receptionist';
	$key = (sort keys %{$defs})[0] unless ref $defs->{'receptionist'} eq 'HASH';
	return undef unless defined $key && ref $defs->{$key} eq 'HASH';
	my %flow = %{ $defs->{$key} };
	$flow{'key'} = $key;
	return \%flow;
}

# ---- telling the screens and the peers --------------------------------------
sub silence_push {
	my ($state) = @_;
	$state = &silence_state() unless ref $state eq 'HASH';
	eval {
		&Websocket::send('tab', {
			console => &Websocket::console_command('jawnosSilence', {
				active => ($state->{'active'} ? 1 : 0),
				since => ($state->{'since'} || 0),
				by => ($state->{'by'} || ''),
				owners => $state->{'owners'},
				apps => $state->{'apps'},
				house => ($state->{'house'} ? 1 : 0),
			}),
		});
	};
	return 1;
}

# The peers get the same message at once over the signed rail; the shared
# setting is what a machine that was asleep finds when it wakes.
sub silence_broadcast {
	my ($c, $state) = @_;
	return 0 unless ref $state eq 'HASH';
	# A write with no request in hand - a navigation plate, the alarm pass -
	# still has to reach the peers. The relay reads only the shape of the rail
	# off the request, so hand it the one this message always uses.
	unless (eval { $c && defined $c->req }) {
		$c = eval { app()->build_controller } unless $c;
		if ($c) {
			eval {
				require Mojo::Message::Request;
				my $req = Mojo::Message::Request->new;
				$req->method('POST');
				$req->url->path('/manager/silence/peer');
				$c->req($req);
			};
		}
	}
	return 0 unless eval { $c && defined $c->req };
	return 0 if ($c->param('remoted') || '') eq 'yes';
	my $self = eval { &subs::signatorial_designer() } || '';
	my $relay_id = eval { &subs::random_string_creator(30) } || '';
	eval { &subs::relay_fresh($relay_id) } if length $relay_id;
	my $queued = eval { &subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		&subs::remote_relay_request($c, {
			override => 'manual',
			url => '/manager/silence/peer',
			type => 'post',
			dissemination => 'yes',
			params => {
				signatorial => $self,
				active => ($state->{'active'} ? 1 : 0),
				state => encode_json($state),
				dissemination => 'yes',
				source_signatorial => $self,
				relay_from => $self,
				relay_id => $relay_id,
			},
		});
	}, { name => 'silence relay' }); };
	return $queued ? 1 : 0;
}

1;
