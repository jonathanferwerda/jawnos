# tests-for: perl/Music/04_music_websockets.pl perl/Music/07_song_maker.pl
# covers:    A sealed video is still named a video (one trailing .enc is
#            stripped) and refused with a precise sentence instead of the
#            misleading "not a video file", while an unsealed MP4 is still
#            handed to the engine. An audio-only WebM/Ogg/Opus/AAC probe result
#            is reclassified from video to audio, a probed picture stays video,
#            and a failed probe keeps the path's guess. Fake static data; no
#            Mojolicious boot and no engine.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();

# One row, as the appointments lookup hands it back.
{
	package DbResult;
	sub new { my ($class, $row) = @_; return bless { row => $row }, $class }
	sub hash { return $_[0]->{'row'} }
}

# The two Music files live in the Manager package and need only a route sink and
# the two subs a media answer quotes. No app, no engine.
package subs;
our %db_answer;
sub media_path_allowed { return 1 }
sub random_string_creator { return 'test' . int(rand(1_000_000)) }
# The intro lookup would read a setting and the cache; this test is about the
# source decision, so it answers "no intro" without touching either. The
# credits and marks lookups share the same settings store, so they are stubbed
# for the same reason.
sub music_intro_lookup { return undef }
sub music_credits_lookup { return undef }
sub music_marks_get { return [] }
# The chapter lookup reads the same settings store (it is folded into the
# intro/credits scan); answer "no detected chapters" without touching it.
sub music_chapters_state { return { chapters => [], scanned => 0 } }
# The now-playing type lookup runs one query; answer it by the file name it
# searched for, and leave a name with no answer as no row.
sub db_query {
	my ($sql, @params) = @_;
	my $needle = $params[0] // '';
	my $type = $db_answer{$needle};
	return DbResult->new(defined $type ? { type => $type } : undef);
}

package main;

our $APP;
{
	package MusicVideoSourceFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package MusicVideoSourceFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return MusicVideoSourceFakeRoutes->new(shift) }
}

$APP = MusicVideoSourceFakeApp->new;
*Manager::app = sub { $APP };

{
	my $loaded = do "$root/perl/Music/04_music_websockets.pl";
	is($@, '', 'the websocket file compiles');
	ok($loaded, 'the websocket file loads');
}
{
	my $loaded = do "$root/perl/Music/07_song_maker.pl";
	is($@, '', 'the song maker file compiles');
	ok($loaded, 'the song maker file loads');
}

# --- a sealed video is still named a video ----------------------------------
ok(Manager::studio_video_source_video_name('/home/me/shows/clip.webm.enc'),
	'a sealed .webm.enc is a video name');
ok(Manager::studio_video_source_video_name('/home/me/shows/clip.mp4.enc'),
	'a sealed .mp4.enc is a video name');
ok(Manager::studio_video_source_video_name('/home/me/shows/clip.webm'),
	'an unsealed .webm is a video name');
ok(!Manager::studio_video_source_video_name('/home/me/shows/notes.txt.enc'),
	'a sealed text file is not a video name');
ok(!Manager::studio_video_source_video_name('/home/me/shows/notes.enc'),
	'a bare .enc with no media extension is not a video name');

# --- a sealed source is refused precisely -----------------------------------
{
	my ($why, $spec) = Manager::studio_video_source_file('/home/me/shows/clip.webm.enc');
	is($spec, undef, 'a sealed video starts no engine run');
	like($why, qr/sealed/, 'the refusal says the video is sealed');
	like($why, qr/engine cannot read it yet/, 'and that the engine cannot read it yet');
	unlike($why, qr/not a video file/, 'the misleading sentence is not used');
}
{
	# A sealed name that is not a video still gets the ordinary sentence.
	my ($why, $spec) = Manager::studio_video_source_file('/home/me/shows/notes.txt.enc');
	is($spec, undef, 'a sealed non-video starts no engine run');
	like($why, qr/not a video file/, 'a sealed non-video is called not a video file');
}

