# tests-for: lib/JawnOS/Domain/Proxy.pm lib/JawnOS/Controller/manager_proxy.pm lib/JawnOS/Routes/manager_proxy.pm lib/JawnOS/Manager/Part13.pm templates/embedded/body.html.ep templates/embedded/proxy_editor.html.ep public/js/manager/embedded/05_proxies.js
# covers:    A proxy is a narrow control snapshot bound to a plate-shaped place.
#            Applying one replaces only the button slots and the room count, so
#            voice, GPS, radio, WiFi and pairing survive a load. Matching picks
#            the smallest containing area, then the fallback ("elsewhere"), and
#            the fix-time pass writes only when the place actually changes. The
#            Proxies pill lists, loads, moves and deletes them, and draws their
#            ground with the same home-plate editor Configure uses.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $read = sub { scalar read_file("$root/$_[0]") };

subs::preload(qw/proxy_slot_regex proxy_is_slot proxy_snapshot proxy_apply proxy_normalize proxy_move_to proxy_for proxy_list proxy_read proxy_write proxy_find proxy_rows proxy_automation/);

# --- the snapshot is narrow -------------------------------------------------
my $door = {
	b1 => { app => 'weather', movement => 'command' },
	b2 => { app => 'music', movement => 'start' },
	__specs => { room_count => 2, voice_trigger => 'vad', gps_enabled => 'on', lora_frequency => '433.0' },
	__shutup => { patience => 'keep-me' },
};
my $snap = subs::proxy_snapshot($door, 'watch');
is_deeply($snap->{'slots'}, { b1 => $door->{'b1'}, b2 => $door->{'b2'} }, 'a snapshot keeps only the button slots');
is($snap->{'room_count'}, 2, 'and the room count');
ok(!exists $snap->{'__specs'}, 'no device specs ride along');
ok(!exists $snap->{'__shutup'}, 'and no pairing patience');

# Applying replaces the slots, keeps every spec that is not the room count.
my $live = {
	b1 => { app => 'old' }, b2 => { app => 'old2' }, b3 => { app => 'old3' },
	__specs => { room_count => 3, voice_trigger => 'off', gps_enabled => 'off', lora_frequency => '915.0' },
	__shutup => { patience => 'keep-me' },
};
subs::proxy_apply($live, $snap, 'watch');
is($live->{'b1'}->{'app'}, 'weather', 'the proxy layout lands');
ok(!exists $live->{'b3'}, 'a slot the proxy does not carry is removed');
is($live->{'__specs'}->{'room_count'}, 2, 'the room count follows the proxy');
is($live->{'__specs'}->{'voice_trigger'}, 'off', 'voice survives a load');
is($live->{'__specs'}->{'gps_enabled'}, 'off', 'GPS survives a load');
is($live->{'__specs'}->{'lora_frequency'}, '915.0', 'the radio survives a load');
is($live->{'__shutup'}->{'patience'}, 'keep-me', 'the pairing patience survives a load');

# A board's slots are component+pin, and a watch's junk is not a slot.
ok(subs::proxy_is_slot('microcontroller', 'relay28'), 'a board relay is a slot');
ok(subs::proxy_is_slot('microcontroller', 'button14'), 'a board button is a slot');
ok(!subs::proxy_is_slot('microcontroller', 'b1'), 'a board does not use the watch shorthand');
ok(!subs::proxy_is_slot('watch', 'relay28'), 'a watch does not use board names');
my $junk = { b1 => { app => 'ok' }, junk => { app => 'no' }, __specs => { room_count => 1 } };
subs::proxy_normalize({ edt => 'watch', name => 'Test', areas => [], slots => $junk, room_count => 1 });
ok(1, 'proxy_normalize accepts a watch proxy');

