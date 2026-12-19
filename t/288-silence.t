# tests-for: lib/JawnOS/Domain/Silence.pm lib/JawnOS/Controller/manager_silence.pm lib/JawnOS/Routes/manager_silence.pm lib/JawnOS/Routes.pm lib/JawnOS/Domain/Phone.pm lib/JawnOS/Manager/Part12.pm lib/JawnOS/Controller/manager_phone.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Domain/Notify.pm lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Manager/Part02.pm lib/JawnOS/Manager/Part30.pm lib/JawnOS/Manager/Core1_tables_hooks.pm lib/JawnOS/Domain/Log.pm lib/JawnOS/Controller/manager_configure4.pm perl/hooks.pl perl/Music.pl perl/help/topics_configure.pl templates/configure/appointment_list.html.ep public/js/manager/silence.js public/js/chunks/console_router.js perl/Reception.pl public/js/manager/manager/02_web_nfc.js perl/Alarm.pl scripts/silence_probe.pl lib/JawnOS/Manager/Part14.pm
# covers:    Silence: the house-wide state, the local mixer snapshot (with the IVR
#            sinks kept audible), the appointment start/stop hook, the phone's
#            forced receptionist route, the audio gates, and the browser guard.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);

my $root = "$FindBin::Bin/..";
sub source { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

{ package Websocket;
	sub send { return 1; }
	sub console_command { return { cmd => $_[0], args => [ @_[1 .. $#_] ] }; }
}

# A controller with no request is what a navigation plate and the alarm pass
# hand the writer. The relay must still be able to send from one.
{ package FakeCtl;
	sub new { return bless { req => undef }, shift }
	sub req { my $self = shift; $self->{'req'} = shift if @_; return $self->{'req'} }
	sub param { return undef }
}
{ package FakeApp;
	sub build_controller { return FakeCtl->new }
}

require "$root/lib/JawnOS/Domain/Silence.pm";

no warnings 'redefine';
our (%STORE, @MUTE, @SET, @CHANNEL, @RELAY);
our $MUTE_FAIL = 0;
our $MUTE_UNSUPPORTED = 0;
our (@QUERY_SETTINGS, @QUERY_APPOINTMENTS, @NATIVE);
our $NOW = 1000;
our $DEVICE = 'computer';

{ package FakeRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class; }
  sub hashes { return $_[0]->{'rows'}; }
}

sub key_of {
	my ($s) = @_;
	return join '|', ($s->{'app'} // ''), ($s->{'setting'} // ''), ($s->{'device'} // '');
}
sub reset_all {
	%STORE = ();
	@MUTE = ();
	@SET = ();
	@CHANNEL = ();
	@RELAY = ();
	@QUERY_SETTINGS = ();
	@QUERY_APPOINTMENTS = ();
	@NATIVE = ();
	$DEVICE = 'computer';
	$MUTE_FAIL = 0;
	$MUTE_UNSUPPORTED = 0;
	$subs::silence_local_retry_at = 0;
	$subs::silence_local_retry_count = 0;
	$subs::silence_local_checked_at = 0;
	$subs::silence_tick_at = 0;
	$subs::silence_native_off_at = 0;
	%subs::silence_owners_seen = ();
	$NOW = 1000;
	$subs::SILENCE_LOCAL_FILE = $main::SCRATCH . '/silence_local.json';
	unlink $subs::SILENCE_LOCAL_FILE;
	$subs::SILENCE_RELEASED_FILE = $main::SCRATCH . '/silence_released.json';
	unlink $subs::SILENCE_RELEASED_FILE;
}
sub state_row { return $STORE{'__president|silence_state|all'} }
sub state_hash { my $raw = state_row(); return (defined $raw && length $raw) ? eval { decode_json($raw) } : undef }

my $scratch = tempdir(CLEANUP => 1);
$main::SCRATCH = $scratch;

*subs::rightNow = sub { $NOW += 10; return $NOW };
*subs::lang = sub { my ($key) = @_; return $key };
*subs::signatorial_designer = sub { return 'me' };
*subs::setting_grabber = sub { my ($s) = @_; return $STORE{ key_of($s) } };
*subs::setting_setter = sub {
	my ($s) = @_;
	$STORE{ key_of($s) } = $s->{'value'};
	return { ok => 1, %{$s} };
};
*subs::app = sub { return bless {}, 'FakeApp' };
*subs::subprocessor = sub { my ($body) = @_; eval { $body->() }; return 1 };
*subs::remote_relay_request = sub { my ($c, $extra) = @_; push @RELAY, { c => $c, extra => $extra }; return 1 };
*subs::relay_fresh = sub { return 1 };
*subs::random_string_creator = sub { return 'relayid' };
*subs::device_setter = sub { return $DEVICE };
*subs::device_call = sub {
	my ($method, $args) = @_;
	push @NATIVE, { method => $method, args => $args || {} };
	return { ok => 1 };
};
*subs::db_query = sub {
	my ($sql, @args) = @_;
	if (defined $sql && $sql =~ /from settings/) {
		my @rows = @QUERY_SETTINGS;
		# Honour the device clause so a legacy row on another device is not read
		# as this machine's. A fixture with no device is kept: older cases wrote
		# only app/setting/value.
		if ($sql =~ /device = \?/) {
			my $want = defined $args[0] ? $args[0] : '';
			@rows = grep {
				ref $_ eq 'HASH' && (!defined $_->{'device'} || ($_->{'device'} // '') eq $want)
			} @rows;
		}
		elsif ($sql =~ /device in \(([^)]*)\)/) {
			my $count = () = $1 =~ /\?/g;
			my %want = map { $_ => 1 } @args[0 .. $count - 1];
			@rows = grep {
				ref $_ eq 'HASH' && (!defined $_->{'device'} || $want{$_->{'device'}})
			} @rows;
		}
		return FakeRows->new(\@rows);
	}
	if (defined $sql && $sql =~ /from appointments/) {
		# The reconciler asks only for sessions whose own timestamp is due;
		# honour that so a scheduled row is not counted before its time.
		my @rows = @QUERY_APPOINTMENTS;
		if ($sql =~ /where uuid = \?/) {
			my $want = defined $args[0] ? $args[0] : '';
			@rows = grep { ref $_ eq 'HASH' && ($_->{'uuid'} // '') eq $want } @rows;
		}
		if ($sql =~ /timestamp <= \?/) {
			my $now = $args[-1];
			@rows = grep {
				ref $_ eq 'HASH' && (!defined $_->{'timestamp'} || $_->{'timestamp'} <= $now)
			} @rows;
		}
		# The live-session scan reads two shapes: the open sessions, and the closed
		# sessions of the same apps that can cover a stale start. Serve each shape
		# exactly, instead of layering generic filters that can leak between them.
		# The closed shape ranges on cast(stop_timestamp as integer); the type is
		# filtered in the caller, so the fake applies the range here and leaves the
		# type to the code under test.
		if ($sql =~ /stop_seen is not null/ && $sql =~ /cast\(stop_timestamp as integer\) >= \?/) {
			my $earliest = $args[-1];
			@rows = grep {
				ref $_ eq 'HASH'
					&& defined $_->{'stop_seen'} && length $_->{'stop_seen'}
					&& defined $_->{'stop_timestamp'} && length $_->{'stop_timestamp'}
					&& (0 + $_->{'stop_timestamp'}) >= $earliest
			} @rows;
			return FakeRows->new(\@rows);
		}
		# Honour the open-session clauses the reconciler binds, so a closed row
		# is not read as an owner again. A fixture with no type is kept: older
		# cases wrote only uuid/app.
		if ($sql =~ /stop_seen is null/) {
			@rows = grep { ref $_ eq 'HASH' && !(defined $_->{'stop_seen'} && length $_->{'stop_seen'}) } @rows;
		}
		if ($sql =~ /type in \(\'start\',\'record\'\)/) {
			@rows = grep {
				ref $_ eq 'HASH'
					&& (!defined $_->{'type'} || $_->{'type'} eq 'start' || $_->{'type'} eq 'record')
			} @rows;
		}
		if ($sql =~ /order by timestamp desc/i) {
			@rows = sort { ($b->{'timestamp'} // 0) <=> ($a->{'timestamp'} // 0) } @rows;
		}
		return FakeRows->new(\@rows);
	}
	return FakeRows->new([]);
};
*subs::sound_android_streams = sub { return [] };
*subs::sound_devices = sub {
	return {
		ok => 1,
		backend => 'pactl',
		outputs => [
			{ id => 'alsa_output', name => 'Speaker', volume => 55, muted => 0 },
			{ id => 'jawn_prompt', name => 'Prompt', volume => 100, muted => 0 },
			{ id => 'bluez_output.AA', name => 'Headset', volume => 80, muted => 0 },
		],
	};
};
*subs::sound_mute = sub {
	my ($kind, $id, $mute) = @_;
	push @MUTE, "$kind|$id|$mute";
	return { ok => 0, supported => 0, error => 'mute is not available on this machine' }
		if $MUTE_UNSUPPORTED;
	return { ok => ($MUTE_FAIL ? 0 : 1) };
};
*subs::sound_set = sub { my ($kind, $id, $volume) = @_; push @SET, "$kind|$id|$volume"; return { ok => 1 } };
*subs::sound_channels = sub {
	return {
		music => { volume => 70, muted => 0 },
		phone => { volume => 100, muted => 0 },
		alarm => { volume => 100, muted => 0 },
	};
};
*subs::sound_channel_set = sub { my ($name, $volume, $muted) = @_; push @CHANNEL, "$name|" . (defined $volume ? $volume : '') . '|' . (defined $muted ? $muted : ''); return { ok => 1 } };

# ---- the profiles list and its writes ---------------------------------------
reset_all();
@QUERY_SETTINGS = (
	{ app => 'mirror', setting => 'sound_profile', value => 'mute' },
	{ app => 'lens', setting => 'sound_profile', value => 'passive' },
	{ app => 'old', setting => 'silence', value => 'checked' },
	{ app => '__president', setting => 'sound_profile', value => 'silence' },
);
@QUERY_APPOINTMENTS = ( { uuid => 'a', app => 'lens', timestamp => subs::rightNow() - 1000 } );
my $profiles = subs::sound_profiles_list();
is_deeply([ map { $_->{'app'} } @{$profiles} ], [ 'lens', 'mirror', 'old' ],
	'the list names every app with a profile, plus a running one');
is($profiles->[0]->{'level'}, 'passive', 'a running Passive app is listed');
is($profiles->[0]->{'running'}, 1, 'and marked running');
is($profiles->[1]->{'level'}, 'mute', 'an app profile is read');
is($profiles->[2]->{'level'}, 'silence', 'the legacy box reads as Silence');

@QUERY_SETTINGS = ( { app => 'mirror' }, { app => '__president' }, { app => 'lens' } );
is_deeply(subs::sound_app_choices(), [ 'mirror', 'lens' ], 'the choices drop the house rows');

reset_all();
is(subs::sound_house_level_write('quiet'), 'quiet', 'the house level is written as given');
is($STORE{'__president|sound_level|all'}, 'quiet', 'on the house-wide row');
is(subs::sound_house_level_write('passive'), 'sound', 'Passive is written as ordinary sound');
is(subs::sound_house_level_write('nonsense'), 'sound', 'an unknown level is ordinary sound');

reset_all();
ok(subs::sound_app_level_write('mirror', 'silence'), 'an app profile is written');
is($STORE{'mirror|sound_profile|all'}, 'silence', 'on the house-wide row');
is(subs::sound_app_level('mirror'), 'silence', 'and reads back');
ok(!subs::sound_app_level_write('', 'mute'), 'an app is required');

# ============================================================================
# what each level takes
# ============================================================================
reset_all();
is(subs::sound_level_mutes('sound', 'notification'), 0, 'Sound takes nothing');
is(subs::sound_level_mutes('passive', 'notification'), 0, 'Passive takes nothing of its own');
is(subs::sound_level_mutes('quiet', 'notification'), 1, 'Quiet drops notifications');
is(subs::sound_level_mutes('quiet', 'media'), 0, 'but keeps media');
is(subs::sound_level_mutes('mute', 'media'), 1, 'Mute drops media');
is(subs::sound_level_mutes('mute', 'speech'), 1, 'and speech');
is(subs::sound_level_mutes('mute', 'ui'), 1, 'and the interface sounds');
is(subs::sound_level_mutes('mute', 'alarm'), 0, 'but leaves the alarm');
is(subs::sound_level_mutes('mute', 'call'), 0, 'and a ringing call');
is(subs::sound_level_mutes('silence', 'alarm'), 1, 'Silence takes the alarm too');
is(subs::sound_level_mutes('silence', 'call'), 1, 'and the call, which goes to the IVR');

# The app's own profile wins for its sounds; the newest running profile takes
# the house for everything else.
reset_all();
@QUERY_SETTINGS = (
	{ app => 'mirror', setting => 'sound_profile', value => 'silence' },
	{ app => 'lens', setting => 'sound_profile', value => 'sound' },
);
@QUERY_APPOINTMENTS = (
	{ uuid => 'old', app => 'mirror', timestamp => subs::rightNow() - 2000 },
	{ uuid => 'new', app => 'lens', timestamp => subs::rightNow() - 1000 },
);
is(subs::sound_house_level(), 'sound', 'the newest running profile sets the house');
is(subs::sound_muted_for('alarm', 'mirror'), 1, 'while the older app keeps its own Silence');
is(subs::sound_muted_for('alarm'), 0, 'and the house keeps its alarm');

reset_all();
$STORE{'__president|sound_level|all'} = 'quiet';
is(subs::sound_muted_for('notification'), 1, 'a Quiet house drops notifications');
is(subs::sound_muted_for('media'), 0, 'and keeps media');

# ============================================================================
# the state and the appointment hook
# ============================================================================
reset_all();
is(subs::silence_active(), 0, 'a house with no row is not silent');
$STORE{'mirror|silence|all'} = 'checked';
is(subs::silence_app_setting('mirror'), 'checked', 'the app box is read from the house row');
ok(subs::silence_app_setting_on('mirror'), 'checked turns the box on');
$STORE{'mirror|silence|all'} = 'unchecked';
ok(!subs::silence_app_setting_on('mirror'), 'unchecked leaves it off');

# ============================================================================
# the four levels
# ============================================================================
reset_all();
is(subs::sound_profile_level('passive'), 'passive', 'Passive is the inherit level');
is(subs::sound_profile_level('Mute'), 'mute', 'a level is read without regard to case');
is(subs::sound_profile_level('checked'), 'silence', 'the old Silence box reads as Silence');
is(subs::sound_profile_level('unchecked'), 'passive', 'an unticked box inherits');
is(subs::sound_profile_level('nonsense'), 'passive', 'an unknown value inherits');
is(subs::sound_profile_level(undef), 'passive', 'a missing value inherits');
is(subs::sound_level_label('passive'), 'sound_passive', 'Passive has its own label key');
is(subs::sound_level_label('checked'), 'sound_silence', 'Silence keeps its label under the old box too');

$STORE{'mirror|sound_profile|all'} = 'quiet';
is(subs::sound_app_level('mirror'), 'quiet', 'an app profile is read from the house-wide row');
$STORE{'mirror|sound_profile|'} = 'mute';
delete $STORE{'mirror|sound_profile|all'};
is(subs::sound_app_level('mirror'), 'mute', 'a per-device row is the fallback');
delete $STORE{'mirror|sound_profile|'};
$STORE{'mirror|silence|all'} = 'checked';
is(subs::sound_app_level('mirror'), 'silence', 'the legacy box answers when no profile row exists');

is(subs::sound_house_setting_level(), 'sound', 'an unset house level is ordinary sound');
$STORE{'__president|sound_level|all'} = 'passive';
is(subs::sound_house_setting_level(), 'sound', 'and a Passive house row still means sound');
$STORE{'__president|sound_level|all'} = 'mute';
is(subs::sound_house_setting_level(), 'mute', 'the house level is read house-wide');

reset_all();
@QUERY_APPOINTMENTS = ();
is(subs::sound_house_level(), 'sound', 'no running profile leaves the house at Sound');
$STORE{'__president|sound_level|all'} = 'quiet';
is(subs::sound_house_level(), 'quiet', 'otherwise the house setting answers');
@QUERY_SETTINGS = (
	{ app => 'mirror', setting => 'sound_profile', value => 'mute' },
	{ app => 'lens', setting => 'sound_profile', value => 'silence' },
);
@QUERY_APPOINTMENTS = (
	{ uuid => 'old', app => 'mirror', timestamp => subs::rightNow() - 2000 },
	{ uuid => 'new', app => 'lens', timestamp => subs::rightNow() - 1000 },
);
is(subs::sound_house_level(), 'silence', 'the most recently started profile wins');
@QUERY_APPOINTMENTS = (
	{ uuid => 'old', app => 'lens', timestamp => subs::rightNow() - 2000 },
	{ uuid => 'new', app => 'mirror', timestamp => subs::rightNow() - 1000 },
);
is(subs::sound_house_level(), 'mute', 'and the answer follows the start time');
@QUERY_SETTINGS = (
	{ app => 'mirror', setting => 'sound_profile', value => 'mute' },
	{ app => 'lens', setting => 'sound_profile', value => 'passive' },
);
@QUERY_APPOINTMENTS = (
	{ uuid => 'new', app => 'lens', timestamp => subs::rightNow() - 1000 },
	{ uuid => 'old', app => 'mirror', timestamp => subs::rightNow() - 2000 },
);
is(subs::sound_house_level(), 'mute', 'a Passive app does not take the house');
@QUERY_APPOINTMENTS = ( { uuid => 'later', app => 'mirror', timestamp => subs::rightNow() + 300000 } );
is(subs::sound_house_level(), 'quiet', 'a start in the future does not count yet');
@QUERY_APPOINTMENTS = ( { uuid => 'now', app => 'mirror', timestamp => subs::rightNow() - 1000 } );
is(subs::sound_house_level(), 'mute', 'and counts once it is due');

reset_all();
$STORE{'mirror|sound_profile|all'} = 'silence';
subs::silence_appointment_write('mirror', 'start', 'p1');
is(state_hash()->{active}, 1, 'a Silence profile engages like the old box');
reset_all();
$STORE{'mirror|sound_profile|all'} = 'mute';
subs::silence_appointment_write('mirror', 'start', 'p2');
is(state_hash(), undef, 'Mute is not absolute silence');

reset_all();
$STORE{'mirror|silence|all'} = 'checked';
subs::silence_appointment_write('mirror', 'start', 'u1');
my $state = state_hash();
is($state->{active}, 1, 'a start engages silence');
is_deeply($state->{owners}, ['u1'], 'the start row is the owner');
is($state->{apps}->{u1}, 'mirror', 'the owner remembers its app');
is(scalar(grep { /\|1$/ } @MUTE), 1, 'the one speaker that is not the call link is muted');
is_deeply([ grep { /alsa_output/ } @MUTE ], ['output|alsa_output|1'], 'the ordinary sink is muted');
ok(!grep(/jawn_prompt/, @MUTE), 'the IVR prompt sink is left audible');
ok(!grep(/bluez/, @MUTE), 'the Bluetooth call sink is left audible');
is(scalar(grep { /^music\|/ } @CHANNEL), 1, 'the music channel is muted');
ok(-e $subs::SILENCE_LOCAL_FILE, 'the local snapshot is written');

my $mutes_after_first = scalar @MUTE;
subs::silence_appointment_write('mirror', 'start', 'u2');
is(scalar @MUTE, $mutes_after_first, 'a second owner does not mute the mixer twice');
is_deeply(state_hash()->{owners}, [ 'u1', 'u2' ], 'the second owner joins the state');

subs::silence_appointment_write('mirror', 'stop', 'u1');
is(state_hash()->{active}, 1, 'one owner leaving keeps silence on');
is_deeply(state_hash()->{owners}, ['u2'], 'and leaves the other owner');

subs::silence_appointment_write('mirror', 'stop', 'u2');
$state = state_hash();
is($state->{active}, 0, 'the last owner leaving ends silence');
is_deeply($state->{owners}, [], 'and clears the owners');
is_deeply([ grep { /alsa_output/ } @SET ], ['output|alsa_output|55'], 'the saved volume is put back');
is((grep { /^alarm\|/ } @CHANNEL)[-1], 'alarm|100|0', 'the alarm channel is restored');
ok(!-e $subs::SILENCE_LOCAL_FILE, 'the snapshot is cleared');
my ($stop_msg) = grep { ($_->{'extra'}->{'url'} // '') eq '/manager/silence/peer'
	&& !$_->{'extra'}->{'params'}->{'active'} } @RELAY;
my $stop_state = $stop_msg ? decode_json($stop_msg->{'extra'}->{'params'}->{'state'}) : {};
is_deeply($stop_state->{'released'}, ['u2'],
	'the stop names the owner it released, for a peer whose row lags');

# A peer that received that stop must not read its own lagging row as a fresh
# start: the note suppresses the owner until the row closes or the window ends.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
@QUERY_APPOINTMENTS = ({ uuid => 'u-lag', app => 'mirror', timestamp => subs::rightNow() - 1000 });
subs::silence_release_note(['u-lag']);
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash(), undef, 'a lagging row a verified peer stopped does not re-engage silence');
my $notes = subs::silence_released_read();
$notes->{'u-lag'} = subs::rightNow() - 1;
subs::silence_released_write($notes);
$subs::silence_tick_at = 0;
subs::silence_tick();
is_deeply(state_hash()->{owners}, ['u-lag'],
	'and the row engages again once the note has expired');
reset_all();
subs::silence_release_note(['u-lag']);
subs::silence_release_clear(['u-lag']);
is(scalar(keys %{ subs::silence_released_read() }), 0,
	'a start from the peer lifts the suppression (a navigation reopen)');

# The signed relay is not the only way a release arrives: the shared house row
# names the owners it released too. A machine whose own copy of the stop is
# still lagging - and which missed the broadcast, as a peer that refuses it
# does - must not re-engage from the stale open row.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
@QUERY_APPOINTMENTS = ({ uuid => 'u-row-release', app => 'mirror', timestamp => subs::rightNow() - 1000 });
$STORE{'__president|silence_state|all'} = encode_json({
	active => 0, owners => [], apps => {}, house => 0, since => 0,
	released => ['u-row-release'],
});
$subs::silence_tick_at = 0;
subs::silence_tick();
my $row_state = state_hash() || {};
is(($row_state->{active} || 0), 0, 'a house row that released the owner does not re-engage silence');
is_deeply($row_state->{owners} || [], [], 'and the lagging open row is not an owner');

# An active house row names the owners it is holding: its released list is the
# history of an earlier stop, not a second release, so the live session stays.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
@QUERY_APPOINTMENTS = ({ uuid => 'u-live', app => 'mirror', timestamp => subs::rightNow() - 1000 });
$STORE{'__president|silence_state|all'} = encode_json({
	active => 1, owners => ['u-live'], apps => { 'u-live' => 'mirror' }, house => 0,
	since => subs::rightNow() - 1000, released => ['u-live'],
});
$subs::silence_tick_at = 0;
subs::silence_tick();
is((state_hash()->{active} || 0), 1, 'an active row keeps a live owner even when its released list names it');
is_deeply(state_hash()->{owners}, ['u-live'], 'and the open session stays the owner');

# A mixer that refuses the restore must not lose the record of what to put
# back: the snapshot stays and the next alarm pass tries again.
reset_all();
subs::silence_local_write({ outputs => [ { id => 'alsa_output', volume => 55, muted => 0 } ], channels => {}, streams => [] });
$MUTE_FAIL = 1;
is(subs::silence_local_apply(0), 0, 'a refused restore reports failure');
ok(-e $subs::SILENCE_LOCAL_FILE, 'and keeps the snapshot for the next pass');
$MUTE_FAIL = 0;
is(subs::silence_local_apply(0), 1, 'the next pass restores it');
ok(!-e $subs::SILENCE_LOCAL_FILE, 'and clears the snapshot');

# A backend with no mute setter (the phone's bridge) has nothing to restore.
# Counting that as a refusal kept the snapshot alive, so every alarm pass wrote
# the saved levels over whatever the person had just set.
reset_all();
$MUTE_UNSUPPORTED = 1;
subs::silence_local_write({
	outputs => [ { id => 'music', volume => 27, muted => 0 } ],
	channels => {},
	streams => [ { stream => 'music', volume => 4 } ],
});
is(subs::silence_local_apply(0), 1, 'a backend with no mute setter still restores');
ok(!-e $subs::SILENCE_LOCAL_FILE, 'and the snapshot is cleared, not retried forever');

# The reconciler keeps the snapshot and the state in step. A quiet house with
# no snapshot is silenced again; an audible house with one is restored, but the
# restore is retried at most once a minute and then dropped, so a stale entry
# cannot command the mixer on every pass.
reset_all();
$STORE{'__president|silence_state|all'} = encode_json({ active => 1, owners => ['u1'], apps => {} });
is(subs::silence_local_reconcile(), 1, 'a quiet house with no snapshot is silenced again');
ok(-e $subs::SILENCE_LOCAL_FILE, 'and the snapshot is written');
my $fresh = subs::silence_local_read();
ok($fresh->{'set_at'} && $fresh->{'checked_at'},
	'a new snapshot records when it was set and when it was checked');
is($fresh->{'set_at'}, $fresh->{'checked_at'}, 'the first check is the set time');

# A later look moves the checked time but not the set time, and the write is
# throttled to a minute so the two-second alarm pass does not rewrite the file.
reset_all();
subs::silence_local_write({ applied => 1, set_at => 111, checked_at => 111, outputs => [], channels => {}, streams => [] });
$NOW += 100000;
is(subs::silence_local_touch(), 1, 'a look records itself');
my $touched = subs::silence_local_read();
is($touched->{'set_at'}, 111, 'the set time is left alone');
isnt($touched->{'checked_at'}, 111, 'the checked time moves');
my $first_check = $touched->{'checked_at'};
$NOW += 1000;
is(subs::silence_local_touch(), 0, 'a second look inside the minute is skipped');
is(subs::silence_local_read()->{'checked_at'}, $first_check, 'so the checked time holds');
$NOW += 61000;
is(subs::silence_local_touch(), 1, 'the next minute records another look');
isnt(subs::silence_local_read()->{'checked_at'}, $first_check, 'and the checked time moves again');

reset_all();
subs::silence_local_write({
	outputs => [ { id => 'music', volume => 27, muted => 0 } ],
	channels => {},
	streams => [ { stream => 'music', volume => 4 } ],
});
$MUTE_FAIL = 1;
my $sets_before = scalar @SET;
is(subs::silence_local_reconcile(), 0, 'a refused restore is reported once');
my $sets_after_first = scalar @SET;
ok($sets_after_first > $sets_before, 'the first pass writes the mixer');
$NOW += 30000;
is(subs::silence_local_reconcile(), 0, 'a retry inside the minute is skipped');
is(scalar @SET, $sets_after_first, 'so the mixer is not written again');
$MUTE_FAIL = 0;
$NOW += 61000;
is(subs::silence_local_reconcile(), 1, 'the next minute restores it');
ok(!-e $subs::SILENCE_LOCAL_FILE, 'and clears the snapshot');

# A backend that keeps refusing stops being asked: the record is dropped rather
# than rewriting the saved levels forever.
reset_all();
subs::silence_local_write({
	outputs => [ { id => 'music', volume => 27, muted => 0 } ],
	channels => {},
	streams => [ { stream => 'music', volume => 4 } ],
});
$MUTE_FAIL = 1;
is(subs::silence_local_reconcile(), 0, 'the first refusal is kept');
$NOW += 61000;
is(subs::silence_local_reconcile(), 0, 'the second refusal is reported');
ok(!-e $subs::SILENCE_LOCAL_FILE, 'and the record is dropped, not retried forever');

# A lost snapshot must not leave the channels muted. The hold mutes all three
# together; a person mutes one. So all three muted with no snapshot is a lost
# hold and is given back at the volumes the channels setting still holds.
reset_all();
{
	no warnings 'redefine';
	local *subs::sound_channels = sub {
		return {
			music => { volume => 25, muted => 1 },
			phone => { volume => 27, muted => 1 },
			alarm => { volume => 57, muted => 1 },
		};
	};
	local *subs::sound_channel_set = sub {
		my ($name, $volume, $muted) = @_;
		push @CHANNEL, "$name|" . (defined $volume ? $volume : '') . '|' . (defined $muted ? $muted : '');
		return { ok => 1 };
	};
	@CHANNEL = ();
	is(subs::silence_local_reconcile(), 1, 'an audible house with all channels muted is a lost hold');
	is_deeply(\@CHANNEL, [ 'alarm|57|0', 'phone|27|0', 'music|25|0' ],
		'and all three are given back at their stored volumes');
	@CHANNEL = ();
	local *subs::sound_channels = sub {
		return {
			music => { volume => 25, muted => 1 },
			phone => { volume => 27, muted => 0 },
			alarm => { volume => 57, muted => 0 },
		};
	};
	is(subs::silence_local_reconcile(), 0, 'one muted channel is the person, not a lost hold');
	is_deeply(\@CHANNEL, [], 'and it is left alone');
}

# A stop releases even when the box was unticked before the stop arrived.
reset_all();
$STORE{'mirror|silence|all'} = 'checked';
subs::silence_appointment_write('mirror', 'start', 'u9');
delete $STORE{'mirror|silence|all'};
subs::silence_appointment_write('mirror', 'stop', 'u9');
is(state_hash()->{active}, 0, 'a stop releases without the box still ticked');

# A start with the box unticked does nothing.
reset_all();
subs::silence_appointment_write('mirror', 'start', 'u10');
is(state_hash(), undef, 'an unticked appointment never writes a silence row');
is(scalar @MUTE, 0, 'and never touches the mixer');

# A start saved for later is not running yet: an appointment scheduled a few
# minutes ahead must not quiet the house the moment it is written.
reset_all();
$STORE{'mirror|silence|all'} = 'checked';
subs::silence_appointment_write('mirror', 'start', 'u11', undef, subs::rightNow() + 300000);
is(state_hash(), undef, 'a start written for later does not engage silence early');
is(scalar @MUTE, 0, 'and leaves the mixer alone');
subs::silence_appointment_write('mirror', 'start', 'u12', undef, subs::rightNow());
is(state_hash()->{active}, 1, 'a start due now engages silence');

# A writer settles the house from the row it just wrote, rather than trusting
# the movement it was handed.
reset_all();
$DEVICE = 'mobile';
$STORE{'mirror|silence|all'} = 'checked';
@QUERY_APPOINTMENTS = ({ uuid => 'u-settle', app => 'mirror', type => 'start' });
is(subs::silence_appointment_settle('mirror', 'u-settle', undef), 1,
	'an open start row settles silence on');
is(state_hash()->{active}, 1, 'and the house is quiet');
@QUERY_APPOINTMENTS = ({ uuid => 'u-settle', app => 'mirror', type => 'stop', stop_seen => 'yes' });
@NATIVE = ();
is(subs::silence_appointment_settle('mirror', 'u-settle', undef), 1,
	'a closed row settles silence off');
my $settle_off = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 0 } @NATIVE;
ok($settle_off, 'and the phone is told off');
# A movement that opened no session engages nothing.
reset_all();
$STORE{'mirror|silence|all'} = 'checked';
@QUERY_APPOINTMENTS = ({ uuid => 'u-add', app => 'mirror', type => 'add' });
subs::silence_appointment_settle('mirror', 'u-add', undef);
is(state_hash(), undef, 'a non-session row engages no silence');
# A start written for later waits for its own time.
@QUERY_APPOINTMENTS = ({ uuid => 'u-future', app => 'mirror', type => 'start' });
is(subs::silence_appointment_settle('mirror', 'u-future', undef, subs::rightNow() + 300000), 0,
	'a future start settles nothing yet');
is(state_hash(), undef, 'and leaves the house alone');

# ============================================================================
# the house level is an owner too
# ============================================================================
reset_all();
$DEVICE = 'mobile';
$STORE{'__president|sound_level|all'} = 'silence';
@QUERY_APPOINTMENTS = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
my $house_state = state_hash();
is($house_state->{active}, 1, 'a house level of Silence engages with no appointment');
is($house_state->{house}, 1, 'and the state says the house owns it');
is_deeply($house_state->{owners}, [], 'with no appointment owner');
my $muted = grep { /\|1$/ } @MUTE;
ok($muted, 'the mixer is muted');
my $native_on = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 1 } @NATIVE;
ok($native_on, 'and the phone is told on');

# Writing the level engages and releases at once, which is what the widget's
# dropdown does.
reset_all();
is(subs::sound_house_level_write('silence'), 'silence', 'the level write takes');
is(subs::silence_active(), 1, 'and engages the house at once');
is(subs::sound_house_level_write('sound'), 'sound', 'writing Sound back');
is(subs::silence_active(), 0, 'releases at once');

# Switching the level away releases and names the house marker for a peer
# whose own copy of the setting still reads Silence.
reset_all();
$STORE{'__president|sound_level|all'} = 'silence';
@QUERY_APPOINTMENTS = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
$STORE{'__president|sound_level|all'} = 'sound';
@NATIVE = ();
@MUTE = ();
@SET = ();
@CHANNEL = ();
@RELAY = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
$house_state = state_hash();
is($house_state->{active}, 0, 'a house level of Sound releases');
is($house_state->{house}, 0, 'and clears the house flag');
my $restored = grep { /^output\|alsa_output\|/ } @SET;
ok($restored, 'the saved volume is put back');
my ($house_relay) = grep { ($_->{'extra'}->{'url'} // '') eq '/manager/silence/peer'
	&& !$_->{'extra'}->{'params'}->{'active'} } @RELAY;
ok($house_relay, 'and the stop is relayed');
my $house_released = $house_relay ? decode_json($house_relay->{'extra'}->{'params'}->{'state'}) : {};
is_deeply($house_released->{'released'}, ['__house__'],
	'naming the house marker for a lagging peer');

# A relayed release covers the level until this machine's own setting syncs.
reset_all();
$STORE{'__president|sound_level|all'} = 'silence';
subs::silence_release_note(['__house__']);
$subs::silence_tick_at = 0;
subs::silence_tick();
ok(!subs::silence_active(), 'a verified house release is not undone by a stale level');

# ============================================================================
# the alarm pass: start and stop without a Manager page
# ============================================================================
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
@QUERY_APPOINTMENTS = ({ uuid => 'u-open', app => 'mirror' });
$DEVICE = 'mobile';
$subs::silence_tick_at = 0;
subs::silence_tick();
my $tick_state = state_hash();
is($tick_state->{active}, 1, 'the alarm pass starts silence');
is_deeply($tick_state->{owners}, ['u-open'], 'and owns the open silent session');
my $on_pushed = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 1 } @NATIVE;
ok($on_pushed, 'and tells the phone app directly');
my $start_relay = grep { ($_->{'extra'}->{'url'} // '') eq '/manager/silence/peer'
	&& $_->{'extra'}->{'params'}->{'active'} } @RELAY;
ok($start_relay, 'and hands the start to the peers with no request in hand');
@QUERY_APPOINTMENTS = ({ uuid => 'u2-open', app => 'mirror' });
$subs::silence_tick_at = 0;
subs::silence_tick();
is_deeply(state_hash()->{owners}, ['u2-open'], 'the owners follow the open session');

# The same holds for a row written ahead of its time: it owns the house only
# once its timestamp is due, which is what makes a scheduled appointment work.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
$DEVICE = 'mobile';
@QUERY_APPOINTMENTS = ({ uuid => 'u-later', app => 'mirror', timestamp => subs::rightNow() + 300000 });
subs::silence_tick();
is(state_hash(), undef, 'a start in the future owns nothing yet');
@QUERY_APPOINTMENTS = ({ uuid => 'u-later', app => 'mirror', timestamp => subs::rightNow() - 1000 });
$subs::silence_tick_at = 0;
subs::silence_tick();
is_deeply(state_hash()->{owners}, ['u-later'], 'the same row starts owning silence when it is due');

# The legacy Silence box was written on the device's own row, not the house
# row. The start hook has always read that fallback; the alarm pass must too,
# or a press that only writes an appointment never quiets the house.
reset_all();
$DEVICE = 'mobile';
@QUERY_SETTINGS = ({ app => 'email_test', setting => 'silence', device => 'mobile', value => 'checked' });
@QUERY_APPOINTMENTS = ({ uuid => 'u-legacy', app => 'email_test', type => 'start', timestamp => subs::rightNow() - 1000 });
$subs::silence_tick_at = 0;
subs::silence_tick();
my $legacy_state = state_hash();
is($legacy_state->{active}, 1, 'the alarm pass sees a per-device legacy Silence box');
is_deeply($legacy_state->{owners}, ['u-legacy'], 'and the open session owns the house');
my $legacy_on = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 1 } @NATIVE;
ok($legacy_on, 'and the phone is told on');

# A house row still beats a device row, exactly as silence_app_setting reads it.
@QUERY_SETTINGS = (
	{ app => 'email_test', setting => 'silence', device => 'all', value => 'unchecked' },
	{ app => 'email_test', setting => 'silence', device => 'mobile', value => 'checked' },
);
is(subs::sound_profile_rows_level(subs::sound_profile_rows(), 'email_test'), 'passive',
	'the house Silence row wins over the device row');

# A machine that watched that session run stops it at once when its own row
# closes, and relays the stop - no sync window to wait out.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
$DEVICE = 'mobile';
@QUERY_APPOINTMENTS = ({ uuid => 'u-own', app => 'mirror' });
subs::silence_tick();
is(state_hash()->{active}, 1, 'the machine engages its own session');
@QUERY_APPOINTMENTS = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 0, 'its own session closing releases at once');
my $own_off = grep { ($_->{'extra'}->{'url'} // '') eq '/manager/silence/peer'
	&& !$_->{'extra'}->{'params'}->{'active'} } @RELAY;
ok($own_off, 'and relays the stop to the peers');

# email_test carries Silence. A machine that was asleep through the session can
# wake with a stale open copy of its start: the stop was pressed on another
# machine, that stop closed its own row, and this machine kept the unmatched
# start. The closed span covers the open start, so it is a leftover twin, not a
# running session; the alarm pass must not quiet the house from it.
reset_all();
@QUERY_SETTINGS = ({ app => 'email_test', setting => 'sound_profile', value => 'silence' });
my $twin_start = subs::rightNow() - 600000;
@QUERY_APPOINTMENTS = (
	{ uuid => 'email-test-twin', app => 'email_test', type => 'start', stop_seen => undef,
		timestamp => $twin_start, server_time => subs::rightNow() },
	{ uuid => 'email-test-real', app => 'email_test', type => 'stop', stop_seen => 'yes',
		timestamp => $twin_start, stop_timestamp => subs::rightNow() - 1000, server_time => subs::rightNow() - 1000 },
);
$subs::silence_tick_at = 0;
subs::silence_tick();
my $twin_state = state_hash() || {};
is(($twin_state->{active} || 0), 0, 'a stale open twin of a stopped email_test session does not quiet the house');
is_deeply($twin_state->{owners} || [], [], 'and it is not an owner');
is_deeply(subs::sound_running_levels()->{order}, [], 'and the Sound widget does not call it running');
is(subs::sound_house_level(), 'sound', 'so the resolved level is the house setting, not the twin\'s Silence');

# The same stale twin already held as an owner releases at once, rather than
# waiting out the sync window as if its row were still on the way.
reset_all();
@QUERY_SETTINGS = ({ app => 'email_test', setting => 'sound_profile', value => 'silence' });
@QUERY_APPOINTMENTS = (
	{ uuid => 'email-test-twin', app => 'email_test', type => 'start', stop_seen => undef,
		timestamp => $twin_start, server_time => subs::rightNow() },
	{ uuid => 'email-test-real', app => 'email_test', type => 'stop', stop_seen => 'yes',
		timestamp => $twin_start, stop_timestamp => subs::rightNow() - 1000, server_time => subs::rightNow() - 1000 },
);
$STORE{'__president|silence_state|all'} = encode_json({
	active => 1, owners => ['email-test-twin'], apps => { 'email-test-twin' => 'email_test' },
	since => subs::rightNow() - 1000,
});
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 0, 'a held stale twin owner releases without waiting out the sync window');

# A live open email_test session is still an owner: the span rule must not
# silence a session that has not been stopped.
reset_all();
@QUERY_SETTINGS = ({ app => 'email_test', setting => 'sound_profile', value => 'silence' });
@QUERY_APPOINTMENTS = (
	{ uuid => 'email-test-live', app => 'email_test', type => 'start', stop_seen => undef,
		timestamp => subs::rightNow() - 1000, server_time => subs::rightNow() },
);
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 1, 'a live email_test session still quiets the house');
is_deeply(state_hash()->{owners}, ['email-test-live'], 'and it is the owner');

# Two appointments of one app can overlap: the model closes the oldest on stop,
# and a later start that began at its own moment is a session of its own, not the
# twin of the closed one. It must keep the house even though a closed span
# covers its start.
reset_all();
@QUERY_SETTINGS = ({ app => 'email_test', setting => 'sound_profile', value => 'silence' });
my $first_start = subs::rightNow() - 600000;
my $second_start = $first_start + 120000;   # two minutes later, beyond the twin window
@QUERY_APPOINTMENTS = (
	{ uuid => 'email-test-newer', app => 'email_test', type => 'start', stop_seen => undef,
		timestamp => $second_start, server_time => subs::rightNow() },
	{ uuid => 'email-test-older', app => 'email_test', type => 'stop', stop_seen => 'yes',
		timestamp => $first_start, stop_timestamp => $second_start + 60000, server_time => subs::rightNow() - 1000 },
);
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 1, 'a genuinely overlapping session of the same app still owns silence');
is_deeply(state_hash()->{owners}, ['email-test-newer'], 'and it is the owner');

# Different apps can both ask for Silence at once. Each owns the house, and a
# release of one leaves the other held.
reset_all();
@QUERY_SETTINGS = (
	{ app => 'email_test', setting => 'sound_profile', value => 'silence' },
	{ app => 'concert', setting => 'sound_profile', value => 'silence' },
);
@QUERY_APPOINTMENTS = (
	{ uuid => 'email-live', app => 'email_test', type => 'start', stop_seen => undef, timestamp => subs::rightNow() - 2000 },
	{ uuid => 'concert-live', app => 'concert', type => 'start', stop_seen => undef, timestamp => subs::rightNow() - 1000 },
);
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 1, 'two apps at Silence both quiet the house');
is_deeply([ sort @{ state_hash()->{owners} } ], ['concert-live', 'email-live'], 'and both are owners');
subs::silence_release('concert-live', 'concert');
is(state_hash()->{active}, 1, 'releasing one silenced app leaves the other held');
is_deeply(state_hash()->{owners}, ['email-live'], 'with only the remaining owner');

# Now behave as a peer that received the state but not the appointment: it did
# not watch any of these owners, so a young state is held for the sync window.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
$DEVICE = 'mobile';
@QUERY_APPOINTMENTS = ({ uuid => 'u-later', app => 'mirror', timestamp => subs::rightNow() - 1000 });
subs::silence_tick();
@QUERY_APPOINTMENTS = ();
$subs::silence_tick_at = 0;
%subs::silence_owners_seen = ();
my $recent = state_hash();
$recent->{'since'} = subs::rightNow() - 1000;
$STORE{'__president|silence_state|all'} = encode_json($recent);
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 1, 'a fresh state is kept while a peer syncs');
# The ordinary sync pass runs about every ten minutes, so a relayed peer may
# not hold the appointment yet well after two minutes. It must still hold the
# state rather than drop it.
$recent = state_hash();
$recent->{'since'} = subs::rightNow() - 300000;
$STORE{'__president|silence_state|all'} = encode_json($recent);
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 1, 'a relayed state is held long enough for the appointment row to sync');
$recent = state_hash();
$recent->{'since'} = subs::rightNow() - 1000000;
$STORE{'__president|silence_state|all'} = encode_json($recent);
@NATIVE = ();
@SET = ();
@CHANNEL = ();
@MUTE = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 0, 'the alarm pass clears silence when the appointment is gone');
my $off_pushed = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 0 } @NATIVE;
ok($off_pushed, 'and tells the phone app off');
my $peer_stop_relay = grep { ($_->{'extra'}->{'url'} // '') eq '/manager/silence/peer'
	&& !$_->{'extra'}->{'params'}->{'active'} } @RELAY;
ok(!$peer_stop_relay, 'but a peer never relays a release it did not witness');

# A stop performed on another machine closes this machine's row, but this
# process never watched that owner open. The row is present and closed, so the
# session is over: a young state must not be held for the whole sync window and
# leave the phone's Do Not Disturb on.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
$DEVICE = 'mobile';
@QUERY_APPOINTMENTS = ({ uuid => 'u-done', app => 'mirror', type => 'stop', stop_seen => 'yes' });
$STORE{'__president|silence_state|all'} = encode_json({
	active => 1, owners => ['u-done'], apps => { 'u-done' => 'mirror' },
	since => subs::rightNow() - 1000,
});
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 0, 'a stopped owner whose closed row has arrived releases at once');
my $done_off = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 0 } @NATIVE;
ok($done_off, 'and the phone is told off');
is(scalar @RELAY, 0, 'without relaying a stop this process did not witness');

