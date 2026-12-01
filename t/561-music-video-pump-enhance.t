# tests-for: perl/Music/03_remote_video.pl
# covers:    The pump's colour bake for the engine fallback. When Remote picture
#            is the engine, the peer receiver is told `engine` and skips its CSS
#            filter; the engine's plan bakes the enhancement, but the pump - the
#            engine's fallback - sends raw frames, so it must bake the same
#            enhancement itself. `music_video_pump_enhance_filter` turns the
#            client's {contrast, saturate, brightness, k} into an ffmpeg filter
#            suffix (`eq` for the three CSS multipliers, `unsharp` for sharpen),
#            reads every value through a number pattern and clamps it, and
#            appends to the existing `scale` chain only when
#            `music_video_engine_remote()` is on. With the setting off the pump
#            adds nothing, because the receiver still filters its frames.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $src  = read_file("$root/perl/Music/03_remote_video.pl");

# --- static: the builder and its call site ----------------------------------
like($src, qr/^sub music_video_pump_enhance_filter\(\$enhance\) \{/m,
	'the pump enhancement filter builder is defined');
ok(index($src, "'eq=' . join") >= 0, 'the builder emits an eq stage');
ok(index($src, "'unsharp=5:5:'") >= 0, 'and an unsharp stage for sharpen');
ok(index($src, '/^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/') >= 0,
	'every value is read through a number pattern');
like($src, qr/if \(&music_video_engine_remote\(\)\) \{\s*my \$bake = &music_video_pump_enhance_filter\(\$st->\{'hello'\}->\{'enhance'\} \|\| \{\}\);\s*\$vf \.= ',' \. \$bake if length \$bake;/,
	'the pump bakes only when Remote picture is the engine');
like($src, qr/my \$vf = 'scale=-2:' \. \$h;/, 'the pump keeps its scale chain');
like($src, qr/'-vf', \$vf, '-r', \$fps,/, 'the assembled chain reaches ffmpeg');
like($src, qr/-an', '-threads', '4',/, 'the audio path stays untouched');

# --- the builder itself, evaluated as written -------------------------------
my ($body) = $src =~ /^(sub music_video_pump_enhance_filter\(\$enhance\) \{.*?^\})/ms
	or BAIL_OUT('perl/Music/03_remote_video.pl no longer defines music_video_pump_enhance_filter');
my $ok = eval "package PumpEnhanceProbe; use feature 'signatures'; no warnings 'experimental::signatures';\n$body\n1;";
is($ok, 1, 'the builder compiles on its own') or diag($@);

sub filt { return PumpEnhanceProbe::music_video_pump_enhance_filter(@_) }

# The identity case: nothing to add, so no filter suffix at all.
is(filt({}), '', 'an empty enhancement adds nothing');
is(filt(undef), '', 'a missing enhancement adds nothing');
is(filt('nope'), '', 'a non-hash adds nothing');
is(filt({ contrast => 1, saturate => 1, brightness => 1, k => 0 }), '',
	'the identity values add nothing');

# The presets: CSS multipliers become eq, and the three combine into one stage.
is(filt({ contrast => 1.08 }), 'eq=contrast=1.080', 'contrast alone is eq=contrast');
is(filt({ saturate => 1.14 }), 'eq=saturation=1.140', 'saturate alone is eq=saturation');
is(filt({ brightness => 1.02 }), 'eq=brightness=0.020',
	'brightness is an offset, not the multiplier (CSS 1.02 -> ffmpeg 0.02)');
is(filt({ contrast => 1.08, saturate => 1.14, brightness => 1.02 }),
	'eq=contrast=1.080:saturation=1.140:brightness=0.020',
	'the three colour values share one eq stage');
is(filt({ k => 0.45 }), 'unsharp=5:5:0.450', 'sharpen strength k is the unsharp amount');
is(filt({ contrast => 1.08, k => 0.2 }), 'eq=contrast=1.080,unsharp=5:5:0.200',
	'eq runs before unsharp, joined into one chain');

# Nothing from the wire is interpolated: a non-number is dropped, not passed on.
is(filt({ contrast => '1.08; rm -rf /' }), '', 'a numeric string with a payload is refused');
is(filt({ contrast => 'NaN' }), '', 'NaN is refused');
is(filt({ contrast => [1.08] }), '', 'a reference is refused');
is(filt({ saturate => '1e9' }), '', 'an exponent form is refused');

# Sane clamps, so a wild value cannot ask ffmpeg for an out-of-range filter.
is(filt({ contrast => 9 }), 'eq=contrast=2.000', 'contrast clamps to 2');
is(filt({ contrast => -3 }), 'eq=contrast=0.000', 'contrast clamps to 0');
is(filt({ saturate => 9 }), 'eq=saturation=3.000', 'saturation clamps to 3');
is(filt({ saturate => -1 }), 'eq=saturation=0.000', 'saturation clamps to 0 (grayscale)');
is(filt({ brightness => 9 }), 'eq=brightness=1.000', 'brightness clamps to the +1 offset');
is(filt({ brightness => -1 }), 'eq=brightness=-1.000', 'brightness clamps to the -1 offset');
is(filt({ k => 9 }), 'unsharp=5:5:1.500', 'sharpen clamps to ffmpeg\'s amount ceiling');
is(filt({ k => -0.5 }), '', 'a negative sharpen adds nothing');

done_testing();
