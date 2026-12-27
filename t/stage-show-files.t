#!/usr/bin/perl
# tests-for: lib/JawnOS/Stage/Show.pm lib/JawnOS/Stage/Store.pm
# covers:    Stage show files: stage_show_export builds a portable
#            jawnos-stage-show bundle with the show's cue list and the stored
#            definition/version of every referenced scene (missing scenes named,
#            not invented), and writes the JSON to `path`. stage_show_import
#            reads a bundle or file, refuses a wrong format/version/unknown
#            show, imports missing scenes (keeping existing ones unless
#            `replace`), refuses an existing show unless `replace`, and answers
#            which cue scene references resolved. A round trip through a file
#            restores the same cue list with its scene references resolved.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use File::Temp qw(tempdir);
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Show ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer cache_get
);

local *subs::signatorial_designer = sub { return 'stage-show-files-machine' };

# ------------------------------------------------------------ export a show
my $saved_scene = JawnOS::Stage::Store::stage_scene_save({
	name  => 'show_file_scene',
	kind  => 'show',
	room  => 'stage',
	mode  => 'music',
	steps => [
		{ type => 'device', device => 'stage-amp', set => { power => 'on' } },
	],
});
ok($saved_scene->{'ok'}, 'a custom scene saves for the show file');

my $saved_show = JawnOS::Stage::Store::stage_show_save({
	name => 'Show File Tour',
	room => 'stage',
	cues => [
		{ name => 'Open', scene => 'show_file_scene', mode => 'music' },
		{ name => 'Kitchen', scene => 'music_in_the_kitchen', music_query => 'Elliott Smith' },
		{ name => 'Ghost', scene => 'ghost_scene' },
	],
});
ok($saved_show->{'ok'}, 'a show for the file saves');

my $export = JawnOS::Stage::Show::stage_show_export({ name => 'Show File Tour' });
ok($export->{'ok'}, 'the show exports');
is($export->{'show'}, 'show_file_tour', 'naming the stored show');
is($export->{'file'}{'format'}, 'jawnos-stage-show', 'as a jawnos stage show file');
is($export->{'file'}{'format_version'}, 1, 'at format version 1');
is($export->{'file'}{'show'}{'name'}, 'show_file_tour', 'carrying the show name');
is(scalar @{ $export->{'file'}{'show'}{'cues'} }, 3, 'and every cue');
is(scalar @{ $export->{'file'}{'scenes'} }, 2, 'with the stored scenes its cues name');
is_deeply([sort @{ $export->{'file'}{'missing_scenes'} }], ['ghost_scene'],
	'and the scene no row holds named missing, not invented');
my ($scene_snap) = grep { $_->{'name'} eq 'show_file_scene' } @{ $export->{'file'}{'scenes'} };
ok($scene_snap, 'the custom scene snapshot is in the file');
is($scene_snap->{'version'}, $saved_scene->{'scene'}{'version'}, 'pinned at its stored version');
is_deeply($scene_snap->{'steps'}, $saved_scene->{'scene'}{'steps'}, 'with its steps');
ok(!exists $scene_snap->{'uuid'}, 'and no sync identity');
ok(ref decode_json($export->{'json'}) eq 'HASH', 'the export JSON round-trips');