# A peer that never saw the owner must not tell the house the session ended:
# it only clears its own machine and leaves the relay to the machine that ran it.
reset_all();
@QUERY_SETTINGS = ({ app => 'mirror', setting => 'silence', value => 'checked' });
$STORE{'__president|silence_state|all'} = encode_json({
	active => 1, owners => ['ghost'], apps => { ghost => 'mirror' },
	since => subs::rightNow() - 1000000,
});
@QUERY_APPOINTMENTS = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
is(state_hash()->{active}, 0, 'a peer with an expired state still clears its own machine');
is(scalar @RELAY, 0, 'but never relays a release it did not witness');

# A machine whose manager missed the stop still has the mixer snapshot on
# disk. The next pass with no owner must put the mixer back even though the
# house row already reads inactive.
reset_all();
$STORE{'__president|silence_state|all'} = encode_json({ active => 0, owners => [], apps => {}, since => 0 });
subs::silence_local_write({ outputs => [ { id => 'alsa_output', volume => 55, muted => 0 } ], channels => {}, streams => [] });
subs::silence_tick();
ok(!-e $subs::SILENCE_LOCAL_FILE, 'an inactive house clears a stale local snapshot');
is_deeply(\@SET, ['output|alsa_output|55'], 'and restores the saved volume');

