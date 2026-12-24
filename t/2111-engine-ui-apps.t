# tests-for: lib/JawnOS/Domain/UiMusic.pm lib/JawnOS/Domain/UiWeather.pm lib/JawnOS/Domain/UiStore.pm lib/JawnOS/Domain/UiActivity.pm lib/JawnOS/Domain/UiNotes.pm lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the first real Manager app ports to protocol screens: Music,
#            Weather, Store, Activity and Notes read their live state, build
#            their screens and dispatch their actions.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Slurp qw(read_file write_file);
use JSON::PP ();
use Test::More;
use JawnOSTest;

my $root = abs_path("$FindBin::Bin/..");
my $protocol = read_file("$root/lib/JawnOS/Domain/UiProtocol.pm");
my $music = read_file("$root/lib/JawnOS/Domain/UiMusic.pm");
my $weather = read_file("$root/lib/JawnOS/Domain/UiWeather.pm");
my $store = read_file("$root/lib/JawnOS/Domain/UiStore.pm");
my $activity = read_file("$root/lib/JawnOS/Domain/UiActivity.pm");
my $notes = read_file("$root/lib/JawnOS/Domain/UiNotes.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $matrix = read_file("$root/docs/engine-a-compatibility.md");

like($protocol, qr/^sub ui_protocol_fit_text\b/m, 'shared text fitting exists');
like($protocol, qr/require JawnOS::Domain::UiMusic/, 'UiProtocol loads the Music screen');
like($protocol, qr/require JawnOS::Domain::UiWeather/, 'and the Weather screen');
like($protocol, qr/require JawnOS::Domain::UiStore/, 'and the Store screen');
like($protocol, qr/require JawnOS::Domain::UiActivity/, 'and the Activity screen');
like($protocol, qr/require JawnOS::Domain::UiNotes/, 'and the Notes screen');
like($music, qr/app => 'music'/, 'Music registers its protocol screen');
like($weather, qr/app => 'weather'/, 'Weather registers its protocol screen');
like($store, qr/app => 'store'/, 'Store registers its protocol screen');
like($activity, qr/app => 'activity'/, 'Activity registers its protocol screen');
like($notes, qr/app => 'notes'/, 'Notes registers its protocol screen');
like($loader, qr/JawnOS::Domain::UiMusic/, 'the loader maps the Music helpers');
like($loader, qr/JawnOS::Domain::UiWeather/, 'the loader maps the Weather helpers');
like($loader, qr/JawnOS::Domain::UiStore/, 'the loader maps the Store helpers');
like($loader, qr/JawnOS::Domain::UiActivity/, 'the loader maps the Activity helpers');
like($loader, qr/JawnOS::Domain::UiNotes/, 'the loader maps the Notes helpers');

ok(subs::ui_protocol_known('music'), 'Music is a known protocol screen');
ok(subs::ui_protocol_known('weather'), 'Weather is a known protocol screen');
ok(subs::ui_protocol_known('store'), 'Store is a known protocol screen');
ok(subs::ui_protocol_known('activity'), 'Activity is a known protocol screen');
ok(subs::ui_protocol_known('notes'), 'Notes is a known protocol screen');
ok(!subs::ui_protocol_local('music'), 'Music reads the live Manager state');
ok(!subs::ui_protocol_local('weather'), 'Weather reads the live Manager state');
ok(!subs::ui_protocol_local('store'), 'Store reads the live Manager state');
ok(!subs::ui_protocol_local('activity'), 'Activity reads the live Manager state');
ok(!subs::ui_protocol_local('notes'), 'Notes reads the live Manager state');

my $music_state = {
	playing => 1, title => 'Song', artist => 'Band', album => 'Disc',
	file => '/music/song.mp3', currentTime => 65, duration => 200,
};
my $music_ui = subs::ui_protocol_state('music', 480, 320, $music_state, 1);
my %music_item = map { ($_->{'id'} // '') => $_ } @{ $music_ui->{'items'} || [] };
is($music_item{'title'}{'text'}, 'Song', 'the Music title line shows the track');
is($music_item{'artist'}{'text'}, 'Band - Disc', 'and the artist/album meta');
is($music_item{'status'}{'text'}, 'Playing', 'and the playback state');
is($music_item{'time'}{'text'}, '1:05 / 3:20', 'with the progress readout');
is($music_item{'play'}{'action'}, 'music.toggle', 'the transport button sends toggle');
is($music_item{'prev'}{'action'}, 'music.prev', 'and prev');
is($music_item{'next'}{'action'}, 'music.next', 'and next');
my $paused_ui = subs::ui_protocol_state('music', 480, 320, { %{$music_state}, playing => 0 }, 2);
my %paused_item = map { ($_->{'id'} // '') => $_ } @{ $paused_ui->{'items'} || [] };
is($paused_item{'status'}{'text'}, 'Paused', 'a paused player says so');

{
	no warnings 'once';
	my @sent;
	local *Manager::music_protocol_transport = sub {
		push @sent, [ @_ ];
		return 1;
	};
	my $result = subs::ui_protocol_action('music',
		{ type => 'action', kind => 'press', target => 'play', value => 'music.toggle' });
	ok($result->{'handled'} && $result->{'ok'}, 'a transport press is handled');
	is($sent[0][0], 'toggle', 'and calls music_transport_local with the operation');
	my $refresh = subs::ui_protocol_action('music',
		{ type => 'action', kind => 'press', target => 'refresh', value => 'music.refresh' });
	ok($refresh->{'handled'} && $refresh->{'force'}, 'refresh asks for a fresh state');
}

my $weather_state = {
	location => 'Home',
	current => {
		temperature => 8.7, feels_like => 7, condition => 'Overcast',
		temperature_unit => 'C',
	},
	daily => [
		{ date => '2026-11-06', high => 11, low => 4, condition => 'Overcast', precip_prob => 30 },
		{ date => '2026-11-07', high => 7, low => 1, condition => 'Rain', precip_prob => 80 },
	],
};
my $weather_ui = subs::ui_protocol_state('weather', 480, 320, $weather_state, 1);
my %weather_item = map { ($_->{'id'} // '') => $_ } @{ $weather_ui->{'items'} || [] };
is($weather_item{'location'}{'text'}, 'Home', 'the Weather screen names the place');
is($weather_item{'temperature'}{'text'}, '9 C', 'and rounds the current temperature');
is($weather_item{'condition'}{'text'}, 'Overcast', 'and shows the condition');
like($weather_item{'range'}{'text'}, qr/High 11.*Low 4.*Rain 30%/, 'and the day range');
like($weather_item{'day_0'}{'text'}, qr/2026-11-06.*Overcast.*H:11.*L:4.*30%/, 'with the first forecast line');
like($weather_item{'day_1'}{'text'}, qr/2026-11-07.*Rain/, 'and the next day');
is($weather_item{'refresh'}{'action'}, 'weather.refresh', 'the refresh action is wired');

my $empty_weather = subs::ui_protocol_state('weather', 480, 320, { error => 'No weather reading yet' }, 2);
my %empty_weather_item = map { ($_->{'id'} // '') => $_ } @{ $empty_weather->{'items'} || [] };
like($empty_weather_item{'error'}{'text'}, qr/No weather reading yet/, 'a missing reading is shown');

{
	no warnings 'once';
	my $seen = 0;
	local *subs::weather_home_place = sub { return { uuid => 'home1', name => 'Home', lat => 45, lon => -75 } };
	local *subs::weather_last_data_get = sub {
		$seen++;
		return { current => { temperature => 2, condition => 'Snow' }, daily => [] };
	};
	my $live = subs::ui_protocol_state('weather', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'location'}{'text'}, 'Home', 'the Weather source reads the home place');
	is($live_item{'temperature'}{'text'}, '2 C', 'and its kept reading');
	ok($seen > 0, 'through weather_last_data_get');
	local *subs::weather_fetch = sub { die 'no network in tests' };
	local *subs::weather_home_place = sub { return undef };
	my $action = subs::ui_protocol_action('weather',
		{ type => 'action', kind => 'press', target => 'refresh', value => 'weather.refresh' });
	ok($action->{'handled'} && $action->{'force'}, 'weather refresh is handled without a place');
}

my @orders = map {
	{
		id => "o$_", label => "Table $_",
		items => [ { price => 5, quantity => 1 } ],
		totals => { total => 5 * $_, count => 1 },
	}
} (1 .. 12);
my $store_state = { orders => \@orders, scroll => 0 };
my $store_ui = subs::ui_protocol_state('store', 480, 320, $store_state, 1);
my %store_item = map { ($_->{'id'} // '') => $_ } @{ $store_ui->{'items'} || [] };
is($store_item{'title'}{'text'}, 'Store register', 'the Store screen has its title');
is($store_item{'count'}{'text'}, '12 open orders', 'and the open order count');
is($store_item{'orders'}{'role'}, 'list', 'with a scrollable order list');
like($store_item{'order_0'}{'text'}, qr/Table 1.*\$5\.00.*\(1\)/, 'and a row per order');
ok(($store_item{'orders'}{'scroll_max'} // 0) > 0, 'the order list can scroll');
is($store_item{'new_order'}{'action'}, 'store.open', 'New order opens an order');
is($store_item{'refresh'}{'action'}, 'store.refresh', 'Refresh re-reads the till');
my $scroll = subs::ui_protocol_action('store',
	{ type => 'action', kind => 'scroll', target => 'orders', value => '24' });
ok($scroll->{'handled'}, 'scrolling the order list is handled');
my $scrolled_ui = subs::ui_protocol_state('store', 480, 320,
	{ orders => \@orders, scroll => 24 }, 2);
my %scrolled_item = map { ($_->{'id'} // '') => $_ } @{ $scrolled_ui->{'items'} || [] };
is($scrolled_item{'orders'}{'scroll'}, 24, 'and moves the list offset');

{
	no warnings 'once';
	my $opened = 0;
	local *subs::store_register_order_open = sub { $opened++; return { id => 'new', label => 'Customer' }; };
	my $action = subs::ui_protocol_action('store',
		{ type => 'action', kind => 'press', target => 'new_order', value => 'store.open' });
	ok($action->{'handled'} && $action->{'ok'}, 'New order is handled');
	is($opened, 1, 'and calls store_register_order_open');
}

my $empty_store = subs::ui_protocol_state('store', 480, 320, { orders => [] }, 3);
my %empty_store_item = map { ($_->{'id'} // '') => $_ } @{ $empty_store->{'items'} || [] };
like($empty_store_item{'empty'}{'text'}, qr/No open orders/, 'an empty till says so');

my $activity_state = {
	now => 1000000000,
	devices => [
		{ device => 'laptop', at => 999820000 },
		{ device => 'phone', at => 996400000 },
	],
};
my $activity_ui = subs::ui_protocol_state('activity', 480, 320, $activity_state, 1);
my %activity_item = map { ($_->{'id'} // '') => $_ } @{ $activity_ui->{'items'} || [] };
is($activity_item{'title'}{'text'}, 'Activity', 'the Activity screen has its title');
is($activity_item{'count'}{'text'}, '2 active devices', 'and the active device count');
is($activity_item{'devices'}{'role'}, 'list', 'with a scrollable device list');
like($activity_item{'device_0'}{'text'}, qr/^laptop - 3 min ago$/, 'and a row per device with its last-seen time');
like($activity_item{'device_1'}{'text'}, qr/^phone - 1 hr ago$/, 'and a relative line for an older device');
is($activity_item{'refresh'}{'action'}, 'activity.refresh', 'Refresh re-reads activity');
my $activity_scroll = subs::ui_protocol_action('activity',
	{ type => 'action', kind => 'scroll', target => 'devices', value => '24' });
ok($activity_scroll->{'handled'}, 'scrolling the device list is handled');
my $activity_refresh = subs::ui_protocol_action('activity',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'activity.refresh' });
ok($activity_refresh->{'handled'} && $activity_refresh->{'force'}, 'activity refresh asks for a fresh state');
my $empty_activity = subs::ui_protocol_state('activity', 480, 320, { devices => [] }, 2);
my %empty_activity_item = map { ($_->{'id'} // '') => $_ } @{ $empty_activity->{'items'} || [] };
is($empty_activity_item{'count'}{'text'}, 'No active devices', 'an empty activity log says so');
like($empty_activity_item{'empty'}{'text'}, qr/No active devices/, 'with a placeholder line');
{
	no warnings 'once';
	local *subs::activity_recent = sub { return [
		{ device => 'laptop', value => 1000000 },
		{ device => 'tablet', value => 'not-a-time' },
		{ device => '', value => 5 },
	]; };
	my $live = subs::ui_protocol_state('activity', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	like($live_item{'device_0'}{'text'}, qr/^laptop - /, 'the Activity source reads activity_recent');
	is($live_item{'count'}{'text'}, '2 active devices', 'and keeps only named devices');
}

my $notes_state = {
	category => '',
	scroll => 0,
	categories => [
		{ code => 'errands', label => 'Errands' },
		{ code => 'journal', label => 'Journal' },
	],
	notes => [
		{ uuid => 'n1', text => "buy milk\nand eggs", category => 'errands', status => 'open' },
		{ uuid => 'n2', text => 'old idea', category => 'journal', status => 'completed' },
		{ uuid => 'n3', text => 'fix door', category => 'errands', status => 'open' },
	],
};
my $notes_ui = subs::ui_protocol_state('notes', 480, 320, $notes_state, 1);
my %notes_item = map { ($_->{'id'} // '') => $_ } @{ $notes_ui->{'items'} || [] };
is($notes_item{'title'}{'text'}, 'Notes', 'the Notes screen has its title');
is($notes_item{'count'}{'text'}, 'All notes - 3 notes', 'and the note count for All notes');
is($notes_item{'notes'}{'role'}, 'list', 'with a scrollable note list');
is($notes_item{'note_0'}{'text'}, 'buy milk and eggs', 'a note row collapses whitespace');
is($notes_item{'note_1'}{'text'}, 'old idea (done)', 'and marks a completed note');
is($notes_item{'category'}{'action'}, 'notes.category', 'Category cycles the filter');
is($notes_item{'refresh'}{'action'}, 'notes.refresh', 'Refresh re-reads the notes');
my $errands_ui = subs::ui_protocol_state('notes', 480, 320, { %{$notes_state}, category => 'errands' }, 2);
my %errands_item = map { ($_->{'id'} // '') => $_ } @{ $errands_ui->{'items'} || [] };
is($errands_item{'count'}{'text'}, 'Errands - 2 notes', 'one category filters the list');
is($errands_item{'note_0'}{'text'}, 'buy milk and eggs', 'and shows the first filtered note');
is($errands_item{'note_1'}{'text'}, 'fix door', 'and the second filtered note');
ok(!exists $errands_item{'note_2'}, 'without the other categories');
my $notes_scroll = subs::ui_protocol_action('notes',
	{ type => 'action', kind => 'scroll', target => 'notes', value => '24' });
ok($notes_scroll->{'handled'}, 'scrolling the note list is handled');
my $notes_refresh = subs::ui_protocol_action('notes',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'notes.refresh' });
ok($notes_refresh->{'handled'} && $notes_refresh->{'force'}, 'notes refresh asks for a fresh state');
my $notes_cycle = subs::ui_protocol_action('notes',
	{ type => 'action', kind => 'press', target => 'category', value => 'notes.category' });
ok($notes_cycle->{'handled'} && $notes_cycle->{'changed'}, 'the Category button cycles the filter');
is(subs::_ui_protocol_notes_view()->{'category'}, 'journal', 'to the next category');
subs::ui_protocol_action('notes',
	{ type => 'action', kind => 'press', target => 'category', value => 'notes.category' });
is(subs::_ui_protocol_notes_view()->{'category'}, '', 'and wraps back to All notes');
my $empty_notes = subs::ui_protocol_state('notes', 480, 320, { notes => [], categories => [] }, 3);
my %empty_notes_item = map { ($_->{'id'} // '') => $_ } @{ $empty_notes->{'items'} || [] };
like($empty_notes_item{'empty'}{'text'}, qr/No notes/, 'an empty notebook says so');
{
	no warnings 'once';
	local *subs::notes_category_rows = sub { return [
		{ uuid => 'x1', text => "first\nline", category => 'errands', status => 'open' },
		{ uuid => 'x2', text => '   ', category => 'errands', status => 'open' },
	]; };
	local *subs::notes_category_list = sub { return [ { code => 'errands', label => 'Errands' } ]; };
	%subs::UI_PROTOCOL_NOTES_VIEW = (category => '', scroll => 0, scroll_max => 0, codes => [ '' ]);
	my $live = subs::ui_protocol_state('notes', 480, 320, undef, 4);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, 'All notes - 1 note', 'the Notes source reads notes_category_rows');
	is($live_item{'note_0'}{'text'}, 'first line', 'and collapses the note text');
}

my $dir = tempdir(CLEANUP => 1);
my $json = JSON::PP->new->canonical;
my %fixtures = (
	music => $music_state,
	weather => $weather_state,
	store => $store_state,
	activity => $activity_state,
	notes => $notes_state,
);
foreach my $app (sort keys %fixtures) {
	my $file = "$dir/$app.json";
	write_file($file, $json->encode($fixtures{$app}) . "\n");
	my $out = `cd '$root' && perl scripts/engine_ui_bridge.pl --app $app --once --state-command "cat '$file'" 2>&1`;
	is($? >> 8, 0, "the $app bridge emits a state line") or diag($out);
	my $decoded = eval { $json->decode($out) };
	is(ref $decoded eq 'HASH' ? ($decoded->{'app'} // '') : '', $app, "for the $app screen");
}

like($design, qr/A1 real app ports landed/, 'the design note records the app ports');
like($design, qr/UiMusic\.pm[\s\S]*UiWeather\.pm[\s\S]*UiStore\.pm/, 'naming the three screens');
like($matrix, qr/Music, Weather and Store are ported/, 'and the acceptance plan names them');
like($design, qr/A1 Activity protocol screen landed/, 'the design note records the Activity screen');
like($matrix, qr/Activity is ported to a protocol screen/, 'and the acceptance plan names Activity');
like($design, qr/A1 Notes protocol screen landed/, 'the design note records the Notes screen');
like($matrix, qr/Notes is\s+ported to a protocol screen/, 'and the acceptance plan names Notes');

done_testing();
