# tests-for: public/js/music.js
# covers:    The Music client's native video embed. It only asks the desktop
#            shell for a child view when the injected marker says canEmbed, and
#            only while the picture is the browser <video> path with a /play
#            src -- never the engine MSE overlay, whose bytes live in the page.
#            The pure decision runs in node when node is present; the static
#            checks always run.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $js = read_file("$root/public/js/music.js");

# The embed block is one marked region, so the node harness can run exactly it;
# it is still one script in the browser, in music.js's own scope.
my ($embed) = $js =~ m!(// ---- the native video embed.*?)(?=// ---- the Music picture over MSE)!s;
ok(defined $embed && length $embed, 'the native video embed block is present and marked');
$embed = '' unless defined $embed;

# --- static: the request and its guards -------------------------------------
like($embed, qr/window\.JawnDesktop\s*&&\s*window\.JawnDesktop\.videoHost/,
	'the client feature-detects the shell marker');
like($embed, qr/host\.canEmbed/, 'and requires canEmbed before asking');
like($embed, qr/window\.__jawnQtBridge/, 'the request rides the existing Qt bridge');
like($embed, qr/action: 'video_embed'/, 'the allowlisted action is video_embed');
like($embed, qr/op: 'show'/, 'show carries the stream and rect');
like($embed, qr/op: 'rect'/, 'rect re-positions on layout changes');
like($embed, qr/op: 'hide'/, 'hide tears the child down');
like($embed, qr/op: 'control'/, 'control mirrors the transport');
like($embed, qr/getBoundingClientRect\(\)/, 'the rect comes from the live element');
like($embed, qr/devicePixelRatio/, 'and the page reports its dpr');
like($embed, qr/addEventListener\('resize'/, 'a resize re-positions');
like($embed, qr/addEventListener\('scroll'/, 'so does a scroll, in capture');
like($embed, qr/fullscreenchange/, 'and entering or leaving fullscreen');
like($embed, qr/'pagehide'/, 'leaving the page hides the child');
like($embed, qr/!v\.paused\s*&&\s*!v\.ended/, 'play state is mirrored from the element');
like($embed, qr/function musicVideoEmbedWanted\(host, primary, overlay, tag, type, src\)/,
	'one pure decision names every reason to stay with the in-page <video>');
unlike($embed, qr/\balert\s*\(|\bconfirm\s*\(|\bprompt\s*\(/,
	'a bridge error never opens a dialog; the in-page <video> simply stays');
unlike($js, qr/video_embed.*?\bMusicPlayerEmbed\b/s, 'no second client protocol was invented');

# --- the pure decision, exercised in node -----------------------------------
my $node = qx(command -v node 2>/dev/null);
chomp $node;
SKIP: {
	skip 'node is not installed here', 1 unless $node;

	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print {$fh} <<'JS';
var fails = 0;
function check(name, got, want) {
	if (got === want) { console.log('ok - ' + name); }
	else { console.log('not ok - ' + name + ' got ' + got); fails++; }
}
JS
	print {$fh} $embed;
	print {$fh} <<'JS';
var yes = { canEmbed: true };
var no = { canEmbed: false };
check('no host', musicVideoEmbedWanted(null, false, false, 'VIDEO', 'video', '/play?track=x'), false);
check('canEmbed false', musicVideoEmbedWanted(no, false, false, 'VIDEO', 'video', '/play?track=x'), false);
check('browser video /play', musicVideoEmbedWanted(yes, false, false, 'VIDEO', 'video', '/play?track=x'), true);
check('bare /play', musicVideoEmbedWanted(yes, false, false, 'video', 'video', '/play'), true);
check('engine primary', musicVideoEmbedWanted(yes, true, false, 'VIDEO', 'video', '/play?track=x'), false);
check('engine overlay', musicVideoEmbedWanted(yes, false, true, 'VIDEO', 'video', '/play?track=x'), false);
check('audio tag', musicVideoEmbedWanted(yes, false, false, 'AUDIO', 'video', '/play?track=x'), false);
check('audio type', musicVideoEmbedWanted(yes, false, false, 'VIDEO', 'audio', '/play?track=x'), false);
check('wrong route', musicVideoEmbedWanted(yes, false, false, 'VIDEO', 'video', '/player'), false);
check('absolute url', musicVideoEmbedWanted(yes, false, false, 'VIDEO', 'video', 'https://e/play'), false);
check('no src', musicVideoEmbedWanted(yes, false, false, 'VIDEO', 'video', ''), false);
if (fails) { process.exit(1); }
JS
	close $fh;
	my $out = `$node $file 2>&1`;
	my $status = $?;
	unlink $file;
	is($status, 0, 'the embed decision passes in node')
		or diag($out);
	my $passed = () = $out =~ /^ok - /mg;
	cmp_ok($passed, '>=', 11, 'the node harness covers the marker, the overlay and the src shape');
}

done_testing();
