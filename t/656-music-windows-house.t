# tests-for: lib/JawnOS/Domain/Intro.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Archive.pm perl/Music/05_library_and_queue.pl perl/Music/07_song_maker.pl perl/Music/08_music_routes.pl
# covers:    A window or a mark belongs to the file's bytes, not to the path one
#            machine happens to use. The content digest and the archive place key
#            are the shared settings keys, so a copy or a peer finds what another
#            machine taught; credits are a second kind of window; a dropped mark
#            is a chapter kept in the same synced store.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp ();
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Intro.pm";

# --- content identity --------------------------------------------------------
my $dir = File::Temp->newdir;
my $one = "$dir/one.mkv";
my $two = "$dir/two.mkv";
my $bytes = ('A' x 4096) . 'MIDDLE' . ('Z' x 4096);
write_file($one, $bytes);
write_file($two, $bytes);
my $d1 = subs::music_media_digest($one);
my $d2 = subs::music_media_digest($two);
like($d1, qr/^[0-9a-f]{25}$/, 'a file has a 25-character content digest');
is($d1, $d2, 'a copy at another path has the same digest');
my $other = "$dir/other.mkv";
write_file($other, 'B' x length($bytes));
isnt(subs::music_media_digest($other), $d1, 'different bytes have a different digest');

# --- keys --------------------------------------------------------------------
my $place_a = subs::music_media_place_key('video', 'Show/Season 1/e1.mkv');
my $place_b = subs::music_media_place_key('video', '/Show/Season 1/e1.mkv');
is($place_a, $place_b, 'a leading slash does not change the archive place key');
isnt($place_a, subs::music_media_place_key('video', 'Show/Season 1/e2.mkv'), 'another file is another place');
my $f = { filename => $one, digest => $d1, location => 'video', relative => 'Show/Season 1/e1.mkv' };
my $keys = subs::music_media_keys($f);
is($keys->[0], $d1, 'the content digest is the first key');
is($keys->[1], $place_a, 'the archive place is next');
is($keys->[2], subs::music_intro_key($one), 'the old path key is kept last');

# --- window storage ----------------------------------------------------------
my %settings;
local *subs::setting_grabber = sub { my ($p) = @_; return $settings{$p->{'app'}}{$p->{'setting'}}; };
local *subs::setting_setter = sub { my ($p) = @_; $settings{$p->{'app'}}{$p->{'setting'}} = $p->{'value'}; return 1; };
my $win = subs::music_window_set('intro', $f, 12, 48, 'manual');
ok($win, 'a taught window is saved');
is($settings{'music_intro'}{$d1}, '12.00,48.00,manual', 'under the content digest');
is($settings{'music_intro'}{$place_a}, '12.00,48.00,manual', 'under the archive place');
is($settings{'music_intro'}{subs::music_intro_key($one)}, '12.00,48.00,manual', 'and the old path key');
my $got = subs::music_window_get('intro', $f);
is($got->{'start'}, 12, 'the window reads back');
is($got->{'end'}, 48, 'with its end');
is($got->{'source'}, 'manual', 'and its source');

# A row written before this shape was JSON.
$settings{'music_intro'}{$d1} = '{"start":20,"end":60}';
delete $settings{'music_intro'}{$place_a};
delete $settings{'music_intro'}{subs::music_intro_key($one)};
my $legacy = subs::music_window_get('intro', $f);
is($legacy->{'start'}, 20, 'a JSON row from before this change still reads');
is($legacy->{'source'}, 'manual', 'as a taught window');

# Credits are a separate kind and a separate settings app.
subs::music_window_set('credits', $f, 1800, 2700, 'manual');
is($settings{'music_credits'}{$d1}, '1800.00,2700.00,manual', 'credits use their own settings app');
is(subs::music_window_get('credits', $f)->{'start'}, 1800, 'and read back');
subs::music_window_forget('credits', $f);
is($settings{'music_credits'}{$d1}, '', 'forget clears the digest key');
ok(!subs::music_window_get('credits', $f), 'and the window is gone');

# --- marks -------------------------------------------------------------------
my $marks = subs::music_marks_add($f, 12.346);
is_deeply($marks, [12.35], 'a mark is kept to a hundredth of a second');
subs::music_marks_add($f, 12.5);
is_deeply(subs::music_marks_get($f), [12.35], 'a mark within a second is the same mark');
subs::music_marks_add($f, 40);
is_deeply(subs::music_marks_get($f), [12.35, 40], 'another mark lands after it');
subs::music_marks_remove($f, 12.4);
is_deeply(subs::music_marks_get($f), [40], 'and a mark can be removed');
subs::music_marks_set($f, []);
is_deeply(subs::music_marks_get($f), [], 'clearing leaves no marks');

# --- credits from chapters ---------------------------------------------------
my $credits = subs::music_credits_from_chapters({
	duration => 1000,
	chapters => [
		{ start_time => 100, end_time => 160, tags => { title => 'Opening Credits' } },
		{ start_time => 900, end_time => 1000, tags => { title => 'End Credits' } },
	],
});
ok($credits, 'an end-credits chapter is found');
is($credits->{'start'}, 900, 'at its own start');
is($credits->{'end'}, 1000, 'to its own end');
is(subs::music_credits_from_chapters({ duration => 1000, chapters => [
	{ start_time => 10, end_time => 60, tags => { title => 'Credits' } },
]}), undef, 'a credits chapter in the first half is not the end credits');

# --- source contract ---------------------------------------------------------
my $song = read_file("$root/perl/Music/07_song_maker.pl");
like($song, qr/music_credits_lookup/, 'the probe attaches the credits window');
like($song, qr/music_marks_get/, 'and the marks');
like($song, qr/\$entry->\{'marks'\}/, 'the manifest entry carries marks');
my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr/music_window_set\(\$kind/, 'the route saves either kind');
like($routes, qr/music_marks_add\(\$f/, 'and writes a dropped mark');
like($routes, qr/\$kind eq 'credits'/, 'credits are a named kind');
my $archive = read_file("$root/lib/JawnOS/Domain/Archive.pm");
like($archive, qr/music_media_digest\(\$path\)/, 'the archive manifest carries the content digest');
my $library = read_file("$root/perl/Music/05_library_and_queue.pl");
like($library, qr/digest => \$row->\{'digest'\}/, 'and the music listing hands it on');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/music_media_digest/, 'the new helpers are in the domain map');
like($loader, qr/music_window_set/, 'including the window writer');

done_testing();
