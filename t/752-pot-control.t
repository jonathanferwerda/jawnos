# tests-for: lib/JawnOS/Domain/Embedded2.pm lib/JawnOS/Domain/Ble2.pm perl/watch.pl lib/JawnOS/Domain/Edt.pm lib/JawnOS/Domain/PinAction.pm lib/JawnOS/Controller/manager_watch.pm
# covers:    One pot scaler. A raw reading maps through the pin's own
#            calibration or, failing that, the app measure's min/max, with a raw
#            clamp, an optional invert, the linear map and optional step
#            quantization. A compiled action's {value}/{delta}/{state} tokens are
#            filled from the press without mutating the stored action, so a pot
#            can run the action at the position it was turned to.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

subs::preload($_) for qw(
	pot_scale _pot_calibration pin_action_fill pin_action_run edt_button_presser
);

# --- pot_scale: the app measure is the historical fallback -------------------
my $volume_pin = { app => 'sound', measure => 'volume', inverted => 0 };
my $measures   = { volume => { min => 0, max => 100 } };
my %raw        = (raw_min => 0, raw_max => 1024, app_measures => $measures);

is(subs::pot_scale($volume_pin, 0,    %raw), 0,   'raw 0 is the low value');
is(subs::pot_scale($volume_pin, 512,  %raw), 50,  'raw halfway is halfway');
is(subs::pot_scale($volume_pin, 1024, %raw), 100, 'raw max is the high value');
is(subs::pot_scale($volume_pin, 4096, %raw), 100, 'a reading past max is clamped');

# --- pot_scale: inverted flips the reading inside its own span ---------------
my $inverted_pin = { app => 'sound', measure => 'volume', inverted => 1 };
is(subs::pot_scale($inverted_pin, 0,    %raw), 100, 'inverted raw 0 is the high value');
is(subs::pot_scale($inverted_pin, 512,  %raw), 50,  'the midpoint stays put');
is(subs::pot_scale($inverted_pin, 1024, %raw), 0,   'inverted raw max is the low value');

# The calibration blob can invert too (a pin with no `inverted` flag).
my $cal_invert = { app => 'sound', calibration => {
	raw_min => 0, raw_max => 1024, value_min => 0, value_max => 100, invert => 1,
} };
is(subs::pot_scale($cal_invert, 0, app_measures => {}), 100,
	'a calibration invert flips the reading');

# --- pot_scale: step quantization rounds to the nearest step from value_min --
my $stepped_pin = { app => 'sound', calibration => {
	raw_min => 0, raw_max => 1024, value_min => 0, value_max => 100, step => 25,
} };
is(subs::pot_scale($stepped_pin, 512, app_measures => {}), 50, '51.2% rounds to 50');
is(subs::pot_scale($stepped_pin, 600, app_measures => {}), 50, '58.6% rounds down to 50');
is(subs::pot_scale($stepped_pin, 700, app_measures => {}), 75, '68.4% rounds up to 75');

# --- pot_scale: the pin's own calibration wins over the app measure ----------
my $override_pin = { app => 'sound', measure => 'volume', calibration => {
	raw_min => 0, raw_max => 1000, value_min => 10, value_max => 20,
} };
is(subs::pot_scale($override_pin, 500, raw_min => 0, raw_max => 1024,
	app_measures => $measures), 15,
	'the pin calibration, not the app measure, sets the range');

# --- pot_scale: no calibration and no app measure passes the raw value -------
my $bare_pin = { app => 'sound', measure => 'volume' };
is(subs::pot_scale($bare_pin, 37, app_measures => {}), 37,
	'no calibration and no app measure returns the raw reading');
is(subs::pot_scale({}, 42, app_measures => {}), 42,
	'a pin with no measure returns the raw reading');

# A collapsed raw span has no slope; hold at the low value instead of dividing.
is(subs::pot_scale({ calibration => {
	raw_min => 100, raw_max => 100, value_min => 5, value_max => 9,
} }, 100, app_measures => {}), 5, 'a collapsed raw span holds the low value');