# --- an unsealed MP4 is still handed to the engine --------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $mp4 = "$dir/clip.mp4";
	open my $fh, '>', $mp4 or die "create $mp4: $!";
	print {$fh} "\0" x 64;
	close $fh;
	my ($why, $spec) = Manager::studio_video_source_file($mp4);
	is($why, undef, 'an unsealed MP4 needs no refusal');
	is(ref $spec, 'HASH', 'an unsealed MP4 yields a spec');
	is($spec->{'kind'}, 'ffmpeg', 'the spec is an ffmpeg source');
	is($spec->{'path'}, abs_path($mp4), 'the spec names the resolved file');
}

# --- the probe decides audio vs video ---------------------------------------
is(Manager::music_probe_effective_type('video',
		{ duration => '12.5', format_name => 'matroska,webm' }),
	'audio', 'an audio-only WebM probe becomes audio');
is(Manager::music_probe_effective_type('video',
		{ width => 0, height => 0, duration => '3.0' }),
	'audio', 'zero width and height with a duration is audio');
is(Manager::music_probe_effective_type('video',
		{ width => '640', height => '360', duration => '42' }),
	'video', 'a probed picture keeps a video');
is(Manager::music_probe_effective_type('video',
		{ width => '1280', height => '720', duration => '10' }),
	'video', 'an unsealed MP4 stays video');
is(Manager::music_probe_effective_type('audio', { duration => '9' }),
	'audio', 'an audio row is left audio');
is(Manager::music_probe_effective_type('video', {}),
	'video', 'a failed probe keeps the path guess');
is(Manager::music_probe_effective_type('video', { format_name => 'mov' }),
	'video', 'a probe with no duration and no picture stays video');

# --- the now-playing appointment type is the authority ----------------------
{
	%subs::db_answer = (
		'x.webm.enc' => 'audio',
		'show.mp4'   => 'video',
	);
	is(Manager::music_now_playing_type('/home/me/Music/journal/x.webm.enc'), 'audio',
		'a sealed recording whose appointment says audio is audio');
	is(Manager::music_now_playing_type('/home/me/Movies/show.mp4'), 'video',
		'a path whose appointment says video is video');
	is(Manager::music_now_playing_type('/home/me/Music/unknown.webm'), undef,
		'a path with no matching appointment is undef');
	is(Manager::music_now_playing_type(undef), undef, 'an undef path is undef');
	%subs::db_answer = ( 'notes.txt' => 'invoice' );
	is(Manager::music_now_playing_type('/home/me/notes.txt'), undef,
		'a non-media appointment type is not authoritative');
}

# --- the now-playing type is applied to the playing file only ---------------
{
	*Manager::music_media_labels = sub {
		return { artist => '', album => '', track => '', code => '', meta => '' };
	};
	my $dir = tempdir(CLEANUP => 1);
	my %file;
	foreach my $name (qw/x.webm.enc y.mp4.enc/) {
		my $path = "$dir/$name";
		open my $fh, '>', $path or die "create $path: $!";
		print {$fh} 'sealed';
		close $fh;
		$file{$name} = $path;
	}
	my $ctx = {
		now_playing_file => $file{'x.webm.enc'},
		now_playing_type => 'audio',
		thumb_cache      => {},
		file_information => {},
	};
	my $playing = Manager::music_song_probe($ctx, {
		filename => $file{'x.webm.enc'}, file => $file{'x.webm.enc'},
		type => 'video', album_folder => '', artist_folder => '', noise => {},
	});
	is($playing->{'type'}, 'audio',
		'a matching sealed file takes the playing record type');
	my $other = Manager::music_song_probe($ctx, {
		filename => $file{'y.mp4.enc'}, file => $file{'y.mp4.enc'},
		type => 'video', album_folder => '', artist_folder => '', noise => {},
	});
	is($other->{'type'}, 'video',
		'a non-matching sealed file is left alone');
}

done_testing();
