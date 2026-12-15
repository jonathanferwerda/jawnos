# tests-for: templates/apps/video/script.html.ep
# covers:    The seek preview thumb follows the pointer in a fullscreen. The
#            preview is fixed to the viewport, where the fullscreen player
#            fills the screen; clamping to the window's frame - still behind
#            the player at its old size - left the thumb over the window's own
#            seek bar instead of the fullscreen one. The restored full-screen
#            dress counts as the same box. The hovered second is also the seek
#            bar's own pointer mapping, not the raw pixel fraction: a range
#            input's thumb is inset half its width at each end, so x / width
#            read ahead through the left half by a couple of percent, which is
#            tens of seconds on a long film. A zoomed window scales the pixel
#            lengths inside its contents while the pointer stays in viewport
#            pixels, so the placement is worked out in viewport pixels and
#            divided by that zoom for the CSS lengths, or the preview stands
#            up and left of the pointer on a zoomed-out window.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $script = read_file("$root/templates/apps/video/script.html.ep");

my ($hover) = $script =~ /(vidOn\('hover mousemove mouseover touchmove'.*?\n\t\t\t\}\);)/s;
ok($hover, 'the seek bar hover handler is where the preview is placed');

like($hover, qr/var fullscreen = document\.fullscreenElement \|\| document\.webkitFullscreenElement;/,
	'the placement asks whether the player is fullscreen');
like($hover, qr/if \(fullscreen && fullscreen\.contains\(this\)\)/,
	'and follows it only when the bar is inside the fullscreen element');
like($hover, qr/fullscreen && fullscreen\.contains\(this\)[\s\S]*?var full = fullscreen\.getBoundingClientRect\(\);[\s\S]*?wl = full\.left;[\s\S]*?wr = full\.right;/,
	'the clamp spans the fullscreen element, not the window behind it');