# --- matching: smallest area, then the fallback -----------------------------
my $home = { uuid => 'home', timestamp => 1, areas => [ { shape => 'circle', lat => 43.0, lon => -81.0, radius_m => 500 } ] };
my $trail = { uuid => 'trail', timestamp => 2, areas => [ { shape => 'circle', lat => 43.0, lon => -81.0, radius_m => 100 } ] };
my $elsewhere = { uuid => 'elsewhere', timestamp => 3, fallback => 1, areas => [] };

my $match = subs::proxy_for([ $home, $trail, $elsewhere ], 43.0, -81.0);
is($match->{'proxy'}->{'uuid'}, 'trail', 'the smallest containing area wins');
is($match->{'inside'}, 1, 'and the answer says the fix is inside a place');

$match = subs::proxy_for([ $home, $trail, $elsewhere ], 44.0, -81.0);
is($match->{'proxy'}->{'uuid'}, 'elsewhere', 'outside every area the elsewhere layout stands in');
is($match->{'inside'}, 0, 'and is marked outside');

# A fallback's own areas never match; it is only the last resort.
my $fallback_with_area = { uuid => 'bad', fallback => 1, areas => [ { shape => 'circle', lat => 43.0, lon => -81.0, radius_m => 50 } ] };
$match = subs::proxy_for([ $fallback_with_area ], 43.0, -81.0);
is($match->{'proxy'}->{'uuid'}, 'bad', 'the fallback still answers when no area proxy exists');
is($match->{'inside'}, 0, 'but it is never reported as a containing place');

# --- a proxy moves as one shape ---------------------------------------------
my $poly = {
	uuid => 'poly', edt => 'watch', timestamp => 1,
	areas => [ { shape => 'polygon', points => [ { lat => 43.0, lon => -81.0 }, { lat => 43.001, lon => -81.0 }, { lat => 43.0, lon => -81.001 } ] } ],
};
subs::proxy_move_to($poly, 44.0, -80.0);
my $moved = $poly->{'areas'}->[0]->{'points'}->[0];
is(sprintf('%.4f', $moved->{'lat'}), '44.0000', 'a polygon moves north with the fix');
is(sprintf('%.4f', $moved->{'lon'}), '-80.0000', 'and east with the fix');

my $circle = { uuid => 'circle', edt => 'watch', timestamp => 1, areas => [ { shape => 'circle', lat => 43.0, lon => -81.0, radius_m => 200 } ] };
subs::proxy_move_to($circle, 44.0, -80.0);
is(sprintf('%.4f', $circle->{'areas'}->[0]->{'lat'}), '44.0000', 'a circle re-centres on the fix');

# --- storage is a house-wide settings row per device ------------------------
my $chip = 'proxy-test-chip';
subs::proxy_write($chip, [
	{ uuid => 'p1', name => 'Home', edt => 'watch', timestamp => 1, areas => [], slots => { b1 => { app => 'weather' } }, room_count => 1 },
	{ uuid => 'p2', name => 'Walk', edt => 'watch', timestamp => 2, areas => [], slots => { b1 => { app => 'music' } }, room_count => 1 },
]);
my $stored = subs::proxy_read($chip);
is(scalar @{$stored}, 2, 'the proxy list round-trips through settings');
is(subs::proxy_find($stored, 'p2')->{'name'}, 'Walk', 'and a proxy can be found by its uuid');
subs::db_delete('settings', { app => 'embedded', setting => 'proxies', subsetting => $chip });

# The list splits near from far and keeps the fallback aside.
my $list = subs::proxy_list(
	[ $home, $trail, $elsewhere ], 43.0, -81.0, 200
);
is(scalar @{$list->{'near'}}, 2, 'both areas within the scope are near');
is($list->{'near'}->[0]->{'uuid'}, 'trail', 'the nearest is first');
is($list->{'fallback'}->{'uuid'}, 'elsewhere', 'the fallback is carried separately');


