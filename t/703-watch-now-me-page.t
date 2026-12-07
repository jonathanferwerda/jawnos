# tests-for: jw/jw_03_setup.ino jw/jw_04_loop.ino jw/jw_07_house_audio.ino jw/jw_15_config_files.ino
# covers:    A Now Me push must not navigate the watch. Both pushes already
#            carried the homebase, the clock and the room shape; they also
#            forced the buttons room, so a person reading the clock, the net
#            page or an app page was yanked away mid-push. Each path now
#            remembers jw_room/room/notification_viewing before the params land
#            and draws the same page after them. The room index is clamped to
#            the new room_count (first contact with no homebase stays on the
#            clock), and a push that lands while the panel is dark (dozing)
#            restores only the state and draws nothing, so it never lights the
#            screen.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root    = repo_root();
my $jw_setup = read_file("$root/jw/jw_03_setup.ino");
my $jw_loop  = read_file("$root/jw/jw_04_loop.ino");
my $jw_house = read_file("$root/jw/jw_07_house_audio.ino");
my $jw_config = read_file("$root/jw/jw_15_config_files.ino");

# --- the BLE push keeps the page it found ------------------------------------
my ($ble) = $jw_loop =~ /if \(ble_now_me_ready\) \{(.*?)\n  \}/s;
ok( $ble, 'the BLE now_me apply was found' );
unlike( $ble, qr/\broom = 1;/,
	'a BLE push no longer forces the buttons room' );
unlike( $ble, qr/remote_room\(\);/,
	'and does not navigate there directly' );
like( $ble, qr/now_me_page_remember\(\);/,
	'it remembers the current page before the params take the screen' );
like( $ble, qr/now_me_page_restore\(\);/,
	'and puts it back afterwards' );
like( $ble, qr/clock_apply_to_face\(\);/,
	'the clock sync the push owed still happens' );
my $ble_remember = index($ble, 'now_me_page_remember();');
my $ble_restore  = index($ble, 'now_me_page_restore();');
ok( $ble_remember >= 0 && $ble_restore > $ble_remember,
	'the save comes before the restore' );

# --- the HTTP push keeps the page it found -----------------------------------
my ($http) = $jw_setup =~ /server\.on\("\/now_me", \[\]\(\) \{(.*?)\n  \}\);/s;
ok( $http, 'the HTTP now_me handler was found' );
unlike( $http, qr/remote_room\(\);/,
	'an HTTP push no longer forces the buttons room' );
like( $http, qr/now_me_page_remember\(\);\s*homebaseIP = server\.arg\("homebase"\);/,
	'it remembers the page before the params land' );
like( $http, qr/room_count = server\.arg\("room_count"\)\.toInt\(\);.*?now_me_page_restore\(\);/s,
	'and restores the page after the room shape is applied' );
my $http_remember = index($http, 'now_me_page_remember();');
my $http_restore  = index($http, 'now_me_page_restore();');
ok( $http_remember >= 0 && $http_restore > $http_remember,
	'the save comes before the restore' );
like( $http, qr/pmuIrq = true;/,
	'Now Me may still wake the watch over HTTP' );

# --- the shared helpers ------------------------------------------------------
my ($remember) = $jw_config =~ /void now_me_page_remember\(\) \{(.*?)\n\}/s;
ok( $remember, 'the page save helper was found' );
like( $remember, qr/now_me_page = jw_room;/,
	'it remembers the page name' );
like( $remember, qr/now_me_room = room;/,
	'and the buttons-room index' );
like( $remember, qr/now_me_notification = notification_viewing;/,
	'and whether a notification review was open' );

my ($restore) = $jw_config =~ /void now_me_page_restore\(\) \{(.*?)\n\}/s;
ok( $restore, 'the page restore helper was found' );

# The room page is clamped to the shape the push just set; a first contact with
# no homebase or room_count stays on the clock, exactly as configRestore does.
like( $restore, qr/if \(homebaseIP\.length\(\) == 0 \|\| authorization\.length\(\) == 0 \|\| room_count <= 0\) \{\s*jw_room = "watch";\s*notification_viewing = 0;\s*clock_writer\(\);/,
	'a room push with no homebase/room_count falls back to the clock' );
like( $restore, qr/if \(room < 1\) \{ room = 1; \}\s*if \(room > room_count\) \{ room = room_count; \}/,
	'and a room push clamps the index to the new room_count' );
like( $restore, qr/if \(now_me_page == "room"\).*?remote_room\(\);/s,
	'a valid room push redraws that same room' );
like( $restore, qr/else if \(now_me_page == "watch"\) \{\s*clock_writer\(\);/,
	'the watch page is redrawn as the clock' );
like( $restore, qr/else if \(now_me_page == "net"\) \{\s*net_room\(\);/,
	'the net page is redrawn' );
like( $restore, qr/else if \(now_me_page == "configure"\) \{\s*setting_room\(\);/,
	'the configure page is redrawn' );
like( $restore, qr/else if \(now_me_page == "message"\) \{.*?jw_room = "watch";\s*notification_viewing = now_me_notification;\s*clock_writer\(\);/s,
	'a message page falls back to the clock without dropping its notification' );

# --- a dark screen is not redrawn -------------------------------------------
my ($dozing) = $restore =~ /if \(dozing\) \{(.*?)\n  \}/s;
ok( $dozing, 'the dozing branch was found' );
like( $dozing, qr/jw_room = now_me_page;/,
	'it restores the page state' );
like( $dozing, qr/room = now_me_room;/,
	'and the room index' );
like( $dozing, qr/notification_viewing = now_me_notification;/,
	'and the notification state' );
like( $dozing, qr/return;/,
	'before returning' );
unlike( $dozing, qr/\b(?:clock_writer|remote_room|net_room|setting_room|full_refresh|display_exit)\s*\(/,
	'and draws nothing, so a push cannot light the screen' );

# --- ordinary navigation is unchanged ---------------------------------------
my ($remote) = $jw_house =~ /(void remote_room\(\) \{.*?\n\})/s;
ok( $remote, 'remote_room() was found' );
like( $remote, qr/jw_room = "room";/,
	'ordinary navigation still enters the buttons room' );
like( $remote, qr/display_exit\(\);/,
	'and still wipes the screen first, so this change did not alter it' );

done_testing();