# The phone keeps its own copy of the switch. Even with no transition, a
# pass tells it off so a missed push or a cold start cannot leave it silent.
reset_all();
$DEVICE = 'mobile';
$STORE{'__president|silence_state|all'} = encode_json({ active => 0, owners => [], apps => {}, since => 0 });
subs::silence_tick();
my $heal_off = grep { $_->{'method'} eq 'silence.set' && $_->{'args'}->{'on'} == 0 } @NATIVE;
ok($heal_off, 'every quiet-free pass can tell the phone app off');
@NATIVE = ();
$subs::silence_tick_at = 0;
subs::silence_tick();
is(scalar @NATIVE, 0, 'but the off push is throttled, not one per pass');

# ============================================================================
# the phone
# ============================================================================
reset_all();
my $defs = {
	receptionist => { name => 'Receptionist', greeting => 'hello' },
	sales => { name => 'Sales' },
};
ok(!defined subs::silence_phone_flow($defs), 'no silence, no forced flow');
$STORE{'__president|silence_state|all'} = encode_json({ active => 1, owners => ['x'], apps => { x => 'mirror' }, since => 1 });
my $flow = subs::silence_phone_flow($defs);
is(ref $flow, 'HASH', 'silence returns a flow');
is($flow->{key}, 'receptionist', 'and it is the receptionist');
is($flow->{greeting}, 'hello', 'with the flow\'s own words');
ok(subs::silence_local_keep_sink('jawn_prompt', 'Prompt'), 'the prompt sink is kept');
ok(subs::silence_local_keep_sink('bluez_output.AA', 'Headset'), 'the Bluetooth call sink is kept');
ok(!subs::silence_local_keep_sink('alsa_output.pci', 'Speaker'), 'an ordinary sink is not kept');
ok(subs::silence_android_keep_stream('call'), 'the call stream is kept on Android');
ok(!subs::silence_android_keep_stream('alarm'), 'the alarm stream is muted on Android');

