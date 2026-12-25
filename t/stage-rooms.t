# tests-for: lib/JawnOS/Stage/Store.pm lib/JawnOS/Stage/Alias.pm lib/JawnOS/Stage/Devices.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm lib/JawnOS/Domain/Migrations.pm database/schema.sql
# covers:    Room records and the shared room matcher: a room is house-wide
#            with a name, aliases, default scene and audio zone; aliases are
#            normalized, deduped and a partial save keeps them; a stale version
#            is refused; a delete tombstones and is idempotent. A room alias
#            reaches the stored scene through the alias index and the device
#            through the device lookup, and two room spellings match by exact
#            name, alias or the word rule. A device answers to its own aliases.
#            The rooms/room routes save, list and delete a room.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Devices ();
use JawnOS::Stage::Alias ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name guide_name_near_score sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer
);

local *subs::signatorial_designer = sub { return 'stage-rooms-test-machine' };

require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

{
	package FakeStageRoomsC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		return $self;
	}
}
package main;

# ---------------------------------------------------------------- the store
is_deeply(JawnOS::Stage::Store::stage_room_list(), [], 'an empty room registry reads empty');

my $living = JawnOS::Stage::Store::stage_room_save({
	name         => 'Living Room',
	aliases      => [ 'lounge', 'TV Room', 'lounge', 'living room' ],
	default_scene => 'watch_movie',
	audio_zone   => 'Living',
});
ok($living->{'ok'}, 'a room saves');
is($living->{'room'}{'name'}, 'living_room', 'with the house spelling');
is_deeply($living->{'room'}{'aliases'}, [ 'lounge', 'tv_room' ],
	'aliases are normalized, deduped and the room name itself is dropped');
is($living->{'room'}{'default_scene'}, 'watch_movie', 'the default scene is kept');
is($living->{'room'}{'audio_zone'}, 'living', 'and the audio zone');
is($living->{'room'}{'version'}, 1, 'the first save is version 1');
is(scalar @{ JawnOS::Stage::Store::stage_room_list() }, 1, 'the registry lists the room');

my $by_name = JawnOS::Stage::Store::stage_room_get('Living Room');
is($by_name ? $by_name->{'name'} : undef, 'living_room', 'a room is found by the name a person reads');
my $by_alias = JawnOS::Stage::Store::stage_room_get('lounge');
is($by_alias ? $by_alias->{'name'} : undef, 'living_room', 'and by one of its aliases');
ok(!JawnOS::Stage::Store::stage_room_get('kitchen'), 'an unknown room is not found');

my $partial = JawnOS::Stage::Store::stage_room_save({
	name => 'living_room', default_scene => 'watch_movie',
});
ok($partial->{'ok'}, 'a partial room save succeeds');
is_deeply($partial->{'room'}{'aliases'}, [ 'lounge', 'tv_room' ],
	'and keeps the aliases it did not name');
is($partial->{'room'}{'version'}, 2, 'with the version moving on');

my $stale = JawnOS::Stage::Store::stage_room_save({
	name => 'living_room', version => 1, audio_zone => 'other',
});
ok(!$stale->{'ok'}, 'a stale room version is refused');
is($stale->{'stale'}, 1, 'marked stale');
is($stale->{'version'}, 2, 'naming the stored version');
is(JawnOS::Stage::Store::stage_room_get('living_room')->{'audio_zone'}, 'living',
	'and the stored room is unchanged');

my $bad_aliases = JawnOS::Stage::Store::stage_room_save({
	name => 'den', aliases => 'study',
});
ok(!$bad_aliases->{'ok'}, 'aliases that are not a list are refused');
like($bad_aliases->{'error'}, qr/aliases must be a list/, 'naming the shape');

my $kitchen = JawnOS::Stage::Store::stage_room_save({ name => 'kitchen' });
ok($kitchen->{'ok'}, 'a room with no aliases saves');
is_deeply($kitchen->{'room'}{'aliases'}, [], 'its aliases default empty');

# ------------------------------------------------------------ room matching
ok(JawnOS::Stage::Store::stage_room_match('living room', 'lounge'),
	'an alias and the room name are the same place');
ok(JawnOS::Stage::Store::stage_room_match('living_room', 'the living room'),
	'the room matches with "the"');
ok(JawnOS::Stage::Store::stage_room_match('living room', ''),
	'an empty narrowing matches any room');
ok(!JawnOS::Stage::Store::stage_room_match('', 'living room'),
	'an empty room does not match a named one');
ok(!JawnOS::Stage::Store::stage_room_match('living room', 'kitchen'),
	'different rooms do not match');
ok(!JawnOS::Stage::Store::stage_room_match('lounge', 'kitchen'),
	'an alias does not cross to another room');
ok(JawnOS::Stage::Store::stage_room_match('living room', 'living rom'),
	'a misspelled room name still names the same place');
ok(JawnOS::Stage::Store::stage_room_match('living room', 'lounje'),
	'a misspelled alias still names the same place');
