# tests-for: public/js/screensaver.js public/images/screensavers/ t/730-screensaver-harness.js templates/padlock.html.ep templates/configure/misc_setting_list.html.ep templates/apps/display.html.ep perl/help/topics_configure.pl perl/help/topics_apps.pl perl/language/
# covers:    The screensaver bounds Chromium's retained canvas memory with a flush (on a cadence and on a cartoon scene change), and the slideshow cycles every free-licensed photograph - the original landscapes and the staged photo groups - without a continuous 30fps loop.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Spec;
use JSON::PP qw(decode_json);
use RepoSource;

my $root = repo_root();
my $js   = js_source('public/js/screensaver.js');

# --- the flush is wired into the animated loop ------------------------------
like($js, qr/var FLUSH_MS = 90000;/, 'the flush cadence is set');
like($js, qr/function flushCanvas\(canvas, renderer\)/, 'a flush drops the canvas backing store');
like($js, qr/canvas\.width = w;\s*canvas\.height = h;/, 'the flush reassigns width and height');
like($js, qr/if \(renderer && renderer\.resize\) \{ renderer\.resize\(\); \}/,
	'the flush resizes and reacquires the context');
like($js, qr/if \(renderer && renderer\.reset\) \{ renderer\.reset\(\); \}/,
	'the flush drops the renderer caches (fallback)');
like($js, qr/if \(renderer && renderer\.flush\) \{\s*renderer\.flush\(\);/s,
	'a renderer flush keeps the current picture and only drops the canvas store');
like($js, qr/if \(!canvas \|\| !canvas\.width \|\| !canvas\.height\) \{ return false; \}/,
	'a zero-size canvas is left alone');
like($js, qr/function flushDue\(now, lastFlush, sceneChanged\)/,
	'the cadence and scene change share one guard');
like($js, qr/return !!sceneChanged \|\| \(now - lastFlush\) >= FLUSH_MS;/,
	'a scene change flushes at once, otherwise the interval');
like($js, qr/function maybeFlush\(now, t, sceneChanged\)[\s\S]*?flushCanvas\(canvas, renderer\)[\s\S]*?paint\(now, t\);/,
	'the flush repaints the same moment in the same tick');
like($js, qr/var changed = paint\(now, t\);\s*maybeFlush\(now, t, changed\);/,
	'the animation loop hands the scene-change flag to the flush');
like($js, qr/if \(idx !== scene\) \{ buildScene\(idx\); changed = true; \}/,
	'the cartoon renderer reports a scene change');
like($js, qr/return changed;\s*\}\s*function reset\(\)/s,
	'and draw returns it');
like($js, qr/ctx = canvas\.getContext\('2d'\);/, 'a resize reacquires the 2d context');

# --- the slideshow look -----------------------------------------------------
like($js, qr/function slideshowRenderer\(canvas, layer\)/, 'the slideshow renderer exists');
like($js, qr{'/images/screensavers/landscapes/manifest\.json'}, 'it reads the landscape manifest');
like($js, qr{'/images/wallpapers/photos/manifest\.json'}, 'and the staged photo manifest');
like($js, qr/names = names\.concat\(more\)/, 'merging later sources instead of replacing the list');
like($js, qr/function nextDelay\(t\)/, 'it exposes the next moment it needs to draw');
like($js, qr/if \(s\.slideNo > 0 && s\.pos < SLIDESHOW_FADE\) \{ return 33; \}/,
	'a fade asks for frames, and nothing else does');
like($js, qr/return Math\.max\(33, Math\.round\(\(slide - s\.pos\) \* 1000\)\);/,
	'otherwise it waits for the next slide');
my ($slideshow_body) = $js =~ /(function slideshowRenderer\(canvas, layer\) \{.*?\n\t\})/s;
ok(defined $slideshow_body, 'the slideshow body is found');
unlike($slideshow_body // '', qr/requestAnimationFrame/,
	'the slideshow runs no animation-frame loop');
like($js, qr/if \(style === 'slideshow'\) \{ renderer = slideshowRenderer\(canvas, layer\); \}/,
	'start picks the slideshow by style');
like($js, qr/var timed = typeof renderer\.nextDelay === 'function';/,
	'a timed renderer takes the timer path');
like($js, qr/function scheduleStep\(now\)[\s\S]*?setTimeout\(step, Math\.max\(33, renderer\.nextDelay\(t\)\)\);/,
	'its wake-up is a timer at the renderer next moment');
like($js, qr/function pageHidden\(\)/, 'the page visibility is watched');
like($js, qr/document\.addEventListener\('visibilitychange', watch, false\)/,
	'hiding the page stops the timers');
