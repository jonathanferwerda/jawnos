# tests-for: scripts/webui_api_inventory.pl docs/engine-a-compatibility.md t/2102-webui-api-inventory.t
# covers:    slice 0 of the A engine: the static browser-API inventory over the
#            current WebUI and the compatibility matrix/Servo spike plan in
#            docs/engine-a-compatibility.md.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use JSON::PP qw(decode_json);
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/webui_api_inventory.pl";
my $doc = "$root/docs/engine-a-compatibility.md";

ok(-f $script, 'the inventory script exists');
ok(-f $doc, 'the compatibility note exists');

my $json_out = `cd '$root' && perl '$script' --json 2>&1`;
is($? >> 8, 0, 'the inventory script runs with --json') or diag($json_out);
my $data = eval { decode_json($json_out) };
ok(ref $data eq 'HASH', 'the --json output parses') or diag($@ || $json_out);
is($data->{files_scanned} > 500, 1, 'the scan covered the web UI tree')
	or diag('files_scanned=' . ($data->{files_scanned} // 'undef'));

my %by_key = map { $_->{key} => $_ } @{ $data->{features} || [] };
for my $key (qw(
	dom_jquery canvas_2d webgl rtc_peer_connection rtc_data_channel
	get_user_media get_display_media media_source_mse web_audio
	audio_video_elements websocket fetch xmlhttp_request service_worker
	indexed_db local_storage session_storage webauthn file_api
	jawn_desktop_bridge webkit_message_handlers jawn_browse workers
	web_assembly clipboard fullscreen drag_drop ime_contenteditable
)) {
	my $row = $by_key{$key};
	ok($row && $row->{count} > 0, "inventory finds $key")
		or diag("$key row: " . ($row ? 'count=' . $row->{count} : 'missing'));
}
for my $zero (qw(notification_api event_source)) {
	ok($by_key{$zero} && $by_key{$zero}->{count} == 0,
		"inventory confirms $zero is unused");
}

my $text_out = `cd '$root' && perl '$script' 2>&1`;
is($? >> 8, 0, 'the inventory script runs in text mode') or diag($text_out);
like($text_out, qr/scanned \d+ files/, 'text mode names the scan size');
like($text_out, qr/^canvas_2d\s+\d+\s+\d+/m, 'text mode prints feature rows');

my $note = read_file($doc);
like($note, qr/TO MEASURE/, 'the note marks unmeasured phone/device baselines');
like($note, qr/phone/i, 'the note covers the phone baseline');
like($note, qr/A destination/i, 'the note uses the A/B names');
like($note, qr/B checkpoint/i, 'and points at B as the checkpoint');
like($note, qr/Servo/, 'the note names the Servo spike');
like($note, qr/no-AI/i, 'and records Servo\'s no-AI contribution policy');
like($note, qr/compatibility matrix/i, 'and names the acceptance matrix');
like($note, qr/JawnDesktop/, 'and the house bridge requirement');

done_testing();
