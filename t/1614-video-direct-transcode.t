#!/usr/bin/perl
# tests-for: engine/crates/jawn-video/src/serve.rs
#
# The direct VA-API transcode (serve.rs) runs when the plan asks for no pixel
# stage, so a plain file play decodes, scales and encodes inside one ffmpeg
# process instead of through the RGBA frame graph that costs ~400% CPU.
#
# The property that keeps it working on a real AVI: the filter chain always
# names the encoder's nv12 surface. h264_vaapi only takes an nv12 surface, so a
# source that is not 8-bit 4:2:0 (a DV, DivX or Xvid AVI, a 4:2:2 camera file)
# or a run that needs no scale at all would otherwise hand ffmpeg a surface the
# encoder refuses and the transcode would exit at once. `scale_vaapi` with no
# width or height is the identity scale, so one filter covers both cases.
use strict;
use warnings;
use Test::More;
use FindBin;
use File::Spec;

my $root = File::Spec->rel2abs("$FindBin::Bin/..");
my $path = "$root/engine/crates/jawn-video/src/serve.rs";

ok( -f $path, 'the engine source is present' ) or BAIL_OUT("no $path");

open my $fh, '<', $path or BAIL_OUT("open $path: $!");
my $text = do { local $/; <$fh> };
close $fh;

my ($arguments) = $text =~ /(fn direct_transcode_arguments\b.*?\n\}\n)/s;
ok( $arguments, 'the direct transcode argument builder is present' )
	or BAIL_OUT('serve.rs moved; this test needs its range updated');

like( $arguments, qr/scale_vaapi=format=nv12/,
	'a run that needs no scale still names the nv12 surface' );
like( $arguments, qr/scale_vaapi=w=\{\}:h=\{\}:format=nv12/,
	'a scaled run converts to nv12 in the same pass' );
unlike( $arguments, qr/hwupload/,
	'the frame is decoded straight to the GPU, never uploaded from system memory' );
like( $arguments, qr/"-c:v",\s*"h264_vaapi"/,
	'the transcode encodes with the VA-API encoder' );
unlike( $arguments, qr/libx264/,
	'the shortcut never falls back to the software encoder' );
like( $arguments, qr/"-hwaccel_output_format",\s*"vaapi"/,
	'frames stay on the GPU between decode and encode' );

my ($gate) = $text =~ /(fn direct_candidate\b.*?\n\}\n)/s;
ok( $gate, 'the direct candidate gate is present' )
	or BAIL_OUT('serve.rs moved; this test needs its range updated');

like( $gate, qr/HwEncoder::Vaapi/, 'the gate needs the hardware encoder' );
like( $gate, qr/plan\.names\(\)\.is_empty\(\)/,
	'an empty effect plan is what earns the GPU shortcut' );
like( $gate, qr/overlay/, 'an overlay keeps the run on the frame graph' );

like( $text, qr/direct_transcode_arguments\(run, start_seconds\)/,
	'the spawned process uses the argument builder' );

done_testing();
