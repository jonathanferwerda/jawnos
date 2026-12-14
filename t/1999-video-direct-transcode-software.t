#!/usr/bin/perl
# tests-for: engine/crates/jawn-video/src/serve.rs
#
# Guards the direct video transcode: direct_candidate picks it, the ffmpeg
# arguments always pin an nv12 surface (h264_vaapi takes nothing else), and a
# transcode that dies is handed back to the frame graph.
#
# A machine with no VA-API (this laptop has no /dev/dri) takes the direct path
# too: one libx264 process decodes, scales and encodes inside ffmpeg, so a
# plain local file play no longer runs the RGBA frame graph at full CPU.
#
# The sound does not change that. When jawnos-audio owns it the plan says
# `mux_audio: false`, and the transcode then writes pictures only (`-an`) at
# the source's native rate, instead of being sent back to the frame graph for
# its clock pacing.
use strict;
use warnings;
use FindBin;
use Test::More;

my $root   = "$FindBin::Bin/..";
my $source = "$root/engine/crates/jawn-video/src/serve.rs";

ok(-f $source, 'serve.rs is in the tree') or BAIL_OUT("cannot find $source");

open my $fh, '<', $source or BAIL_OUT("cannot read $source: $!");
local $/;
my $text = <$fh>;
close $fh;

ok($text =~ /fn direct_candidate\(/, 'direct_candidate decides on the direct transcode');
ok($text =~ /fn direct_transcode_arguments\(/, 'direct_transcode_arguments builds the ffmpeg arguments');
ok($text =~ /fn run_direct_worker\(/, 'run_direct_worker spawns the one ffmpeg process');

my $args = extract_fn($text, 'direct_transcode_arguments');
ok(length $args, 'the transcode arguments function was found for inspection');
like($args, qr/format=nv12/, 'the arguments always pin an nv12 surface');

ok($text =~ /fall|frame graph/i, 'the source carries the hand-back to the frame graph');

like($args, qr/libx264/, 'a machine without a hardware encoder still gets one ffmpeg process');
like($args, qr/-pix_fmt yuv420p/, 'the software encoder is handed 8-bit 4:2:0 frames');

my $candidate = extract_fn($text, 'direct_candidate');
ok(length $candidate, 'the candidate check was found for inspection');
like($candidate, qr/HwEncoder::Software/, 'a software machine may take the direct transcode');
like($candidate, qr/insert\.bypass/, 'only a live insert is a pixel stage');
like($candidate, qr/audio: mux_audio,/, 'the plan decides whether the sound rides the transcode');
unlike($candidate, qr/!mux_audio/, 'a master sound no longer refuses the direct transcode');
like($args, qr/"-an"/, 'a pictures-only run drops the source audio');

my $worker = extract_fn($text, 'run_worker');
ok(length $worker, 'the worker was found for inspection');
like(
    $worker,
    qr/HwEncoder::Software => true/,
    'a machine with no render node takes the direct transcode for any codec ffmpeg reads'
);
like(
    $worker,
    qr/HwEncoder::Vaapi => source_is_h264\(path\)/,
    'only a hardware run still needs an H.264 source'
);
unlike(
    $worker,
    qr/encoder == HwEncoder::Vaapi\s*\n\s*&&/,
    'the H.264 probe no longer gates the software run'
);

sub extract_fn {
    my ($text, $name) = @_;
    my ($body) = $text =~ /(fn \Q$name\E\b.*?)(?=\n(?:pub )?fn |\n#\[cfg\(test\)\]|\z)/s;
    return $body // '';
}

done_testing;