# ============================================================================
# the wires a reviewer cannot see from one hunk
# ============================================================================
my $routes = source('lib/JawnOS/Routes/manager_silence.pm');
like($routes, qr/\[\s*53041\s*,\s*'get'\s*,\s*'\/manager\/silence'\s*,\s*'action_53041'\s*\]/,
	'the state route is registered');
like($routes, qr/\[\s*53042\s*,\s*'post'\s*,\s*'\/manager\/silence\/peer'\s*,\s*'action_53042'\s*\]/,
	'the peer relay route is registered');
like(source('lib/JawnOS/Routes.pm'), qr/\bmanager_silence\b/, 'the route module is named in Routes.pm');
like(source('lib/JawnOS/Domain/Loader.pm'), qr/JawnOS::Domain::Silence.*silence_engage/s,
	'the domain helpers are mapped');
like(source('lib/JawnOS/Manager/Part05.pm'), qr/silence_appointment_settle/,
	'the appointment writer settles silence from the row');
like(source('lib/JawnOS/Manager/Part14.pm'), qr/silence_appointment_settle/,
	'and the rail press settles it too');
like(source('lib/JawnOS/Controller/manager_configure4.pm'), qr/&subs::house_app_setting\(\$setting\)/,
	'the sound profile and the legacy box are saved house-wide');
