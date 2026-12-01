# tests-for: perl/Music.pl perl/Music/04_music_websockets.pl lib/JawnOS/Manager/Core1_tables_hooks.pm perl/Music/07_song_maker.pl perl/Music/06_track_naming.pl
# covers:    the format compatibility that lets the Music app list and play
#            more containers: the base %playable_suffix keeps the browser/audio
#            formats, the engine gate adds the uncertain containers; the remote
#            hello types a file through the shared video-name helper; the studio
#            source set, _music_video_container (extension and ffprobe fallback)
#            and %media_type_for_ext learn the new containers and their MIMEs;
#            song_maker cheap-types the new audio containers as audio instead of
#            video, and 06_track_naming strips the same extensions from a title.
#            Static checks in the t/556 style; the live lookups are t/554.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root   = "$FindBin::Bin/..";
my $music  = read_file("$root/perl/Music.pl");
my $route  = read_file("$root/perl/Music/04_music_websockets.pl");
my $types  = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
my $song   = read_file("$root/perl/Music/07_song_maker.pl");
my $naming = read_file("$root/perl/Music/06_track_naming.pl");

# --- the playable suffix lists ---------------------------------------------
my ($base_text) = $music =~ /^my %playable_suffix = .*?qw\/([^\/]*)\/;/m
	or BAIL_OUT('perl/Music.pl no longer has a %playable_suffix qw/.../ initializer');
my %base = map { $_ => 1 } split ' ', $base_text;
for my $ext (qw/mp4 m4v mov webm weba wmv
	ogg oga opus aac aiff aif m4b wma mp2 mka spx/) {
	ok($base{$ext}, "the base playable list carries $ext");
}

my @engine_only;
while ($music =~ /^if \(\$music_engine_ready\) \{ \$playable_suffix\{\$_\} = 1 for qw\/([^\/]*)\/; \}$/mg) {
	push @engine_only, split ' ', $1;
}
my %engine = map { $_ => 1 } @engine_only;
for my $ext (qw/avi mpg mpeg mkv ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob/) {
	ok($engine{$ext}, "the engine-gated set carries $ext");
	ok(!$base{$ext}, "$ext stays out of the base playable list");
}

# The extension is read whole, so a two-character .ts or .qt can match.
ok(index($music, q{my $ext = ($name =~ /\.([A-Za-z0-9]+)\z/) ? lc $1 : '';}) >= 0,
	'playable_name reads the real extension, not a fixed three/four-character tail');

# --- the remote hello type inference ---------------------------------------
ok(index($route, q{: (studio_video_source_video_name($st->{'file'}) ? 'video' : 'audio');}) >= 0,
	'the remote hello types the file through the shared video-name helper');

# --- the studio source set --------------------------------------------------
like($route, qr/our %studio_video_source_ext = map \{ \$_ => 1 \} qw\([^)]*\bts\b[^)]*\b3gp\b[^)]*\bogv\b[^)]*\bvob\b[^)]*\);/,
	'%studio_video_source_ext covers the new video containers');

# --- _music_video_container: extension branches ----------------------------
for my $branch (
	[ "return ('ogg', 'video/ogg') if \$ext eq 'ogv';", 'OGV is Ogg' ],
	[ "return ('mpegts', 'video/mp2t') if \$ext eq 'ts' || \$ext eq 'm2ts' || \$ext eq 'mts';",
		'TS, M2TS and MTS are MPEG-TS' ],
	[ "return ('flv', 'video/x-flv') if \$ext eq 'flv';", 'FLV is FLV' ],
	[ "return ('asf', 'video/x-ms-asf') if \$ext eq 'asf';", 'ASF is ASF' ],
	[ "return ('asf', 'video/x-ms-wmv') if \$ext eq 'wmv';", 'WMV is the ASF family' ],
	[ "return ('mp4', 'video/3gpp') if \$ext eq '3gp';", '3GP is MP4/3GPP' ],
	[ "return ('mp4', 'video/3gpp2') if \$ext eq '3g2';", '3G2 is MP4/3GPP2' ],
	[ "return ('mp4', 'video/mp4') if \$ext eq 'qt';", 'QT shares the MOV/MP4 container' ],
	[ "return ('mpeg', 'video/mpeg') if \$ext eq 'm2v' || \$ext eq 'vob';", 'M2V and VOB are MPEG' ],
) {
	ok(index($route, $branch->[0]) >= 0, $branch->[1]);
}

# --- _music_video_container: the no-extension ffprobe fallback -------------
for my $fallback (
	[ "return ('ogg', 'video/ogg') if \$has{'ogg'};", 'the format fallback names Ogg' ],
	[ "return ('mpegts', 'video/mp2t') if \$has{'mpegts'};", 'and MPEG-TS' ],
	[ "return ('flv', 'video/x-flv') if \$has{'flv'};", 'and FLV' ],
	[ "return ('asf', 'video/x-ms-asf') if \$has{'asf'};", 'and ASF' ],
) {
	ok(index($route, $fallback->[0]) >= 0, $fallback->[1]);
}

# --- the served MIME types --------------------------------------------------
for my $pair (
	[ aiff => 'audio/aiff' ], [ aif => 'audio/aiff' ], [ m4b => 'audio/mp4' ],
	[ wma => 'audio/x-ms-wma' ], [ mp2 => 'audio/mpeg' ], [ mka => 'audio/x-matroska' ],
	[ spx => 'audio/ogg' ], [ ogv => 'video/ogg' ], [ ts => 'video/mp2t' ],
	[ m2ts => 'video/mp2t' ], [ mts => 'video/mp2t' ], [ '3gp' => 'video/3gpp' ],
	[ '3g2' => 'video/3gpp2' ], [ flv => 'video/x-flv' ], [ asf => 'video/x-ms-asf' ],
	[ qt => 'video/quicktime' ], [ m2v => 'video/mpeg' ], [ vob => 'video/mpeg' ],
	[ f4v => 'video/mp4' ],
) {
	my ($ext, $mime) = @{$pair};
	my $key = $ext =~ /^\d/ ? "'$ext'" : $ext;
	ok(index($types, "$key => '$mime'") >= 0, "%media_type_for_ext maps $ext to $mime");
}

# --- song_maker cheap-typing ------------------------------------------------
ok(index($song, '\.(?:mp3|m4a|wav|flac|ogg|oga|opus|aac|aiff|aif|wma|m4b|mp2|mka|spx|weba)') >= 0,
	'song_maker cheap-types the new audio containers as audio, not video');

# --- 06_track_naming extensions ---------------------------------------------
like($naming, qr/music_media_extension = qr\/.*?mts\|3gp\|3g2\|ogv\|asf\|qt\|m2v\|vob\|.*?oga\|opus\|aiff\|aif\|wma\|m4b\|mp2\|mka\|spx\|weba\).*?\$\/i/,
	'music_media_extension strips the new video and audio containers');
like($naming, qr/tag_title !~ \/.*?mts\|3gp\|3g2\|ogv\|asf\|qt\|m2v\|vob\|.*?spx\|weba\)\$\/i/,
	'the video tag-title reject knows the new container extensions');

done_testing();
