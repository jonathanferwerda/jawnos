# tests-for: lib/JawnOS/Stage/Runner.pm lib/JawnOS/Stage/Store.pm perl/help/topics_apps.pl
# covers:    Scene safety levels: a scene carries guest, home or trusted (home
#            when absent), the save refuses any other word and a partial save
#            keeps the stored level. The runner refuses a step that cuts power or
#            blacks out the lights below home, and a lock step below trusted,
#            marks it safety_blocked with the required level, and never reaches
#            the driver; the same step runs once the scene holds the level. A
#            power-on or a warm look still runs at guest. An unknown level on a
#            directly passed scene fails closed to guest.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Runner ();
use JawnOS::Stage::Driver ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer
);

local *subs::signatorial_designer = sub { return 'stage-safety-test-machine' };

# ---------------------------------------------------------- store validation
my $default = JawnOS::Stage::Store::stage_scene_save({
	name => 'Safety Default Probe', room => 'den', mode => 'movie', steps => [],
});
ok($default->{'ok'}, 'a scene saves without a safety field');
is($default->{'scene'}{'safety'}, 'home', 'and defaults to the home safety level');

my $bad = JawnOS::Stage::Store::stage_scene_save({
	name => 'Safety Bad Probe', safety => 'admin', steps => [],
});
ok(!$bad->{'ok'}, 'an unknown scene safety is refused');
like($bad->{'error'}, qr/guest, home or trusted/, 'naming the closed set');

my $guest_saved = JawnOS::Stage::Store::stage_scene_save({
	name  => 'Guest Power Off',
	room  => 'living room',
	mode  => 'movie',
	safety => 'Guest',
	steps => [ { type => 'device', device => 'tv', set => { power => 'off' } } ],
});
ok($guest_saved->{'ok'}, 'a guest scene saves');
is($guest_saved->{'scene'}{'safety'}, 'guest', 'with its safety in the house spelling');

my $partial = JawnOS::Stage::Store::stage_scene_save({
	name => 'guest_power_off', room => 'den',
});
is($partial->{'scene'}{'safety'}, 'guest', 'a partial save keeps the stored safety');

my $read = JawnOS::Stage::Store::stage_scene_get('guest_power_off');
is($read->{'safety'}, 'guest', 'a read returns the stored safety');

# ---------------------------------------------------------- the runner gate
my $driver_calls = 0;
local *JawnOS::Stage::Driver::stage_apply_step = sub {
	my ($c, $step, $opts) = @_;
	$driver_calls++;
	my $capability = (sort keys %{ $step->{'set'} || {} })[0] || '';
	return {
		type       => 'device',
		ok         => 1,
		applied    => 1,
		skipped    => 0,
		device     => $step->{'device'},
		capability => $capability,
		speech     => 'the test driver ran the step',
	};
};

{
	my $result = JawnOS::Stage::Runner::stage_run_scene({}, 'guest_power_off', {});
	ok(!$result->{'ok'}, 'a guest scene that would cut power does not finish ok');
	is($result->{'safety'}, 'guest', 'the result names the scene safety');
	my $step = $result->{'steps'}[0];
	is($step->{'safety_blocked'}, 1, 'the step is marked safety_blocked');
	is($step->{'blocked'}, 1, 'and blocked');
	is($step->{'ok'}, 0, 'the step did not succeed');
	is($step->{'applied'}, 0, 'nothing was applied');
	is($step->{'required_safety'}, 'home', 'the step names the level it needs');
	is($driver_calls, 0, 'the driver was never reached');
}

{
	JawnOS::Stage::Store::stage_scene_save({ name => 'guest_power_off', safety => 'home' });
	$driver_calls = 0;
	my $result = JawnOS::Stage::Runner::stage_run_scene({}, 'guest_power_off', {});
	ok($result->{'ok'}, 'the same scene runs once it is a home scene');
	is($result->{'safety'}, 'home', 'and the result names the home level');
	is($driver_calls, 1, 'the driver is reached exactly once');
	ok(!$result->{'steps'}[0]{'safety_blocked'}, 'with no safety block');
}

# ---------------------------------------------------------- what a guest may do
{
	JawnOS::Stage::Store::stage_scene_save({
		name => 'Guest Warm Look', room => 'den', mode => 'movie', safety => 'guest',
		steps => [ { type => 'device', device => 'lamp', set => { look => 'warm' } } ],
	});
	$driver_calls = 0;
	my $result = JawnOS::Stage::Runner::stage_run_scene({}, 'guest_warm_look', {});
	ok($result->{'ok'}, 'a guest scene may set a warm look');
	is($driver_calls, 1, 'and the driver runs it');
}

{
	JawnOS::Stage::Store::stage_scene_save({
		name => 'Guest Power On', room => 'den', mode => 'movie', safety => 'guest',
		steps => [ { type => 'device', device => 'tv', set => { power => 'on' } } ],
	});
	$driver_calls = 0;
	my $result = JawnOS::Stage::Runner::stage_run_scene({}, 'guest_power_on', {});
	ok($result->{'ok'}, 'a guest scene may turn a device on');
	is($driver_calls, 1, 'and the driver runs it');
}

{
	JawnOS::Stage::Store::stage_scene_save({
		name => 'Guest Blackout', room => 'den', mode => 'movie', safety => 'guest',
		steps => [ { type => 'device', device => 'lights', set => { look => 'blackout' } } ],
	});
	$driver_calls = 0;
	my $result = JawnOS::Stage::Runner::stage_run_scene({}, 'guest_blackout', {});
	ok(!$result->{'ok'}, 'a guest scene may not black out the lights');
	is($result->{'steps'}[0]{'safety_blocked'}, 1, 'the blackout step is blocked');
	is($result->{'steps'}[0]{'required_safety'}, 'home', 'and needs the home level');
	is($driver_calls, 0, 'the driver is not reached');
}

# ---------------------------------------------------------- locks need trusted
{
	JawnOS::Stage::Store::stage_scene_save({
		name => 'Home Lock', room => 'front hall', mode => 'movie', safety => 'home',
		steps => [ { type => 'device', device => 'front_door', set => { lock => 'locked' } } ],
	});
	$driver_calls = 0;
	my $home = JawnOS::Stage::Runner::stage_run_scene({}, 'home_lock', {});
	ok(!$home->{'ok'}, 'a home scene may not work a lock');
	is($home->{'steps'}[0]{'required_safety'}, 'trusted', 'the lock step needs trusted');
	is($driver_calls, 0, 'and the driver is not reached');

	JawnOS::Stage::Store::stage_scene_save({ name => 'home_lock', safety => 'trusted' });
	$driver_calls = 0;
	my $trusted = JawnOS::Stage::Runner::stage_run_scene({}, 'home_lock', {});
	ok($trusted->{'ok'}, 'a trusted scene may work the lock');
	is($driver_calls, 1, 'the driver runs the lock step');
}

# ---------------------------------------------------------- unknown fails closed
{
	$driver_calls = 0;
	my $result = JawnOS::Stage::Runner::stage_run_scene({}, {
		name  => 'Unstored Safety Word',
		mode  => 'movie',
		steps => [ { type => 'device', device => 'tv', set => { power => 'off' } } ],
		safety => 'superuser',
	}, {});
	ok(!$result->{'ok'}, 'an unknown safety word on a passed scene fails closed');
	is($result->{'safety'}, 'guest', 'as guest');
	is($result->{'steps'}[0]{'safety_blocked'}, 1, 'so a power-off step is blocked');
	is($driver_calls, 0, 'and the driver is not reached');
}

done_testing();
