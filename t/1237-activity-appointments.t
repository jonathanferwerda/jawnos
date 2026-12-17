# tests-for: lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/appt_activity.html.ep templates/configure/appointment_list.html.ep perl/gb/01_state_and_defaults.pl
# covers:    the per-app activity / Health Connect rules: normalization, the
#           ActivityTransition name mapping, ENTER starts, EXIT stops, a blip
#           under min_minutes is removed, and Health Connect sleep sessions
#           become deduped finished rows.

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

my (@writes, @deletes, @settings, @health);
my $open;

local *Manager::appointment_writer = sub {
	my ($c, $row) = @_;
	push @writes, { %{$row} };
	return { uuid => ($row->{'uuid'} // 'u'), server_time => 1000 };
};
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /from settings where setting='activity'/) { return FakeRows->new(\@settings) }
	if ($sql =~ /subtype='activity'/) { return FakeRows->new($open ? [$open] : []) }
	if ($sql =~ /source_uuid/) { return FakeRows->new([]) }
	return FakeRows->new([]);
};
local *subs::db_delete = sub { push @deletes, [ @_ ]; return 1 };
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
like($tmpl, qr{include 'configure/appt_activity'}, 'the appointment list carries the activity card');
my $defaults = do { open(my $fh, '<', "$FindBin::Bin/../perl/gb/01_state_and_defaults.pl") or die $!; local $/; <$fh> };
like($defaults, qr/'health_sleep'\s*=>/, 'the sleep import is a scheduled job');

my $ctl4 = do { open(my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Controller/manager_configure4.pm") or die $!; local $/; <$fh> };
like($ctl4, qr/activity\.start/, 'saving an activity rule starts the phone\'s activity recognition');

done_testing();
