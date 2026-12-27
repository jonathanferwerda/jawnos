# tests-for: lib/JawnOS/Domain/UiMusic.pm lib/JawnOS/Domain/UiWeather.pm lib/JawnOS/Domain/UiStore.pm lib/JawnOS/Domain/UiActivity.pm lib/JawnOS/Domain/UiNotes.pm lib/JawnOS/Domain/UiEngines.pm lib/JawnOS/Domain/UiPower.pm lib/JawnOS/Domain/UiVacation.pm lib/JawnOS/Domain/UiClimate.pm lib/JawnOS/Domain/UiNetwork.pm lib/JawnOS/Domain/UiPackages.pm lib/JawnOS/Domain/UiClothesline.pm lib/JawnOS/Domain/UiNotifications.pm lib/JawnOS/Domain/UiPeople.pm lib/JawnOS/Domain/UiTasks.pm lib/JawnOS/Domain/UiStage.pm lib/JawnOS/Domain/UiHelp.pm lib/JawnOS/Domain/UiGames.pm lib/JawnOS/Domain/UiPhone.pm lib/JawnOS/Domain/UiSearch.pm lib/JawnOS/Domain/UiOffice.pm lib/JawnOS/Domain/UiDisplay.pm lib/JawnOS/Domain/UiSound.pm lib/JawnOS/Domain/UiEmail.pm lib/JawnOS/Domain/UiCamera.pm lib/JawnOS/Domain/UiHealth.pm lib/JawnOS/Domain/UiReminders.pm lib/JawnOS/Domain/UiEmbedded.pm lib/JawnOS/Domain/UiCrypto.pm lib/JawnOS/Domain/UiProcesses.pm lib/JawnOS/Domain/UiMarket.pm lib/JawnOS/Domain/UiWarehouse.pm lib/JawnOS/Domain/UiBudget.pm lib/JawnOS/Domain/UiCards.pm lib/JawnOS/Domain/UiScan.pm lib/JawnOS/Domain/Scan.pm lib/JawnOS/Domain/UiTravel.pm lib/JawnOS/Domain/UiInventory.pm lib/JawnOS/Domain/UiFolders.pm lib/JawnOS/Domain/UiChat.pm lib/JawnOS/Domain/UiMeasures.pm lib/JawnOS/Domain/UiAppointments.pm lib/JawnOS/Domain/UiRemote.pm lib/JawnOS/Domain/UiSecurity.pm lib/JawnOS/Domain/UiStudio.pm lib/JawnOS/Domain/UiSynth.pm lib/JawnOS/Domain/UiGallery.pm lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the real Manager app ports to protocol screens: Music, Weather,
#            Store, Activity and Notes read their live state, then Packages,
#            Clothesline, Notifications, People and Tasks, Stage, Help, Games,
#            Phone and Search, and finally Office, Display, Sound, Email and
#            Camera.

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
my $engines = read_file("$root/lib/JawnOS/Domain/UiEngines.pm");
my $power = read_file("$root/lib/JawnOS/Domain/UiPower.pm");
my $vacation = read_file("$root/lib/JawnOS/Domain/UiVacation.pm");
my $climate = read_file("$root/lib/JawnOS/Domain/UiClimate.pm");
my $network = read_file("$root/lib/JawnOS/Domain/UiNetwork.pm");
my $packages = read_file("$root/lib/JawnOS/Domain/UiPackages.pm");
my $clothesline = read_file("$root/lib/JawnOS/Domain/UiClothesline.pm");
my $notifications = read_file("$root/lib/JawnOS/Domain/UiNotifications.pm");
my $people = read_file("$root/lib/JawnOS/Domain/UiPeople.pm");
my $tasks = read_file("$root/lib/JawnOS/Domain/UiTasks.pm");
my $stage = read_file("$root/lib/JawnOS/Domain/UiStage.pm");
my $help = read_file("$root/lib/JawnOS/Domain/UiHelp.pm");
my $games = read_file("$root/lib/JawnOS/Domain/UiGames.pm");
my $phone = read_file("$root/lib/JawnOS/Domain/UiPhone.pm");
my $search = read_file("$root/lib/JawnOS/Domain/UiSearch.pm");
my $office = read_file("$root/lib/JawnOS/Domain/UiOffice.pm");
my $display = read_file("$root/lib/JawnOS/Domain/UiDisplay.pm");
my $sound = read_file("$root/lib/JawnOS/Domain/UiSound.pm");
my $email = read_file("$root/lib/JawnOS/Domain/UiEmail.pm");
my $camera = read_file("$root/lib/JawnOS/Domain/UiCamera.pm");
my $health = read_file("$root/lib/JawnOS/Domain/UiHealth.pm");
my $reminders = read_file("$root/lib/JawnOS/Domain/UiReminders.pm");
my $embedded = read_file("$root/lib/JawnOS/Domain/UiEmbedded.pm");
my $crypto = read_file("$root/lib/JawnOS/Domain/UiCrypto.pm");
my $processes = read_file("$root/lib/JawnOS/Domain/UiProcesses.pm");
my $market = read_file("$root/lib/JawnOS/Domain/UiMarket.pm");
my $warehouse = read_file("$root/lib/JawnOS/Domain/UiWarehouse.pm");
my $budget = read_file("$root/lib/JawnOS/Domain/UiBudget.pm");
my $cards = read_file("$root/lib/JawnOS/Domain/UiCards.pm");
my $scan = read_file("$root/lib/JawnOS/Domain/UiScan.pm");
my $travel = read_file("$root/lib/JawnOS/Domain/UiTravel.pm");
my $inventory = read_file("$root/lib/JawnOS/Domain/UiInventory.pm");
my $folders = read_file("$root/lib/JawnOS/Domain/UiFolders.pm");
my $chat = read_file("$root/lib/JawnOS/Domain/UiChat.pm");
my $measures = read_file("$root/lib/JawnOS/Domain/UiMeasures.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $matrix = read_file("$root/docs/engine-a-compatibility.md");

like($protocol, qr/^sub ui_protocol_fit_text\b/m, 'shared text fitting exists');
like($protocol, qr/require JawnOS::Domain::UiMusic/, 'UiProtocol loads the Music screen');
like($protocol, qr/require JawnOS::Domain::UiWeather/, 'and the Weather screen');
like($protocol, qr/require JawnOS::Domain::UiStore/, 'and the Store screen');
like($protocol, qr/require JawnOS::Domain::UiActivity/, 'and the Activity screen');
like($protocol, qr/require JawnOS::Domain::UiNotes/, 'and the Notes screen');
like($protocol, qr/require JawnOS::Domain::UiEngines/, 'and the Engines screen');
like($protocol, qr/require JawnOS::Domain::UiPower/, 'and the Power screen');
like($protocol, qr/require JawnOS::Domain::UiVacation/, 'and the Vacation screen');
like($protocol, qr/require JawnOS::Domain::UiClimate/, 'and the Climate screen');
like($protocol, qr/require JawnOS::Domain::UiNetwork/, 'and the Network screen');
like($protocol, qr/require JawnOS::Domain::UiPackages/, 'and the Packages screen');
like($protocol, qr/require JawnOS::Domain::UiClothesline/, 'and the Clothesline screen');
like($protocol, qr/require JawnOS::Domain::UiNotifications/, 'and the Notifications screen');
like($protocol, qr/require JawnOS::Domain::UiPeople/, 'and the People screen');
like($protocol, qr/require JawnOS::Domain::UiTasks/, 'and the Tasks screen');
like($protocol, qr/require JawnOS::Domain::UiStage/, 'and the Stage screen');
like($protocol, qr/require JawnOS::Domain::UiHelp/, 'and the Help screen');
like($protocol, qr/require JawnOS::Domain::UiGames/, 'and the Games screen');
like($protocol, qr/require JawnOS::Domain::UiPhone/, 'and the Phone screen');
like($protocol, qr/require JawnOS::Domain::UiSearch/, 'and the Search screen');
like($protocol, qr/require JawnOS::Domain::UiOffice/, 'and the Office screen');
like($protocol, qr/require JawnOS::Domain::UiDisplay/, 'and the Display screen');
like($protocol, qr/require JawnOS::Domain::UiSound/, 'and the Sound screen');
like($protocol, qr/require JawnOS::Domain::UiEmail/, 'and the Email screen');
like($protocol, qr/require JawnOS::Domain::UiCamera/, 'and the Camera screen');
like($protocol, qr/require JawnOS::Domain::UiHealth/, 'and the Health screen');
like($protocol, qr/require JawnOS::Domain::UiReminders/, 'and the Reminders screen');
like($protocol, qr/require JawnOS::Domain::UiEmbedded/, 'and the Embedded screen');
like($protocol, qr/require JawnOS::Domain::UiCrypto/, 'and the Crypto screen');
like($protocol, qr/require JawnOS::Domain::UiProcesses/, 'and the Process Monitor screen');
like($protocol, qr/require JawnOS::Domain::UiMarket/, 'and the Market screen');
like($protocol, qr/require JawnOS::Domain::UiWarehouse/, 'and the Warehouse screen');
like($protocol, qr/require JawnOS::Domain::UiBudget/, 'and the Accounting screen');
like($protocol, qr/require JawnOS::Domain::UiCards/, 'and the Cards screen');
like($protocol, qr/require JawnOS::Domain::UiScan/, 'and the Scan screen');
like($protocol, qr/require JawnOS::Domain::UiTravel/, 'and the Travel screen');
like($protocol, qr/require JawnOS::Domain::UiInventory/, 'and the Inventory screen');
like($protocol, qr/require JawnOS::Domain::UiFolders/, 'and the Folders screen');
like($protocol, qr/require JawnOS::Domain::UiChat/, 'and the Chat screen');
like($protocol, qr/require JawnOS::Domain::UiMeasures/, 'and the Measures screen');
like($music, qr/app => 'music'/, 'Music registers its protocol screen');
like($weather, qr/app => 'weather'/, 'Weather registers its protocol screen');
like($store, qr/app => 'store'/, 'Store registers its protocol screen');
like($activity, qr/app => 'activity'/, 'Activity registers its protocol screen');
like($notes, qr/app => 'notes'/, 'Notes registers its protocol screen');
like($engines, qr/app => 'engines'/, 'Engines registers its protocol screen');
like($power, qr/app => 'power'/, 'Power registers its protocol screen');
like($vacation, qr/app => 'vacation'/, 'Vacation registers its protocol screen');
like($climate, qr/app => 'climate'/, 'Climate registers its protocol screen');
like($network, qr/app => 'network'/, 'Network registers its protocol screen');
like($packages, qr/app => 'packages'/, 'Packages registers its protocol screen');
like($clothesline, qr/app => 'clothesline'/, 'Clothesline registers its protocol screen');
like($notifications, qr/app => 'notifications'/, 'Notifications registers its protocol screen');
like($people, qr/app => 'people'/, 'People registers its protocol screen');
like($tasks, qr/app => 'tasks'/, 'Tasks registers its protocol screen');
like($stage, qr/app => 'stage'/, 'Stage registers its protocol screen');
like($help, qr/app => 'help'/, 'Help registers its protocol screen');
like($games, qr/app => 'games'/, 'Games registers its protocol screen');
like($phone, qr/app => 'phone'/, 'Phone registers its protocol screen');
like($search, qr/app => 'search'/, 'Search registers its protocol screen');
like($office, qr/app => 'office_app'/, 'Office registers its protocol screen');
like($display, qr/app => 'display'/, 'Display registers its protocol screen');
like($sound, qr/app => 'sound'/, 'Sound registers its protocol screen');
like($email, qr/app => 'email'/, 'Email registers its protocol screen');
like($camera, qr/app => 'camera'/, 'Camera registers its protocol screen');
like($health, qr/app => 'health'/, 'Health registers its protocol screen');
like($reminders, qr/app => 'reminders'/, 'Reminders registers its protocol screen');
like($embedded, qr/app => 'embedded'/, 'Embedded registers its protocol screen');
like($crypto, qr/app => 'crypto'/, 'Crypto registers its protocol screen');
like($processes, qr/app => 'process_monitor'/, 'Process Monitor registers its protocol screen');
like($market, qr/app => 'market'/, 'Market registers its protocol screen');
like($warehouse, qr/app => 'warehouse'/, 'Warehouse registers its protocol screen');
like($budget, qr/app => 'budget'/, 'Accounting registers its protocol screen');
like($cards, qr/app => 'cards'/, 'Cards registers its protocol screen');
like($scan, qr/app => 'scan'/, 'Scan registers its protocol screen');
like($travel, qr/app => 'travel'/, 'Travel registers its protocol screen');
like($inventory, qr/app => 'inventory'/, 'Inventory registers its protocol screen');
like($folders, qr/app => 'folders'/, 'Folders registers its protocol screen');
like($chat, qr/app => 'chat'/, 'Chat registers its protocol screen');
like($measures, qr/app => 'measures'/, 'Measures registers its protocol screen');
like($loader, qr/JawnOS::Domain::UiMusic/, 'the loader maps the Music helpers');
like($loader, qr/JawnOS::Domain::UiWeather/, 'the loader maps the Weather helpers');
like($loader, qr/JawnOS::Domain::UiStore/, 'the loader maps the Store helpers');
like($loader, qr/JawnOS::Domain::UiActivity/, 'the loader maps the Activity helpers');
like($loader, qr/JawnOS::Domain::UiNotes/, 'the loader maps the Notes helpers');
like($loader, qr/JawnOS::Domain::UiEngines/, 'the loader maps the Engines helpers');
like($loader, qr/JawnOS::Domain::UiPower/, 'the loader maps the Power helpers');
like($loader, qr/JawnOS::Domain::UiVacation/, 'the loader maps the Vacation helpers');
like($loader, qr/JawnOS::Domain::UiClimate/, 'the loader maps the Climate helpers');
like($loader, qr/JawnOS::Domain::UiNetwork/, 'the loader maps the Network helpers');
like($loader, qr/JawnOS::Domain::UiPackages/, 'the loader maps the Packages helpers');
like($loader, qr/JawnOS::Domain::UiClothesline/, 'the loader maps the Clothesline helpers');
like($loader, qr/JawnOS::Domain::UiNotifications/, 'the loader maps the Notifications helpers');
like($loader, qr/JawnOS::Domain::UiPeople/, 'the loader maps the People helpers');
like($loader, qr/JawnOS::Domain::UiTasks/, 'the loader maps the Tasks helpers');
like($loader, qr/JawnOS::Domain::UiStage/, 'the loader maps the Stage helpers');
like($loader, qr/JawnOS::Domain::UiHelp/, 'the loader maps the Help helpers');
like($loader, qr/JawnOS::Domain::UiGames/, 'the loader maps the Games helpers');
like($loader, qr/JawnOS::Domain::UiPhone/, 'the loader maps the Phone helpers');
like($loader, qr/JawnOS::Domain::UiSearch/, 'the loader maps the Search helpers');
like($loader, qr/JawnOS::Domain::UiOffice/, 'the loader maps the Office helpers');
like($loader, qr/JawnOS::Domain::UiDisplay/, 'the loader maps the Display helpers');
like($loader, qr/JawnOS::Domain::UiSound/, 'the loader maps the Sound helpers');
like($loader, qr/JawnOS::Domain::UiEmail/, 'the loader maps the Email helpers');
like($loader, qr/JawnOS::Domain::UiCamera/, 'the loader maps the Camera helpers');
like($loader, qr/JawnOS::Domain::UiHealth/, 'the loader maps the Health helpers');
like($loader, qr/JawnOS::Domain::UiReminders/, 'the loader maps the Reminders helpers');
like($loader, qr/JawnOS::Domain::UiEmbedded/, 'the loader maps the Embedded helpers');
like($loader, qr/JawnOS::Domain::UiCrypto/, 'the loader maps the Crypto helpers');
like($loader, qr/JawnOS::Domain::UiProcesses/, 'the loader maps the Process Monitor helpers');
like($loader, qr/JawnOS::Domain::UiMarket/, 'the loader maps the Market helpers');
like($loader, qr/JawnOS::Domain::UiWarehouse/, 'the loader maps the Warehouse helpers');
like($loader, qr/JawnOS::Domain::UiBudget/, 'the loader maps the Accounting helpers');
like($loader, qr/JawnOS::Domain::UiCards/, 'the loader maps the Cards helpers');
like($loader, qr/JawnOS::Domain::UiScan/, 'the loader maps the Scan helpers');
like($loader, qr/JawnOS::Domain::UiTravel/, 'the loader maps the Travel helpers');
like($loader, qr/JawnOS::Domain::UiInventory/, 'the loader maps the Inventory helpers');
like($loader, qr/JawnOS::Domain::UiFolders/, 'the loader maps the Folders helpers');
like($loader, qr/JawnOS::Domain::UiChat/, 'the loader maps the Chat helpers');
like($loader, qr/JawnOS::Domain::UiMeasures/, 'the loader maps the Measures helpers');
like($loader, qr/travel_place_list travel_trip_list/, 'and the public travel readers');
like($loader, qr/inventory_app_overview/, 'and the inventory overview reader');
like($loader, qr/chat_conversation_list/, 'and the chat conversation reader');
like($loader, qr/folders_home_listing/, 'and the folders home listing reader');

ok(subs::ui_protocol_known('music'), 'Music is a known protocol screen');
ok(subs::ui_protocol_known('weather'), 'Weather is a known protocol screen');
ok(subs::ui_protocol_known('store'), 'Store is a known protocol screen');
ok(subs::ui_protocol_known('activity'), 'Activity is a known protocol screen');
ok(subs::ui_protocol_known('notes'), 'Notes is a known protocol screen');
ok(subs::ui_protocol_known('engines'), 'Engines is a known protocol screen');
ok(subs::ui_protocol_known('power'), 'Power is a known protocol screen');
ok(subs::ui_protocol_known('vacation'), 'Vacation is a known protocol screen');
ok(subs::ui_protocol_known('climate'), 'Climate is a known protocol screen');
ok(subs::ui_protocol_known('network'), 'Network is a known protocol screen');
ok(subs::ui_protocol_known('packages'), 'Packages is a known protocol screen');
ok(subs::ui_protocol_known('clothesline'), 'Clothesline is a known protocol screen');
ok(subs::ui_protocol_known('notifications'), 'Notifications is a known protocol screen');
ok(subs::ui_protocol_known('people'), 'People is a known protocol screen');
ok(subs::ui_protocol_known('tasks'), 'Tasks is a known protocol screen');
ok(subs::ui_protocol_known('stage'), 'Stage is a known protocol screen');
ok(subs::ui_protocol_known('help'), 'Help is a known protocol screen');
ok(subs::ui_protocol_known('games'), 'Games is a known protocol screen');
ok(subs::ui_protocol_known('phone'), 'Phone is a known protocol screen');
ok(subs::ui_protocol_known('search'), 'Search is a known protocol screen');
ok(subs::ui_protocol_known('office_app'), 'Office is a known protocol screen');
ok(subs::ui_protocol_known('display'), 'Display is a known protocol screen');
ok(subs::ui_protocol_known('sound'), 'Sound is a known protocol screen');
ok(subs::ui_protocol_known('email'), 'Email is a known protocol screen');
ok(subs::ui_protocol_known('camera'), 'Camera is a known protocol screen');
ok(subs::ui_protocol_known('health'), 'Health is a known protocol screen');
ok(subs::ui_protocol_known('reminders'), 'Reminders is a known protocol screen');
ok(subs::ui_protocol_known('embedded'), 'Embedded is a known protocol screen');
ok(subs::ui_protocol_known('crypto'), 'Crypto is a known protocol screen');
ok(subs::ui_protocol_known('process_monitor'), 'Process Monitor is a known protocol screen');
ok(subs::ui_protocol_known('market'), 'Market is a known protocol screen');
ok(subs::ui_protocol_known('warehouse'), 'Warehouse is a known protocol screen');
ok(subs::ui_protocol_known('budget'), 'Accounting is a known protocol screen');
ok(subs::ui_protocol_known('cards'), 'Cards is a known protocol screen');
ok(subs::ui_protocol_known('scan'), 'Scan is a known protocol screen');
ok(subs::ui_protocol_known('travel'), 'Travel is a known protocol screen');
ok(subs::ui_protocol_known('inventory'), 'Inventory is a known protocol screen');
ok(subs::ui_protocol_known('folders'), 'Folders is a known protocol screen');
ok(subs::ui_protocol_known('chat'), 'Chat is a known protocol screen');
ok(subs::ui_protocol_known('measures'), 'Measures is a known protocol screen');
ok(!subs::ui_protocol_local('music'), 'Music reads the live Manager state');
ok(!subs::ui_protocol_local('weather'), 'Weather reads the live Manager state');
ok(!subs::ui_protocol_local('store'), 'Store reads the live Manager state');
ok(!subs::ui_protocol_local('activity'), 'Activity reads the live Manager state');
ok(!subs::ui_protocol_local('notes'), 'Notes reads the live Manager state');
ok(!subs::ui_protocol_local('engines'), 'Engines reads the live Manager state');
ok(!subs::ui_protocol_local('power'), 'Power reads the live Manager state');
ok(!subs::ui_protocol_local('vacation'), 'Vacation reads the live Manager state');
ok(!subs::ui_protocol_local('climate'), 'Climate reads the live Manager state');
ok(!subs::ui_protocol_local('network'), 'Network reads the live Manager state');
ok(!subs::ui_protocol_local('packages'), 'Packages reads the live Manager state');
ok(!subs::ui_protocol_local('clothesline'), 'Clothesline reads the live Manager state');
ok(!subs::ui_protocol_local('notifications'), 'Notifications reads the live Manager state');
ok(!subs::ui_protocol_local('people'), 'People reads the live Manager state');
ok(!subs::ui_protocol_local('tasks'), 'Tasks reads the live Manager state');
ok(!subs::ui_protocol_local('stage'), 'Stage reads the live Manager state');
ok(!subs::ui_protocol_local('help'), 'Help reads the live Manager state');
ok(!subs::ui_protocol_local('games'), 'Games reads the live Manager state');
ok(!subs::ui_protocol_local('phone'), 'Phone reads the live Manager state');
ok(!subs::ui_protocol_local('search'), 'Search reads the live Manager state');
ok(!subs::ui_protocol_local('office_app'), 'Office reads the live Manager state');
ok(!subs::ui_protocol_local('display'), 'Display reads the live Manager state');
ok(!subs::ui_protocol_local('sound'), 'Sound reads the live Manager state');
ok(!subs::ui_protocol_local('email'), 'Email reads the live Manager state');
ok(!subs::ui_protocol_local('camera'), 'Camera reads the live Manager state');
ok(!subs::ui_protocol_local('health'), 'Health reads the live Manager state');
ok(!subs::ui_protocol_local('reminders'), 'Reminders reads the live Manager state');
ok(!subs::ui_protocol_local('embedded'), 'Embedded reads the live Manager state');
ok(!subs::ui_protocol_local('crypto'), 'Crypto reads the live Manager state');
ok(!subs::ui_protocol_local('process_monitor'), 'Process Monitor reads the live Manager state');
ok(!subs::ui_protocol_local('market'), 'Market reads the live Manager state');
ok(!subs::ui_protocol_local('warehouse'), 'Warehouse reads the live Manager state');
ok(!subs::ui_protocol_local('budget'), 'Accounting reads the live Manager state');
ok(!subs::ui_protocol_local('cards'), 'Cards reads the live Manager state');
ok(!subs::ui_protocol_local('scan'), 'Scan reads the live Manager state');
ok(!subs::ui_protocol_local('travel'), 'Travel reads the live Manager state');
ok(!subs::ui_protocol_local('inventory'), 'Inventory reads the live Manager state');
ok(!subs::ui_protocol_local('folders'), 'Folders reads the live Manager state');
ok(!subs::ui_protocol_local('chat'), 'Chat reads the live Manager state');
ok(!subs::ui_protocol_local('measures'), 'Measures reads the live Manager state');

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

my $engines_state = {
	engines => [
		{ name => 'Audio', state => 'running', running => 1, stale => 0, pid => 4242, restarts => 0, error => '' },
		{ name => 'Video', state => 'stopped', running => 0, stale => 0, pid => undef, restarts => 2, error => 'exit 1' },
	],
	scroll => 0,
};
my $engines_ui = subs::ui_protocol_state('engines', 480, 320, $engines_state, 1);
my %engines_item = map { ($_->{'id'} // '') => $_ } @{ $engines_ui->{'items'} || [] };
is($engines_item{'title'}{'text'}, 'Engines', 'the Engines screen has its title');
is($engines_item{'count'}{'text'}, '2 engines', 'and the engine count');
is($engines_item{'engines'}{'role'}, 'list', 'with a scrollable engine list');
like($engines_item{'engine_0'}{'text'}, qr/^Audio - running \(pid 4242\)$/, 'the audio engine row shows running and pid');
like($engines_item{'engine_1'}{'text'}, qr/^Video - stopped.*2 restarts$/, 'the video engine row shows stopped and restarts');
is($engines_item{'refresh'}{'action'}, 'engines.refresh', 'Refresh re-reads the engines');
my $engines_refresh = subs::ui_protocol_action('engines',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'engines.refresh' });
ok($engines_refresh->{'handled'} && $engines_refresh->{'force'}, 'engines refresh asks for a fresh state');
my $engines_scroll = subs::ui_protocol_action('engines',
	{ type => 'action', kind => 'scroll', target => 'engines', value => '24' });
ok($engines_scroll->{'handled'}, 'scrolling the engine list is handled');
my $empty_engines = subs::ui_protocol_state('engines', 480, 320, { engines => [] }, 2);
my %empty_engines_item = map { ($_->{'id'} // '') => $_ } @{ $empty_engines->{'items'} || [] };
is($empty_engines_item{'count'}{'text'}, 'No engines', 'an empty engine panel says so');
like($empty_engines_item{'empty'}{'text'}, qr/No engines/, 'with a placeholder line');
{
	no warnings 'once';
	local *subs::engine_status_report = sub { return [
		{ name => 'Audio', kind => 'audio', present => 1, running => 1, stale => 1, pid => 7, restarts => 1, last_error => '' },
		{ name => 'Video', kind => 'video', present => 0, running => 0, stale => 0 },
	]; };
	my $live = subs::ui_protocol_state('engines', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 engines', 'the Engines source reads engine_status_report');
	like($live_item{'engine_0'}{'text'}, qr/^Audio - stale.*pid 7/, 'and marks a stale running engine');
	like($live_item{'engine_1'}{'text'}, qr/^Video - no status/, 'and shows a missing status file');
}

my $power_state = { present => 1, ac => 1, percentage => 87, status => 'charging',
	voltage => 4.12, temperature => 31.5, charge_eta => 1800, estimated => 0 };
my $power_ui = subs::ui_protocol_state('power', 480, 320, $power_state, 1);
my %power_item = map { ($_->{'id'} // '') => $_ } @{ $power_ui->{'items'} || [] };
is($power_item{'title'}{'text'}, 'Power', 'the Power screen has its title');
is($power_item{'percentage'}{'text'}, '87%', 'and the battery percentage');
is($power_item{'state'}{'text'}, 'Charging', 'and the charging state');
like($power_item{'detail_0'}{'text'}, qr/AC online: yes/, 'and the AC line');
like($power_item{'detail_1'}{'text'}, qr/4\.12 V/, 'and the voltage');
like($power_item{'detail_2'}{'text'}, qr/31\.5 C/, 'and the temperature');
like($power_item{'detail_3'}{'text'}, qr/Ready in 30m/, 'and the charge estimate');
is($power_item{'refresh'}{'action'}, 'power.refresh', 'Refresh re-reads the battery');
my $power_refresh = subs::ui_protocol_action('power',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'power.refresh' });
ok($power_refresh->{'handled'} && $power_refresh->{'force'}, 'power refresh asks for a fresh state');
my $no_power = subs::ui_protocol_state('power', 480, 320, { present => 0 }, 2);
my %no_power_item = map { ($_->{'id'} // '') => $_ } @{ $no_power->{'items'} || [] };
is($no_power_item{'percentage'}{'text'}, '--', 'a device without a battery shows --');
is($no_power_item{'state'}{'text'}, 'No battery', 'and says No battery');
{
	no warnings 'once';
	local *subs::power_battery_read = sub { return { present => 1, percentage => 42, status => 'discharging',
		ac => 0, voltage => 3.9, temperature => 30, discharge_eta => 7200 }; };
	my $live = subs::ui_protocol_state('power', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'percentage'}{'text'}, '42%', 'the Power source reads power_battery_read');
	is($live_item{'state'}{'text'}, 'Discharging', 'and its discharging state');
	like($live_item{'detail_0'}{'text'}, qr/AC online: no/, 'and the AC line');
}

my $vacation_state = {
	active => 1,
	current => { uuid => 'v1', from => '2026-12-24', to => '2026-12-28', state => 'accepted' },
	periods => [
		{ uuid => 'v1', from => '2026-12-24', to => '2026-12-28', state => 'accepted' },
		{ uuid => 'v2', from => '2027-01-10', to => '2027-01-12', state => 'proposed' },
	],
	scroll => 0,
};
my $vacation_ui = subs::ui_protocol_state('vacation', 480, 320, $vacation_state, 1);
my %vacation_item = map { ($_->{'id'} // '') => $_ } @{ $vacation_ui->{'items'} || [] };
is($vacation_item{'title'}{'text'}, 'Vacation', 'the Vacation screen has its title');
like($vacation_item{'status'}{'text'}, qr/^On vacation.*2026-12-24 - 2026-12-28/, 'and the active vacation range');
is($vacation_item{'count'}{'text'}, '2 periods', 'and the period count');
is($vacation_item{'periods'}{'role'}, 'list', 'with a scrollable period list');
is($vacation_item{'period_0'}{'text'}, '2026-12-24 - 2026-12-28 (accepted)', 'and a row per period');
is($vacation_item{'period_1'}{'text'}, '2027-01-10 - 2027-01-12 (proposed)', 'and the proposed period');
is($vacation_item{'refresh'}{'action'}, 'vacation.refresh', 'Refresh re-reads vacation state');
my $vacation_scroll = subs::ui_protocol_action('vacation',
	{ type => 'action', kind => 'scroll', target => 'periods', value => '24' });
ok($vacation_scroll->{'handled'}, 'scrolling the period list is handled');
my $vacation_refresh = subs::ui_protocol_action('vacation',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'vacation.refresh' });
ok($vacation_refresh->{'handled'} && $vacation_refresh->{'force'}, 'vacation refresh asks for a fresh state');
my $idle_vacation = subs::ui_protocol_state('vacation', 480, 320, { active => 0, periods => [] }, 2);
my %idle_vacation_item = map { ($_->{'id'} // '') => $_ } @{ $idle_vacation->{'items'} || [] };
is($idle_vacation_item{'status'}{'text'}, 'Not on vacation', 'an inactive vacation says so');
is($idle_vacation_item{'count'}{'text'}, 'No vacation periods', 'with an empty period count');
{
	no warnings 'once';
	local *subs::vacation_status = sub { return {
		active => 0,
		periods => [ { uuid => 'p1', from => 1766539200000, to => 1766884800000, state => 'accepted' } ],
	}; };
	local *subs::clock_zone_house = sub { return 'UTC' };
	my $live = subs::ui_protocol_state('vacation', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 period', 'the Vacation source reads vacation_status');
	like($live_item{'period_0'}{'text'}, qr/^\d{4}-\d{2}-\d{2} - \d{4}-\d{2}-\d{2} \(accepted\)$/, 'and formats a numeric period range');
}

my $climate_state = {
	configured => 'kitchen',
	rooms => [
		{ key => 'kitchen', label => 'Kitchen', temperature => 21.5, humidity => 45, unit => 'C' },
		{ key => 'living_room', label => 'Living room', temperature => 19, humidity => 52, unit => 'C' },
	],
	scroll => 0,
};
my $climate_ui = subs::ui_protocol_state('climate', 480, 320, $climate_state, 1);
my %climate_item = map { ($_->{'id'} // '') => $_ } @{ $climate_ui->{'items'} || [] };
is($climate_item{'title'}{'text'}, 'Climate', 'the Climate screen has its title');
is($climate_item{'count'}{'text'}, '2 rooms', 'and the room count');
like($climate_item{'configured'}{'text'}, qr/Phone room: Kitchen/, 'and the configured phone room');
is($climate_item{'rooms'}{'role'}, 'list', 'with a scrollable room list');
like($climate_item{'room_0'}{'text'}, qr/^Kitchen - 21\.5 C.*45% humidity/, 'and a row per room');
like($climate_item{'room_1'}{'text'}, qr/^Living room - 19\.0 C.*52% humidity/, 'and the second room');
is($climate_item{'refresh'}{'action'}, 'climate.refresh', 'Refresh re-reads the rooms');
my $climate_scroll = subs::ui_protocol_action('climate',
	{ type => 'action', kind => 'scroll', target => 'rooms', value => '24' });
ok($climate_scroll->{'handled'}, 'scrolling the room list is handled');
my $climate_refresh = subs::ui_protocol_action('climate',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'climate.refresh' });
ok($climate_refresh->{'handled'} && $climate_refresh->{'force'}, 'climate refresh asks for a fresh state');
my $empty_climate = subs::ui_protocol_state('climate', 480, 320, { rooms => [] }, 2);
my %empty_climate_item = map { ($_->{'id'} // '') => $_ } @{ $empty_climate->{'items'} || [] };
is($empty_climate_item{'count'}{'text'}, 'No room readings', 'an empty climate panel says so');
{
	no warnings 'once';
	local *subs::_errand_state_read = sub { return { rooms => {
		kitchen => { temperature => 22, humidity => 40, unit => 'C' },
		living_room => { temperature => 19.5, humidity => 50, unit => 'C' },
	} }; };
	local *subs::sensor_house_room_read = sub { return 'living_room' };
	my $live = subs::ui_protocol_state('climate', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 rooms', 'the Climate source reads the room climate document');
	like($live_item{'configured'}{'text'}, qr/Phone room: Living room/, 'and the configured room');
	like($live_item{'room_0'}{'text'}, qr/^Kitchen - 22\.0 C/, 'and a room row');
}

my $network_state = {
	units => [
		{ unit => 'dhcpcd', enabled => 1 },
		{ unit => 'connman', enabled => 0 },
	],
	scroll => 0,
};
my $network_ui = subs::ui_protocol_state('network', 480, 320, $network_state, 1);
my %network_item = map { ($_->{'id'} // '') => $_ } @{ $network_ui->{'items'} || [] };
is($network_item{'title'}{'text'}, 'Network', 'the Network screen has its title');
is($network_item{'count'}{'text'}, '2 units', 'and the unit count');
is($network_item{'units'}{'role'}, 'list', 'with a scrollable unit list');
is($network_item{'unit_0'}{'text'}, 'dhcpcd - enabled', 'and a managed unit row');
is($network_item{'unit_1'}{'text'}, 'connman - disabled', 'and a disabled unit row');
is($network_item{'refresh'}{'action'}, 'network.refresh', 'Refresh re-reads the network units');
my $network_scroll = subs::ui_protocol_action('network',
	{ type => 'action', kind => 'scroll', target => 'units', value => '24' });
ok($network_scroll->{'handled'}, 'scrolling the unit list is handled');
my $network_refresh = subs::ui_protocol_action('network',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'network.refresh' });
ok($network_refresh->{'handled'} && $network_refresh->{'force'}, 'network refresh asks for a fresh state');
my $empty_network = subs::ui_protocol_state('network', 480, 320, { units => [] }, 2);
my %empty_network_item = map { ($_->{'id'} // '') => $_ } @{ $empty_network->{'items'} || [] };
is($empty_network_item{'count'}{'text'}, 'No takeover units', 'an empty network panel says so');
{
	no warnings 'once';
	local *subs::network_takeover_state = sub { return [
		{ unit => 'dhcpcd', enabled => 1 },
		{ unit => 'connman', enabled => 0 },
		{ unit => '', enabled => 1 },
	]; };
	my $live = subs::ui_protocol_state('network', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 units', 'the Network source reads network_takeover_state');
	is($live_item{'unit_0'}{'text'}, 'dhcpcd - enabled', 'and skips nameless units');
}

{
	package FakePeopleRows;
	sub hashes { return $_[0]->{'rows'} }
}

my $packages_state = {
	ok => 1, kind => 'apt', runtime => 'computer', manager => 'apt', manager_version => '2.7.14',
	aur => 'yay', restart_needed => 0,
	managers => [
		{ name => 'apt', label => 'APT', version => '2.7.14', tool => '/usr/bin/apt' },
		{ name => 'flatpak', label => 'Flatpak', version => '1.14.4', tool => '/usr/bin/flatpak' },
	],
	scroll => 0,
};
my $packages_ui = subs::ui_protocol_state('packages', 480, 320, $packages_state, 1);
my %packages_item = map { ($_->{'id'} // '') => $_ } @{ $packages_ui->{'items'} || [] };
is($packages_item{'title'}{'text'}, 'Packages', 'the Packages screen has its title');
is($packages_item{'manager'}{'text'}, 'APT 2.7.14', 'and the primary manager with its version');
is($packages_item{'count'}{'text'}, '2 managers', 'and the manager count');
is($packages_item{'aur'}{'text'}, 'AUR through yay', 'and the AUR helper line');
is($packages_item{'managers'}{'role'}, 'list', 'with a scrollable manager list');
is($packages_item{'manager_0'}{'text'}, 'APT - 2.7.14', 'and a row per manager');
is($packages_item{'manager_1'}{'text'}, 'Flatpak - 1.14.4', 'and the second manager');
is($packages_item{'refresh'}{'action'}, 'packages.refresh', 'Refresh re-reads the packages');
my $packages_scroll = subs::ui_protocol_action('packages',
	{ type => 'action', kind => 'scroll', target => 'managers', value => '24' });
ok($packages_scroll->{'handled'}, 'scrolling the manager list is handled');
my $packages_refresh = subs::ui_protocol_action('packages',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'packages.refresh' });
ok($packages_refresh->{'handled'} && $packages_refresh->{'force'}, 'packages refresh asks for a fresh state');
my $runtime_packages = subs::ui_protocol_state('packages', 480, 320, {
	kind => 'runtime', runtime_note => 'This device runs a prebuilt runtime', runtime_binaries => 42, managers => [],
}, 2);
my %runtime_item = map { ($_->{'id'} // '') => $_ } @{ $runtime_packages->{'items'} || [] };
is($runtime_item{'manager'}{'text'}, 'This runtime', 'a runtime says so on the manager line');
is($runtime_item{'count'}{'text'}, 'Prebuilt runtime', 'and on the count line');
is($runtime_item{'empty'}{'text'}, 'This device runs a prebuilt runtime', 'and shows the runtime note');
my $empty_packages = subs::ui_protocol_state('packages', 480, 320, { kind => 'none', managers => [] }, 3);
my %empty_packages_item = map { ($_->{'id'} // '') => $_ } @{ $empty_packages->{'items'} || [] };
is($empty_packages_item{'count'}{'text'}, 'No package manager', 'a machine with no package manager says so');
is($empty_packages_item{'empty'}{'text'}, 'No package manager', 'with a placeholder line');
{
	no warnings 'once';
	my $seen = 0;
	local *subs::packages_status = sub {
		$seen++;
		return { ok => 1, kind => 'pacman', manager => 'pacman', aur => 'paru',
			backends => [ { name => 'pacman', label => 'Pacman', version => '6.0', tool => '/usr/bin/pacman' } ] };
	};
	my $live = subs::ui_protocol_state('packages', 480, 320, undef, 4);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'manager'}{'text'}, 'Pacman 6.0', 'the Packages source reads packages_status');
	is($live_item{'count'}{'text'}, '1 manager', 'and counts the detected managers');
	ok($seen > 0, 'through packages_status');
}

my $clothesline_state = {
	ok => 1,
	status => 'Hangs on 1 day through 2026-12-31, 3pm to 6pm',
	hidden => 0,
	schedules => [
		{ index => 0, say => 'every Thursday from 3pm to 6pm', plans => 'Every Thursday', hours => '3pm to 6pm', count => 1, first => '2026-12-31', last => '2026-12-31', next => ['2026-12-31'] },
	],
	scroll => 0,
};
my $clothesline_ui = subs::ui_protocol_state('clothesline', 480, 320, $clothesline_state, 1);
my %clothesline_item = map { ($_->{'id'} // '') => $_ } @{ $clothesline_ui->{'items'} || [] };
is($clothesline_item{'title'}{'text'}, 'Clothesline', 'the Clothesline screen has its title');
is($clothesline_item{'count'}{'text'}, '1 schedule', 'and the schedule count');
is($clothesline_item{'visibility'}{'text'}, 'Shown on the clothesline', 'and its visibility');
is($clothesline_item{'status'}{'text'}, 'Hangs on 1 day through 2026-12-31, 3pm to 6pm', 'and the schedule status');
is($clothesline_item{'schedules'}{'role'}, 'list', 'with a scrollable schedule list');
like($clothesline_item{'schedule_0'}{'text'}, qr/^every Thursday from 3pm to 6pm - Every Thursday - 2026-12-31$/, 'and a row per schedule');
is($clothesline_item{'refresh'}{'action'}, 'clothesline.refresh', 'Refresh re-reads the clothesline');
my $clothesline_scroll = subs::ui_protocol_action('clothesline',
	{ type => 'action', kind => 'scroll', target => 'schedules', value => '24' });
ok($clothesline_scroll->{'handled'}, 'scrolling the schedule list is handled');
my $clothesline_refresh = subs::ui_protocol_action('clothesline',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'clothesline.refresh' });
ok($clothesline_refresh->{'handled'} && $clothesline_refresh->{'force'}, 'clothesline refresh asks for a fresh state');
my $hidden_clothesline = subs::ui_protocol_state('clothesline', 480, 320, { hidden => 1, schedules => [] }, 2);
my %hidden_clothesline_item = map { ($_->{'id'} // '') => $_ } @{ $hidden_clothesline->{'items'} || [] };
is($hidden_clothesline_item{'visibility'}{'text'}, 'Hidden from the clothesline', 'a hidden hang says so');
is($hidden_clothesline_item{'count'}{'text'}, 'No schedules', 'and an empty clothesline has no schedules');
is($hidden_clothesline_item{'empty'}{'text'}, 'No schedules', 'with a placeholder line');
{
	no warnings 'once';
	local *subs::clothesline_app_setting = sub { return '{"hidden":1,"anticipatory":"exclude"}'; };
	local *subs::clothesline_schedule_status = sub { return 'Hangs on 1 day'; };
	local *subs::clothesline_schedule_cards = sub {
		return [ { index => 0, text => 'every Friday', plans => 'Every Friday', next => ['2026-12-25'] } ];
	};
	%subs::UI_PROTOCOL_CLOTHESLINE_VIEW = (scroll => 0, scroll_max => 0);
	my $live = subs::ui_protocol_state('clothesline', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 schedule', 'the Clothesline source reads its stored schedules');
	is($live_item{'visibility'}{'text'}, 'Hidden from the clothesline', 'and the hidden setting');
	is($live_item{'status'}{'text'}, 'Hangs on 1 day', 'and the schedule status');
	like($live_item{'schedule_0'}{'text'}, qr/^every Friday - Every Friday - 2026-12-25$/, 'and formats a schedule row');
}

my $notifications_state = {
	now => 1798142000000,
	notifications => [
		{ title => 'Music', message => 'Now playing Song', app => 'music', timestamp => 1798140000000 },
		{ title => 'Door', message => 'Front door opened', app => 'house', timestamp => 1798141960000 },
	],
	scroll => 0,
};
my $notifications_ui = subs::ui_protocol_state('notifications', 480, 320, $notifications_state, 1);
my %notifications_item = map { ($_->{'id'} // '') => $_ } @{ $notifications_ui->{'items'} || [] };
is($notifications_item{'title'}{'text'}, 'Notifications', 'the Notifications screen has its title');
is($notifications_item{'count'}{'text'}, '2 notifications', 'and the notification count');
is($notifications_item{'notifications'}{'role'}, 'list', 'with a scrollable notification list');
is($notifications_item{'notification_0'}{'text'}, 'Music - Now playing Song - 33 min ago', 'and a row per notice with a relative time');
is($notifications_item{'notification_1'}{'text'}, 'Door - Front door opened - just now', 'and a recent notice says just now');
is($notifications_item{'refresh'}{'action'}, 'notifications.refresh', 'Refresh re-reads the notices');
my $notifications_scroll = subs::ui_protocol_action('notifications',
	{ type => 'action', kind => 'scroll', target => 'notifications', value => '24' });
ok($notifications_scroll->{'handled'}, 'scrolling the notification list is handled');
my $notifications_refresh = subs::ui_protocol_action('notifications',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'notifications.refresh' });
ok($notifications_refresh->{'handled'} && $notifications_refresh->{'force'}, 'notifications refresh asks for a fresh state');
my $empty_notifications = subs::ui_protocol_state('notifications', 480, 320, { notifications => [] }, 2);
my %empty_notifications_item = map { ($_->{'id'} // '') => $_ } @{ $empty_notifications->{'items'} || [] };
is($empty_notifications_item{'count'}{'text'}, 'No notifications', 'an empty notification list says so');
is($empty_notifications_item{'empty'}{'text'}, 'No notifications', 'with a placeholder line');
{
	no warnings 'once';
	local *Manager::notification_grabber = sub {
		return { list => [ { title => 'Call', message => 'Missed call', app => 'phone', timestamp => '0' } ] };
	};
	my $live = subs::ui_protocol_state('notifications', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 notification', 'the Notifications source reads notification_grabber');
	is($live_item{'notification_0'}{'text'}, 'Call - Missed call', 'and shows a notice without a timestamp');
}

my $people_state = {
	people => [
		{ uuid => 'p1', app => 'ada_lovelace', name => 'Ada Lovelace', relationship => 'friend' },
		{ uuid => 'p2', app => 'bob', name => 'Bob', relationship => '' },
	],
	scroll => 0,
};
my $people_ui = subs::ui_protocol_state('people', 480, 320, $people_state, 1);
my %people_item = map { ($_->{'id'} // '') => $_ } @{ $people_ui->{'items'} || [] };
is($people_item{'title'}{'text'}, 'People', 'the People screen has its title');
is($people_item{'count'}{'text'}, '2 people', 'and the people count');
is($people_item{'people'}{'role'}, 'list', 'with a scrollable people list');
is($people_item{'person_0'}{'text'}, 'Ada Lovelace - friend', 'and a person row with their relationship');
is($people_item{'person_1'}{'text'}, 'Bob', 'and a person with no relationship');
is($people_item{'refresh'}{'action'}, 'people.refresh', 'Refresh re-reads the people');
my $people_scroll = subs::ui_protocol_action('people',
	{ type => 'action', kind => 'scroll', target => 'people', value => '24' });
ok($people_scroll->{'handled'}, 'scrolling the people list is handled');
my $people_refresh = subs::ui_protocol_action('people',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'people.refresh' });
ok($people_refresh->{'handled'} && $people_refresh->{'force'}, 'people refresh asks for a fresh state');
my $empty_people = subs::ui_protocol_state('people', 480, 320, { people => [] }, 2);
my %empty_people_item = map { ($_->{'id'} // '') => $_ } @{ $empty_people->{'items'} || [] };
is($empty_people_item{'count'}{'text'}, 'No people', 'an empty people list says so');
is($empty_people_item{'empty'}{'text'}, 'No people', 'with a placeholder line');
{
	no warnings 'once';
	local *subs::people_index = sub { return { person_apps => ['ada_lovelace', 'bob', 'house_hold'] } };
	local *subs::db_select = sub {
		return bless { rows => [
			{ app => 'ada_lovelace', name => 'Ada Lovelace' },
			{ app => 'bob', name => '' },
			{ app => 'house_hold', name => 'House Hold' },
			{ app => 'other', name => 'Other' },
		] }, 'FakePeopleRows';
	};
	local *subs::self_identity = sub { return { app => 'me', aliases => ['House Hold'] } };
	local *subs::format_name = sub { return 'Formatted Bob'; };
	local *subs::person_relationship_value = sub { return $_[0] eq 'ada_lovelace' ? 'friend' : '' };
	my $live = subs::ui_protocol_state('people', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 people', 'the People source reads people_index and active rows');
	is($live_item{'person_0'}{'text'}, 'Ada Lovelace - friend', 'and skips non-person and self-alias rows');
	is($live_item{'person_1'}{'text'}, 'Formatted Bob', 'and formats a nameless person by app');
}

my $tasks_state = {
	tasks => [
		{ uuid => 't1', name => 'Buy milk', status => 'off' },
		{ uuid => 't2', name => 'Pay rent', status => 'on' },
		{ uuid => 't3', name => 'Call plumber', status => 'expired' },
	],
	scroll => 0,
};
my $tasks_ui = subs::ui_protocol_state('tasks', 480, 320, $tasks_state, 1);
my %tasks_item = map { ($_->{'id'} // '') => $_ } @{ $tasks_ui->{'items'} || [] };
is($tasks_item{'title'}{'text'}, 'Tasks', 'the Tasks screen has its title');
is($tasks_item{'count'}{'text'}, '3 tasks', 'and the task count');
is($tasks_item{'tasks'}{'role'}, 'list', 'with a scrollable task list');
is($tasks_item{'task_0'}{'text'}, 'Buy milk', 'and an open task row');
is($tasks_item{'task_1'}{'text'}, 'Pay rent (done)', 'and a done task row');
is($tasks_item{'task_2'}{'text'}, 'Call plumber (expired)', 'and an expired task row');
is($tasks_item{'refresh'}{'action'}, 'tasks.refresh', 'Refresh re-reads the tasks');
my $tasks_scroll = subs::ui_protocol_action('tasks',
	{ type => 'action', kind => 'scroll', target => 'tasks', value => '24' });
ok($tasks_scroll->{'handled'}, 'scrolling the task list is handled');
my $tasks_refresh = subs::ui_protocol_action('tasks',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'tasks.refresh' });
ok($tasks_refresh->{'handled'} && $tasks_refresh->{'force'}, 'tasks refresh asks for a fresh state');
my $empty_tasks = subs::ui_protocol_state('tasks', 480, 320, { tasks => [] }, 2);
my %empty_tasks_item = map { ($_->{'id'} // '') => $_ } @{ $empty_tasks->{'items'} || [] };
is($empty_tasks_item{'count'}{'text'}, 'No tasks', 'an empty task list says so');
is($empty_tasks_item{'empty'}{'text'}, 'No tasks', 'with a placeholder line');
{
	no warnings 'once';
	local *subs::setting_grabber = sub {
		return '[{"uuid":"r1","task":"buy milk","completed":"off"},{"uuid":"new","task":"New task","completed":"off"},{"uuid":"r2","task":"pay_rent","completed":"on"},{"uuid":"r3","task":"expired_task","expired":1}]';
	};
	local *subs::format_name = sub { my $name = shift; $name =~ s/_/ /g; return $name; };
	my $live = subs::ui_protocol_state('tasks', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '3 tasks', 'the Tasks source reads settings.tasks');
	is($live_item{'task_0'}{'text'}, 'buy milk', 'and skips the new placeholder row');
	is($live_item{'task_1'}{'text'}, 'pay rent (done)', 'and marks a done task');
	is($live_item{'task_2'}{'text'}, 'expired task (expired)', 'and marks an expired task');
}

{
	require JawnOS::Stage::Store;
	require JawnOS::Stage::Devices;
}

my $stage_state = {
	scenes => [
		{ name => 'Watch Movie', room => 'living room', mode => 'movie', kind => 'home' },
		{ name => 'party', room => 'living room', mode => 'party', kind => 'home' },
	],
	devices => 2,
	scroll => 0,
};
my $stage_ui = subs::ui_protocol_state('stage', 480, 320, $stage_state, 1);
my %stage_item = map { ($_->{'id'} // '') => $_ } @{ $stage_ui->{'items'} || [] };
is($stage_item{'title'}{'text'}, 'Stage', 'the Stage screen has its title');
is($stage_item{'count'}{'text'}, '2 scenes', 'and the scene count');
is($stage_item{'devices'}{'text'}, '2 devices', 'and the device count');
is($stage_item{'scenes'}{'role'}, 'list', 'with a scrollable scene list');
is($stage_item{'scene_0'}{'text'}, 'Watch Movie - living room (movie)', 'and a scene row with room and mode');
is($stage_item{'scene_1'}{'text'}, 'Party - living room (party)', 'and a formatted second scene');
is($stage_item{'refresh'}{'action'}, 'stage.refresh', 'Refresh re-reads the stage');
my $stage_scroll = subs::ui_protocol_action('stage',
	{ type => 'action', kind => 'scroll', target => 'scenes', value => '24' });
ok($stage_scroll->{'handled'}, 'scrolling the scene list is handled');
my $stage_refresh = subs::ui_protocol_action('stage',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'stage.refresh' });
ok($stage_refresh->{'handled'} && $stage_refresh->{'force'}, 'stage refresh asks for a fresh state');
my $empty_stage = subs::ui_protocol_state('stage', 480, 320, { scenes => [], devices => 0 }, 2);
my %empty_stage_item = map { ($_->{'id'} // '') => $_ } @{ $empty_stage->{'items'} || [] };
is($empty_stage_item{'count'}{'text'}, 'No scenes', 'an empty stage says so');
is($empty_stage_item{'devices'}{'text'}, 'No devices', 'and shows no devices');
is($empty_stage_item{'empty'}{'text'}, 'No scenes', 'with a placeholder line');
{
	no warnings 'once';
	local *JawnOS::Stage::Store::stage_scene_list = sub {
		return [ { name => 'party', room => 'living room', mode => 'party' } ];
	};
	local *JawnOS::Stage::Devices::stage_device_list = sub {
		return [ { name => 'tv' }, { name => 'lamp' }, { name => '' } ];
	};
	%subs::UI_PROTOCOL_STAGE_VIEW = (scroll => 0, scroll_max => 0);
	my $live = subs::ui_protocol_state('stage', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 scene', 'the Stage source reads the scene store');
	is($live_item{'devices'}{'text'}, '2 devices', 'and the device registry');
	is($live_item{'scene_0'}{'text'}, 'Party - living room (party)', 'and formats a live scene');
}

my $help_state = {
	category => '',
	scroll => 0,
	categories => ['apps', 'features'],
	topics => [
		{ id => 'widgets', title => 'Widgets', category => 'apps' },
		{ id => 'clock', title => 'Clock', category => 'apps' },
		{ id => 'power', title => 'Power', category => 'features' },
	],
};
my $help_ui = subs::ui_protocol_state('help', 480, 320, $help_state, 1);
my %help_item = map { ($_->{'id'} // '') => $_ } @{ $help_ui->{'items'} || [] };
is($help_item{'title'}{'text'}, 'Help', 'the Help screen has its title');
is($help_item{'count'}{'text'}, 'All topics - 3 topics', 'and the topic count for All topics');
is($help_item{'topics'}{'role'}, 'list', 'with a scrollable topic list');
is($help_item{'topic_0'}{'text'}, 'Widgets - Apps', 'and a topic row with its category');
is($help_item{'topic_1'}{'text'}, 'Clock - Apps', 'and the next topic row');
is($help_item{'category'}{'action'}, 'help.category', 'Category cycles the filter');
is($help_item{'refresh'}{'action'}, 'help.refresh', 'Refresh re-reads the topics');
my $features_help = subs::ui_protocol_state('help', 480, 320, { %{$help_state}, category => 'features' }, 2);
my %features_help_item = map { ($_->{'id'} // '') => $_ } @{ $features_help->{'items'} || [] };
is($features_help_item{'count'}{'text'}, 'Features - 1 topic', 'one category filters the topics');
is($features_help_item{'topic_0'}{'text'}, 'Power - Features', 'and shows the filtered topic');
ok(!exists $features_help_item{'topic_1'}, 'without the other categories');
my $help_scroll = subs::ui_protocol_action('help',
	{ type => 'action', kind => 'scroll', target => 'topics', value => '24' });
ok($help_scroll->{'handled'}, 'scrolling the topic list is handled');
my $help_refresh = subs::ui_protocol_action('help',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'help.refresh' });
ok($help_refresh->{'handled'} && $help_refresh->{'force'}, 'help refresh asks for a fresh state');
{
	no warnings 'once';
	%subs::UI_PROTOCOL_HELP_VIEW = (category => '', scroll => 0, scroll_max => 0, codes => ['']);
	subs::ui_protocol_state('help', 480, 320, $help_state, 3);
	my $cycle = subs::ui_protocol_action('help',
		{ type => 'action', kind => 'press', target => 'category', value => 'help.category' });
	ok($cycle->{'handled'} && $cycle->{'changed'}, 'the Category button cycles the filter');
	is(subs::_ui_protocol_help_view()->{'category'}, 'apps', 'to the next category');
	subs::ui_protocol_action('help',
		{ type => 'action', kind => 'press', target => 'category', value => 'help.category' });
	is(subs::_ui_protocol_help_view()->{'category'}, 'features', 'and the next category');
	subs::ui_protocol_action('help',
		{ type => 'action', kind => 'press', target => 'category', value => 'help.category' });
	is(subs::_ui_protocol_help_view()->{'category'}, '', 'then wraps back to All topics');
}
my $empty_help = subs::ui_protocol_state('help', 480, 320, { topics => [], categories => [] }, 4);
my %empty_help_item = map { ($_->{'id'} // '') => $_ } @{ $empty_help->{'items'} || [] };
is($empty_help_item{'count'}{'text'}, 'All topics - No topics', 'an empty help catalogue says so');
like($empty_help_item{'empty'}{'text'}, qr/No topics/, 'with a placeholder line');
{
	no warnings 'once';
	local *help::catalogue = sub {
		return [
			{ id => 'a', title => 'Alpha', category => 'apps' },
			{ id => 'b', title => 'Beta', category => 'apps' },
			{ id => 'c', title => 'Gamma', category => 'features' },
		];
	};
	%subs::UI_PROTOCOL_HELP_VIEW = (category => '', scroll => 0, scroll_max => 0, codes => ['']);
	my $live = subs::ui_protocol_state('help', 480, 320, undef, 5);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, 'All topics - 3 topics', 'the Help source reads help::catalogue');
	is($live_item{'topic_0'}{'text'}, 'Alpha - Apps', 'and sorts topics by category and title');
	is($live_item{'topic_2'}{'text'}, 'Gamma - Features', 'and shows the later category');
}

my $games_state = {
	games => [
		{ id => 'g1', title => 'Tetris', system => 'Game Boy' },
		{ id => 'g2', title => 'Super Mario World', system => 'Super Nintendo' },
	],
	systems => 2,
	revision => 'r1',
	scroll => 0,
};
my $games_ui = subs::ui_protocol_state('games', 480, 320, $games_state, 1);
my %games_item = map { ($_->{'id'} // '') => $_ } @{ $games_ui->{'items'} || [] };
is($games_item{'title'}{'text'}, 'Games', 'the Games screen has its title');
is($games_item{'count'}{'text'}, '2 games', 'and the game count');
is($games_item{'systems'}{'text'}, '2 systems', 'and the system count');
is($games_item{'games'}{'role'}, 'list', 'with a scrollable game list');
is($games_item{'game_0'}{'text'}, 'Tetris - Game Boy', 'and a game row with its system');
is($games_item{'game_1'}{'text'}, 'Super Mario World - Super Nintendo', 'and the next game');
is($games_item{'refresh'}{'action'}, 'games.refresh', 'Refresh re-reads the games');
my $games_scroll = subs::ui_protocol_action('games',
	{ type => 'action', kind => 'scroll', target => 'games', value => '24' });
ok($games_scroll->{'handled'}, 'scrolling the game list is handled');
my $games_refresh = subs::ui_protocol_action('games',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'games.refresh' });
ok($games_refresh->{'handled'} && $games_refresh->{'force'}, 'games refresh asks for a fresh state');
my $empty_games = subs::ui_protocol_state('games', 480, 320, { games => [], systems => 0 }, 2);
my %empty_games_item = map { ($_->{'id'} // '') => $_ } @{ $empty_games->{'items'} || [] };
is($empty_games_item{'count'}{'text'}, 'No games', 'an empty shelf says so');
is($empty_games_item{'systems'}{'text'}, 'No systems', 'and shows no systems');
like($empty_games_item{'empty'}{'text'}, qr/No games/, 'with a placeholder line');
{
	no warnings 'once';
	%subs::UI_PROTOCOL_GAMES_CACHE = ();
	my $revision = 'rev-1';
	my $scans = 0;
	local *subs::game_root = sub { return '/roms-test'; };
	local *subs::game_revision = sub { return $revision; };
	local *subs::game_library = sub {
		$scans++;
		return {
			games => [ { id => 'g1', title => 'Tetris', system => 'gb', system_label => 'Game Boy' } ],
			systems => [ { id => 'gb' } ],
		};
	};
	my $live = subs::ui_protocol_state('games', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 game', 'the Games source reads game_library');
	is($live_item{'systems'}{'text'}, '1 system', 'and the system count');
	is($live_item{'game_0'}{'text'}, 'Tetris - Game Boy', 'and formats a live game row');
	is($scans, 1, 'the library scan runs once');
	subs::ui_protocol_state('games', 480, 320, undef, 4);
	is($scans, 1, 'and is cached for the same revision');
	$revision = 'rev-2';
	subs::ui_protocol_state('games', 480, 320, undef, 5);
	is($scans, 2, 'and rescans when the revision moves');
	%subs::UI_PROTOCOL_GAMES_CACHE = ();
}

my $phone_state = {
	now => 1798142000000,
	calls => [
		{ uuid => 'c1', name => 'Alice', number => '5199188319', when => 1798141960000, type => 'cancel', duration => 0, missed => 1 },
		{ uuid => 'c2', name => 'Bob', number => '', when => 1798141000000, type => 'call', duration => 95, missed => 0 },
	],
	scroll => 0,
};
my $phone_ui = subs::ui_protocol_state('phone', 480, 320, $phone_state, 1);
my %phone_item = map { ($_->{'id'} // '') => $_ } @{ $phone_ui->{'items'} || [] };
is($phone_item{'title'}{'text'}, 'Phone', 'the Phone screen has its title');
is($phone_item{'count'}{'text'}, '2 recent calls, 1 missed', 'and the recent call count with missed');
is($phone_item{'calls'}{'role'}, 'list', 'with a scrollable call list');
like($phone_item{'call_0'}{'text'}, qr/^Alice \(.+\) - missed - just now$/, 'and a missed call row with number and time');
is($phone_item{'call_1'}{'text'}, 'Bob - call - 95s - 16 min ago', 'and an answered call row');
is($phone_item{'refresh'}{'action'}, 'phone.refresh', 'Refresh re-reads the calls');
my $phone_scroll = subs::ui_protocol_action('phone',
	{ type => 'action', kind => 'scroll', target => 'calls', value => '24' });
ok($phone_scroll->{'handled'}, 'scrolling the call list is handled');
my $phone_refresh = subs::ui_protocol_action('phone',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'phone.refresh' });
ok($phone_refresh->{'handled'} && $phone_refresh->{'force'}, 'phone refresh asks for a fresh state');
my $empty_phone = subs::ui_protocol_state('phone', 480, 320, { calls => [] }, 2);
my %empty_phone_item = map { ($_->{'id'} // '') => $_ } @{ $empty_phone->{'items'} || [] };
is($empty_phone_item{'count'}{'text'}, 'No recent calls', 'an empty call list says so');
like($empty_phone_item{'empty'}{'text'}, qr/No recent calls/, 'with a placeholder line');
{
	no warnings 'once';
	local *Manager::_phone_recent_calls = sub {
		return [ { uuid => 'x1', app => 'alice', timestamp => '0', type => 'call', duration => 0 } ];
	};
	my $live = subs::ui_protocol_state('phone', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 recent call', 'the Phone source reads recent calls');
	is($live_item{'call_0'}{'text'}, 'Alice - call', 'and formats a live call row');
}

my $search_state = {
	query => 'wea',
	searched => 1,
	results => [
		{ app => 'weather', name => 'Weather' },
		{ app => 'store', name => 'Store' },
	],
	scroll => 0,
};
my $search_ui = subs::ui_protocol_state('search', 480, 320, $search_state, 1);
my %search_item = map { ($_->{'id'} // '') => $_ } @{ $search_ui->{'items'} || [] };
is($search_item{'title'}{'text'}, 'Search', 'the Search screen has its title');
is($search_item{'query'}{'role'}, 'input', 'with a query input');
is($search_item{'query'}{'text'}, 'wea', 'showing the typed query');
is($search_item{'status'}{'text'}, '2 results', 'and the result count');
is($search_item{'results'}{'role'}, 'list', 'with a scrollable result list');
is($search_item{'result_0'}{'text'}, 'Weather', 'and a result row');
is($search_item{'result_1'}{'text'}, 'Store', 'and the next result');
is($search_item{'search'}{'action'}, 'search.go', 'Search runs the query');
is($search_item{'clear'}{'action'}, 'search.clear', 'Clear resets the query');
my $empty_search = subs::ui_protocol_state('search', 480, 320,
	{ query => 'zzz', searched => 1, results => [] }, 2);
my %empty_search_item = map { ($_->{'id'} // '') => $_ } @{ $empty_search->{'items'} || [] };
is($empty_search_item{'status'}{'text'}, 'No results', 'an empty search result says so');
like($empty_search_item{'empty'}{'text'}, qr/No results/, 'with a placeholder line');
my $idle_search = subs::ui_protocol_state('search', 480, 320,
	{ query => '', searched => 0, results => [] }, 3);
my %idle_search_item = map { ($_->{'id'} // '') => $_ } @{ $idle_search->{'items'} || [] };
is($idle_search_item{'status'}{'text'}, 'Type to search', 'a fresh search prompts for a term');
{
	no warnings 'once';
	%subs::UI_PROTOCOL_SEARCH_VIEW = (query => '', results => [], searched => 0, scroll => 0, scroll_max => 0);
	my $typed = subs::ui_protocol_action('search',
		{ type => 'action', kind => 'text', target => 'query', value => 'wea' });
	ok($typed->{'handled'} && $typed->{'changed'}, 'typing into the query input is handled');
	is(subs::_ui_protocol_search_view()->{'query'}, 'wea', 'and appends to the query');
	ok(!subs::_ui_protocol_search_view()->{'searched'}, 'but does not search on every letter');
	my @seen;
	local *Manager::search_app_matches = sub {
		push @seen, [ @_ ];
		return [ { app => 'weather', name => 'Weather' }, { app => 'store', name => 'Store' } ];
	};
	my $enter = subs::ui_protocol_action('search',
		{ type => 'action', kind => 'key', target => 'query', value => 'Enter' });
	ok($enter->{'handled'} && $enter->{'changed'}, 'Enter searches the typed query');
	is($seen[0][0], 'wea', 'through search_app_matches');
	is(subs::_ui_protocol_search_view()->{'searched'}, 1, 'and marks the results searched');
	is(scalar @{ subs::_ui_protocol_search_view()->{'results'} || [] }, 2, 'and stores the matches');
	my $live = subs::ui_protocol_state('search', 480, 320, undef, 4);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'status'}{'text'}, '2 results', 'the Search source returns the matched results');
	is($live_item{'result_0'}{'text'}, 'Weather', 'and names the first app');
	my $scroll = subs::ui_protocol_action('search',
		{ type => 'action', kind => 'scroll', target => 'results', value => '24' });
	ok($scroll->{'handled'}, 'scrolling the result list is handled');
	my $clear = subs::ui_protocol_action('search',
		{ type => 'action', kind => 'press', target => 'clear', value => 'search.clear' });
	ok($clear->{'handled'} && $clear->{'changed'}, 'Clear resets the search');
	is(subs::_ui_protocol_search_view()->{'query'}, '', 'clearing the query');
	is(scalar @{ subs::_ui_protocol_search_view()->{'results'} || [] }, 0, 'and the results');
	subs::ui_protocol_action('search',
		{ type => 'action', kind => 'text', target => 'query', value => 'sto' });
	subs::ui_protocol_action('search',
		{ type => 'action', kind => 'key', target => 'query', value => 'Backspace' });
	is(subs::_ui_protocol_search_view()->{'query'}, 'st', 'Backspace edits the query');
	my $press = subs::ui_protocol_action('search',
		{ type => 'action', kind => 'press', target => 'search', value => 'search.go' });
	ok($press->{'handled'} && $press->{'changed'}, 'the Search button runs the query');
	is($seen[1][0], 'st', 'with the edited query');
}

my $office_state = {
	documents => [
		{ uuid => 'd1', title => 'Budget Sheet', kind => 'sheet', visibility => 'visible' },
		{ uuid => 'd2', title => 'Draft Memo', kind => 'writer', visibility => 'visible' },
	],
	scroll => 0,
};
my $office_ui = subs::ui_protocol_state('office_app', 480, 320, $office_state, 1);
my %office_item = map { ($_->{'id'} // '') => $_ } @{ $office_ui->{'items'} || [] };
is($office_item{'title'}{'text'}, 'Office', 'the Office screen has its title');
is($office_item{'count'}{'text'}, '2 documents', 'and the document count');
is($office_item{'documents'}{'role'}, 'list', 'with a scrollable document list');
is($office_item{'document_0'}{'text'}, 'Budget Sheet - Sheet', 'and a document row with its kind');
is($office_item{'document_1'}{'text'}, 'Draft Memo - Writer', 'and the next document');
is($office_item{'refresh'}{'action'}, 'office.refresh', 'Refresh re-reads the documents');
my $office_scroll = subs::ui_protocol_action('office_app',
	{ type => 'action', kind => 'scroll', target => 'documents', value => '24' });
ok($office_scroll->{'handled'}, 'scrolling the document list is handled');
my $office_refresh = subs::ui_protocol_action('office_app',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'office.refresh' });
ok($office_refresh->{'handled'} && $office_refresh->{'force'}, 'office refresh asks for a fresh state');
my $empty_office = subs::ui_protocol_state('office_app', 480, 320, { documents => [] }, 2);
my %empty_office_item = map { ($_->{'id'} // '') => $_ } @{ $empty_office->{'items'} || [] };
is($empty_office_item{'count'}{'text'}, 'No documents', 'an empty Office list says so');
like($empty_office_item{'empty'}{'text'}, qr/No documents/, 'with a placeholder line');
{
	no warnings 'once';
	require JawnOS::Office::Store;
	local *JawnOS::Office::Store::office_document_list = sub {
		return [
			{ uuid => 'd1', title => 'Private Note', kind => 'writer', visibility => 'private' },
			{ uuid => 'd2', title => 'Open Sheet', kind => 'sheet', visibility => 'visible' },
		];
	};
	local *subs::private_revealed = sub { return 0 };
	local *subs::private_reachable_now = sub { return 0 };
	%subs::UI_PROTOCOL_OFFICE_VIEW = (scroll => 0, scroll_max => 0);
	my $live = subs::ui_protocol_state('office_app', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 document', 'the Office source reads office_document_list');
	is($live_item{'document_0'}{'text'}, 'Open Sheet - Sheet', 'and hides a private document while locked');
	local *subs::private_revealed = sub { return 1 };
	local *subs::private_reachable_now = sub { return 1 };
	my $unlocked = subs::ui_protocol_state('office_app', 480, 320, undef, 4);
	my %unlocked_item = map { ($_->{'id'} // '') => $_ } @{ $unlocked->{'items'} || [] };
	is($unlocked_item{'count'}{'text'}, '2 documents', 'and includes private documents once revealed');
	is($unlocked_item{'document_0'}{'text'}, 'Private Note - Writer', 'with the private title');
}

my $display_state = {
	machines => [
		{ uuid => 'm1', name => 'Laptop', signatorial => 'laptop-house', reachable => 1, privilege => 'trusted' },
		{ uuid => 'm2', name => 'Tablet', signatorial => 'tablet-house', reachable => 0, privilege => '' },
	],
	scroll => 0,
};
my $display_ui = subs::ui_protocol_state('display', 480, 320, $display_state, 1);
my %display_item = map { ($_->{'id'} // '') => $_ } @{ $display_ui->{'items'} || [] };
is($display_item{'title'}{'text'}, 'Display', 'the Display screen has its title');
is($display_item{'count'}{'text'}, '2 machines', 'and the linked machine count');
is($display_item{'machines'}{'role'}, 'list', 'with a scrollable machine list');
is($display_item{'machine_0'}{'text'}, 'Laptop (laptop-house) - reachable - trusted', 'and a reachable machine row');
is($display_item{'machine_1'}{'text'}, 'Tablet (tablet-house) - offline', 'and an offline machine row');
is($display_item{'refresh'}{'action'}, 'display.refresh', 'Refresh re-reads the machines');
my $display_scroll = subs::ui_protocol_action('display',
	{ type => 'action', kind => 'scroll', target => 'machines', value => '24' });
ok($display_scroll->{'handled'}, 'scrolling the machine list is handled');
my $display_refresh = subs::ui_protocol_action('display',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'display.refresh' });
ok($display_refresh->{'handled'} && $display_refresh->{'force'}, 'display refresh asks for a fresh state');
my $empty_display = subs::ui_protocol_state('display', 480, 320, { machines => [] }, 2);
my %empty_display_item = map { ($_->{'id'} // '') => $_ } @{ $empty_display->{'items'} || [] };
is($empty_display_item{'count'}{'text'}, 'No linked machines', 'an empty machine list says so');
like($empty_display_item{'empty'}{'text'}, qr/No linked machines/, 'with a placeholder line');
{
	no warnings 'once';
	local *subs::signatorial_designer = sub { return 'me-house' };
	local *subs::remote_machine_lister = sub {
		return [
			{ uuid => 'x', hostname => 'Self', signatorial => 'me-house', connection => 'active' },
			{ uuid => 'y', hostname => 'Laptop', signatorial => 'laptop-house', connection => 'active', privilege => 'trusted' },
			{ uuid => 'z', fqdn => 'tablet.lan', signatorial => 'tablet-house', lan => 'yes' },
		];
	};
	my $live = subs::ui_protocol_state('display', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 machines', 'the Display source reads remote_machine_lister');
	is($live_item{'machine_0'}{'text'}, 'Laptop (laptop-house) - reachable - trusted', 'and skips this machine');
	is($live_item{'machine_1'}{'text'}, 'tablet.lan (tablet-house) - reachable', 'and falls back to the fqdn');
}

my $sound_state = {
	channels => [
		{ name => 'music', volume => 70, muted => 0 },
		{ name => 'voice', volume => 80, muted => 1 },
	],
	scroll => 0,
};
my $sound_ui = subs::ui_protocol_state('sound', 480, 320, $sound_state, 1);
my %sound_item = map { ($_->{'id'} // '') => $_ } @{ $sound_ui->{'items'} || [] };
is($sound_item{'title'}{'text'}, 'Sound', 'the Sound screen has its title');
is($sound_item{'count'}{'text'}, '2 channels', 'and the channel count');
is($sound_item{'channels'}{'role'}, 'list', 'with a scrollable channel list');
is($sound_item{'channel_0'}{'text'}, 'Music - 70%', 'and a channel row with its volume');
is($sound_item{'channel_1'}{'text'}, 'Voice - 80% - muted', 'and a muted channel row');
is($sound_item{'refresh'}{'action'}, 'sound.refresh', 'Refresh re-reads the channels');
my $sound_scroll = subs::ui_protocol_action('sound',
	{ type => 'action', kind => 'scroll', target => 'channels', value => '24' });
ok($sound_scroll->{'handled'}, 'scrolling the channel list is handled');
my $sound_refresh = subs::ui_protocol_action('sound',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'sound.refresh' });
ok($sound_refresh->{'handled'} && $sound_refresh->{'force'}, 'sound refresh asks for a fresh state');
my $empty_sound = subs::ui_protocol_state('sound', 480, 320, { channels => [] }, 2);
my %empty_sound_item = map { ($_->{'id'} // '') => $_ } @{ $empty_sound->{'items'} || [] };
is($empty_sound_item{'count'}{'text'}, 'No channels', 'an empty channel list says so');
like($empty_sound_item{'empty'}{'text'}, qr/No channels/, 'with a placeholder line');
{
	no warnings 'once';
	local *subs::sound_channels = sub {
		return { music => { volume => 55, muted => 0 }, alarm => { volume => 100, muted => 1 } };
	};
	my $live = subs::ui_protocol_state('sound', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 channels', 'the Sound source reads sound_channels');
	is($live_item{'channel_0'}{'text'}, 'Alarm - 100% - muted', 'and sorts the channels by name');
	is($live_item{'channel_1'}{'text'}, 'Music - 55%', 'and formats the next channel');
}

my $email_state = {
	folders => [
		{ name => 'inbox', count => 3 },
		{ name => 'drafts', count => 1 },
		{ name => 'work', count => 2 },
	],
	scroll => 0,
};
my $email_ui = subs::ui_protocol_state('email', 480, 320, $email_state, 1);
my %email_item = map { ($_->{'id'} // '') => $_ } @{ $email_ui->{'items'} || [] };
is($email_item{'title'}{'text'}, 'Email', 'the Email screen has its title');
is($email_item{'count'}{'text'}, '3 folders', 'and the folder count');
is($email_item{'folders'}{'role'}, 'list', 'with a scrollable folder list');
is($email_item{'folder_0'}{'text'}, 'Inbox (3)', 'and an inbox row with its count');
is($email_item{'folder_1'}{'text'}, 'Drafts (1)', 'and a drafts row');
is($email_item{'folder_2'}{'text'}, 'Work (2)', 'and a custom folder row');
is($email_item{'refresh'}{'action'}, 'email.refresh', 'Refresh re-reads the folders');
my $email_scroll = subs::ui_protocol_action('email',
	{ type => 'action', kind => 'scroll', target => 'folders', value => '24' });
ok($email_scroll->{'handled'}, 'scrolling the folder list is handled');
my $email_refresh = subs::ui_protocol_action('email',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'email.refresh' });
ok($email_refresh->{'handled'} && $email_refresh->{'force'}, 'email refresh asks for a fresh state');
my $empty_email = subs::ui_protocol_state('email', 480, 320, { folders => [] }, 2);
my %empty_email_item = map { ($_->{'id'} // '') => $_ } @{ $empty_email->{'items'} || [] };
is($empty_email_item{'count'}{'text'}, 'No folders', 'an empty folder list says so');
like($empty_email_item{'empty'}{'text'}, qr/No folders/, 'with a placeholder line');
{
	no warnings 'once';
	local *Manager::email_folder_counts = sub {
		return { inbox => 4, starred => 1, drafts => 2, trash => 0, projects => 5 };
	};
	local *Manager::email_extra_folders = sub { return ['projects'] };
	my $live = subs::ui_protocol_state('email', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '5 folders', 'the Email source reads the folder counts');
	is($live_item{'folder_0'}{'text'}, 'Inbox (4)', 'and the built-in folders');
	is($live_item{'folder_4'}{'text'}, 'Projects (5)', 'and the extra folders');
}

my $camera_state = {
	items => [
		{ name => 'IMG_0001.jpg', type => 'image', server_time => 100 },
		{ name => 'clip.mp4', type => 'video', server_time => 90 },
	],
	scroll => 0,
};
my $camera_ui = subs::ui_protocol_state('camera', 480, 320, $camera_state, 1);
my %camera_item = map { ($_->{'id'} // '') => $_ } @{ $camera_ui->{'items'} || [] };
is($camera_item{'title'}{'text'}, 'Camera', 'the Camera screen has its title');
is($camera_item{'count'}{'text'}, '2 unclaimed items', 'and the unclaimed item count');
is($camera_item{'media'}{'role'}, 'list', 'with a scrollable media list');
is($camera_item{'item_0'}{'text'}, 'IMG_0001.jpg - image', 'and an image row');
is($camera_item{'item_1'}{'text'}, 'clip.mp4 - video', 'and a video row');
is($camera_item{'refresh'}{'action'}, 'camera.refresh', 'Refresh re-reads the pool');
my $camera_scroll = subs::ui_protocol_action('camera',
	{ type => 'action', kind => 'scroll', target => 'media', value => '24' });
ok($camera_scroll->{'handled'}, 'scrolling the media list is handled');
my $camera_refresh = subs::ui_protocol_action('camera',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'camera.refresh' });
ok($camera_refresh->{'handled'} && $camera_refresh->{'force'}, 'camera refresh asks for a fresh state');
my $empty_camera = subs::ui_protocol_state('camera', 480, 320, { items => [] }, 2);
my %empty_camera_item = map { ($_->{'id'} // '') => $_ } @{ $empty_camera->{'items'} || [] };
is($empty_camera_item{'count'}{'text'}, 'No unclaimed media', 'an empty camera pool says so');
like($empty_camera_item{'empty'}{'text'}, qr/No unclaimed media/, 'with a placeholder line');
{
	no warnings 'once';
	local *subs::db_select = sub {
		return bless { rows => [ {
			uuid => 'h1',
			server_time => '200',
			file => '[{"uuid":"f1","f":"/photos/IMG_2.jpg","type":"image","server_time":"200"},{"uuid":"f2","f":"/photos/clip.mp4","type":"video","server_time":"100"}]',
		} ] }, 'FakePeopleRows';
	};
	my $live = subs::ui_protocol_state('camera', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 unclaimed items', 'the Camera source reads unclaimed appointments');
	is($live_item{'item_0'}{'text'}, 'IMG_2.jpg - image', 'and sorts by server time');
	is($live_item{'item_1'}{'text'}, 'clip.mp4 - video', 'and lists the second file');
}

my $dir = tempdir(CLEANUP => 1);
my $json = JSON::PP->new->canonical;
my %fixtures = (
	music => $music_state,
	weather => $weather_state,
	store => $store_state,
	activity => $activity_state,
	notes => $notes_state,
	engines => $engines_state,
	power => $power_state,
	vacation => $vacation_state,
	climate => $climate_state,
	network => $network_state,
	packages => $packages_state,
	clothesline => $clothesline_state,
	notifications => $notifications_state,
	people => $people_state,
	tasks => $tasks_state,
	stage => $stage_state,
	help => $help_state,
	games => $games_state,
	phone => $phone_state,
	search => $search_state,
	office_app => $office_state,
	display => $display_state,
	sound => $sound_state,
	email => $email_state,
	camera => $camera_state,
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
like($design, qr/A1 Engine, Power, Vacation, Climate and Network protocol screens landed/, 'the design note records the five new screens');
like($design, qr/UiEngines\.pm[\s\S]*UiPower\.pm[\s\S]*UiVacation\.pm[\s\S]*UiClimate\.pm[\s\S]*UiNetwork\.pm/, 'naming the five new screens');
like($matrix, qr/Engine, Power, Vacation, Climate\s+and Network are ported/, 'and the acceptance plan names them');
like($design, qr/A1 Packages, Clothesline, Notifications, People and Tasks protocol screens landed/, 'the design note records the five new screens');
like($design, qr/UiPackages\.pm[\s\S]*UiClothesline\.pm[\s\S]*UiNotifications\.pm[\s\S]*UiPeople\.pm[\s\S]*UiTasks\.pm/, 'naming the five new screens');
like($matrix, qr/Packages, Clothesline,\s+Notifications, People\s+and Tasks are ported/, 'and the acceptance plan names them');
like($design, qr/A1 Stage, Help, Games, Phone and Search protocol screens landed/, 'the design note records the five newest screens');
like($design, qr/UiStage\.pm[\s\S]*UiHelp\.pm[\s\S]*UiGames\.pm[\s\S]*UiPhone\.pm[\s\S]*UiSearch\.pm/, 'naming the five newest screens');
like($matrix, qr/Stage, Help, Games, Phone\s+and Search are ported/, 'and the acceptance plan names them');
like($design, qr/A1 Office, Display, Sound, Email and Camera protocol screens landed/, 'the design note records the five newest screens');
like($design, qr/UiOffice\.pm[\s\S]*UiDisplay\.pm[\s\S]*UiSound\.pm[\s\S]*UiEmail\.pm[\s\S]*UiCamera\.pm/, 'naming the five newest screens');
like($matrix, qr/Office, Display, Sound, Email\s+and Camera are ported/, 'and the acceptance plan names them');

my $health_state = { facts => ['Rest on 2026-12-20: a demanding day.', 'Tired in the evening came back three times.'], scroll => 0 };
my $health_ui = subs::ui_protocol_state('health', 480, 320, $health_state, 1);
my %health_item = map { ($_->{'id'} // '') => $_ } @{ $health_ui->{'items'} || [] };
is($health_item{'title'}{'text'}, 'Health', 'the Health screen has its title');
is($health_item{'count'}{'text'}, '2 notes', 'and the projection fact count');
is($health_item{'facts'}{'role'}, 'list', 'with a scrollable fact list');
like($health_item{'fact_0'}{'text'}, qr/Rest on 2026-12-20/, 'a row per projection sentence');
is($health_item{'refresh'}{'action'}, 'health.refresh', 'Refresh re-reads Health');
my $health_refresh = subs::ui_protocol_action('health', { kind => 'press', target => 'refresh', value => 'health.refresh' });
ok($health_refresh->{'handled'} && $health_refresh->{'force'}, 'health refresh asks for a fresh state');
my $empty_health = subs::ui_protocol_state('health', 480, 320, { facts => [] }, 2);
my %empty_health_item = map { ($_->{'id'} // '') => $_ } @{ $empty_health->{'items'} || [] };
like($empty_health_item{'empty'}{'text'}, qr/No health notes/, 'an empty projection says so');
{
    no warnings 'once';
    local *subs::health_logic_projection = sub { return { ok => 1, text => ['Live rest suggestion.'] }; };
    my $live_health = subs::ui_protocol_state('health', 480, 320, undef, 3);
    my %live_health_item = map { ($_->{'id'} // '') => $_ } @{ $live_health->{'items'} || [] };
    is($live_health_item{'count'}{'text'}, '1 note', 'the Health source reads the projection');
    like($live_health_item{'fact_0'}{'text'}, qr/Live rest suggestion/, 'and lists its sentence');
}

my $reminders_state = { rows => ['07:00 Wake', '22:00 Bed (off)', 'Tea - running'], count => 3, scroll => 0 };
my $reminders_ui = subs::ui_protocol_state('reminders', 480, 320, $reminders_state, 1);
my %reminders_item = map { ($_->{'id'} // '') => $_ } @{ $reminders_ui->{'items'} || [] };
is($reminders_item{'title'}{'text'}, 'Reminders', 'the Reminders screen has its title');
is($reminders_item{'count'}{'text'}, '3 reminders', 'and the alarm/timer count');
is($reminders_item{'reminders'}{'role'}, 'list', 'with a scrollable list');
like($reminders_item{'reminder_0'}{'text'}, qr/07:00 Wake/, 'a row per alarm or timer');
is($reminders_item{'refresh'}{'action'}, 'reminders.refresh', 'Refresh re-reads reminders');
my $reminders_refresh = subs::ui_protocol_action('reminders', { kind => 'press', target => 'refresh', value => 'reminders.refresh' });
ok($reminders_refresh->{'handled'} && $reminders_refresh->{'force'}, 'reminders refresh asks for a fresh state');
my $empty_reminders = subs::ui_protocol_state('reminders', 480, 320, { rows => [] }, 2);
my %empty_reminders_item = map { ($_->{'id'} // '') => $_ } @{ $empty_reminders->{'items'} || [] };
like($empty_reminders_item{'empty'}{'text'}, qr/No alarms or timers/, 'an empty reminder list says so');
{
    no warnings 'once';
    local *subs::clock_state = sub { return { alarms => [{ hour => 7, minute => 0, label => 'Wake', enabled => 1 }], timers => [{ label => 'Tea', state => 'running' }] }; };
    my $live_reminders = subs::ui_protocol_state('reminders', 480, 320, undef, 3);
    my %live_reminders_item = map { ($_->{'id'} // '') => $_ } @{ $live_reminders->{'items'} || [] };
    is($live_reminders_item{'count'}{'text'}, '2 reminders', 'the Reminders source reads clock_state');
    like($live_reminders_item{'reminder_0'}{'text'}, qr/07:00 Wake/, 'formatting the alarm');
    like($live_reminders_item{'reminder_1'}{'text'}, qr/Tea - running/, 'and the timer');
}

my $embedded_state = { devices => [ { name => 'Watch', hostname => 'watch', id => 'aa', seen_display => '3 min ago' }, { id => 'bb', hostname => 'hub', distance_m => 12 } ], scroll => 0 };
my $embedded_ui = subs::ui_protocol_state('embedded', 480, 320, $embedded_state, 1);
my %embedded_item = map { ($_->{'id'} // '') => $_ } @{ $embedded_ui->{'items'} || [] };
is($embedded_item{'title'}{'text'}, 'Embedded', 'the Embedded screen has its title');
is($embedded_item{'count'}{'text'}, '2 devices', 'and the device count');
is($embedded_item{'devices'}{'role'}, 'list', 'with a scrollable device list');
like($embedded_item{'device_0'}{'text'}, qr/Watch.*3 min ago/, 'a row per sighted radio');
like($embedded_item{'device_1'}{'text'}, qr/hub.*12 m/, 'with distance when fresh');
is($embedded_item{'refresh'}{'action'}, 'embedded.refresh', 'Refresh re-reads devices');
my $embedded_refresh = subs::ui_protocol_action('embedded', { kind => 'press', target => 'refresh', value => 'embedded.refresh' });
ok($embedded_refresh->{'handled'} && $embedded_refresh->{'force'}, 'embedded refresh asks for a fresh state');
my $empty_embedded = subs::ui_protocol_state('embedded', 480, 320, { devices => [] }, 2);
my %empty_embedded_item = map { ($_->{'id'} // '') => $_ } @{ $empty_embedded->{'items'} || [] };
like($empty_embedded_item{'empty'}{'text'}, qr/No embedded devices/, 'an empty fleet says so');
{
    no warnings 'once';
    local *subs::ble_device_listing = sub { return [{ name => 'Tag', hostname => 'tag', id => 'cc' }]; };
    my $live_embedded = subs::ui_protocol_state('embedded', 480, 320, undef, 3);
    my %live_embedded_item = map { ($_->{'id'} // '') => $_ } @{ $live_embedded->{'items'} || [] };
    is($live_embedded_item{'count'}{'text'}, '1 device', 'the Embedded source reads ble_device_listing');
    like($live_embedded_item{'device_0'}{'text'}, qr/Tag/, 'and lists the radio');
}

my $crypto_state = { wallets => [ { asset => 'BTC', native_display => '0.5000 BTC', value => 30000, count => 3 }, { asset => 'ETH', native_display => '2.0 ETH', value => 6000, count => 1 } ], scroll => 0 };
my $crypto_ui = subs::ui_protocol_state('crypto', 480, 320, $crypto_state, 1);
my %crypto_item = map { ($_->{'id'} // '') => $_ } @{ $crypto_ui->{'items'} || [] };
is($crypto_item{'title'}{'text'}, 'Crypto', 'the Crypto screen has its title');
is($crypto_item{'count'}{'text'}, '2 wallets', 'and the wallet count');
is($crypto_item{'wallets'}{'role'}, 'list', 'with a scrollable wallet list');
like($crypto_item{'wallet_0'}{'text'}, qr/0.5000 BTC.*30000.*3 txs/, 'a row per wallet with value and tx count');
is($crypto_item{'refresh'}{'action'}, 'crypto.refresh', 'Refresh re-reads wallets');
my $crypto_refresh = subs::ui_protocol_action('crypto', { kind => 'press', target => 'refresh', value => 'crypto.refresh' });
ok($crypto_refresh->{'handled'} && $crypto_refresh->{'force'}, 'crypto refresh asks for a fresh state');
my $empty_crypto = subs::ui_protocol_state('crypto', 480, 320, { wallets => [] }, 2);
my %empty_crypto_item = map { ($_->{'id'} // '') => $_ } @{ $empty_crypto->{'items'} || [] };
like($empty_crypto_item{'empty'}{'text'}, qr/No crypto wallets/, 'an empty wallet list says so');
{
    no warnings 'once';
    local *subs::crypto_wallets_report = sub { return [{ asset => 'BTC', native_display => '1.0 BTC', value => 1, count => 0 }]; };
    my $live_crypto = subs::ui_protocol_state('crypto', 480, 320, undef, 3);
    my %live_crypto_item = map { ($_->{'id'} // '') => $_ } @{ $live_crypto->{'items'} || [] };
    is($live_crypto_item{'count'}{'text'}, '1 wallet', 'the Crypto source reads crypto_wallets_report');
    like($live_crypto_item{'wallet_0'}{'text'}, qr/1.0 BTC/, 'and lists the wallet');
}

my $processes_state = { load_text => '1.20 0.90 0.70', mem_text => '4.0 GB available of 7.8 GB', uptime_text => '3d 4h' };
my $processes_ui = subs::ui_protocol_state('process_monitor', 480, 320, $processes_state, 1);
my %processes_item = map { ($_->{'id'} // '') => $_ } @{ $processes_ui->{'items'} || [] };
is($processes_item{'title'}{'text'}, 'Process Monitor', 'the Process Monitor screen has its title');
like($processes_item{'load'}{'text'}, qr/1.20 0.90 0.70/, 'showing the load average');
like($processes_item{'memory'}{'text'}, qr/4.0 GB/, 'and memory');
like($processes_item{'uptime'}{'text'}, qr/3d 4h/, 'and uptime');
is($processes_item{'refresh'}{'action'}, 'process_monitor.refresh', 'Refresh re-reads the host');
my $processes_refresh = subs::ui_protocol_action('process_monitor', { kind => 'press', target => 'refresh', value => 'process_monitor.refresh' });
ok($processes_refresh->{'handled'} && $processes_refresh->{'force'}, 'process monitor refresh asks for a fresh state');
my $live_processes = subs::ui_protocol_state('process_monitor', 480, 320, undef, 9);
ok($live_processes && ref $live_processes->{'items'} eq 'ARRAY', 'the Processes source gathers host load without dying');
is($live_processes->{'title'}, 'Process Monitor', 'and keeps its screen title');

like($design, qr/A1 Health, Reminders, Embedded, Crypto and Process Monitor protocol screens landed/, 'the design note records the five new screens');
like($matrix, qr/Health, Reminders, Embedded, Crypto and Process Monitor are ported/, 'and the acceptance plan names them');

my $market_state = {
	items => [
		{ uuid => 'm1', text => "buy milk\nnow", kind => 'need', vendor => 'Corner shop', cart => 0, picked => 0 },
		{ uuid => 'm2', text => 'tea', kind => 'want', vendor => '', cart => 1, picked => 1 },
	],
	scroll => 0,
};
my $market_ui = subs::ui_protocol_state('market', 480, 320, $market_state, 1);
my %market_item = map { ($_->{'id'} // '') => $_ } @{ $market_ui->{'items'} || [] };
is($market_item{'title'}{'text'}, 'Market', 'the Market screen has its title');
is($market_item{'count'}{'text'}, '2 items', 'and the shopping item count');
is($market_item{'items'}{'role'}, 'list', 'with a scrollable shopping list');
is($market_item{'item_0'}{'text'}, 'buy milk now (need) - Corner shop', 'and a row with kind and vendor');
is($market_item{'item_1'}{'text'}, 'tea (want) (in cart)', 'and a cart row says so');
is($market_item{'refresh'}{'action'}, 'market.refresh', 'Refresh re-reads the list');
my $market_scroll = subs::ui_protocol_action('market', { type => 'action', kind => 'scroll', target => 'items', value => '24' });
ok($market_scroll->{'handled'}, 'scrolling the shopping list is handled');
my $market_refresh = subs::ui_protocol_action('market', { type => 'action', kind => 'press', target => 'refresh', value => 'market.refresh' });
ok($market_refresh->{'handled'} && $market_refresh->{'force'}, 'market refresh asks for a fresh state');
my $empty_market = subs::ui_protocol_state('market', 480, 320, { items => [] }, 2);
my %empty_market_item = map { ($_->{'id'} // '') => $_ } @{ $empty_market->{'items'} || [] };
like($empty_market_item{'empty'}{'text'}, qr/No items/, 'an empty shopping list says so');
{
	no warnings 'once';
	local *Manager::market_list = sub { return [ { uuid => 'x', text => 'bread', kind => 'need', vendor => 'bakery' }, { uuid => 'y', text => '   ' } ]; };
	my $live = subs::ui_protocol_state('market', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 item', 'the Market source reads Manager::market_list');
	is($live_item{'item_0'}{'text'}, 'bread (need) - bakery', 'and skips blank rows');
}

my $warehouse_state = {
	items => [
		{ item => 'coffee', days_left => 2, state => 'Low' },
		{ item => 'rice', days_left => 5, state => 'Running low' },
	],
	scroll => 0,
};
my $warehouse_ui = subs::ui_protocol_state('warehouse', 480, 320, $warehouse_state, 1);
my %warehouse_item = map { ($_->{'id'} // '') => $_ } @{ $warehouse_ui->{'items'} || [] };
is($warehouse_item{'title'}{'text'}, 'Warehouse', 'the Warehouse screen has its title');
is($warehouse_item{'count'}{'text'}, '2 items low', 'and the low-stock count');
is($warehouse_item{'items'}{'role'}, 'list', 'with a scrollable shelf list');
is($warehouse_item{'item_0'}{'text'}, 'coffee - Low - 2 days left', 'and a row with state and days left');
is($warehouse_item{'item_1'}{'text'}, 'rice - Running low - 5 days left', 'and the second low item');
is($warehouse_item{'refresh'}{'action'}, 'warehouse.refresh', 'Refresh re-reads the shelf');
my $warehouse_scroll = subs::ui_protocol_action('warehouse', { type => 'action', kind => 'scroll', target => 'items', value => '24' });
ok($warehouse_scroll->{'handled'}, 'scrolling the shelf list is handled');
my $warehouse_refresh = subs::ui_protocol_action('warehouse', { type => 'action', kind => 'press', target => 'refresh', value => 'warehouse.refresh' });
ok($warehouse_refresh->{'handled'} && $warehouse_refresh->{'force'}, 'warehouse refresh asks for a fresh state');
my $empty_warehouse = subs::ui_protocol_state('warehouse', 480, 320, { items => [] }, 2);
my %empty_warehouse_item = map { ($_->{'id'} // '') => $_ } @{ $empty_warehouse->{'items'} || [] };
like($empty_warehouse_item{'empty'}{'text'}, qr/No low stock/, 'a full shelf says so');
{
	no warnings 'once';
	local *subs::rightNow = sub { return 1798213788000; };
	local *subs::warehouse_low_stock = sub { return { count => 1, items => [ { item => 'flour', days_left => 1, state => 'Low' } ] }; };
	my $live = subs::ui_protocol_state('warehouse', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 item low', 'the Warehouse source reads warehouse_low_stock');
	is($live_item{'item_0'}{'text'}, 'flour - Low - 1 days left', 'and lists the low item');
}

my $budget_state = {
	count => 2, total => 45.5,
	rows => [
		{ uuid => 'b1', vendor => 'power_co', item => '', app => 'budget', balance => 20.5, age => 3, bucket => 'current' },
		{ uuid => 'b2', vendor => '', item => 'rent', app => 'house', balance => 25, age => 35, bucket => '31_60' },
	],
	scroll => 0,
};
my $budget_ui = subs::ui_protocol_state('budget', 480, 320, $budget_state, 1);
my %budget_item = map { ($_->{'id'} // '') => $_ } @{ $budget_ui->{'items'} || [] };
is($budget_item{'title'}{'text'}, 'Accounting', 'the Accounting screen has its title');
is($budget_item{'count'}{'text'}, '2 bills due', 'and the bill count');
is($budget_item{'total'}{'text'}, 'Total $45.50', 'and the total owed');
is($budget_item{'bills'}{'role'}, 'list', 'with a scrollable bill list');
is($budget_item{'bill_0'}{'text'}, 'power_co - $20.50 (budget), 3 days', 'and a row with vendor, balance and age');
is($budget_item{'bill_1'}{'text'}, 'rent - $25.00 (house), 35 days', 'and an item-named bill');
is($budget_item{'refresh'}{'action'}, 'budget.refresh', 'Refresh re-reads the payables');
my $budget_scroll = subs::ui_protocol_action('budget', { type => 'action', kind => 'scroll', target => 'bills', value => '24' });
ok($budget_scroll->{'handled'}, 'scrolling the bill list is handled');
my $budget_refresh = subs::ui_protocol_action('budget', { type => 'action', kind => 'press', target => 'refresh', value => 'budget.refresh' });
ok($budget_refresh->{'handled'} && $budget_refresh->{'force'}, 'budget refresh asks for a fresh state');
my $empty_budget = subs::ui_protocol_state('budget', 480, 320, { rows => [], total => 0 }, 2);
my %empty_budget_item = map { ($_->{'id'} // '') => $_ } @{ $empty_budget->{'items'} || [] };
like($empty_budget_item{'empty'}{'text'}, qr/No bills due/, 'nothing owed says so');
{
	no warnings 'once';
	local *subs::rightNow = sub { return 1798213788000; };
	local *Manager::accounting_payables = sub { return { count => 1, total => 10, rows => [ { uuid => 'z', vendor => 'shop', balance => 10, age => 1 } ] }; };
	my $live = subs::ui_protocol_state('budget', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 bill due', 'the Accounting source reads accounting_payables');
	is($live_item{'bill_0'}{'text'}, 'shop - $10.00, 1 day', 'and formats the open bill');
}

my $cards_state = {
	mode => 'day',
	draws => [
		{ title => 'Draw 1', cards => [ 'The Fool', 'The Star' ], timestamp => 1 },
		{ title => 'Single', cards => [], timestamp => 2 },
	],
	scroll => 0,
};
my $cards_ui = subs::ui_protocol_state('cards', 480, 320, $cards_state, 1);
my %cards_item = map { ($_->{'id'} // '') => $_ } @{ $cards_ui->{'items'} || [] };
is($cards_item{'title'}{'text'}, 'Cards', 'the Cards screen has its title');
is($cards_item{'count'}{'text'}, '2 draws', 'and the draw count');
is($cards_item{'draws'}{'role'}, 'list', 'with a scrollable draw list');
is($cards_item{'draw_0'}{'text'}, 'Draw 1 - The Fool, The Star', 'and a row with its cards');
is($cards_item{'draw_1'}{'text'}, 'Single', 'and a title-only draw');
is($cards_item{'refresh'}{'action'}, 'cards.refresh', 'Refresh re-reads the draws');
my $cards_scroll = subs::ui_protocol_action('cards', { type => 'action', kind => 'scroll', target => 'draws', value => '24' });
ok($cards_scroll->{'handled'}, 'scrolling the draw list is handled');
my $cards_refresh = subs::ui_protocol_action('cards', { type => 'action', kind => 'press', target => 'refresh', value => 'cards.refresh' });
ok($cards_refresh->{'handled'} && $cards_refresh->{'force'}, 'cards refresh asks for a fresh state');
my $empty_cards = subs::ui_protocol_state('cards', 480, 320, { draws => [] }, 2);
my %empty_cards_item = map { ($_->{'id'} // '') => $_ } @{ $empty_cards->{'items'} || [] };
like($empty_cards_item{'empty'}{'text'}, qr/No draws/, 'no draws says so');
{
	no warnings 'once';
	local *subs::setting_grabber = sub { return 'day'; };
	local *subs::cards_list = sub { return [ { title => 'Today', cards => [ 'The Sun' ], timestamp => 1 } ]; };
	my $live = subs::ui_protocol_state('cards', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 draw', 'the Cards source reads cards_list');
	is($live_item{'draw_0'}{'text'}, 'Today - The Sun', 'and lists the draw');
}

my $scan_state = {
	pages => [
		{ file_uuid => 'f1', name => 'page1.jpg', file_type => 'image', kind => 'receipt', text => 'milk' },
		{ file_uuid => 'f2', name => 'page2.pdf', file_type => 'pdf', kind => '' },
	],
	scroll => 0,
};
my $scan_ui = subs::ui_protocol_state('scan', 480, 320, $scan_state, 1);
my %scan_item = map { ($_->{'id'} // '') => $_ } @{ $scan_ui->{'items'} || [] };
is($scan_item{'title'}{'text'}, 'Scan', 'the Scan screen has its title');
is($scan_item{'count'}{'text'}, '2 pages waiting', 'and the waiting page count');
is($scan_item{'pages'}{'role'}, 'list', 'with a scrollable page list');
is($scan_item{'page_0'}{'text'}, 'page1.jpg (receipt) [image]', 'and a row with file type and kind');
is($scan_item{'page_1'}{'text'}, 'page2.pdf [pdf]', 'and a page without a kind');
is($scan_item{'refresh'}{'action'}, 'scan.refresh', 'Refresh re-reads the scan pool');
my $scan_scroll = subs::ui_protocol_action('scan', { type => 'action', kind => 'scroll', target => 'pages', value => '24' });
ok($scan_scroll->{'handled'}, 'scrolling the page list is handled');
my $scan_refresh = subs::ui_protocol_action('scan', { type => 'action', kind => 'press', target => 'refresh', value => 'scan.refresh' });
ok($scan_refresh->{'handled'} && $scan_refresh->{'force'}, 'scan refresh asks for a fresh state');
my $empty_scan = subs::ui_protocol_state('scan', 480, 320, { pages => [] }, 2);
my %empty_scan_item = map { ($_->{'id'} // '') => $_ } @{ $empty_scan->{'items'} || [] };
like($empty_scan_item{'empty'}{'text'}, qr/No pages waiting/, 'an empty scan pool says so');
{
	no warnings 'once';
	local *subs::scan_pool_items = sub { return [ { file_uuid => 'f9', name => 'new.jpg', file_type => 'image', kind => 'letter', text => '' } ]; };
	my $live = subs::ui_protocol_state('scan', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 page waiting', 'the Scan source reads subs::scan_pool_items');
	is($live_item{'page_0'}{'text'}, 'new.jpg (letter) [image]', 'and lists the page');
}
{
	package FakeScanPoolRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class; }
	sub hashes { return $_[0]->{'rows'}; }
}
{
	no warnings 'once';
	require "$root/lib/JawnOS/Domain/Scan.pm";
	my $rows = [ {
		uuid => 'scan-1', server_time => 100, warranty => 0,
		file => '[{"uuid":"f1","f":"/tmp/page.jpg","ocr":"SEALED","server_time":100}]',
	} ];
	local *subs::db_select = sub { return FakeScanPoolRows->new($rows); };
	local *subs::media_file_type = sub { return 'image'; };
	local *subs::note_decrypter = sub {
		my ($key, $sealed) = @_;
		return $key eq 'house-key' && $sealed eq 'SEALED'
			? "ACME HARDWARE\nSubtotal 4.10\nTOTAL \$4.43\nCARD 4.43" : '';
	};
	my $items = subs::scan_pool_items('house-key');
	is($items->[0]{'kind'}, 'receipt', 'the domain reader decrypts OCR with the supplied key');
	like($items->[0]{'text'}, qr/TOTAL \$4\.43/, 'and returns the page text');
	my $locked = subs::scan_pool_items('');
	is($locked->[0]{'text'}, '', 'an empty key leaves the OCR text blank');
	is($locked->[0]{'kind'}, 'blank', 'and the kind blank');
}

like($design, qr/A1 Market, Warehouse, Accounting, Cards and Scan protocol screens landed/, 'the design note records the five new screens');
like($matrix, qr/Market, Warehouse, Accounting, Cards and Scan are ported to protocol screens/, 'and the acceptance plan names them');

my $travel_state = {
	places => [ { app => 'home', name => 'Home', lat => 45.5, lon => -75.25 } ],
	trips => [ { uuid => 't1', app => 'home', name => 'Home', at => '2026-12-24', fixes => 3 } ],
	zone => 'UTC',
	scroll => 0,
};
my $travel_ui = subs::ui_protocol_state('travel', 480, 320, $travel_state, 1);
my %travel_item = map { ($_->{'id'} // '') => $_ } @{ $travel_ui->{'items'} || [] };
is($travel_item{'title'}{'text'}, 'Travel', 'the Travel screen has its title');
is($travel_item{'count'}{'text'}, '1 place - 1 trip', 'and the place and trip counts');
is($travel_item{'travel'}{'role'}, 'list', 'with a scrollable travel list');
is($travel_item{'place_0'}{'text'}, 'Home - 45.5000, -75.2500', 'and a place row with its coordinates');
is($travel_item{'trip_0'}{'text'}, 'Home - 2026-12-24 - 3 fixes', 'and a trip row with its day and fixes');
is($travel_item{'refresh'}{'action'}, 'travel.refresh', 'Refresh re-reads travel');
my $travel_scroll = subs::ui_protocol_action('travel', { type => 'action', kind => 'scroll', target => 'travel', value => '24' });
ok($travel_scroll->{'handled'}, 'scrolling the travel list is handled');
my $travel_refresh = subs::ui_protocol_action('travel', { type => 'action', kind => 'press', target => 'refresh', value => 'travel.refresh' });
ok($travel_refresh->{'handled'} && $travel_refresh->{'force'}, 'travel refresh asks for a fresh state');
my $empty_travel = subs::ui_protocol_state('travel', 480, 320, { places => [], trips => [] }, 2);
my %empty_travel_item = map { ($_->{'id'} // '') => $_ } @{ $empty_travel->{'items'} || [] };
like($empty_travel_item{'empty'}{'text'}, qr/No travel entries/, 'an empty travel log says so');
{
	no warnings 'once';
	local *subs::travel_place_list = sub { return [ { app => 'home', name => 'Home', lat => 1, lon => 2 } ]; };
	local *subs::travel_trip_list = sub { return [ { uuid => 't9', app => 'home', name => 'Home', at => 1766539200000, fixes => 2 } ]; };
	local *subs::clock_zone_house = sub { return 'UTC'; };
	local *subs::rightNow = sub { return 1798241764000; };
	%subs::UI_PROTOCOL_TRAVEL_VIEW = (scroll => 0, scroll_max => 0, period => 30, uuid => '', trips => []);
	my $live = subs::ui_protocol_state('travel', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 place - 1 trip', 'the Travel source reads travel_place_list and travel_trip_list');
	like($live_item{'trip_0'}{'text'}, qr/^Home - \d{4}-\d{2}-\d{2} - 2 fixes$/, 'and formats the trip line');
}
{
	no warnings 'once';
	require JawnOS::Domain::GuideTravel;
	local *subs::_guide_travel_places = sub { return [ { app => 'home', name => 'Home', lat => 1.5, lon => 2.5 } ]; };
	local *subs::_guide_travel_trips = sub { return [
		{ uuid => 'a', app => 'home', name => 'Home', at => 100, fixes => 1 },
		{ uuid => 'b', app => 'home', name => 'Home', at => 200, fixes => 2 },
	] };
	my $places = subs::travel_place_list();
	is($places->[0]{'lat'}, 1.5, 'travel_place_list wraps the place reader');
	my $trips = subs::travel_trip_list(0, 1000);
	is($trips->[0]{'at'}, 200, 'travel_trip_list returns newest first');
	is($trips->[1]{'at'}, 100, 'and keeps the older trip next');
}

my $inventory_state = {
	apps => [
		{ app => 'app', name => 'App', records => 3, duration => 3600000, duration_text => '1 hr', total => 12.5 },
		{ app => 'house', name => 'House', records => 1, duration => 0, duration_text => '', total => 0 },
	],
	scroll => 0,
};
my $inventory_ui = subs::ui_protocol_state('inventory', 480, 320, $inventory_state, 1);
my %inventory_item = map { ($_->{'id'} // '') => $_ } @{ $inventory_ui->{'items'} || [] };
is($inventory_item{'title'}{'text'}, 'Inventory', 'the Inventory screen has its title');
is($inventory_item{'count'}{'text'}, '2 apps', 'and the tracked app count');
is($inventory_item{'apps'}{'role'}, 'list', 'with a scrollable app list');
is($inventory_item{'app_0'}{'text'}, 'App - 3 records - 1 hr - $12.50', 'and a row with records, duration and total');
is($inventory_item{'app_1'}{'text'}, 'House - 1 record', 'and a row with a single record');
is($inventory_item{'refresh'}{'action'}, 'inventory.refresh', 'Refresh re-reads the inventory');
my $inventory_scroll = subs::ui_protocol_action('inventory', { type => 'action', kind => 'scroll', target => 'apps', value => '24' });
ok($inventory_scroll->{'handled'}, 'scrolling the inventory list is handled');
my $inventory_refresh = subs::ui_protocol_action('inventory', { type => 'action', kind => 'press', target => 'refresh', value => 'inventory.refresh' });
ok($inventory_refresh->{'handled'} && $inventory_refresh->{'force'}, 'inventory refresh asks for a fresh state');
my $empty_inventory = subs::ui_protocol_state('inventory', 480, 320, { apps => [] }, 2);
my %empty_inventory_item = map { ($_->{'id'} // '') => $_ } @{ $empty_inventory->{'items'} || [] };
like($empty_inventory_item{'empty'}{'text'}, qr/No tracked apps/, 'an empty inventory says so');
{
	no warnings 'once';
	local *subs::inventory_app_overview = sub { return [ { app => 'app', name => 'App', records => 2, duration => 5000, duration_text => '5 sec', total => 0 } ]; };
	my $live = subs::ui_protocol_state('inventory', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 app', 'the Inventory source reads inventory_app_overview');
	is($live_item{'app_0'}{'text'}, 'App - 2 records - 5 sec', 'and lists the tracked app');
}
{
	no warnings 'once';
	local *subs::db_query = sub { return bless { rows => [
		{ app_name => 'app', records => 3, duration => 3600000, total => 0 },
		{ app_name => '', records => 1, duration => 0, total => 0 },
	] }, 'FakePeopleRows'; };
	local *subs::format_name = sub { my $n = shift; return ucfirst $n; };
	local *subs::duration_sayer = sub { return '1 hr'; };
	my $overview = subs::inventory_app_overview();
	is(scalar @{$overview}, 1, 'inventory_app_overview skips blank apps');
	is($overview->[0]{'name'}, 'App', 'and formats the app name');
	is($overview->[0]{'records'}, 3, 'with its record count');
	is($overview->[0]{'duration_text'}, '1 hr', 'and its duration text');
}

my $folders_state = {
	ok => 1, name => 'Home',
	entries => [
		{ name => 'docs', dir => 1, sealed => 0 },
		{ name => 'note.txt', dir => 0, sealed => 0 },
		{ name => 'secret.enc', dir => 0, sealed => 1 },
	],
	scroll => 0,
};
my $folders_ui = subs::ui_protocol_state('folders', 480, 320, $folders_state, 1);
my %folders_item = map { ($_->{'id'} // '') => $_ } @{ $folders_ui->{'items'} || [] };
is($folders_item{'title'}{'text'}, 'Folders', 'the Folders screen has its title');
is($folders_item{'count'}{'text'}, 'Home - 3 entries', 'and the folder entry count');
is($folders_item{'entries'}{'role'}, 'list', 'with a scrollable entry list');
is($folders_item{'entry_0'}{'text'}, 'docs/', 'and a folder row with a slash');
is($folders_item{'entry_1'}{'text'}, 'note.txt', 'and a plain file row');
is($folders_item{'entry_2'}{'text'}, 'secret.enc (sealed)', 'and a sealed name marked sealed');
is($folders_item{'refresh'}{'action'}, 'folders.refresh', 'Refresh re-reads the folder');
my $folders_scroll = subs::ui_protocol_action('folders', { type => 'action', kind => 'scroll', target => 'entries', value => '24' });
ok($folders_scroll->{'handled'}, 'scrolling the entry list is handled');
my $folders_refresh = subs::ui_protocol_action('folders', { type => 'action', kind => 'press', target => 'refresh', value => 'folders.refresh' });
ok($folders_refresh->{'handled'} && $folders_refresh->{'force'}, 'folders refresh asks for a fresh state');
my $locked_folders = subs::ui_protocol_state('folders', 480, 320, { ok => 0, locked => 1, entries => [] }, 2);
my %locked_folders_item = map { ($_->{'id'} // '') => $_ } @{ $locked_folders->{'items'} || [] };
is($locked_folders_item{'count'}{'text'}, 'Locked', 'a locked folder says so');
is($locked_folders_item{'empty'}{'text'}, 'Folder is locked', 'with a locked placeholder');
my $error_folders = subs::ui_protocol_state('folders', 480, 320, { ok => 0, error => 'That folder is not inside your home.', entries => [] }, 3);
my %error_folders_item = map { ($_->{'id'} // '') => $_ } @{ $error_folders->{'items'} || [] };
like($error_folders_item{'count'}{'text'}, qr/not inside your home/, 'a refused folder shows the reason');
my $empty_folders = subs::ui_protocol_state('folders', 480, 320, { ok => 1, name => 'Home', entries => [] }, 4);
my %empty_folders_item = map { ($_->{'id'} // '') => $_ } @{ $empty_folders->{'items'} || [] };
is($empty_folders_item{'count'}{'text'}, 'Home - No entries', 'an empty folder says No entries');
is($empty_folders_item{'empty'}{'text'}, 'This folder is empty', 'with an empty placeholder');
{
	no warnings 'once';
	local *subs::folders_home_listing = sub { return { ok => 1, name => 'Home', entries => [ { name => 'docs', dir => 1, sealed => 0 } ] }; };
	local *subs::folders_pending_queue = sub { return []; };
	local *subs::folders_home_status = sub { return { ok => 1, free_text => '', total_text => '' }; };
	%subs::UI_PROTOCOL_FOLDERS_VIEW = (scroll => 0, scroll_max => 0, rel => '', names => [], dirs => []);
	my $live = subs::ui_protocol_state('folders', 480, 320, undef, 5);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, 'Home - 1 entry', 'the Folders source reads folders_home_listing');
	is($live_item{'entry_0'}{'text'}, 'docs/', 'and lists the entry');
}
{
	no warnings 'once';
	local *subs::_guide_folders_private_open = sub { return 0; };
	my $locked = subs::folders_home_listing('');
	ok($locked->{'locked'}, 'folders_home_listing returns the private lock');
	is(scalar @{ $locked->{'entries'} || [] }, 0, 'without naming any entry');
	local *subs::_guide_folders_private_open = sub { return 1; };
	my $tmpdir = tempdir(CLEANUP => 1);
	mkdir "$tmpdir/docs";
	write_file("$tmpdir/note.txt", 'x');
	write_file("$tmpdir/secret.enc", 'x');
	local *subs::_guide_folders_home_dir = sub { return $tmpdir; };
	local *subs::_guide_folders_resolve_path = sub { return $tmpdir; };
	local *subs::_guide_folders_display_name = sub { return 'Home'; };
	local *subs::path_is_under = sub { return 1; };
	local *subs::path_is_within = sub { return 1; };
	my $listing = subs::folders_home_listing('');
	ok($listing->{'ok'}, 'folders_home_listing reads an unlocked home folder');
	is($listing->{'entries'}[0]{'name'}, 'docs', 'a folder sorts before files');
	is($listing->{'entries'}[0]{'dir'}, 1, 'and is marked a folder');
	is($listing->{'entries'}[2]{'name'}, 'secret.enc', 'and a sealed name is last');
	is($listing->{'entries'}[2]{'sealed'}, 1, 'and marked sealed');
}

my $chat_state = {
	conversations => [
		{ key => 'c:1', name => 'Ada', kind => 'chat', preview => 'hi there', unread => 2, latest_ts => 1000 },
		{ key => 'p:2', name => 'Bob', kind => 'text', preview => '', unread => 0, latest_ts => 500 },
	],
	scroll => 0,
};
my $chat_ui = subs::ui_protocol_state('chat', 480, 320, $chat_state, 1);
my %chat_item = map { ($_->{'id'} // '') => $_ } @{ $chat_ui->{'items'} || [] };
is($chat_item{'title'}{'text'}, 'Chat', 'the Chat screen has its title');
is($chat_item{'count'}{'text'}, '2 conversations', 'and the conversation count');
is($chat_item{'conversations'}{'role'}, 'list', 'with a scrollable conversation list');
is($chat_item{'conversation_0'}{'text'}, 'Ada (chat); latest: hi there; 2 unread', 'and a row with preview and unread count');
is($chat_item{'conversation_1'}{'text'}, 'Bob (text)', 'and a quiet conversation');
is($chat_item{'refresh'}{'action'}, 'chat.refresh', 'Refresh re-reads the chats');
my $chat_scroll = subs::ui_protocol_action('chat', { type => 'action', kind => 'scroll', target => 'conversations', value => '24' });
ok($chat_scroll->{'handled'}, 'scrolling the conversation list is handled');
my $chat_refresh = subs::ui_protocol_action('chat', { type => 'action', kind => 'press', target => 'refresh', value => 'chat.refresh' });
ok($chat_refresh->{'handled'} && $chat_refresh->{'force'}, 'chat refresh asks for a fresh state');
my $empty_chat = subs::ui_protocol_state('chat', 480, 320, { conversations => [] }, 2);
my %empty_chat_item = map { ($_->{'id'} // '') => $_ } @{ $empty_chat->{'items'} || [] };
like($empty_chat_item{'empty'}{'text'}, qr/No conversations/, 'an empty chat list says so');
{
	no warnings 'once';
	local *subs::chat_conversation_list = sub { return [ { name => 'Ada', kind => 'chat', preview => 'hello', unread => 1 } ]; };
	my $live = subs::ui_protocol_state('chat', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 conversation', 'the Chat source reads chat_conversation_list');
	is($live_item{'conversation_0'}{'text'}, 'Ada (chat); latest: hello; 1 unread', 'and lists the conversation');
}
{
	no warnings 'once';
	require JawnOS::Domain::GuideChat;
	local *subs::_guide_chat_me = sub { return 'me'; };
	local *subs::_guide_chat_suds = sub { return 'key'; };
	local *subs::_guide_chat_text = sub { my ($suds, $row, $cap) = @_; return $row->{'body'} // ''; };
	local *subs::_guide_chat_conversations = sub { return [
		{ key => 'c:1', kind => 'chat', name => 'Ada', latest_ts => 100, unread => 2, latest => { body => 'hi', _incoming => 1 } },
		{ key => 'p:2', kind => 'sms', name => 'Bob', latest_ts => 50, unread => 0, latest => { body => 'yo', _incoming => 0 } },
	] };
	my $list = subs::chat_conversation_list();
	is(scalar @{$list}, 2, 'chat_conversation_list returns the conversations');
	is($list->[0]{'preview'}, 'hi', 'an incoming preview has no Me prefix');
	is($list->[1]{'preview'}, 'Me: yo', 'and an outgoing preview is prefixed');
}

my $measures_state = {
	measures => [
		{ key => 'steps', name => 'Steps', app => 'Health', pv => '1200' },
		{ key => 'weight', name => 'weight', app => '', pv => '' },
	],
	scroll => 0,
};
my $measures_ui = subs::ui_protocol_state('measures', 480, 320, $measures_state, 1);
my %measures_item = map { ($_->{'id'} // '') => $_ } @{ $measures_ui->{'items'} || [] };
is($measures_item{'title'}{'text'}, 'Measures', 'the Measures screen has its title');
is($measures_item{'count'}{'text'}, '2 measures', 'and the measure count');
is($measures_item{'measures'}{'role'}, 'list', 'with a scrollable measure list');
is($measures_item{'measure_0'}{'text'}, 'Steps (steps) - Health - 1200', 'and a row with name, key, app and PV');
is($measures_item{'measure_1'}{'text'}, 'weight', 'and a bare measure row');
is($measures_item{'refresh'}{'action'}, 'measures.refresh', 'Refresh re-reads measures');
my $measures_scroll = subs::ui_protocol_action('measures', { type => 'action', kind => 'scroll', target => 'measures', value => '24' });
ok($measures_scroll->{'handled'}, 'scrolling the measure list is handled');
my $measures_refresh = subs::ui_protocol_action('measures', { type => 'action', kind => 'press', target => 'refresh', value => 'measures.refresh' });
ok($measures_refresh->{'handled'} && $measures_refresh->{'force'}, 'measures refresh asks for a fresh state');
my $empty_measures = subs::ui_protocol_state('measures', 480, 320, { measures => [] }, 2);
my %empty_measures_item = map { ($_->{'id'} // '') => $_ } @{ $empty_measures->{'items'} || [] };
like($empty_measures_item{'empty'}{'text'}, qr/No measures/, 'an empty measure list says so');
{
	no warnings 'once';
	local *subs::settings_grabber = sub { return { measures => '{"steps":{"name":"Steps","app":"health","pv":"1200"},"weight":{}}' }; };
	local *subs::format_name = sub { my $n = shift; return ucfirst $n; };
	my $live = subs::ui_protocol_state('measures', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 measures', 'the Measures source reads settings.measures');
	is($live_item{'measure_0'}{'text'}, 'Steps (steps) - Health - 1200', 'and formats the measure row');
	is($live_item{'measure_1'}{'text'}, 'weight', 'and a measure with no details');
}

like($design, qr/A1 Travel, Inventory, Folders, Chat and Measures protocol screens landed/, 'the design note records the five new screens');
like($matrix, qr/Travel, Inventory, Folders, Chat and Measures are ported to protocol screens/, 'and the acceptance plan names them');

# --- A1 remaining screens: Appointments, Remote, Security, Studio, Synth ---

my $appointments_state = {
	appointments => [
		{ uuid => 'a1', app => 'Health', label => 'Dentist', type => 'start', at => '2026-12-24' },
		{ uuid => 'a2', app => 'Home', label => 'Boiler check', type => '', at => 1766539200000 },
	],
	zone => 'UTC',
	scroll => 0,
};
my $appointments_ui = subs::ui_protocol_state('appointments', 480, 320, $appointments_state, 1);
my %appointments_item = map { ($_->{'id'} // '') => $_ } @{ $appointments_ui->{'items'} || [] };
is($appointments_item{'title'}{'text'}, 'Appointments', 'the Appointments screen has its title');
is($appointments_item{'count'}{'text'}, '2 appointments', 'and the appointment count');
is($appointments_item{'appointments'}{'role'}, 'list', 'with a scrollable appointment list');
is($appointments_item{'appointment_0'}{'text'}, 'Dentist - Health - 2026-12-24 - start', 'and a row with label, app, day and type');
like($appointments_item{'appointment_1'}{'text'}, qr/^Boiler check - Home - \d{4}-\d{2}-\d{2}$/, 'and a row with a numeric timestamp');
is($appointments_item{'refresh'}{'action'}, 'appointments.refresh', 'Refresh re-reads the appointments');
my $appointments_scroll = subs::ui_protocol_action('appointments', { type => 'action', kind => 'scroll', target => 'appointments', value => '24' });
ok($appointments_scroll->{'handled'}, 'scrolling the appointment list is handled');
my $appointments_refresh = subs::ui_protocol_action('appointments', { type => 'action', kind => 'press', target => 'refresh', value => 'appointments.refresh' });
ok($appointments_refresh->{'handled'} && $appointments_refresh->{'force'}, 'appointments refresh asks for a fresh state');
my $empty_appointments = subs::ui_protocol_state('appointments', 480, 320, { appointments => [] }, 2);
my %empty_appointments_item = map { ($_->{'id'} // '') => $_ } @{ $empty_appointments->{'items'} || [] };
is($empty_appointments_item{'count'}{'text'}, 'No appointments', 'an empty appointment list says so');
is($empty_appointments_item{'empty'}{'text'}, 'No appointments', 'with a placeholder line');
{
	no warnings 'once';
	local *subs::appointments_recent = sub { return [ { uuid => 'a1', app => 'Health', name => 'Health', label => 'Dentist', type => 'start', at => 1766539200000 } ]; };
	local *subs::clock_zone_house = sub { return 'UTC'; };
	my $live = subs::ui_protocol_state('appointments', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 appointment', 'the Appointments source reads appointments_recent');
	like($live_item{'appointment_0'}{'text'}, qr/^Dentist - Health - \d{4}-\d{2}-\d{2} - start$/, 'and formats the appointment row');
}
{
	no warnings 'once';
	require JawnOS::Domain::GuideAppointments;
	local *subs::db_query = sub { return bless { rows => [
		{ uuid => 'x1', app => 'health', type => 'start', timestamp => '1766539200000', notes => 'Dentist' },
		{ uuid => 'x2', app => 'home', type => 'stop', timestamp => '1766539300000', notes => 'Older' },
	] }, 'FakePeopleRows'; };
	local *subs::format_name = sub { my $n = shift; return ucfirst $n; };
	local *subs::appointment_private_now = sub { return 0; };
	local *subs::private_reachable_now = sub { return 0; };
	local *subs::private_revealed = sub { return 0; };
	my $recent = subs::appointments_recent();
	is(scalar @{$recent}, 2, 'appointments_recent returns the visible rows');
	is($recent->[0]{'uuid'}, 'x2', 'newest first');
	is($recent->[0]{'label'}, 'Older', 'with its label');
	is($recent->[1]{'name'}, 'Health', 'and the formatted app name');
	local *subs::appointment_private_now = sub { return 1; };
	my $gated = subs::appointments_recent();
	is(scalar @{$gated}, 0, 'a private appointment is hidden while the private gate is closed');
	local *subs::private_reachable_now = sub { return 1; };
	local *subs::private_revealed = sub { return 1; };
	my $open = subs::appointments_recent();
	is(scalar @{$open}, 2, 'and shown when the private gate is open');
}

my $remote_state = {
	machines => [
		{ uuid => 'm1', name => 'laptop', address => '10.0.0.5', reachable => 1, privilege => 'citizen' },
		{ uuid => 'm2', name => 'phone', address => '', reachable => 0, privilege => '' },
	],
	scroll => 0,
};
my $remote_ui = subs::ui_protocol_state('remote', 480, 320, $remote_state, 1);
my %remote_item = map { ($_->{'id'} // '') => $_ } @{ $remote_ui->{'items'} || [] };
is($remote_item{'title'}{'text'}, 'Remote', 'the Remote screen has its title');
is($remote_item{'count'}{'text'}, '2 machines', 'and the machine count');
is($remote_item{'machines'}{'role'}, 'list', 'with a scrollable machine list');
is($remote_item{'machine_0'}{'text'}, 'laptop - 10.0.0.5 - reachable - citizen', 'and a peer row with address, state and privilege');
is($remote_item{'machine_1'}{'text'}, 'phone - offline', 'and an offline peer row');
is($remote_item{'refresh'}{'action'}, 'remote.refresh', 'Refresh re-reads the peers');
my $remote_scroll = subs::ui_protocol_action('remote', { type => 'action', kind => 'scroll', target => 'machines', value => '24' });
ok($remote_scroll->{'handled'}, 'scrolling the machine list is handled');
my $remote_refresh = subs::ui_protocol_action('remote', { type => 'action', kind => 'press', target => 'refresh', value => 'remote.refresh' });
ok($remote_refresh->{'handled'} && $remote_refresh->{'force'}, 'remote refresh asks for a fresh state');
my $empty_remote = subs::ui_protocol_state('remote', 480, 320, { machines => [] }, 2);
my %empty_remote_item = map { ($_->{'id'} // '') => $_ } @{ $empty_remote->{'items'} || [] };
is($empty_remote_item{'count'}{'text'}, 'No linked machines', 'an empty Remote list says so');
is($empty_remote_item{'empty'}{'text'}, 'No linked machines', 'with a placeholder line');
{
	no warnings 'once';
	local *subs::signatorial_designer = sub { return 'selfsig'; };
	local *subs::remote_machine_lister = sub { return [
		{ uuid => 's', hostname => 'me', signatorial => 'selfsig', ip => '127.0.0.1' },
		{ uuid => 'm1', hostname => 'laptop', signatorial => 'peersig', ip => '10.0.0.5', connection => 'active', privilege => 'citizen' },
		{ uuid => 'm2', hostname => '', fqdn => 'phone.lan', signatorial => 'phonesig', lan_ip => '10.0.0.6', lan => 'yes' },
	]; };
	my $live = subs::ui_protocol_state('remote', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '2 machines', 'the Remote source reads remote_machine_lister and drops this machine');
	is($live_item{'machine_0'}{'text'}, 'laptop - 10.0.0.5 - reachable - citizen', 'and lists a reachable peer');
	is($live_item{'machine_1'}{'text'}, 'phone.lan - 10.0.0.6 - reachable', 'and a LAN peer by its fqdn and lan address');
}

my $locked_security_state = { locked => 1, reason => 'Security is locked. Unlock it with your fingerprint first.' };
my $locked_security_ui = subs::ui_protocol_state('security', 480, 320, $locked_security_state, 1);
my %locked_security_item = map { ($_->{'id'} // '') => $_ } @{ $locked_security_ui->{'items'} || [] };
is($locked_security_item{'title'}{'text'}, 'Security', 'the Security screen has its title');
is($locked_security_item{'count'}{'text'}, 'Locked', 'a locked Security screen says Locked');
like($locked_security_item{'empty'}{'text'}, qr/Unlock it with your fingerprint/, 'and shows the locked reason');
is($locked_security_item{'refresh'}{'action'}, 'security.refresh', 'Refresh re-reads Security');
my $security_state = { locked => 0, items => [
	{ key => 'lock', label => 'House lock', value => 'the house is open on this device' },
	{ key => 'devices', label => 'Paired devices', value => '2' },
], scroll => 0 };
my $security_ui = subs::ui_protocol_state('security', 480, 320, $security_state, 2);
my %security_item = map { ($_->{'id'} // '') => $_ } @{ $security_ui->{'items'} || [] };
is($security_item{'count'}{'text'}, '2 items', 'an unlocked Security screen counts its items');
is($security_item{'security'}{'role'}, 'list', 'with a scrollable security list');
is($security_item{'item_0'}{'text'}, 'House lock: the house is open on this device', 'and a label: value row');
is($security_item{'item_1'}{'text'}, 'Paired devices: 2', 'and the device count');
my $security_scroll = subs::ui_protocol_action('security', { type => 'action', kind => 'scroll', target => 'security', value => '24' });
ok($security_scroll->{'handled'}, 'scrolling the security list is handled');
my $security_refresh = subs::ui_protocol_action('security', { type => 'action', kind => 'press', target => 'refresh', value => 'security.refresh' });
ok($security_refresh->{'handled'} && $security_refresh->{'force'}, 'security refresh asks for a fresh state');
{
	no warnings 'once';
	require JawnOS::Domain::GuideSecurity;
	local *subs::private_reachable_now = sub { return 0; };
	local *subs::private_revealed = sub { return 0; };
	my $overview = subs::security_overview();
	ok($overview->{'locked'}, 'security_overview keeps the fingerprint gate closed');
	is(scalar @{ $overview->{'items'} || [] }, 0, 'and returns no items while locked');
	local *subs::private_reachable_now = sub { return 1; };
	local *subs::private_revealed = sub { return 1; };
	local *subs::_guide_security_device = sub { return 'dev1'; };
	local *subs::_guide_security_house_lock = sub { return { has_padlock => 1, locked => 0, contexts => ['general'] }; };
	local *subs::_guide_security_devices = sub { return [ { name => 'phone', kind => 'phone' }, { name => 'laptop', kind => 'app' } ]; };
	local *subs::_guide_security_pending_requests = sub { return [ { name => 'tablet', status => 'pending' } ]; };
	local *subs::_guide_security_setting_present = sub { return 1; };
	local *subs::_guide_security_shamir = sub { return { k => 2, n => 3 }; };
	local *subs::_guide_security_share_counts = sub { return { held => 3, holders => 2, open => 0, has_set => 1 }; };
	local *subs::_guide_security_rotation = sub { return { pending => 0, phase => 'unknown', last => undef }; };
	local *subs::lockdown_active = sub { return 0; };
	my $sec_open = subs::security_overview();
	is($sec_open->{'locked'}, 0, 'security_overview opens with the fingerprint gate');
	my %by = map { $_->{'key'} => $_->{'value'} } @{ $sec_open->{'items'} || [] };
	is($by{'lock'}, 'the house is open on this device', 'and reports the house lock');
	is($by{'devices'}, '2', 'the paired device count');
	is($by{'pending'}, '1', 'the waiting request count');
	is($by{'shares'}, '3 held, 2 holders (2 of 3)', 'the key share counts and policy');
	is($by{'rotation'}, 'never', 'and the rotation state');
	local *subs::security_overview = sub { return { ok => 1, locked => 1, reason => 'Locked by gate.' }; };
	my $locked_live = subs::ui_protocol_state('security', 480, 320, undef, 3);
	my %locked_live_item = map { ($_->{'id'} // '') => $_ } @{ $locked_live->{'items'} || [] };
	is($locked_live_item{'count'}{'text'}, 'Locked', 'the Security source follows the locked overview');
	is($locked_live_item{'empty'}{'text'}, 'Locked by gate.', 'and shows its reason');
}

my $studio_state = {
	songs => [
		{ uuid => 's1', name => 'Demo', at => '2026-12-24' },
		{ uuid => 's2', name => 'Second', at => 1766539200000 },
	],
	last_name => 'Demo',
	engine => { state => 'ready', backend => 'alsa', device => 'hw:0' },
	transport => { state => 'stopped' },
	zone => 'UTC',
	scroll => 0,
};
my $studio_ui = subs::ui_protocol_state('studio', 480, 320, $studio_state, 1);
my %studio_item = map { ($_->{'id'} // '') => $_ } @{ $studio_ui->{'items'} || [] };
is($studio_item{'title'}{'text'}, 'Studio', 'the Studio screen has its title');
is($studio_item{'count'}{'text'}, '2 songs', 'and the song count');
is($studio_item{'last'}{'text'}, 'Last song: Demo', 'and the last song line');
is($studio_item{'engine'}{'text'}, 'Engine: ready - alsa (hw:0)', 'and the engine status');
is($studio_item{'transport'}{'text'}, 'Transport: stopped', 'and the transport state');
is($studio_item{'songs'}{'role'}, 'list', 'with a scrollable song list');
is($studio_item{'song_0'}{'text'}, 'Demo - 2026-12-24', 'and a song row with its date');
like($studio_item{'song_1'}{'text'}, qr/^Second - \d{4}-\d{2}-\d{2}$/, 'and a numeric song date');
is($studio_item{'refresh'}{'action'}, 'studio.refresh', 'Refresh re-reads Studio');
my $studio_scroll = subs::ui_protocol_action('studio', { type => 'action', kind => 'scroll', target => 'songs', value => '24' });
ok($studio_scroll->{'handled'}, 'scrolling the song list is handled');
my $studio_refresh = subs::ui_protocol_action('studio', { type => 'action', kind => 'press', target => 'refresh', value => 'studio.refresh' });
ok($studio_refresh->{'handled'} && $studio_refresh->{'force'}, 'studio refresh asks for a fresh state');
my $empty_studio = subs::ui_protocol_state('studio', 480, 320, { songs => [] }, 2);
my %empty_studio_item = map { ($_->{'id'} // '') => $_ } @{ $empty_studio->{'items'} || [] };
is($empty_studio_item{'count'}{'text'}, 'No studio songs', 'an empty Studio says No studio songs');
is($empty_studio_item{'engine'}{'text'}, 'Engine: not running', 'and says the engine is not running');
is($empty_studio_item{'empty'}{'text'}, 'No studio songs', 'with a placeholder line');
{
	no warnings 'once';
	require JawnOS::Domain::GuideStudio;
	local *subs::_guide_studio_songs = sub { return [ { uuid => 's9', app => 'song', name => 'Take nine', timestamp => '1766539200000' } ]; };
	local *subs::_guide_studio_last_song = sub { return { uuid => 's9', name => 'Take nine' }; };
	local *subs::_guide_studio_engine_data = sub { return { state => 'ready', backend => 'pipewire', device => 'out' }; };
	local *subs::_guide_studio_transport_data = sub { return { state => 'playing' }; };
	local *subs::_guide_studio_library = sub { return []; };
	local *subs::clock_zone_house = sub { return 'UTC'; };
	my $overview = subs::studio_overview();
	is($overview->{'songs'}[0]{'name'}, 'Take nine', 'studio_overview reads the song rows');
	is($overview->{'last_name'}, 'Take nine', 'and the last song');
	is($overview->{'engine'}{'state'}, 'ready', 'and the engine state');
	is($overview->{'transport'}{'state'}, 'playing', 'and the transport state');
	is($overview->{'pedalboards'}, 0, 'and the saved pedalboard count');
	my $live = subs::ui_protocol_state('studio', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 song', 'the Studio source reads studio_overview');
	is($live_item{'last'}{'text'}, 'Last song: Take nine', 'and shows the last song');
	is($live_item{'engine'}{'text'}, 'Engine: ready - pipewire (out)', 'and the engine line');
}

my $synth_state = {
	families => [
		{ name => 'Bass', count => 2, presets => [ 'Sub', 'Pluck' ] },
		{ name => 'Pad', count => 1, presets => [ 'Soft' ] },
	],
	total_families => 2,
	total_presets => 3,
	scroll => 0,
};
my $synth_ui = subs::ui_protocol_state('synth', 480, 320, $synth_state, 1);
my %synth_item = map { ($_->{'id'} // '') => $_ } @{ $synth_ui->{'items'} || [] };
is($synth_item{'title'}{'text'}, 'Synth', 'the Synth screen has its title');
is($synth_item{'count'}{'text'}, '2 families - 3 presets', 'and the family and preset counts');
is($synth_item{'families'}{'role'}, 'list', 'with a scrollable family list');
is($synth_item{'family_0'}{'text'}, 'Bass - 2 presets', 'and a family row with its preset count');
is($synth_item{'family_1'}{'text'}, 'Pad - 1 preset', 'and a single-preset family');
is($synth_item{'refresh'}{'action'}, 'synth.refresh', 'Refresh re-reads Synth');
my $synth_scroll = subs::ui_protocol_action('synth', { type => 'action', kind => 'scroll', target => 'families', value => '24' });
ok($synth_scroll->{'handled'}, 'scrolling the family list is handled');
my $synth_refresh = subs::ui_protocol_action('synth', { type => 'action', kind => 'press', target => 'refresh', value => 'synth.refresh' });
ok($synth_refresh->{'handled'} && $synth_refresh->{'force'}, 'synth refresh asks for a fresh state');
my $empty_synth = subs::ui_protocol_state('synth', 480, 320, { families => [] }, 2);
my %empty_synth_item = map { ($_->{'id'} // '') => $_ } @{ $empty_synth->{'items'} || [] };
is($empty_synth_item{'count'}{'text'}, 'No synth presets', 'an empty Synth library says so');
is($empty_synth_item{'empty'}{'text'}, 'No synth presets', 'with a placeholder line');
{
	no warnings 'once';
	require JawnOS::Domain::GuideSynth;
	local *subs::_guide_synth_library = sub { return { families => [ { name => 'Bass', count => 2, presets => [ 'Sub', 'Pluck' ] } ], presets => [], total_families => 1, total_presets => 2 }; };
	my $overview = subs::synth_overview();
	is($overview->{'families'}[0]{'name'}, 'Bass', 'synth_overview reads the library families');
	is($overview->{'families'}[0]{'count'}, 2, 'with their preset counts');
	is($overview->{'total_presets'}, 2, 'and the total preset count');
	my $live = subs::ui_protocol_state('synth', 480, 320, undef, 3);
	my %live_item = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($live_item{'count'}{'text'}, '1 family - 2 presets', 'the Synth source reads synth_overview');
	is($live_item{'family_0'}{'text'}, 'Bass - 2 presets', 'and lists the family');
}
{
	no warnings 'once';
	my $dir = tempdir(CLEANUP => 1);
	my $js = "$dir/presets.js";
	open(my $fh, '>', $js) or die "open $js: $!";
	print $fh "var SYNTH_PRESETS = [\n"
		. "  { name: 'Bass', base: {}, presets: [ ['Sub', { cutoff: 200 }], ['Pluck', {}] ] },\n"
		. "  { name: 'Pad', base: {}, presets: [ ['Soft', { cutoff: 900 }] ] }\n"
		. "];\n";
	close $fh;
	local *subs::_guide_synth_library_file = sub { return $js; };
	my $overview = subs::synth_overview();
	is($overview->{'total_families'}, 2, 'synth_overview parses the presets file families');
	is($overview->{'total_presets'}, 3, 'and counts its presets');
	is($overview->{'families'}[0]{'name'}, 'Bass', 'naming the first family');
	is(scalar @{ $overview->{'families'}[0]{'presets'} || [] }, 2, 'with its preset names');
}

# --- A1 depth: Folders navigation, Inventory measures, Travel route detail ---

{
	no warnings 'once';
	local *subs::folders_home_listing = sub {
		my $rel = shift;
		return { ok => 1, name => length $rel ? 'Docs' : 'Home', path => '/home/x', rel => $rel,
			entries => length $rel
				? [ { name => 'plan.txt', dir => 0, sealed => 0 } ]
				: [ { name => 'docs', dir => 1, sealed => 0 }, { name => 'note.txt', dir => 0, sealed => 0 } ] };
	};
	local *subs::folders_pending_queue = sub { return [ { id => 'j1', task => 'cloud_sync', state => 'active', line => 'job j1; cloud sync; is active' } ]; };
	local *subs::folders_home_status = sub { return { ok => 1, free_text => '12 GB', total_text => '100 GB' }; };
	%subs::UI_PROTOCOL_FOLDERS_VIEW = (scroll => 0, scroll_max => 0, rel => '', names => [], dirs => []);
	my $live = subs::ui_protocol_state('folders', 480, 320, undef, 10);
	my %li = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($li{'space'}{'text'}, 'Free space: 12 GB of 100 GB', 'the Folders screen shows the free space');
	is($li{'pending_count'}{'text'}, '1 pending', 'and the pending job count');
	is($li{'pending_0'}{'text'}, 'job j1; cloud sync; is active', 'with the pending job row');
	is($li{'entry_0'}{'action'}, 'folders.open:0', 'a folder row opens the child folder');
	ok(!defined $li{'entry_1'}{'action'}, 'a file row has no open action');
	my $opened = subs::ui_protocol_action('folders', { type => 'action', kind => 'press', target => 'entry_0', value => 'folders.open:0' });
	ok($opened->{'handled'} && $opened->{'changed'}, 'opening a child folder is handled');
	is(subs::_ui_protocol_folders_view()->{'rel'}, 'docs', 'and enters the child folder');
	my $child = subs::ui_protocol_state('folders', 480, 320, undef, 11);
	my %ci = map { ($_->{'id'} // '') => $_ } @{ $child->{'items'} || [] };
	is($ci{'count'}{'text'}, 'Docs - 1 entry', 'the child folder listing is shown');
	is($ci{'back'}{'action'}, 'folders.back', 'with a Back button');
	my $back = subs::ui_protocol_action('folders', { type => 'action', kind => 'press', target => 'back', value => 'folders.back' });
	ok($back->{'handled'} && $back->{'changed'}, 'going back is handled');
	is(subs::_ui_protocol_folders_view()->{'rel'}, '', 'and returns to the home listing');
}
{
	no warnings 'once';
	require JawnOS::Domain::GuideFolders;
	local *subs::_guide_folders_jobs = sub { return [
		{ id => 'j1', task => 'archive_transfer', state => 'active', item => { path => '/home/x/a.enc' }, progress => '50%' },
		{ id => 'j2', task => 'cloud_sync', state => 'done' },
	]; };
	my $queue = subs::folders_pending_queue();
	is(scalar @{$queue}, 1, 'folders_pending_queue keeps the active/inactive jobs');
	is($queue->[0]{'id'}, 'j1', 'with the job id');
	is($queue->[0]{'line'}, 'job j1; archive transfer; is active; for a.enc (sealed); 50%', 'and a bounded job line');
	local *subs::_guide_folders_self_space = sub { return { status => 'ok', free_bytes => 2000, total_bytes => 10000 }; };
	local *subs::data_size = sub { my $n = shift; return $n == 2000 ? '2 KB' : '10 KB'; };
	my $status = subs::folders_home_status();
	is($status->{'ok'}, 1, 'folders_home_status reports the space');
	is($status->{'free_text'}, '2 KB', 'with the free text');
	is($status->{'total_text'}, '10 KB', 'and the total text');
}
{
	no warnings 'once';
	local *subs::inventory_app_overview = sub { return [ { app => 'app', name => 'App', records => 2, duration => 5000, duration_text => '5 sec', total => 0 } ]; };
	local *subs::inventory_app_measures = sub { return [
		{ name => 'steps', count => 2, total => 3000, high => 2000, low => 1000, last => 2000, unit => '' },
		{ name => 'weight', count => 1, total => 70, high => 70, low => 70, last => 70, unit => 'kg' },
	]; };
	%subs::UI_PROTOCOL_INVENTORY_VIEW = (scroll => 0, scroll_max => 0, app => '', measure => 0, apps => [], measure_count => 0);
	my $overview = subs::ui_protocol_state('inventory', 480, 320, undef, 10);
	my %oi = map { ($_->{'id'} // '') => $_ } @{ $overview->{'items'} || [] };
	is($oi{'app_0'}{'action'}, 'inventory.select:0', 'an app row selects the app');
	my $sel = subs::ui_protocol_action('inventory', { type => 'action', kind => 'press', target => 'app_0', value => 'inventory.select:0' });
	ok($sel->{'handled'} && $sel->{'changed'}, 'selecting an app is handled');
	is(subs::_ui_protocol_inventory_view()->{'app'}, 'app', 'and remembers the app');
	my $measured = subs::ui_protocol_state('inventory', 480, 320, undef, 11);
	my %mi = map { ($_->{'id'} // '') => $_ } @{ $measured->{'items'} || [] };
	is($mi{'count'}{'text'}, 'App - 2 measures', 'the measures view names the app and count');
	is($mi{'measure'}{'text'}, 'steps - 2 readings - last 2000 (high 2000, low 1000)', 'and shows the first measure');
	is($mi{'measure_btn'}{'action'}, 'inventory.measure', 'with a Measure button');
	is($mi{'back'}{'action'}, 'inventory.back', 'and a Back button');
	my $next = subs::ui_protocol_action('inventory', { type => 'action', kind => 'press', target => 'measure_btn', value => 'inventory.measure' });
	ok($next->{'handled'} && $next->{'changed'}, 'cycling the measure is handled');
	is(subs::_ui_protocol_inventory_view()->{'measure'}, 1, 'and moves to the next measure');
	my $second = subs::ui_protocol_state('inventory', 480, 320, undef, 12);
	my %s2 = map { ($_->{'id'} // '') => $_ } @{ $second->{'items'} || [] };
	is($s2{'measure'}{'text'}, 'weight - 1 reading - last 70 kg (high 70 kg, low 70 kg)', 'the second measure is shown');
	my $back = subs::ui_protocol_action('inventory', { type => 'action', kind => 'press', target => 'back', value => 'inventory.back' });
	ok($back->{'handled'} && $back->{'changed'}, 'going back is handled');
	is(subs::_ui_protocol_inventory_view()->{'app'}, '', 'and returns to the overview');
}
{
	no warnings 'once';
	require JawnOS::Domain::GuideInventory;
	local *subs::unformat_name = sub { return lc shift; };
	local *subs::settings_grabber = sub { return { app_measures => '{"steps":{"unit":"steps"}}' }; };
	local *subs::db_query = sub { return bless { rows => [
		{ uuid => 'r1', app => 'app', timestamp => '1000', measures => '[{"steps":100},{"steps":300,"weight":70}]' },
		{ uuid => 'r2', app => 'app', timestamp => '2000', measures => '[{"steps":200}]' },
	] }, 'FakePeopleRows'; };
	my $rows = subs::inventory_app_measures('App');
	my %by = map { $_->{'name'} => $_ } @{$rows};
	ok($by{'steps'}, 'inventory_app_measures reads the app measures');
	is($by{'steps'}{'count'}, 3, 'with the reading count');
	is($by{'steps'}{'total'}, 600, 'the total');
	is($by{'steps'}{'high'}, 300, 'the high');
	is($by{'steps'}{'low'}, 100, 'the low');
	is($by{'steps'}{'last'}, 200, 'and the latest value');
	is($by{'steps'}{'unit'}, 'steps', 'with the configured unit');
	is($by{'weight'}{'last'}, 70, 'and a second measure from the readings');
}
{
	no warnings 'once';
	local *subs::travel_place_list = sub { return [ { app => 'home', name => 'Home', lat => 1, lon => 2 } ]; };
	local *subs::travel_trip_list = sub { return [ { uuid => 't9', app => 'home', name => 'Home', at => 1766539200000, fixes => 2 } ]; };
	local *subs::travel_trip_detail = sub {
		my $uuid = shift;
		return { ok => 1, uuid => $uuid, name => 'Home', at => 1766539200000, fixes => 2,
			distance_text => '1.2 km', places => [ 'Home', 'School' ],
			points => [ { lat => 1, lon => 2, at => 1766539200000 }, { lat => 1.1, lon => 2.1, at => 1766539300000 } ] };
	};
	local *subs::clock_zone_house = sub { return 'UTC'; };
	local *subs::rightNow = sub { return 1798241764000; };
	%subs::UI_PROTOCOL_TRAVEL_VIEW = (scroll => 0, scroll_max => 0, period => 30, uuid => '', trips => []);
	my $live = subs::ui_protocol_state('travel', 480, 320, undef, 10);
	my %li = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($li{'period'}{'text'}, '30 days', 'the Travel screen shows the trip window');
	is($li{'period'}{'action'}, 'travel.period', 'with a period button');
	is($li{'trip_0'}{'action'}, 'travel.select:0', 'a trip row selects the trip');
	my $period_action = subs::ui_protocol_action('travel', { type => 'action', kind => 'press', target => 'period', value => 'travel.period' });
	ok($period_action->{'handled'} && $period_action->{'changed'}, 'cycling the trip window is handled');
	is(subs::_ui_protocol_travel_view()->{'period'}, 90, 'to the next window');
	my $select = subs::ui_protocol_action('travel', { type => 'action', kind => 'press', target => 'trip_0', value => 'travel.select:0' });
	ok($select->{'handled'} && $select->{'changed'}, 'selecting a trip is handled');
	is(subs::_ui_protocol_travel_view()->{'uuid'}, 't9', 'and remembers the trip');
	my $detail = subs::ui_protocol_state('travel', 480, 320, undef, 11);
	my %di = map { ($_->{'id'} // '') => $_ } @{ $detail->{'items'} || [] };
	like($di{'detail'}{'text'}, qr/^Home - \d{4}-\d{2}-\d{2} - 2 fixes - 1\.2 km$/, 'the trip detail line shows date, fixes and distance');
	is($di{'detail_route'}{'text'}, 'Route: Home -> School', 'and the route places');
	is($di{'back'}{'action'}, 'travel.back', 'with a Back button');
	my $back = subs::ui_protocol_action('travel', { type => 'action', kind => 'press', target => 'back', value => 'travel.back' });
	ok($back->{'handled'} && $back->{'changed'}, 'going back is handled');
	is(subs::_ui_protocol_travel_view()->{'uuid'}, '', 'and closes the detail');
}
{
	no warnings 'once';
	require JawnOS::Domain::GuideTravel;
	local *subs::_guide_travel_trips = sub { return [ { uuid => 't1', app => 'home', name => 'Home', at => 100, fixes => 2 } ]; };
	local *subs::_guide_travel_fixes = sub { return [
		{ app => 'home', lat => 1, lon => 2, timestamp => 100, uuid => 't1-1' },
		{ app => 'home', lat => 1.1, lon => 2.1, timestamp => 200, uuid => 't1-2' },
		{ app => 'home', lat => 9, lon => 9, timestamp => 300, uuid => 'other' },
	]; };
	local *subs::_guide_travel_nearest_place = sub { return { place => { name => 'Home' }, metres => 5 }; };
	local *subs::_guide_travel_metres = sub { return 100; };
	my $detail = subs::travel_trip_detail('t1', 0, 1000);
	is($detail->{'ok'}, 1, 'travel_trip_detail reads the chosen trip');
	is($detail->{'fixes'}, 2, 'and counts only its fixes');
	is($detail->{'points'}[0]{'place'}, 'Home', 'and names the nearest place of the first fix');
	is($detail->{'distance_text'}, '100 m', 'and reports the route distance');
	is($detail->{'places'}[0], 'Home', 'with the route place list');
	my $missing = subs::travel_trip_detail('nope', 0, 1000);
	is($missing->{'ok'}, 0, 'a trip outside the window is refused');
	my $empty = subs::travel_trip_detail('', 0, 1000);
	is($empty->{'ok'}, 0, 'and a blank trip is refused');
}

like($design, qr/A1 Appointments, Remote, Security, Studio and Synth protocol screens landed/, 'the design note records the five remaining screens');
like($matrix, qr/Appointments, Remote, Security, Studio and Synth are ported to protocol screens/, 'and the acceptance plan names them');
like($design, qr/A1 Folders navigation, Inventory measures and Travel route detail landed/, 'the design note records the A1 depth');
like($matrix, qr/Folders can open a child folder, Inventory cycles an app/, 'and the acceptance plan names the depth');

# A10 Gallery protocol screen: album home + album tile view over GuideGallery tiles
{
	no warnings 'once';
	require JawnOS::Domain::GuideGallery;
	my $gallery = read_file("$root/lib/JawnOS/Domain/UiGallery.pm");
	like($protocol, qr/require JawnOS::Domain::UiGallery/, 'UiProtocol loads the Gallery screen');
	like($gallery, qr/app => 'gallery'/, 'Gallery registers its protocol screen');
	like($gallery, qr/ui_protocol_register/, 'Gallery registers through UiProtocol');

	local *subs::_guide_gallery_tiles = sub {
		return [
			{ app => 'home', kind => 'image', name => 'a.jpg', timestamp => 1766539200000, label => undef, entry => { f => '/m/a.jpg' } },
			{ app => 'home', kind => 'video', name => 'b.mp4', timestamp => 1766539200000, label => undef, entry => { f => '/m/b.mp4' } },
			{ app => 'trip', kind => 'image', name => 'c.png', timestamp => 1766539200000, label => undef, entry => { f => '/m/c.png' } },
		];
	};
	local *subs::format_name = sub { return defined $_[0] ? "$_[0]" : ''; };

	my $live = subs::ui_protocol_state('gallery', 480, 320, undef, 1);
	my %li = map { ($_->{'id'} // '') => $_ } @{ $live->{'items'} || [] };
	is($li{'album_0'}{'action'}, 'gallery.open:0', 'the first album row opens');
	like($li{'album_0'}{'text'}, qr/home/, 'the home album is listed with its name');
	like($li{'album_0'}{'text'}, qr/1 photo/, 'and its photo count');

	my $open = subs::ui_protocol_action('gallery', { type => 'action', kind => 'press', target => 'album_0', value => 'gallery.open:0' });
	ok($open->{'handled'} && $open->{'changed'}, 'opening an album is handled');
	is(subs::_ui_protocol_gallery_view()->{'album'}, 'home', 'and remembers the open album');

	my $album = subs::ui_protocol_state('gallery', 480, 320, undef, 2);
	my %ai = map { ($_->{'id'} // '') => $_ } @{ $album->{'items'} || [] };
	like($ai{'tile_0'}{'text'}, qr/a[.]jpg/, 'the album lists its first tile');
	is($ai{'back'}{'action'}, 'gallery.back', 'with a Back button');

	my $back = subs::ui_protocol_action('gallery', { type => 'action', kind => 'press', target => 'back', value => 'gallery.back' });
	ok($back->{'handled'} && $back->{'changed'}, 'going back is handled');
	is(subs::_ui_protocol_gallery_view()->{'album'}, '', 'and returns to the album list');

	my $refresh = subs::ui_protocol_action('gallery', { type => 'action', kind => 'press', target => 'refresh', value => 'gallery.refresh' });
	ok($refresh->{'handled'} && $refresh->{'force'}, 'Refresh is handled and forces a re-read');
}

like($design, qr/A10 Gallery protocol screen landed/, 'the design note records the Gallery screen');
like($matrix, qr/Gallery app ported to a read-only protocol screen/, 'and the acceptance plan names it');

done_testing();
