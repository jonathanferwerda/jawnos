# tests-for: templates/apps/video/script.html.ep
# covers:    The player bar's seek press. The engine (Qt WebEngine) does not have
#            to update a range input's value or fire input/change for a press, so
#            a click could read the old percent and look like a no-op. The bar now
#            derives the thumb from the pointer's own x with SeekFraction, sets
#            the input value itself, captures the pointer for a drag past the bar,
#            and holds the tick while an engine seek re-anchors.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

my $root = "$FindBin::Bin/..";
my $raw  = read_file("$root/templates/apps/video/script.html.ep");
my $js   = $raw;
$js =~ s/<%= \$miss %>/video/g;

like($js, qr/function videoSeekScrub\(el, e\)/, 'the bar has a pointer scrub');
like($js, qr/var percent = videoSeekFraction\(x, width, thumb\) \* 100;/,
	'it maps the pointer x through the same fraction as the preview');
like($js, qr/try \{ el\.value = percent; \} catch \(err\) \{\}/,
	'and writes the input value itself');
like($js, qr/videoSeekClock\(el\);/, 'so the readout follows the pointer');
like($js, qr/var videoSeekMove = videoSeekPointer \? 'pointermove' : 'mousemove touchmove';/,
	'the move event follows the same pointer capability');
like($js, qr/vidOn\(videoSeekDown,[\s\S]*?videoSeekScrub\(this, e\);[\s\S]*?setPointerCapture\(ev\.pointerId\)/,
	'a press scrubs and captures the pointer for a drag past the bar');
like($js, qr/vidOn\(videoSeekMove,[\s\S]*?if \(!this\.jawnosScrubbing\) \{ return; \}[\s\S]*?videoSeekScrub\(this, e\);/,
	'a drag keeps scrubbing while the press is down');
like($js, qr/el\.releasePointerCapture\(el\.jawnosSeekPointer\)/,
	'and a release gives the pointer back');
like($js, qr/if \(typeof musicVideoPrimary === 'function' && musicVideoPrimary\(\)\) \{ el\.jawnosSeekHold = now; \}/,
	'an engine seek holds the bar');
like($js, qr/var bar_holds = bar_node && bar_node\.jawnosSeekHold[\s\S]*?if \(!bar_scrubbing && !bar_holds\) \{/,
	'while the tick leaves the thumb alone');

my ($scrub) = $js =~ /(function videoSeekScrub\(el, e\)\s*\{.*?\n\t\t\t\})/s;
my ($frac)  = $js =~ /(function videoSeekFraction\(x, width, thumb\)\s*\{.*?\n\t\t\t\})/s;
ok(defined $scrub, 'the scrub is readable');
ok(defined $frac, 'the fraction is readable');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 7 unless length $node;
	skip 'the scrub functions were not found', 7 unless defined $scrub && defined $frac;

	my $code = "var WIDTH = 100;\n"
		. "var calls = [];\n"
		. "function videoSeekClock(el) { calls.push(el.value); }\n"
		. "function \$() { return { width:function() { return WIDTH; } }; }\n"
		. $scrub . "\n" . $frac . "\n"
		. "function at(x) { calls = []; var el = { value:0 }; videoSeekScrub(el, { originalEvent:{ offsetX:x } }); return { value:el.value, clock:calls.slice() }; }\n"
		. "function client() { calls = []; var el = { value:0, getBoundingClientRect:function() { return { left:10 }; } }; videoSeekScrub(el, { originalEvent:{ clientX:60 } }); return el.value; }\n"
		. "function touch() { calls = []; var el = { value:0 }; videoSeekScrub(el, { originalEvent:{ touches:[{ offsetX:50 }] } }); return el.value; }\n"
		. "console.log(JSON.stringify({ start:at(0), middle:at(50), end:at(100), quarter:at(25), three:at(75), client:client(), touch:touch() }));\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/seekbar.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	my $got = eval { decode_json($out[0] // '') } || {};
	if (!%{$got}) { diag("node said: $_") for @out; }

	is($got->{'start'}{'value'}, 0, 'the left end is the start');
	is($got->{'middle'}{'value'}, 50, 'the middle is half the track');
	is($got->{'end'}{'value'}, 100, 'the right end is the end');
	is($got->{'quarter'}{'value'}, 20.2, 'the mapping allows for the thumb inset');
	is($got->{'three'}{'value'}, 79.8, 'on both sides of the middle');
	is($got->{'client'}, 50, 'a clientX with no offsetX uses the bar box');
	is($got->{'touch'}, 50, 'and a touch uses its first point');
}

done_testing();