like($js, qr/function hide\(\)[\s\S]*?clearTimeout\(stepTimer\)/,
	'hiding clears the slideshow timer');
like($js, qr/function hide\(\)[\s\S]*?flushCanvas\(canvas, renderer\)/s,
	'hiding releases the canvas backing store');

# --- the template and the picker allow it -----------------------------------
my $padlock = read_file("$root/templates/padlock.html.ep");
like($padlock, qr{/\^\(\?:cartoon\|art\|slideshow\)\$/}, 'the padlock accepts the slideshow style');
like($padlock, qr/data-style="<%= \$screensaver_style %>"/, 'and passes it to the layer');
# The screensaver picker moved from Configure, Misc to the Display app.
my $display = read_file("$root/templates/apps/display.html.ep");
like($display, qr/<option value="slideshow"[\s\S]*?<%= &subs::lang\('screensaver\.slideshow'\) %>/,
	'the Display picker offers it');
my $misc = read_file("$root/templates/configure/misc_setting_list.html.ep");
like($misc, qr/Open Display/, 'Configure now points at Display');

# --- the help names the new look --------------------------------------------
my $help = help_source();
like($help, qr/Photo slideshow/, 'the help names the Photo slideshow');
like($help, qr/free-licensed photographs/, 'and says what it shows');

# --- every interface language carries the label ----------------------------
for my $lang (qw(ar bn de en es fr hi id it ja ko pa pt ru tr zh)) {
	my $text = read_file("$root/perl/language/$lang.pl");
	like($text, qr/'screensaver\.slideshow' => '.+'/, "$lang has the slideshow label");
}

# --- the photos and their manifest ------------------------------------------
my $dir = "$root/public/images/screensavers/landscapes";
my $manifest_path = "$dir/manifest.json";
ok(-f $manifest_path, 'the slideshow manifest is committed');
my $manifest_text = read_file($manifest_path);
my $manifest = decode_json($manifest_text);
my @images = ref $manifest->{images} eq 'ARRAY' ? @{ $manifest->{images} } : ();
cmp_ok(scalar(@images), '>=', 12, 'at least twelve photos');
cmp_ok(scalar(@images), '<=', 16, 'at most sixteen photos');
ok($manifest->{seconds} >= 60 && $manifest->{seconds} <= 120,
	'a slide holds for a minute to two minutes');

my $total = 0;
my $identify = `command -v identify 2>/dev/null`;
chomp $identify if defined $identify;
my $have_identify = ($identify && -x $identify) ? 1 : 0;

for my $photo (@images) {
	my $file = ref $photo eq 'HASH' ? $photo->{file} : $photo;
	my $path = "$dir/$file";
	ok(-f $path, "$file exists");
	my $size = -s $path;
	$total += $size || 0;
	cmp_ok($size || 0, '<=', 300 * 1024, "$file is at most 300 KB");
	my $license = ref $photo eq 'HASH' ? ($photo->{license} // '') : '';
	like($license, qr/^(?:CC0|PD|Public Domain)/i, "$file is public domain or CC0");
	if ($have_identify) {
		my $dims = `$identify -format '%w %h' "$path" 2>/dev/null`;
		my ($w, $h) = $dims =~ /^(\d+) (\d+)/;
		is($w, 1600, "$file is 1600 px wide");
		cmp_ok($h || 0, '>', 0, "$file has a height");
	}
}
cmp_ok($total, '<=', 5 * 1024 * 1024, 'the whole set is at most 5 MB');

my $attr_path = "$dir/ATTRIBUTION.md";
ok(-f $attr_path, 'ATTRIBUTION.md is committed');
my $attr = read_file($attr_path);
for my $photo (@images) {
	my $file = ref $photo eq 'HASH' ? $photo->{file} : $photo;
	like($attr, qr/\Q$file\E/, "$file is credited");
}
like($attr, qr/CC0/i, 'the attribution records the CC0 licence');

# --- the slideshow cycle and the flush guard, with a fake canvas -----------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $harness = "$FindBin::Bin/730-screensaver-harness.js";
	my $photo_manifest = "$root/public/images/wallpapers/photos/manifest.json";
	my $out = `$node "$harness" "$root/public/js/screensaver.js" "$manifest_path" "$photo_manifest" 2>&1`;
	my $status = $? >> 8;
	my @lines = grep { /^(?:not )?ok / } split /\n/, $out;
	ok(scalar @lines >= 20, 'the screensaver harness ran');
	for my $line (@lines) {
		my ($verdict, $name) = $line =~ /^(ok|not ok) (.*)$/;
		ok($verdict eq 'ok', $name);
	}
	is($status, 0, 'the screensaver harness exits clean');
}
else {
	skip 'node is not installed', 23;
}

done_testing();