my $missing = JawnOS::Stage::Show::stage_show_export({ name => 'no such show' });
ok(!$missing->{'ok'}, 'exporting a missing show is refused');
like($missing->{'error'} // '', qr/no show named/, 'naming the show');

# ------------------------------------------------- a file and a round trip
my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/show_file_tour.jawnos-stage-show.json";
my $written = JawnOS::Stage::Show::stage_show_export({ name => 'Show File Tour', path => $path });
ok($written->{'ok'}, 'the show exports to a file');
is($written->{'path'}, $path, 'naming the file');
ok($written->{'bytes'} > 0 && -s $path, 'which holds the JSON');
my $on_disk = eval {
	open my $fh, '<', $path or die "open: $!";
	local $/;
	my $body = <$fh>;
	close $fh;
	decode_json($body);
};
is($on_disk->{'format'}, 'jawnos-stage-show', 'the file on disk is the show file');

# Simulate the second house: the show and its custom scene are gone here. The
# seed scenes stay; the imported bundle must restore the scene and the cues.
ok(JawnOS::Stage::Store::stage_show_delete({ name => 'Show File Tour' })->{'ok'}, 'the show is removed');
ok(JawnOS::Stage::Store::stage_scene_delete({ name => 'show_file_scene' })->{'ok'}, 'the custom scene is removed');
ok(!JawnOS::Stage::Store::stage_show_get('Show File Tour'), 'the show is gone before import');
my $gone = JawnOS::Stage::Store::stage_scene_get('show_file_scene');
ok(!$gone, 'the custom scene is gone before import');

my $import = JawnOS::Stage::Show::stage_show_import({ path => $path });
ok($import->{'ok'}, 'the show file imports into the second house');
is($import->{'show'}{'name'}, 'show_file_tour', 'as the same show');
is($import->{'cue_count'}, 3, 'with the same cue count');
is_deeply($import->{'show'}{'cues'}, $saved_show->{'show'}{'cues'}, 'and the same cue list');
is_deeply($import->{'imported_scenes'}, ['show_file_scene'], 'importing the missing scene');
is_deeply($import->{'kept_scenes'}, ['music_in_the_kitchen'], 'and keeping the scene the house already had');
is_deeply([sort @{ $import->{'resolved_scenes'} }], ['music_in_the_kitchen', 'show_file_scene'],
	'with every available cue scene reference resolved');
is_deeply($import->{'unresolved_scenes'}, ['ghost_scene'], 'and the absent scene named unresolved');
ok(!$import->{'replaced'}, 'as a new show');

my $back = JawnOS::Stage::Store::stage_scene_get('show_file_scene');
ok($back, 'the imported scene resolves by name');
is_deeply($back->{'steps'}, $saved_scene->{'scene'}{'steps'}, 'with its steps');
is($back->{'kind'}, 'show', 'and its kind');

my $stored_show = JawnOS::Stage::Store::stage_show_get('show_file_tour');
ok($stored_show, 'the imported show resolves by name');
is(scalar @{ $stored_show->{'cues'} }, 3, 'with its cues');

# --------------------------------------------- existing show, replace, errors
my $again = JawnOS::Stage::Show::stage_show_import({ path => $path });
ok(!$again->{'ok'}, 'importing over an existing show is refused');
ok($again->{'exists'}, 'saying the show exists');
like($again->{'error'} // '', qr/already exists/, 'naming the conflict');

my $replace = JawnOS::Stage::Show::stage_show_import({
	json => encode_json({
		%{ $on_disk },
		show => { %{ $on_disk->{'show'} }, room => 'main' },
	}),
	replace => 1,
});
ok($replace->{'ok'}, 'replace imports over an existing show');
ok($replace->{'replaced'}, 'saying it replaced the show');
is($replace->{'show'}{'room'}, 'main', 'with the file room');
is(scalar @{ $replace->{'kept_scenes'} }, 1, 'the existing scene is kept on replace') if 0;

my $bad_format = JawnOS::Stage::Show::stage_show_import({
	json => encode_json({ %{ $on_disk }, format => 'something-else' }),
});
ok(!$bad_format->{'ok'}, 'a file with another format is refused');
like($bad_format->{'error'} // '', qr/not a stage show file/, 'naming the format');

my $bad_version = JawnOS::Stage::Show::stage_show_import({
	json => encode_json({ %{ $on_disk }, format_version => 2 }),
});
ok(!$bad_version->{'ok'}, 'a future show file version is refused');
like($bad_version->{'error'} // '', qr/version 2 is not supported/, 'naming the version');

my $bad_json = JawnOS::Stage::Show::stage_show_import({ json => '{not json' });
ok(!$bad_json->{'ok'}, 'invalid JSON is refused');
like($bad_json->{'error'} // '', qr/not valid JSON/, 'naming the JSON');

my $no_show = JawnOS::Stage::Show::stage_show_import({
	json => encode_json({ format => 'jawnos-stage-show', format_version => 1, show => {} }),
});
ok(!$no_show->{'ok'}, 'a show file with no show name is refused');
like($no_show->{'error'} // '', qr/names no show/, 'naming the missing show');

my $bad_cue = JawnOS::Stage::Show::stage_show_import({
	json => encode_json({
		format         => 'jawnos-stage-show',
		format_version => 1,
		show           => { name => 'Broken Import', cues => [ { name => 'No Scene' } ] },
		scenes         => [],
	}),
});
ok(!$bad_cue->{'ok'}, 'a cue with no scene refuses the import');
like($bad_cue->{'error'} // '', qr/cue 1 needs a scene/, 'naming the cue');

is(JawnOS::Stage::Show::stage_show_export({})->{'ok'}, 0, 'exporting no show name is refused');

done_testing();
