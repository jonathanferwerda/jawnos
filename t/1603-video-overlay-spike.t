# tests-for: scripts/video_overlay_spike.py
# covers:    The native overlay spike's pure contract: the engine control
#            socket, the StreamSink port reader, the rect parser and the
#            GStreamer line it prints. The GTK/GStreamer window itself is a
#            manual experiment (docs/video-overlay-spike.md), not a headless
#            test.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $py = read_file("$root/scripts/video_overlay_spike.py");

like($py, qr/def engine_socket_path\(/, 'the engine socket path is resolved');
like($py, qr/JAWNOS_VIDEO_SOCKET/, 'the explicit socket override is honoured');
like($py, qr/def engine_command\(/, 'one JSON line is sent to the engine');
like($py, qr/def stream_port\(/, 'the StreamSink port has its own reader');
like($py, qr/sink\.get\("name"\) != "stream"/, 'only the stream sink is taken');
like($py, qr/def parse_rect\(/, 'the overlay rectangle has a parser');
like($py, qr/def test_plan\(/, 'the test pattern is planned in the script');
like($py, qr/"mux_audio": False/, 'the spike asks for a video-only stream');
like($py, qr/def pipeline_text\(/, 'the equivalent gst-launch line is printed');
like($py, qr/tcpclientsrc host=127\.0\.0\.1 port=%d ! qtdemux ! h264parse !/,
	'it dials the engine loopback and demuxes the H.264 stream');
like($py, qr/avdec_h264 ! videoconvert ! xvimagesink name=sink/,
	'and decodes it natively into the overlay sink');
like($py, qr/def file_uri\(/, 'a local file is named as a file URI');
like($py, qr/def file_pipeline_text\(/, 'the direct-file line is printed');
like($py, qr/uridecodebin uri=%s caps=video\/x-raw/,
	'the direct file decodes once, with no engine or relay');
like($py, qr/uridecodebin/, 'a local file is opened by uridecodebin');
like($py, qr/deep-element-added/, 'the chosen decoder is reported for the A/B log');
like($py, qr/GstVideo\.VideoOverlay\.set_window_handle\(sink, handle\)/,
	'the GStreamer sink is embedded in the GTK window');
like($py, qr/set_keep_above\(True\)/, 'the spike window stays over the Music window');

my $help = `cd "$root" && python3 scripts/video_overlay_spike.py --help 2>&1`;
is($? >> 8, 0, 'the spike answers --help');
like($help, qr/--test-pattern/, 'and names the test-pattern switch');
like($help, qr/--file/, 'and names the direct-file switch');

done_testing();