# --- pin_action_fill: substitutes tokens without mutating the input ----------
my $action = {
	action => 'app',
	app    => 'sound',
	do     => 'set_volume',
	params => {
		volume => '{value}',
		target => 'all',
		note   => 'level {value}%',
	},
	label => 'keep {unknown}',
	list  => [ '{state}', 7 ],
};
my $filled = subs::pin_action_fill($action, { value => 50, state => 1 });

is($filled->{'params'}->{'volume'}, '50', 'an exact {value} is substituted');
is($filled->{'params'}->{'note'}, 'level 50%', 'a token inside a longer string is substituted');
is($filled->{'params'}->{'target'}, 'all', 'a string with no token is left alone');
is($filled->{'label'}, 'keep {unknown}', 'an unknown token is left alone');
is_deeply($filled->{'list'}, [ '1', 7 ], 'an array element is substituted, a number untouched');
is($action->{'params'}->{'volume'}, '{value}', 'the input action is not mutated');
isnt($filled->{'params'}, $action->{'params'}, 'the filled action is a copy');

# A code ref is never entered.
my $code = sub { 'not run' };
my $with_code = subs::pin_action_fill({ action => 'x', run => $code }, { value => 1 });
is($with_code->{'run'}, $code, 'a code ref is passed through untouched');

# --- press: a stored action with {value} receives the scaled value -----------
sub PotFakeC::param { return undef }

my $bkey = subs::shorthand_name('button', 1) . '1';

my $press = sub {
	my ($measure) = @_;
	my (@ran, @writes);
	no warnings 'redefine';
	local $subs::log = undef;
	local *subs::pin_action_run = sub {
		push @ran, [@_];
		return { ok => 1, speech => 'Volume set.' };
	};
	local *Manager::appointment_writer = sub { push @writes, [@_]; return {} };
	local *subs::database_grabber = sub { return (undef, undef) };
	local *subs::rightNow = sub { 1700000000000 };
	local *subs::random_string_creator = sub { 'stub-id' };
	local *subs::setting_grabber = sub { '' };
	local *subs::setting_setter = sub { };
	local *subs::embedded_operator_door = sub { encode_json({ __shutup => { patience => 'keep-me' } }) };

	my $door = {
		$bkey => {
			app => 'sound',
			movement => 'measure',
			numero => 1,
			shorthand_name => 'sound',
			colour => 'abcdef',
			rgb => [ 171, 205, 239 ],
			toggle => 0,
			measure => 'volume',
			action => encode_json({
				action => 'app',
				app    => 'sound',
				do     => 'set_volume',
				params => { volume => '{value}', target => 'all' },
			}),
		},
		__specs => { room_count => 1, room_max => 1 },
		__shutup => { patience => 'keep-me' },
	};

	my $data = {
		timestamp => 1700000000000,
		room => 1,
		watch_settings => $door,
		button => 1,
		edt => 'watch',
		chip_id => 'chip',
		component => 'button',
		remote_address => '127.0.0.1',
	};
	$data->{'measure'} = $measure if defined $measure;
	my $r = subs::edt_button_presser($data);
	return ($r, \@ran, \@writes);
};

my ($r, $ran, $writes) = $press->(42);
ok($r->{'guide'}, 'the pot press runs the stored action');
is(scalar @$ran, 1, 'the runner ran once');
is($ran->[0]->[1]->{'params'}->{'volume'}, '42',
	'the compiled action receives the scaled pot value');
is($ran->[0]->[1]->{'params'}->{'target'}, 'all', 'and keeps its other params');
ok(!@$writes, 'no measurement row is written on the action path');

my ($r2, $ran2) = $press->(undef);
is($ran2->[0]->[1]->{'params'}->{'volume'}, '{value}',
	'a press with no measure leaves the placeholder in place');

done_testing();
