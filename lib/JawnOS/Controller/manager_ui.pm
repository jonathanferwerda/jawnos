package Manager;

# manager_ui: the generic Manager half of the house UI state/action protocol.
# One route builds a snapshot of an app's protocol screen and one WebSocket
# streams `state` lines while taking `action` lines back. Both call the screen
# registry in lib/JawnOS/Domain/UiProtocol.pm, so a ported app serves the
# network route and the engine pipe from one definition.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# GET /manager/ui/state
# One UiState snapshot for an app, as the engine's `state` protocol line.
sub action_99904 {
	my $c = shift;
	my $app = $c->param('app');
	$app = 'clock' unless defined $app && length $app;
	unless (&subs::ui_protocol_known($app)) {
		$c->render(json => { ok => 0, error => 'unknown app' }, status => 404);
		return;
	}
	my $raw_width = $c->param('width');
	my $width = (defined $raw_width && $raw_width =~ /^\d+$/ && $raw_width >= 240 && $raw_width <= 4096)
		? int($raw_width) : 480;
	my $raw_height = $c->param('height');
	my $height = (defined $raw_height && $raw_height =~ /^\d+$/ && $raw_height >= 180 && $raw_height <= 4096)
		? int($raw_height) : 320;
	$c->render(json => &subs::ui_protocol_state($app, $width, $height, undef, 1));
}

# WEBSOCKET /manager/ui/stream
# Keep one app's protocol screen streaming: a Manager hello, then one `state`
# line at connect and only when the rendered screen changes, while `action`
# lines from the engine are dispatched back to the screen's handler.
sub action_99905 {
	my $c = shift;
	my $app = $c->param('app');
	$app = 'clock' unless defined $app && length $app;
	unless (&subs::ui_protocol_known($app)) {
		$c->render(json => { ok => 0, error => 'unknown app' }, status => 404);
		return;
	}
	my $raw_width = $c->param('width');
	my $width = (defined $raw_width && $raw_width =~ /^\d+$/ && $raw_width >= 240 && $raw_width <= 4096)
		? int($raw_width) : 480;
	my $raw_height = $c->param('height');
	my $height = (defined $raw_height && $raw_height =~ /^\d+$/ && $raw_height >= 180 && $raw_height <= 4096)
		? int($raw_height) : 320;
	my $raw_interval = $c->param('interval_ms');
	my $interval_ms = (defined $raw_interval && $raw_interval =~ /^\d+$/ && $raw_interval >= 200)
		? int($raw_interval) : 1000;
	$interval_ms = 5000 if $interval_ms > 5000;

	my $ws = $c->tx;
	my $revision = 0;
	my $last_signature;
	my $emit = sub {
		my ($force) = @_;
		my $state = &subs::ui_protocol_state($app, $width, $height, undef, $revision + 1);
		return 0 unless ref $state eq 'HASH';
		my $signature = &subs::ui_protocol_signature($state);
		return 0 if !$force && defined $last_signature && $signature eq $last_signature;
		$last_signature = $signature;
		$revision++;
		$state->{'revision'} = $revision;
		return (eval { $ws->send(encode_json($state)); 1 } ? 1 : 0);
	};

	$emit->(1);

	my $timer = Mojo::IOLoop->recurring($interval_ms / 1000 => sub {
		$emit->(0);
	});

	$c->on(message => sub($socket, $message) {
		my $decoded = eval { decode_json($message) };
		return if $@ || ref $decoded ne 'HASH';
		my $type = defined $decoded->{'type'} ? $decoded->{'type'} : '';
		if ($type eq 'hello') {
			# A client that attached its handler after the upgrade asks for the
			# current screen again; resend it rather than answering hello (the
			# engine's Bridge greets on every hello, so two replies would loop).
			$emit->(1);
			return;
		}
		if ($type eq 'action') {
			my $result = eval { &subs::ui_protocol_action($app, $decoded) } || {};
			$emit->($result->{'force'} ? 1 : 0);
		}
	});
	$c->on(finish => sub {
		Mojo::IOLoop->remove($timer) if defined $timer;
	});
}

1;