like($hover, qr/else \{[\s\S]*?numeral\(\$\(this\)\.closest\('\.wind'\)\.css\('left'\)\)\.value\(\);[\s\S]*?numeral\(\$\(this\)\.closest\('\.wind'\)\.css\('right'\)\)\.value\(\)/,
	'a windowed player still clamps to its window frame');

# A reload restores the full screen as the music_fullscreen class instead of the
# top layer, so the preview must follow that element when there is no
# document.fullscreenElement.
like($hover, qr/if \(!fullscreen\) \{ fullscreen = \$\('#<%= \$id %>'\)\.closest\('\.music_fullscreen'\)\[0\] \|\| null; \}/,
	'a restored full screen is the same box as the top-layer one');

# A zoomed window scales the CSS lengths inside its contents but not the
# pointer: clientX/Y and the clamp are viewport pixels, the fixed preview's
# left/top are lengths inside the zoomed subtree. Setting the viewport
# numbers as-is rendered them scaled toward the origin - up and left of the
# pointer at a zoom under 100%, in every dress. The zoom is the bar's own
# rect over its layout width, and the size it centres on is scaled with it.
like($hover, qr/var preview_zoom = \(bar_rect && this\.offsetWidth > 0 && bar_rect\.width > 0\)\s*\n\s*\? \(bar_rect\.width \/ this\.offsetWidth\) : 1;/,
	'the hover measures the window zoom from the seek bar itself');
like($hover, qr/var vw = w \* preview_zoom;/, 'and centres on the preview size in viewport pixels');
like($hover, qr/var vh = h \* preview_zoom;/, 'scaled in height too');
like($hover, qr/'left': \(left \/ preview_zoom\), 'top': \(top \/ preview_zoom\)/,
	'the CSS lengths are the viewport placement divided by the zoom');
like($hover, qr/'top': \(\(top - 20\) \/ preview_zoom\)/, 'and the time label follows the same conversion');
unlike($hover, qr/\{ 'position': 'fixed', 'left': left,/, 'no preview path still sets the raw viewport numbers');

# A remote Music window has no element of its own for the peer's track. Its
# seek preview asks the host for that file's frame over the relay, at the
# hovered second, and uses the peer's duration rather than the local element's.
like($hover, qr/typeof musicRemoteTarget === 'function'/, 'the hover knows a remote Music window');
like($hover, qr/music_remote_state\.file/, 'and reads the controlled track\'s file');
like($hover, qr/music_remote_state\.type/, 'and whether that track has a picture');
like($hover, qr/remote_target \? remote_duration : local_duration/, 'the clock uses the controlled track\'s duration');
like($hover, qr/'\/file_open\?file=' \+\s*encodeURIComponent\(remote_file\)/, 'the preview is a file_open thumbnail');
like($hover, qr/remote_uuid=' \+ encodeURIComponent\(remote_origin\)/, 'asked of the machine that holds the file');
like($hover, qr/remote_bucket = Math\.max\(0, Math\.round\(time\)\);/, 'at the hovered second');
unlike($hover, qr/v\.lastPositionPreviewKey = remote_preview_key/, 'the remote preview keeps its own cache key');

# --- the hovered second is the seek bar's own mapping ----------------------
# A range input's thumb is inset by half its width at each end, so the browser
# maps a pointer x to (x - thumb/2) / (width - thumb). Using x / width read
# ahead of the pointer through the left half; on a long film that was tens of
# seconds. The thumb width is not assumed: a real press measures it from the
# value the browser chose for that pixel. Both helpers are extracted and run in
# node so the geometry is proved, not just spelled.
my ($fraction) = $script =~ /(function <%= \$miss %>SeekFraction\(x, width, thumb\) \{.*?\n\t+\})/s;
my ($thumb) = $script =~ /(function <%= \$miss %>SeekThumbFromSample\(width, x, value\) \{.*?\n\t+\})/s;
ok($fraction, 'the pointer-to-fraction helper is extractable');
ok($thumb, 'the thumb-measuring helper is extractable');
like($hover, qr/var thumb = \(isFinite\(this\.jawnosSeekThumb\) && this\.jawnosSeekThumb >= 0\) \? this\.jawnosSeekThumb : 16;/,
	'the hover uses the measured thumb, with 16 px as the engines\' default');
like($hover, qr/var seek_fraction = <%= \$miss %>SeekFraction\(x, width, thumb\);/,
	'the hover maps the pointer through the seek bar helper');
like($hover, qr/var time = \(\(remote_target \? remote_duration : local_duration\) \* seek_fraction\);/,
	'and the preview time uses that fraction');
unlike($hover, qr/\* \(x \/ width\)/, 'no preview path still reads the raw pixel fraction');
like($script, qr/var measured = <%= \$miss %>SeekThumbFromSample\(\$\(this\)\.width\(\), ev\.offsetX, this\.value\);/,
	'a release measures the thumb from the browser\'s own mapping');
like($script, qr/if \(measured\) \{ this\.jawnosSeekThumb = measured; \}/,
	'and keeps the measurement for the preview');
like($script, qr/if \(String\(e\.type \|\| ''\)\.indexOf\('cancel'\) < 0\) \{/,
	'a cancelled gesture does not poison the measurement');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if (!$node || !-x $node || !$fraction || !$thumb) {
	SKIP: { skip 'node is not available to prove the seek fraction', 4; }
}
else {
	$fraction =~ s/<%= \$miss %>/vid/g;
	$thumb =~ s/<%= \$miss %>/vid/g;
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh $fraction, "\n", $thumb, <<'JS';
var fails = 0;
function ok(cond, name) { console.log((cond ? 'ok' : 'not ok') + ' - ' + name); if (!cond) { fails++; } }
function close(a, b, name) { ok(Math.abs(a - b) < 0.0001, name + ' (got ' + a + ', want ' + b + ')'); }
ok(vidSeekFraction(150, 300) === 0.5, 'the middle of the bar is half the track');
close(vidSeekFraction(10, 300), 0.0070422535, 'a point 10 px in is 0.7%, not the raw 3.3%');
close(vidSeekFraction(50, 300), 0.1478873239, 'a point 50 px in is the browser\'s 14.8%');
ok(vidSeekFraction(8, 300) === 0, 'the thumb centre at the left end is the start');
ok(vidSeekFraction(-100, 300) === 0, 'a pointer past the left edge clamps to the start');
ok(vidSeekFraction(999, 300) === 1, 'a pointer past the right edge clamps to the end');
ok(vidSeekFraction(0, 0) === 0, 'a bar with no width asks for the start');
ok(vidSeekFraction(50, 300) < (50 / 300), 'the mapping no longer reads ahead of the pointer');
ok(vidSeekFraction(10, 300, 20) === 0, 'a measured 20 px thumb puts 10 px at the start');
close(vidSeekThumbFromSample(300, 100, 32.4), 15.9090909, 'a real 16 px sample measures 16 px');
close(vidSeekThumbFromSample(300, 50, 14.8), 15.9090909, 'and another point agrees');
close(vidSeekThumbFromSample(300, 10, 0.7), 16.0243408, 'and the left end too');
ok(vidSeekThumbFromSample(300, 150, 50) === 0, 'the middle has no usable denominator');
ok(vidSeekThumbFromSample(300, -5, 3) === 0, 'a sample off the left edge is refused');
ok(vidSeekThumbFromSample(300, 400, 100) === 0, 'a sample off the right edge is refused');
var v20 = (100 - 10) / (300 - 20) * 100; // the browser's value for a 20 px thumb
var t20 = vidSeekThumbFromSample(300, 100, v20);
close(t20, 20, 'a 20 px engine measures 20 px');
close(vidSeekFraction(100, 300, t20), (100 - 10) / (300 - 20), 'and the preview follows the measured thumb');
process.exit(fails ? 1 : 0);
JS
	close $fh;
	my $out = `$node $file 2>&1`;
	my $status = $?;
	unlink $file;
	is($status, 0, 'the seek fraction harness passes in node') or diag($out);
	my $passed = () = $out =~ /^ok - /mg;
	cmp_ok($passed, '>=', 16, 'the harness proved the inset, the clamps and the measured thumb');
}

done_testing();