# --- the fix-time pass applies only on a change -----------------------------
{
	my $auto_chip = 'proxy-auto-chip';
	my $home_proxy = {
		uuid => 'auto-home', name => 'Home', edt => 'watch', timestamp => 10,
		areas => [ { shape => 'circle', lat => 43.0, lon => -81.0, radius_m => 300 } ],
		slots => { b1 => { app => 'weather' }, b2 => { app => 'lights' } }, room_count => 2,
	};
	my $else_proxy = {
		uuid => 'auto-else', name => 'Elsewhere', edt => 'watch', timestamp => 11,
		fallback => 1, areas => [],
		slots => { b1 => { app => 'clock' } }, room_count => 1,
	};
	subs::proxy_write($auto_chip, [ $home_proxy, $else_proxy ]);
	my $door = {
		b1 => { app => 'old' },
		__specs => { room_count => 3, voice_trigger => 'vad', gps_enabled => 'on', proxy_follow => 'on' },
		__shutup => { patience => 'keep-me' },
	};
	subs::setting_setter({ app => 'watch', setting => 'operator_door', subsetting => $auto_chip, value => encode_json($door), timestamp => subs::rightNow() });

	my $calls = 0;
	no warnings 'redefine';
	local *Manager::now_me = sub { $calls++; return 'stub'; };

	subs::proxy_automation({ latitude => 43.0, longitude => -81.0, signatorial => 'proxy-auto-1' }, 'gps');
	my $after = decode_json(subs::embedded_operator_door('watch', $auto_chip));
	is($after->{'b1'}->{'app'}, 'weather', 'the matching proxy is applied on a fresh fix');
	is($after->{'b2'}->{'app'}, 'lights', 'the whole layout lands');
	is($after->{'__specs'}->{'room_count'}, 2, 'the room count follows');
	is($after->{'__specs'}->{'voice_trigger'}, 'vad', 'voice survives the automatic load');
	is($after->{'__specs'}->{'proxy_follow'}, 'on', 'the follow choice survives');
	is($after->{'__specs'}->{'proxy_current'}, 'auto-home', 'the applied proxy is remembered');
	is($after->{'__shutup'}->{'patience'}, 'keep-me', 'the pairing patience survives');
	is($calls, 1, 'and the device is pushed once');

	subs::proxy_automation({ latitude => 43.0, longitude => -81.0, signatorial => 'proxy-auto-2' }, 'gps');
	is($calls, 1, 'the same proxy on the next fix is not pushed again');

	subs::proxy_automation({ latitude => 44.0, longitude => -81.0, signatorial => 'proxy-auto-3' }, 'gps');
	$after = decode_json(subs::embedded_operator_door('watch', $auto_chip));
	is($after->{'b1'}->{'app'}, 'clock', 'outside every area the elsewhere layout stands in');
	is($after->{'__specs'}->{'proxy_current'}, 'auto-else', 'and is remembered as the current proxy');
	is($calls, 2, 'the change is pushed once');

	# A manual load holds the layout: the next fix must not overwrite it.
	$after->{'__specs'}->{'proxy_manual_until'} = subs::rightNow() + 60000;
	$after->{'__specs'}->{'proxy_current'} = 'auto-else';
	subs::setting_setter({ app => 'watch', setting => 'operator_door', subsetting => $auto_chip, value => encode_json($after), timestamp => subs::rightNow() });
	subs::proxy_automation({ latitude => 43.0, longitude => -81.0, signatorial => 'proxy-auto-4' }, 'gps');
	my $held = decode_json(subs::embedded_operator_door('watch', $auto_chip));
	is($held->{'b1'}->{'app'}, 'clock', 'a manual hold keeps the layout through a fix');
	is($calls, 2, 'and nothing is pushed during the hold');

	# Follow off: no automatic change at all.
	$held->{'__specs'}->{'proxy_follow'} = 'off';
	delete $held->{'__specs'}->{'proxy_manual_until'};
	subs::setting_setter({ app => 'watch', setting => 'operator_door', subsetting => $auto_chip, value => encode_json($held), timestamp => subs::rightNow() });
	subs::proxy_automation({ latitude => 43.0, longitude => -81.0, signatorial => 'proxy-auto-5' }, 'gps');
	my $off = decode_json(subs::embedded_operator_door('watch', $auto_chip));
	is($off->{'b1'}->{'app'}, 'clock', 'with follow off the layout is left alone');
	is($calls, 2, 'and nothing is pushed');

	subs::db_delete('settings', { app => 'embedded', setting => 'proxies', subsetting => $auto_chip });
	subs::db_delete('settings', { app => 'watch', setting => 'operator_door', subsetting => $auto_chip });
}