like(source('lib/JawnOS/Domain/Log.pm'), qr/&subs::house_app_settings\(\)/,
	'the App panel reads the house-wide rows from the same list');
like(source('templates/configure/appointment_list.html.ep'), qr/setting="sound_profile"/,
	'the App panel offers the four-level sound profile');
like(source('templates/configure/appointment_list.html.ep'), qr/class="configure_silence_level"/,
	'and it saves through the dropdown handler');
like(source('templates/configure/appointment_list.html.ep'), qr/\@subs::SOUND_LEVELS/,
	'whose options are the model\'s own levels');
like(source('public/js/manager/configure.js'), qr/\.configure_silence_level[\s\S]*?display\.html/s,
	'the dropdown handler redraws the card, never reloading the page');
like(source('lib/JawnOS/Domain/Phone.pm'), qr/silence_phone_flow/, 'the phone resolution asks silence first');
like(source('lib/JawnOS/Manager/Part12.pm'), qr/source => 'silence'/, 'the route sheet knows the silence answer');
like(source('lib/JawnOS/Controller/manager_phone.pm'), qr/silence => \$silenced/, 'the phone sync reports silence');
like(source('lib/JawnOS/Domain/Notify.pm'), qr/sound_muted_for\('notification', \$app\)/,
	'notifications follow the app\'s level');
