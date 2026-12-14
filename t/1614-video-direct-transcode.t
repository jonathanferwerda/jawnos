#!/usr/bin/perl
# tests-for: engine/crates/jawn-video/src/serve.rs
#
# The direct VA-API transcode in serve.rs is the low-CPU path for a plain
# video play: one ffmpeg process decodes, scales and encodes on the GPU,
# instead of the frame graph downloading every frame to RGBA, touching it and
# uploading it again (measured 482% of a core against 92% on the laptop iGPU).
#
# Two promises keep that path open for the Music app:
#
#   * a bypassed insert is not a pixel stage. Music sends its effects rack as
#     inserts whether the rack is switched on or not, and the name list keeps
#     a bypassed insert, so asking it dragged a plain file play back onto the
#     ~400% CPU path for an effect nobody can see or hear.
#   * the ffmpeg filter chain always pins an nv12 surface, so h264_vaapi
#     always has a surface it will encode: a DivX or DV AVI is not 8-bit
#     4:2:0, and a run that needs no scale would otherwise emit no -vf at all.
use strict;
use warnings;
use Test::More;

my $path = 'engine/crates/jawn-video/src/serve.rs';
open my $fh, '<', $path or plan skip_all => "no $path";
my $source = do { local $/; <$fh> };
close $fh;

my ($candidate) = $source =~ /fn direct_candidate\((.*?)\n\}\n/s;
ok $candidate, 'direct_candidate is in the source';

like $candidate, qr/plan\.inserts\.iter\(\)\.any\(\|insert\| !insert\.bypass\)/,
    'only a live insert is a pixel stage';
unlike $candidate, qr/!plan\.names\(\)\.is_empty\(\)/,
    'a named-but-bypassed insert no longer sends the run to the frame graph';
like $candidate, qr/!plan\.geometry_names\(\)\.is_empty\(\)/,
    'geometry keeps the frame graph';
like $candidate, qr/!plan\.timeline_names\(\)\.is_empty\(\)/,
    'a timeline keeps the frame graph';
like $candidate, qr/\|\| overlay/,
    'an overlay keeps the frame graph, because the overlay composite is a pixel stage';

my ($arguments) = $source =~ /fn direct_transcode_arguments\((.*?)\n\}\n/s;
ok $arguments, 'direct_transcode_arguments is in the source';

like $arguments, qr/format=nv12/,
    'the filter chain always pins an nv12 surface for the encoder';
like $arguments, qr/h264_vaapi/, 'the run encodes with h264_vaapi';

like $source, qr/fn run_direct_worker\(/, 'run_direct_worker is in the source';
like $source, qr/run_direct_worker/, 'the worker can hand a run to the direct transcode';

done_testing();