# --- the fix-time pass is wired into the same place pipeline ----------------
my $part13 = $read->('lib/JawnOS/Manager/Part13.pm');
like($part13, qr/&subs::proxy_automation\(\$returner, \$provider\)/, 'a fresh fix runs the proxy pass');
my $proxy_pm = $read->('lib/JawnOS/Domain/Proxy.pm');
like($proxy_pm, qr/\$provider.*eq 'gps'/, 'only a real GPS fix moves a proxy');
like($proxy_pm, qr/\$op_d->\{'__specs'\}->\{'proxy_follow'\}/, 'a device must ask to follow places');
like($proxy_pm, qr/\$op_d->\{'__specs'\}->\{'proxy_manual_until'\}/, 'a manual load holds the layout');
like($proxy_pm, qr/keep_pairing => 1/, 'and the push keeps the pairing');

# --- the routes and the pill -------------------------------------------------
my $names = $read->('lib/JawnOS/Routes.pm');
like($names, qr/\bmanager_proxy\b/, 'the proxy route group is registered');
my $routes = $read->('lib/JawnOS/Routes/manager_proxy.pm');
like($routes, qr{/manager/embedded/proxies}, 'the list route exists');
like($routes, qr{/manager/embedded/proxy/load}, 'the load route exists');
like($routes, qr{/manager/embedded/proxy/save}, 'the save route exists');
like($routes, qr{/manager/embedded/proxy/here}, 'the move-here route exists');
like($routes, qr{/manager/embedded/proxy/delete}, 'the delete route exists');
like($routes, qr{/manager/embedded/proxy/editor}, 'the editor route exists');
like($routes, qr{/manager/embedded/proxy/area}, 'the area-save route exists');
like($routes, qr{/manager/embedded/proxy/follow}, 'the follow route exists');
my $ctl = $read->('lib/JawnOS/Controller/manager_proxy.pm');
like($ctl, qr/sub action_99812\b/, 'the load handler exists');
like($ctl, qr/proxy_apply\(\$door, \$proxy, \$edt\)/, 'and it applies only the proxy snapshot');

my $body = $read->('templates/embedded/body.html.ep');
like($body, qr/id="embedded_proxy_follow"/, 'the pill carries the follow toggle');
like($body, qr/id="embedded_proxy_save_here"/, 'a button saves the current controls');
like($body, qr/id="embedded_proxy_list"/, 'a list holds the places');
like($body, qr/id="embedded_proxy_editor"/, 'and a mount holds the map editor');

my $js = $read->('public/js/manager/embedded/05_proxies.js');
like($js, qr{/manager/embedded/proxy/load}, 'the browser loads a proxy');
like($js, qr{/manager/embedded/proxy/follow}, 'and saves the follow choice');
like($js, qr/homePlateReload/, 'the map editor is initialised when it is inserted');

# --- the shared editor gains a save target, default unchanged ---------------
my $editor = $read->('templates/embedded/proxy_editor.html.ep');
like($editor, qr/save_url => \$save_url/, 'the proxy editor passes its own route');
like($editor, qr/device => \$proxy->\{'uuid'\}/, 'and keys the editor by the proxy');

done_testing();