like(source('lib/JawnOS/Domain/Say.pm'), qr/sound_muted_for\('speech'\)/, 'speech follows the level');
like(source('lib/JawnOS/Domain/Clock2.pm'), qr/silence_active.*clock_device_ring/s, 'alarms are gated');
like(source('lib/JawnOS/Domain/Clock.pm'), qr/sub clock_device_ring.*silence_active/s, 'the board ring is gated');
like(source('perl/Music.pl'), qr/sound_muted_for\('media', 'music'\)/, 'the server-side music player follows the level');
like(source('lib/JawnOS/Manager/Part02.pm'), qr/sub play_audio.*sound_muted_for\('media'\)/s, 'the audio player follows the level');
like(source('lib/JawnOS/AuthPolicy.pm'), qr{'/manager/silence/peer'}, 'the peer door passes the session gate');
like(source('lib/JawnOS/AuthPolicy.pm'), qr{'/manager/silence/peer'}, 'and the app gate');
like(source('public/js/chunks/console_router.js'), qr/jawnosSilence:/, 'the console push is routed');
my $js = source('public/js/manager/silence.js');
like($js, qr/HTMLMediaElement\.prototype\.play/, 'the browser silences media at play');
like($js, qr/MutationObserver/, 'and media that arrives later');
like($js, qr/jawnosSilenceWatchStop/, 'the watcher detaches when the house is audible');
like($js, qr/count > 8/, 'a whole-window batch is scanned once, not per subtree');
like($js, qr{/manager/silence}, 'and follows the house state');
unlike($js, qr/\blocation\s*\.\s*(?:reload|assign|replace)\b/,
	'switching silence never reloads or navigates the page');
