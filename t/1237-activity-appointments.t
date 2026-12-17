# tests-for: lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/appt_activity.html.ep templates/configure/appointment_list.html.ep perl/gb/01_state_and_defaults.pl
# covers:    the per-app activity / Health Connect rules: normalization, the
#           ActivityTransition name mapping, ENTER starts, EXIT stops, a blip
#           under min_minutes is removed, a start is backdated to the first
#           recorded fix and its fixes are filed under the new session, a
#           different activity closes a session whose EXIT was lost, a burst is
#           applied once in order, and Health Connect sleep sessions become
#           deduped finished rows.

use strict;
use warnings;
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Appointment.pm";

package FakeRows;
sub new { my ($class, $rows) = @_; return bless({ rows => $rows }, $class) }
sub hashes { return $_[0]->{'rows'} }

package main;

my (@writes, @deletes, @settings, @health, @tail, @inserts, @updates);
my ($open, $burst_seen) = (undef, '');

local *Manager::appointment_writer = sub {
	my ($c, $row) = @_;
	push @writes, { %{$row} };
	if (($row->{'type'} || '') eq 'stop') { $open = undef; }
	else { $open = { %{$row} }; }
	return { %{$row}, server_time => 1000 };
};
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /from settings where setting='activity'/) { return FakeRows->new(\@settings) }
	if ($sql =~ /subtype='activity'/) { return FakeRows->new($open ? [$open] : []) }
	if ($sql =~ /archived_temporary/) { return FakeRows->new(\@tail) }
	if ($sql =~ /source_uuid/) { return FakeRows->new([]) }
	return FakeRows->new([]);
};
local *subs::db_delete = sub { push @deletes, [ @_ ]; return 1 };
local *subs::db_insert = sub {
	my ($table, $row) = @_;
	push @inserts, [ $table, { %{$row} } ];
	return 1;
};
local *subs::db_update = sub {
	my ($table, $set, $where) = @_;
	push @updates, [ $table, { %{$set} }, { %{$where} } ];
	return 1;
};
local *subs::setting_grabber = sub {
	my ($p) = @_;
	$p ||= {};
	return $burst_seen if ($p->{'setting'} // '') eq 'activity_burst_id';
	return 'once' if ($p->{'setting'} // '') eq 'navigation';
	return undef;
};
local *subs::setting_setter = sub {
	my ($p) = @_;
	$burst_seen = $p->{'value'} if ($p->{'setting'} // '') eq 'activity_burst_id';
	return 1;
};
local *subs::signatorial_designer = sub { return 'sig-test' };
local *subs::geodesic_offset = sub {
	my ($lat1, $lon1, $lat2, $lon2) = @_;
	my $m = abs($lat2 - $lat1) * 111_000
		+ abs($lon2 - $lon1) * 111_000 * cos($lat1 * 3.14159265 / 180);
	return { metres => $m, bearing => 0 };
};
local *subs::device_call = sub { return { ok => 1, records => [ @health ] } };
local *subs::rightNow = sub { return 1000000 };

# ---- normalization -------------------------------------------------------
my $cfg = subs::activity_appointment_normalize(
	'{"walking":{"control":"record","min_minutes":5},'
	. '"running":{"control":"nope"},'
	. '"sleep":{"control":"record","min_minutes":9999,"source":"health"},'
	. '"cycling":{"control":"start"}}'
);
is($cfg->{'walking'}->{'control'}, 'record', 'a valid walking rule is kept');
is($cfg->{'walking'}->{'min_minutes'}, 5, 'its minimum is kept');
ok(!$cfg->{'running'}, 'an unknown control is dropped');
is($cfg->{'sleep'}->{'source'}, 'health', 'sleep may name Health Connect');
is($cfg->{'sleep'}->{'min_minutes'}, 1440, 'minutes are clamped to a day');
is($cfg->{'cycling'}->{'source'}, 'activity', 'a non-sleep rule cannot claim health');
is(subs::activity_appointment_normalize('garbage')->{'walking'}, undef, 'garbage is an empty config');

# ---- the transition names ------------------------------------------------
is(subs::activity_appointment_key('in_vehicle'), 'driving', 'in_vehicle is driving');
is(subs::activity_appointment_key('on_bicycle'), 'cycling', 'on_bicycle is cycling');
is(subs::activity_appointment_key('on_foot'), 'walking', 'on_foot is walking');
is(subs::activity_appointment_key('still'), 'still', 'still is still');
is(subs::activity_appointment_key('sleeping'), 'sleep', 'sleeping is sleep');
is(subs::activity_appointment_key('nonsense'), '', 'an unknown activity is ignored');

# ---- ENTER starts the app's session -------------------------------------
@settings = ({ app => 'walk_app', value => '{"walking":{"control":"record","min_minutes":5}}' });
@writes = (); @deletes = (); $open = undef;
my $enter = subs::activity_appointments_apply({ last => { type => 'walking', transition => 'enter', at => 1000 } });
is($enter->{'applied'}, 1, 'enter applies to the app');
is(scalar @writes, 1, 'one row is written');
is($writes[0]->{'app'}, 'walk_app', 'for the configured app');
is($writes[0]->{'type'}, 'record', 'with the configured control');
is($writes[0]->{'subtype'}, 'activity', 'marked as an activity session');
is($writes[0]->{'source'}, 'activity', 'with an activity origin');

# ---- EXIT stops it -------------------------------------------------------
$open = { app => 'walk_app', uuid => 'u-1', timestamp => 1000 };
@writes = (); @deletes = ();
my $exit = subs::activity_appointments_apply({ last => { type => 'walking', transition => 'exit', at => 1000 + 6 * 60000 } });
is($exit->{'applied'}, 1, 'exit applies');
is(scalar @writes, 1, 'the open session is stopped');
is($writes[0]->{'type'}, 'stop', 'as a stop');
is($writes[0]->{'uuid'}, 'u-1', 'on the row this automation started');

# ---- a blip under the minimum is removed --------------------------------
$open = { app => 'walk_app', uuid => 'u-2', timestamp => 1000 };
@writes = (); @deletes = ();
subs::activity_appointments_apply({ last => { type => 'walking', transition => 'exit', at => 1000 + 60000 } });
is(scalar @deletes, 1, 'a one-minute walk is removed');
is(scalar @writes, 0, 'and never written as a stop');

# ---- a walk starts at the first fix already recorded --------------------
@tail = (
	{ latitude => '45.0000', longitude => '-75.0000', timestamp => 1000, accuracy => '5.00', speed => '', altitude => '' },
	{ latitude => '45.0010', longitude => '-75.0000', timestamp => 1000 + 4 * 60000, accuracy => '5.00', speed => '', altitude => '' },
	{ latitude => '45.0020', longitude => '-75.0000', timestamp => 1000 + 8 * 60000, accuracy => '5.00', speed => '', altitude => '' },
);
@writes = (); @deletes = (); @inserts = (); @updates = (); $open = undef; $burst_seen = '';
my $backfilled = subs::activity_appointments_apply({
	burst => [ { type => 'walking', transition => 'enter', at => 1000 + 10 * 60000 } ],
	burst_id => 'b-walk',
});
is($backfilled->{'applied'}, 1, 'the backfilled enter applies');
is($writes[0]->{'timestamp'}, 1000, 'the start is the first recorded fix, not the transition');
is(scalar @inserts, 3, 'the pre-engagement fixes are filed under the new session');
like($inserts[0][1]{'uuid'}, qr/^\Q$writes[0]{'uuid'}\E-/, 'under the session uuid');
is($inserts[0][1]{'app'}, 'walk_app', 'for the configured app');
is($inserts[0][1]{'timestamp'}, 1000, 'oldest first');
is($inserts[2][1]{'timestamp'}, 1000 + 8 * 60000, 'newest last');
my ($mark) = grep { ($_->[1]{'data'} // '') =~ /"activity":"walking"/ } @updates;
ok($mark, 'the session remembers the activity it was started for');

# ---- a stationary tail does not backdate --------------------------------
@tail = (
	{ latitude => '45.0000', longitude => '-75.0000', timestamp => 1000, accuracy => '5.00', speed => '', altitude => '' },
	{ latitude => '45.0000', longitude => '-75.0000', timestamp => 1000 + 4 * 60000, accuracy => '5.00', speed => '', altitude => '' },
);
@writes = (); @inserts = (); @updates = (); $open = undef; $burst_seen = '';
subs::activity_appointments_apply({
	burst => [ { type => 'walking', transition => 'enter', at => 1000 + 10 * 60000 } ],
	burst_id => 'b-still',
});
is($writes[0]->{'timestamp'}, 1000 + 10 * 60000, 'a stationary tail does not backdate the start');
is(scalar @inserts, 0, 'and files no pre-engagement fixes');

# ---- a different activity closes a session whose EXIT was lost -----------
@settings = ({ app => 'walk_app', value => '{"walking":{"control":"record","min_minutes":5}}' });
@tail = (); @writes = (); @deletes = (); @inserts = (); @updates = (); $burst_seen = '';
$open = { app => 'walk_app', uuid => 'u-3', timestamp => 1000, type => 'record',
	subtype => 'activity', data => '{"activity":"walking"}' };
my $implied = subs::activity_appointments_apply({
	burst => [ { type => 'still', transition => 'enter', at => 1000 + 10 * 60000 } ],
	burst_id => 'b-implied',
});
is($implied->{'applied'}, 1, 'a different activity closes the walk');
is($writes[0]->{'type'}, 'stop', 'as a stop');
is($writes[0]->{'uuid'}, 'u-3', 'on the walking session');
is(scalar @deletes, 0, 'a ten-minute walk is kept');

# ---- a repeat ENTER for the same activity does nothing -------------------
@writes = (); @deletes = (); @inserts = (); @updates = (); $burst_seen = '';
$open = { app => 'walk_app', uuid => 'u-4', timestamp => 1000, type => 'record',
	subtype => 'activity', data => '{"activity":"walking"}' };
my $dup = subs::activity_appointments_apply({
	burst => [ { type => 'walking', transition => 'enter', at => 1000 + 10 * 60000 } ],
	burst_id => 'b-dup',
});
is($dup->{'applied'}, 0, 'a repeat walking enter does nothing');
is(scalar @writes, 0, 'it does not close or duplicate the session');

# ---- a burst is applied in order -----------------------------------------
@settings = ({ app => 'walk_app', value => '{"walking":{"control":"record","min_minutes":5}}' });
@tail = (); @writes = (); @deletes = (); @inserts = (); @updates = (); $burst_seen = '';
$open = { app => 'walk_app', uuid => 'u-5', timestamp => 1000, type => 'record',
	subtype => 'activity', data => '{"activity":"walking"}' };
my $burst = subs::activity_appointments_apply({
	burst => [
		{ type => 'walking', transition => 'exit', at => 1000 + 10 * 60000 },
		{ type => 'still', transition => 'enter', at => 1000 + 10 * 60000 },
	],
	burst_id => 'b-burst',
});
is($burst->{'applied'}, 1, 'both events in the burst are applied');
is($writes[0]->{'uuid'}, 'u-5', 'the walking exit closes the session');

# ---- the same burst is applied once --------------------------------------
@writes = (); @inserts = (); @updates = (); $open = undef; $burst_seen = 'b-walk';
my $again = subs::activity_appointments_apply({
	burst => [ { type => 'walking', transition => 'enter', at => 1000 + 10 * 60000 } ],
	burst_id => 'b-walk',
});
is($again->{'reason'}, 'already_applied', 'the same burst is not applied twice');
is(scalar @writes, 0, 'a re-read of a burst writes nothing');

# ---- Health Connect sleep ------------------------------------------------
@settings = ({ app => 'sleep_app', value => '{"sleep":{"control":"record","source":"health","min_minutes":30}}' });
@health = ([ 1000, 1000 + 8 * 3600 * 1000, 480 ]);
@writes = ();
my $line = subs::health_sleep_appointments();
like($line, qr/1 session/, 'one sleep session is imported');
is($writes[0]->{'app'}, 'sleep_app', 'for the configured sleep app');
is($writes[0]->{'completed_row'}, 1, 'as a finished row');
is($writes[0]->{'source'}, 'health', 'with a health origin');
like($writes[0]->{'source_uuid'}, qr/^sleep:1000:/, 'deduped on the session stamps');
is($writes[0]->{'stop_timestamp'}, 1000 + 8 * 3600 * 1000, 'with the session end');


# ---- the door and the job are wired ------------------------------------
my $routes = do { open(my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Routes/manager_configure4.pm") or die $!; local $/; <$fh> };
like($routes, qr{/manager/configure/appointment_activity}, 'the activity rules have a save route');
my $tmpl = do { open(my $fh, '<', "$FindBin::Bin/../templates/configure/appointment_list.html.ep") or die $!; local $/; <$fh> };
like($tmpl, qr{setting="activity"[^>]*app_configure_toggle}, 'the activity rules have their own expand button');
like($tmpl, qr{app_configure_input[^>]*setting="activity"}, 'the activity rules expand like an ability');
like($tmpl, qr/icon_path\('activity'/, 'the tile carries the activity icon');
like($tmpl, qr{include 'configure/appt_activity'}, 'the appointment list carries the activity card');
like($tmpl, qr{my %ability_rows = map \{ \$_ => 1 \} keys %\{\$abilities\}}, 'activity joins the ability keys');
like($tmpl, qr{\$ability_rows\{'activity'\} = 1}, 'the activity tile is added to the same list');
like($tmpl, qr{foreach my \$b \(sort keys %ability_rows\)}, 'the panel sorts one list, activities included');
my $activity_at = index($tmpl, 'class="configuration_ability_container" setting="activity"');
my $generic_at = index($tmpl, 'class="configuration_ability_container" setting="<%= $b %>"');
ok($activity_at >= 0 && $generic_at > $activity_at, 'the activity tile is emitted inside the sorted ability loop, not after it');
my $defaults = do { open(my $fh, '<', "$FindBin::Bin/../perl/gb/01_state_and_defaults.pl") or die $!; local $/; <$fh> };
like($defaults, qr/'health_sleep'\s*=>/, 'the sleep import is a scheduled job');

my $ctl4 = do { open(my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Controller/manager_configure4.pm") or die $!; local $/; <$fh> };
like($ctl4, qr/activity\.start/, 'saving an activity rule starts the phone\'s activity recognition');

done_testing();
