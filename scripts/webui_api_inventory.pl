#!/usr/bin/perl
# webui_api_inventory.pl -- which browser APIs does the current WebUI use?
#
# Reads the web UI sources (public/js, templates and the desktop bridge JS it
# injects) and prints one deterministic row per browser feature: the feature
# key, matching lines, matching files, and up to three sample paths. It is the
# evidence source for docs/engine-a-compatibility.md, the Slice 0 browser-API
# matrix for the A web engine.
#
#   perl scripts/webui_api_inventory.pl
#   perl scripts/webui_api_inventory.pl --json
#
# The counts include vendored code (jQuery, moment, ...) as well as app code;
# read them as "is it used at all and where", not as a byte count.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Find qw(find);
use File::Spec;
use FindBin;
use JSON::PP qw(encode_json);

my $root = abs_path("$FindBin::Bin/..");
my $json = scalar grep { $_ eq '--json' } @ARGV;

# key, human label, literal/regex feature probe. Keep these close to the
# APIs the Servo/A compatibility matrix asks about; adding a row is one line.
my @FEATURES = (
	[ 'dom_jquery',            'DOM / jQuery',                 qr/\bjQuery\b|\$\(/ ],
	[ 'canvas_2d',             'Canvas 2D context',            qr/getContext\(\s*['"]2d['"]\s*\)/ ],
	[ 'webgl',                 'WebGL / WebGL2',               qr/getContext\(\s*['"](?:webgl2?|experimental-webgl)['"]|WebGL(?:2)?RenderingContext/ ],
	[ 'rtc_peer_connection',   'RTCPeerConnection',            qr/\bRTCPeerConnection\b/ ],
	[ 'rtc_data_channel',      'RTC data channel',             qr/\bRTCDataChannel\b|createDataChannel\s*\(/ ],
	[ 'get_user_media',        'getUserMedia',                 qr/getUserMedia\s*\(|mediaDevices\.getUserMedia/ ],
	[ 'get_display_media',     'getDisplayMedia',              qr/getDisplayMedia\b/ ],
	[ 'media_source_mse',      'MediaSource / MSE',            qr/\bMediaSource\b|\bSourceBuffer\b/ ],
	[ 'web_audio',             'WebAudio',                     qr/\bAudioContext\b|webkitAudioContext|OfflineAudioContext|AudioWorklet/ ],
	[ 'audio_video_elements',  'HTML audio / video',           qr/<video\b|<audio\b|createElement\(\s*['"](?:audio|video)['"]|new\s+Audio\s*\(/ ],
	[ 'websocket',             'WebSocket',                    qr/\bWebSocket\b/ ],
	[ 'fetch',                 'fetch()',                      qr/\bfetch\s*\(/ ],
	[ 'xmlhttp_request',       'XMLHttpRequest',               qr/\bXMLHttpRequest\b/ ],
	[ 'service_worker',        'Service worker',               qr/\bserviceWorker\b|navigator\.serviceWorker/ ],
	[ 'indexed_db',            'IndexedDB',                    qr/\bindexedDB\b|\bIDB(?:Database|OpenDBRequest|Transaction|Request|KeyRange|ObjectStore|Cursor)\b/ ],
	[ 'local_storage',         'localStorage',                 qr/\blocalStorage\b/ ],
	[ 'session_storage',       'sessionStorage',               qr/\bsessionStorage\b/ ],
	[ 'webauthn',              'WebAuthn / credentials',       qr/navigator\.credentials|PublicKeyCredential|\bwebauthn\b/i ],
	[ 'file_api',              'File / Blob API',              qr/\bFileReader\b|\bFile\b|\bBlob\b|show(?:Open|Save)FilePicker/ ],
	[ 'notification_api',      'Notification API',             qr/new\s+Notification\b|Notification\.permission|Notification\.requestPermission/ ],
	[ 'jawn_desktop_bridge',   'JawnDesktop bridge marker',    qr/window\.JawnDesktop|JawnDesktop\./ ],
	[ 'webkit_message_handlers','webkit.messageHandlers',      qr/webkit\.messageHandlers/ ],
	[ 'jawn_browse',           'JawnBrowse bridge',            qr/\bJawnBrowse\b/ ],
	[ 'workers',               'Web Worker',                   qr/new\s+Worker\s*\(|\bSharedWorker\b/ ],
	[ 'web_assembly',          'WebAssembly',                  qr/\bWebAssembly\./ ],
	[ 'event_source',          'EventSource',                  qr/\bEventSource\b/ ],
	[ 'clipboard',             'Clipboard',                    qr/navigator\.clipboard|execCommand\(\s*['"](?:copy|paste|cut)['"]/ ],
	[ 'fullscreen',            'Fullscreen API',               qr/requestFullscreen|webkitRequestFullscreen|fullscreenElement/ ],
	[ 'drag_drop',             'Drag and drop',                qr/ondrag|dragstart|dragover|\bdrop\b/ ],
	[ 'ime_contenteditable',   'contenteditable / IME input',  qr/\bcontenteditable\b|virtualKeyboard|inputmode=/ ],
);

my @files;
find(
	{
		no_chdir => 1,
		wanted   => sub {
			return unless -f $_;
			push @files, $File::Find::name;
		},
	},
	"$root/public/js",
	"$root/templates",
);
for my $extra ("$root/desktop/jawnos_desktop/bridge.py") {
	push @files, $extra if -f $extra;
}
my %seen;
my @sorted = sort grep { !$seen{$_}++ } @files;
my @rel = grep {
	# Vendored libraries are tracked as dependencies, not house API usage;
	# skip them so the scan is fast and the matrix reads the app code.
	$_ !~ m{^public/js/(?:vendor|office/vendor)/}
} map {
	my $p = $_;
	$p =~ s{^\Q$root\E/+}{} if index($p, $root) == 0;
	$p;
} @sorted;

my %rows = map {
	$_->[0] => {
		key     => $_->[0],
		label   => $_->[1],
		count   => 0,
		files   => 0,
		samples => [],
	}
} @FEATURES;
my @text_files;
for my $path (@rel) {
	# Source only: .wasm/vendored binaries are not JS text and make the scan slow.
	next unless $path =~ /\.(?:js|mjs|ep|html?)$/i;
	my $full = File::Spec->catfile($root, $path);
	open( my $fh, '<', $full ) or next;
	local $/;
	my $text = <$fh>;
	close $fh;
	next unless defined $text;
	push @text_files, $path;
	for my $feature (@FEATURES) {
		my ( $key, $label, $re ) = @$feature;
		my $hits = () = $text =~ /$re/g;
		next unless $hits;
		my $row = $rows{$key};
		$row->{count} += $hits;
		$row->{files}++;
		push @{ $row->{samples} }, $path if @{ $row->{samples} } < 3;
	}
}
my @rows = map { $rows{ $_->[0] } } @FEATURES;

if ($json) {
	print encode_json( { root => 'repo', files_scanned => scalar(@text_files), features => \@rows } ), "\n";
	exit 0;
}

printf "scanned %d files (public/js, templates, desktop bridge)\n", scalar(@text_files);
printf "%-24s %7s %6s  %s\n", 'feature', 'matches', 'files', 'samples';
for my $row (@rows) {
	printf "%-24s %7d %6d  %s\n",
		$row->{key}, $row->{count}, $row->{files},
		join(', ', @{ $row->{samples} });
}
exit 0;
