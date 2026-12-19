# tests-for: perl/Music.pl perl/Music/05_library_and_queue.pl perl/Music/08_music_routes.pl public/js/music.js
# covers:    The Music window cache is keyed by the stored video setting, so
#            changing local_audio/local_engine/quality/fps misses the shell that
#            pinned the old value, and the page reads the current setting before
#            a restored video opens its MSE socket. The hello then asks for the
#            audio engine when local_audio is engine; the engine plan leaves the
#            sound out (t/1605 proves the probe and plan), and a browser-audio
#            run is unchanged.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require "$FindBin::Bin/../perl/Music/05_library_and_queue.pl";

my $root = root();
my $js      = read_file("$root/public/js/music.js");
my $musicpl = read_file("$root/perl/Music.pl");
my $routes  = read_file("$root/perl/Music/08_music_routes.pl");

# ---------------------------------------------------------------- the cache key
my $base = 'v0.1.5999-locked';
my $browser = '{"preset":"off","quality":"720p","fps":24,"local_engine":"compat","local_audio":"browser"}';
my $engine  = '{"preset":"off","quality":"720p","fps":24,"local_engine":"compat","local_audio":"engine"}';

is(Manager::music_content_cache_key($base, { video => $browser }),
	Manager::music_content_cache_key($base, { video => $browser }),
	'an unchanged video setting keeps the same shell key');
isnt(Manager::music_content_cache_key($base, { video => $browser }),
	Manager::music_content_cache_key($base, { video => $engine }),
	'local_audio engine misses the browser shell');

my %other = (
	local_engine => '{"quality":"720p","fps":24,"local_engine":"engine","local_audio":"browser"}',
	quality      => '{"quality":"1080p","fps":24,"local_engine":"compat","local_audio":"browser"}',
	fps          => '{"quality":"720p","fps":30,"local_engine":"compat","local_audio":"browser"}',
);
for my $name (sort keys %other) {
	isnt(Manager::music_content_cache_key($base, { video => $browser }),
		Manager::music_content_cache_key($base, { video => $other{$name} }),
		"a $name change misses the old shell too");
}
is(Manager::music_content_cache_key($base, {}),
	Manager::music_content_cache_key($base, { video => '' }),
	'an absent video setting is the same key as an empty one');

# Both the window read and the search write name the video value.
like($musicpl, qr/my \$content_cache = &music_content_cache_key\(&subs::jawn_version\(\) \. \(\$unlocked \? '-unlocked' : '-locked'\), \$settings\);/,
	'the /manager/music read keys the shell by the video setting');
like($routes, qr/my \$content_cache = &music_content_cache_key\(&subs::jawn_version\(\) \. \(\$unlocked \? '-unlocked' : '-locked'\), \$settings\);/,
	'the search write uses the same key');
unlike($musicpl, qr/my \$content_cache = &subs::jawn_version\(\) \. \(\$unlocked \? '-unlocked' : '-locked'\);/,
	'no longer keys the read by the code revision alone');
unlike($routes, qr/my \$content_cache = &subs::jawn_version\(\) \. \(\$unlocked \? '-unlocked' : '-locked'\);/,
	'nor the write');

# ------------------------------------------------------- the page reads it fresh
like($js, qr/async function musicVideoLoad\(\)/,
	'the video loader may read the current setting first');
like($js, qr/url: '\/music\/video\/outputs'/, 'it asks the route for the saved video setting');
like($js, qr/local_engine: el\.getAttribute\('local_engine'\)/,
	'the hidden attribute remains the fallback when the route cannot answer');

my $load_at = index($js, 'await musicVideoLoad()');
my $restore_at = index($js, 'mediaMaker({ file: saved_file');
ok($load_at > 0, 'the window awaits the current video setting');
ok($restore_at > $load_at,
	'and does so before the restored track can open its MSE socket');

# The hello still chooses the engine audio path from that live value.
like($js, qr/audio_engine: \(\(music_video\.local_audio \|\| 'browser'\) == 'engine'[\s\S]*?!m\.native_mux[\s\S]*?musicStreamOutputs\(\)\.length\)\) \? 1 : 0/,
	'the hello asks for audio_engine only when the current setting says engine');
like($js, qr/var audio_master = \(\(music_video\.local_audio \|\| 'browser'\) == 'engine'\) \? 'engine' : 'browser';/,
	'a path change still restarts the run with the new master');

# ------------------------------------------------------- cached shell nonce
# The shell cache outlives one session; its inline scripts must carry the
# serving session's nonce or CSP refuses the video include's tick, seek preview
# and chrome idle timer after a reload.
my $shell = qq{<div id="music"><script nonce="oldnonce">var a = 1;</script><script src="/x.js"></script><script nonce='oldnonce'>b()</script></div>};
my $renonced = Manager::music_shell_renonce($shell, 'freshNonce_123-abc');
like($renonced, qr/<script nonce="freshNonce_123-abc">var a = 1;<\/script>/,
	'a cached inline script takes the serving session nonce');
like($renonced, qr/<script src="\/x\.js"><\/script>/,
	'an external script is left alone');
like($renonced, qr/<script nonce='freshNonce_123-abc'>b\(\)<\/script>/,
	'a single-quoted nonce is rewritten too');
unlike($renonced, qr/oldnonce/, 'no stale nonce survives the rewrite');
is(Manager::music_shell_renonce($shell, ''), $shell, 'an empty nonce leaves the shell unchanged');
is(Manager::music_shell_renonce('<div>plain</div>', 'fresh'), '<div>plain</div>', 'markup without scripts is unchanged');
like($musicpl, qr/my \$cached_contents = &music_shell_renonce\(\$cache->\{'contents'\}, &subs::csp_nonce\(\)\);/,
	'the cached shell is re-nonced with the current session before it is served');

done_testing();