ok(!JawnOS::Stage::Store::stage_room_match('living room', 'kitchin'),
	'a misspelled other room does not cross over');

# --------------------------------------------------------- scene alias index
JawnOS::Stage::Store::stage_scene_save({
	name    => 'watch_movie',
	room    => 'living room',
	mode    => 'movie',
	steps   => [],
	aliases => [ 'watch tv', 'television' ],
});
my $scene_match = JawnOS::Stage::Alias::stage_scene_resolve('watch tv', 'lounge');
ok($scene_match, 'a scene in the living room is reached by its room alias');
is($scene_match ? $scene_match->{'scene'}{'name'} : undef, 'watch_movie', 'the stored scene');
is($scene_match ? $scene_match->{'reason'} : undef, 'alias', 'by the scene alias');

my $room_only = JawnOS::Stage::Alias::stage_scene_resolve('', 'lounge');
ok($room_only, 'a room alias alone reaches a scene');
is($room_only ? $room_only->{'scene'}{'name'} : undef, 'watch_movie', 'the living room scene');
ok(!JawnOS::Stage::Alias::stage_scene_resolve('watch_movie', 'kitchen'),
	'a scene does not match the wrong room alias');

# --------------------------------------------------------- device aliases
my $saved_device = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Living Room TV',
	room         => 'living room',
	kind         => 'tv',
	driver       => 'ir',
	aliases      => [ 'the TV', 'Main Screen', 'the tv' ],
	capabilities => [ 'power' ],
});
ok($saved_device->{'ok'}, 'a device with aliases saves');
is_deeply($saved_device->{'device'}{'aliases'}, [ 'the_tv', 'main_screen' ],
	'its aliases are normalized and deduped');

my $tv_alias = JawnOS::Stage::Devices::stage_device_get('the tv');
is($tv_alias ? $tv_alias->{'name'} : undef, 'living_room_tv', 'a device is found by an alias');
my $tv_room = JawnOS::Stage::Devices::stage_device_get('living_room_tv', 'lounge');
is($tv_room ? $tv_room->{'name'} : undef, 'living_room_tv', 'and narrowed by a room alias');
ok(!JawnOS::Stage::Devices::stage_device_get('the tv', 'kitchen'),
	'but not by the wrong room alias');

my $device_deleted = JawnOS::Stage::Devices::stage_device_delete({ name => 'the tv' });
ok($device_deleted->{'ok'}, 'a device can be deleted by an alias');
is($device_deleted->{'deleted'}, 1, 'and it is removed');

# -------------------------------------------------------------- the routes
{
	my $c = FakeStageRoomsC->new({});
	Manager::action_53120($c);
	is($c->{'json'}{'ok'}, 1, 'the rooms route answers ok');
	is($c->{'json'}{'count'}, 2, 'with two rooms stored');
	is_deeply([ sort map { $_->{'name'} } @{ $c->{'json'}{'rooms'} } ],
		[ 'kitchen', 'living_room' ], 'naming both rooms');
}

{
	my $c = FakeStageRoomsC->new({
		room => encode_json({ name => 'Den', aliases => [ 'Study' ], audio_zone => 'den' }),
	});
	Manager::action_53121($c);
	is($c->{'json'}{'ok'}, 1, 'the room save route saves a room');
	is($c->{'json'}{'room'}{'name'}, 'den', 'under its stored name');
	is_deeply($c->{'json'}{'room'}{'aliases'}, [ 'study' ], 'with its alias');
	ok(JawnOS::Stage::Store::stage_room_get('study'), 'and the alias resolves');
}

{
	my $c = FakeStageRoomsC->new({ room => 'not json' });
	Manager::action_53121($c);
	ok(!$c->{'json'}{'ok'}, 'a room that is not a JSON object is refused');
}

{
	my $c = FakeStageRoomsC->new({ kind => 'room', name => 'den' });
	Manager::action_53107($c);
	ok($c->{'json'}{'ok'}, 'the delete route removes a room by kind room');
	is($c->{'json'}{'deleted'}, 1, 'reporting one deleted');
	ok(!JawnOS::Stage::Store::stage_room_get('den'), 'and the room is gone');
}

{
	my $c = FakeStageRoomsC->new({ kind => 'room', name => 'den' });
	Manager::action_53107($c);
	ok($c->{'json'}{'ok'}, 'a second room delete answers ok');
	is($c->{'json'}{'deleted'}, 0, 'as an idempotent delete');
}

my $removed = JawnOS::Stage::Store::stage_room_delete({ name => 'living_room' });
ok($removed->{'ok'}, 'a direct room delete tombstones and removes the room');
is($removed->{'deleted'}, 1, 'reporting one deleted');
ok(!JawnOS::Stage::Store::stage_room_get('living_room'), 'the room no longer resolves');
ok(!JawnOS::Stage::Store::stage_room_get('lounge'), 'nor its alias');

done_testing();
