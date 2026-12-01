package Manager;

# watch_misc: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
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
use Digest::SHA qw(sha256_hex);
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

# The network server's uplink webhook. It has no browser session, so the task
# token in the query is the gate; hooks.pl lets this one path through for that
# reason. TTN v3 (uplink_message.decoded_payload), TTN v2 (payload_fields) and a
# plain JSON {text:...} body are all accepted.
# ANY /watch/lorawan
sub action_41105 {
	my $c = shift;
	my $s = &lorawan_settings();
	my $token = $c->param('token') // '';
	unless ( length($s->{'webhook_token'}) && &secure_compare($token, $s->{'webhook_token'}) ) {
		return $c->render(status => 403, json => { ok => 0, error => 'bad token' });
	}
	my $body = eval { $c->req->json } || {};
	$body = {} unless ref $body eq 'HASH';
	foreach my $k (qw/text message msg payload/) {
		$body->{$k} = $c->param($k) if !defined $body->{$k} && defined $c->param($k);
	}
	my $text = &lorawan_webhook_text($body);
	return $c->render(json => { ok => 0, error => 'nothing to file' }) unless length $text;
	my $from = 'LoRa';
	if ( ref $body->{'end_device_ids'} eq 'HASH' && $body->{'end_device_ids'}->{'device_id'} ) {
		$from = $body->{'end_device_ids'}->{'device_id'};
	}
	elsif ( $body->{'dev_id'} ) { $from = $body->{'dev_id'}; }
	elsif ( $body->{'device'} && !ref $body->{'device'} ) { $from = $body->{'device'}; }
	$from = 'LoRa' if ref $from;
	# A network can deliver the same uplink more than once (a retry, or two
	# gateways). If the body names the uplink, hash that id instead of minting a
	# fresh uuid so the repeat finds the row already filed and is skipped.
	my $dedupe_id = $body->{'deduplication_id'}
		// $body->{'uuid'}
		// $body->{'id'};
	if ( !defined $dedupe_id && ref $body->{'uplink_message'} eq 'HASH' ) {
		$dedupe_id = $body->{'uplink_message'}->{'deduplication_id'};
	}
	if ( !defined $dedupe_id ) {
		$dedupe_id = $c->param('deduplication_id') // $c->param('uuid') // $c->param('id');
	}
	my $uuid;
	if ( defined $dedupe_id && !ref $dedupe_id && length $dedupe_id ) {
		$uuid = substr(sha256_hex($dedupe_id), 0, 25);
		my $dupe = &subs::db_query('select uuid from mailbox where uuid = ?', $uuid)->hashes->[0];
		return $c->render(json => { ok => 1, uuid => $uuid }) if $dupe;
	}
	else {
		$uuid = &subs::random_string_creator(25);
	}
	my $row = {
		uuid => $uuid,
		timestamp => &subs::rightNow(),
		server_time => &subs::rightNow(),
		body => $text,
		manager_file => $from,
		status => 'public',
		contact => 'lora',
	};
	&subs::db_insert('mailbox', $row);
	&subs::mail_arrival({ c => $c, %{$row} });
	$c->render(json => { ok => 1, uuid => $uuid });
}

1;