like(source('lib/JawnOS/Manager/Core1_tables_hooks.pm'), qr{/js/manager/silence\.js}, 'the guard rides the manager bundle');
like(source('perl/help/topics_configure.pl'), qr/Sound profile is what an app asks the house for/, 'the Configure help explains the levels');
my $phone_js = source('public/js/manager/manager/02_web_nfc.js');
like($phone_js, qr/silence: \(response && response\.silence\)/, 'the phone facts carry the silence state');
like($phone_js, qr/setSilence/, 'and hand it to the native bridge');
like($js, qr/JawnPhone\.setSilence/, 'the browser pushes silence to the native half');
like($js, qr/jawnPhoneSync/, 'and refreshes the phone facts on a change');
like(source('perl/Reception.pl'), qr/silence_active.*enabled/s, 'the reception worker arms during silence');
like(source('lib/JawnOS/Domain/Silence.pm'), qr/type in \('start','record'\) and timestamp <= \?/,
	'the owner query counts only sessions whose start time is due');
like(source('lib/JawnOS/Manager/Part05.pm'), qr/silence_appointment_settle\([^)]*\$app->\{'timestamp'\}/,
	'and the writer hands the start time to the settle');
like(source('perl/Alarm.pl'), qr/silence_tick/, 'the alarm loop starts and stops silence');
my $probe = source('scripts/silence_probe.pl');
like($probe, qr/sound_profile_rows/, 'the probe compares the start hook with the bulk read');
unlike($probe, qr/\bsilence_state_write\b|\bsetting_setter\b|\bsilence_tick\s*\(/, 'and never writes or runs a tick');
like(source('lib/JawnOS/Controller/manager_silence.pm'), qr/silence_release_note/,
	'a verified peer stop is remembered against a lagging row');
like(source('lib/JawnOS/Domain/Loader.pm'), qr/silence_tick/, 'the reconcile helper is mapped');
like(source('jawn'), qr/silence_files_migrate[\s\S]*?remove_tree/,
	'the launcher moves the silence files before the boot wipe');

# --- the snapshot outlives the boot wipe ------------------------------------
# ./jawn wipes ~/.president at every start. A silence held across a restart
# used to lose its snapshot there; the release then restored the muted mixer
# it found instead, leaving every channel muted for good.
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");

	local $ENV{HOME} = $home;
	local $ENV{XDG_STATE_HOME} = "$dir/state";
	delete $ENV{JAWNOS_SILENCE_LOCAL_FILE};
	delete $ENV{JAWNOS_SILENCE_RELEASED_FILE};
	local $subs::SILENCE_LOCAL_FILE = undef;
	local $subs::SILENCE_RELEASED_FILE = undef;

	is(subs::silence_local_file(), "$dir/state/jawnos/silence_local.json",
		'the mixer snapshot lives in the durable state dir');
	is(subs::silence_released_file(), "$dir/state/jawnos/silence_released.json",
		'and the peer-release note sits beside it');
	isnt(subs::silence_local_file(), "$home/.president/silence_local.json",
		'the wiped run directory is never the snapshot path');
}
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");

	local $ENV{HOME} = $home;
	local $ENV{XDG_STATE_HOME};
	delete $ENV{XDG_STATE_HOME};
	delete $ENV{JAWNOS_SILENCE_LOCAL_FILE};
	delete $ENV{JAWNOS_SILENCE_RELEASED_FILE};
	local $subs::SILENCE_LOCAL_FILE = undef;
	local $subs::SILENCE_RELEASED_FILE = undef;

	is(subs::silence_local_file(), "$home/.local/state/jawnos/silence_local.json",
		'without XDG_STATE_HOME it falls back to ~/.local/state/jawnos');
}
{
	my $dir  = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	make_path("$home/.president");

	local $ENV{HOME} = $home;
	local $ENV{XDG_STATE_HOME} = "$dir/state";
	delete $ENV{JAWNOS_SILENCE_LOCAL_FILE};
	delete $ENV{JAWNOS_SILENCE_RELEASED_FILE};
	local $subs::SILENCE_LOCAL_FILE = undef;
	local $subs::SILENCE_RELEASED_FILE = undef;

	my $old_local = "$home/.president/silence_local.json";
	my $old_note  = "$home/.president/silence_released.json";
	write_file($old_local, '{"channels":{"music":{"muted":0,"volume":71}}}');
	write_file($old_note, '{"IUrr":{"at":1}}');

	my $moved = subs::silence_files_migrate();
	is($moved->{ok}, 1, 'the migration succeeds');
	is($moved->{migrated}, 2, 'the snapshot and the release note both move');
	ok(!-e $old_local, 'the run-state snapshot is gone');
	ok(!-e $old_note, 'and so is the run-state note');

	my $new_local = "$dir/state/jawnos/silence_local.json";
	my $new_note  = "$dir/state/jawnos/silence_released.json";
	ok(-e $new_local, 'the snapshot is at the durable path');
	ok(-e $new_note, 'and the note beside it');
	like(read_file($new_local), qr/"muted":0/, 'with the levels intact');

	is(subs::silence_files_migrate()->{migrated}, 0, 'a second boot has nothing to move');

	write_file($old_local, '{"stale":1}');
	my $third = subs::silence_files_migrate();
	is($third->{migrated}, 0, 'a durable copy is not overwritten');
	ok(!-e $old_local, 'and the stale run-state file is removed');
	like(read_file($new_local), qr/"muted":0/, 'the durable snapshot is untouched');

	local $ENV{JAWNOS_SILENCE_LOCAL_FILE} = "$dir/pinned.json";
	write_file($old_local, '{}');
	is(subs::silence_files_migrate()->{skipped}, 'explicit state path',
		'an explicit path never pulls a real file into a test');
}

like($js, qr/function jawnosSilenceFetch\(\) \{\s*if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}/,
	'the silence poll skips HTTP while the page is hidden');
like($js, qr/document\.addEventListener\('visibilitychange', function \(\) \{\s*if \(!document\.hidden\) \{ jawnosSilenceFetch\(\); \}/,
	'returning to the tab still fetches the silence state');

done_testing();
