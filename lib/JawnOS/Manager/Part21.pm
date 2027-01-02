#!/usr/bin/perl
package Manager;

# Manager helpers, part 21 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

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

sub people_crest_install {
	my ($c, $src) = @_;
	my $suds = &subs::session_suds($c);
	return { ok => 0, error => 'the house key is not available' } unless $suds;
	my $device = &subs::device_setter();
	my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $device }) || 'Pictures';
	my $dir = &subs::home($folder) . '/me';
	unless (-d $dir) { eval { require File::Path; File::Path::make_path($dir) }; }
	my $old = &subs::crest_record_read();
	my $version = (($old->{'version'} || 0) + 1);
	my $color_png = "$dir/crest.v$version.color.png";
	my $ref_png = "$dir/crest.v$version.ref.png";
	my $converted = &subs::image_bridge_convert($src, $color_png, format => 'png', quality => 100);
	my $rc = defined $converted ? 0 : system('magick', $src, $color_png);
	unless ($rc == 0 && -e $color_png && -s $color_png > 0) {
		unlink $color_png;
		return { ok => 0, error => 'the picture could not be read' };
	}
	unless (&subs::crest_normalize_image($color_png, $ref_png)) {
		unlink $color_png; unlink $ref_png;
		return { ok => 0, error => 'the picture could not be normalized' };
	}
	my $dhash = &subs::crest_dhash($ref_png);
	my $sha = &subs::crest_sha256_file($ref_png);
	unless (defined $dhash && defined $sha) {
		unlink $color_png; unlink $ref_png;
		return { ok => 0, error => 'the picture could not be hashed' };
	}
	my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard', device => $device }) || 'aes-256-ctr';
	my $color_name = "crest.v$version.color.png.enc";
	my $ref_name = "crest.v$version.ref.png.enc";
	my $color_enc = "$dir/$color_name";
	my $ref_enc = "$dir/$ref_name";
	unless (&subs::openssl_file_crypt('e', $standard, $suds, $color_png, $color_enc, 0, 1)
		&& &subs::openssl_file_crypt('e', $standard, $suds, $ref_png, $ref_enc, 0, 1)) {
		unlink $color_png; unlink $ref_png; unlink $color_enc; unlink $ref_enc;
		return { ok => 0, error => 'the picture could not be sealed' };
	}
	unlink $color_png; unlink $ref_png;
	my $priv = &subs::crest_key_read($suds);
	my $pub;
	if (&subs::crest_key_ok($priv)) {
		$pub = &subs::crest_public_from_private($priv);
	}
	elsif ($old->{'uuid'}) {
		# A record already names a house key. Minting a new one here would turn
		# the house into a stranger without anyone asking; refuse instead.
		return { ok => 0, error => 'the crest key could not be opened; the house identity was left unchanged' };
	}
	else {
		($pub, $priv) = &subs::crest_key_generate();
		unless (defined $pub && defined $priv) {
			return { ok => 0, error => 'the crest key could not be made' };
		}
		unless (&subs::crest_key_write($suds, $priv)) {
			return { ok => 0, error => 'the crest key could not be stored' };
		}
	}
	my $record = {
		uuid => $old->{'uuid'} || &subs::random_string_creator(32),
		house_id => $old->{'house_id'} || &subs::random_string_creator(24),
		name => $old->{'name'} || &subs::crest_house_name_read(),
		pubkey => encode_base64($pub, ''),
		fingerprint => &subs::crest_fingerprint($pub),
		dhash => $dhash,
		sha256 => $sha,
		image => $color_name,
		reference => $ref_name,
		version => $version,
		issued => $old->{'issued'} || &subs::rightNow(),
		server_time => &subs::rightNow(),
		device => $device,
		origin => &subs::crest_origin(),
		members => $old->{'members'} || [ { signatorial => &subs::signatorial_designer(), device => $device } ],
	};
	my $signed = &subs::crest_sign_record($record, $priv);
	unless ($signed && $signed->{'sig'}) {
		return { ok => 0, error => 'the crest could not be signed' };
	}
	unless (&subs::crest_record_write($signed)) {
		return { ok => 0, error => 'the crest could not be saved' };
	}
	my $sync_image = &subs::crest_image_data_uri($color_enc, $suds, $standard, 512);
	&subs::crest_image_sync_store($signed, $sync_image) if defined $sync_image;
	return { ok => 1, crest => $signed, key_tag => $subs::crest_key_mint_tag };
}

# A construct's crest: the same signed record, card and compact code as the
# house crest, signed by the house key and naming the construct. It lives on the
# construct's own settings rows, so deleting the construct takes its crest with
# it. The drawing is stored beside the house drawing with a name only this
# construct's id makes, so the two never collide.
sub construct_crest_install {
	my ($c, $src, $app) = @_;
	my $sing = &people_construct_kind($app);
	return { ok => 0, error => 'no such construct' } unless $sing;
	my $suds = &subs::session_suds($c);
	return { ok => 0, error => 'the house key is not available' } unless $suds;
	my $priv = &subs::crest_key_read($suds);
	unless (&subs::crest_key_ok($priv)) {
		return { ok => 0, error => 'the house crest key is not available' };
	}
	my $house = &subs::crest_record_read();
	unless ($house->{'uuid'} && $house->{'pubkey'}) {
		return { ok => 0, error => 'make the house crest first' };
	}
	my $device = &subs::device_setter();
	my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $device }) || 'Pictures';
	my $dir = &subs::home($folder) . '/me';
	unless (-d $dir) { eval { require File::Path; File::Path::make_path($dir) }; }
	my $old = &subs::construct_crest_record_read($app);
	my $version = (($old->{'version'} || 0) + 1);
	my $uuid = $old->{'uuid'} || &subs::random_string_creator(32);
	my $color_png = "$dir/crest-$uuid.v$version.color.png";
	my $ref_png = "$dir/crest-$uuid.v$version.ref.png";
	my $converted = &subs::image_bridge_convert($src, $color_png, format => 'png', quality => 100);
	my $rc = defined $converted ? 0 : system('magick', $src, $color_png);
	unless ($rc == 0 && -e $color_png && -s $color_png > 0) {
		unlink $color_png;
		return { ok => 0, error => 'the picture could not be read' };
	}
	unless (&subs::crest_normalize_image($color_png, $ref_png)) {
		unlink $color_png; unlink $ref_png;
		return { ok => 0, error => 'the picture could not be normalized' };
	}
	my $dhash = &subs::crest_dhash($ref_png);
	my $sha = &subs::crest_sha256_file($ref_png);
	unless (defined $dhash && defined $sha) {
		unlink $color_png; unlink $ref_png;
		return { ok => 0, error => 'the picture could not be hashed' };
	}
	my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard', device => $device }) || 'aes-256-ctr';
	my $color_name = "crest-$uuid.v$version.color.png.enc";
	my $ref_name = "crest-$uuid.v$version.ref.png.enc";
	my $color_enc = "$dir/$color_name";
	my $ref_enc = "$dir/$ref_name";
	unless (&subs::openssl_file_crypt('e', $standard, $suds, $color_png, $color_enc, 0, 1)
		&& &subs::openssl_file_crypt('e', $standard, $suds, $ref_png, $ref_enc, 0, 1)) {
		unlink $color_png; unlink $ref_png; unlink $color_enc; unlink $ref_enc;
		return { ok => 0, error => 'the picture could not be sealed' };
	}
	unlink $color_png; unlink $ref_png;
	my $record = {
		uuid => $uuid,
		construct => $app,
		construct_type => $sing,
		name => $old->{'name'} || &subs::format_name($app),
		pubkey => $house->{'pubkey'},
		house_uuid => $house->{'uuid'},
		house_pubkey => $house->{'pubkey'},
		dhash => $dhash,
		sha256 => $sha,
		image => $color_name,
		reference => $ref_name,
		version => $version,
		issued => $old->{'issued'} || &subs::rightNow(),
		server_time => &subs::rightNow(),
		device => $device,
		origin => &subs::crest_origin(),
	};
	$record->{'fingerprint'} = &subs::construct_crest_fingerprint($record);
	my $signed = &subs::crest_sign_record($record, $priv);
	unless ($signed && $signed->{'sig'}) {
		return { ok => 0, error => 'the crest could not be signed' };
	}
	unless (&subs::construct_crest_record_write($app, $signed)) {
		return { ok => 0, error => 'the crest could not be saved' };
	}
	my $sync_image = &subs::crest_image_data_uri($color_enc, $suds, $standard, 512);
	&subs::construct_crest_image_sync_store($app, $signed, $sync_image) if defined $sync_image;
	return { ok => 1, crest => $signed, app => $app };
}

sub people_crest_upload_file {
	my ($c) = @_;
	my @uploads = @{ $c->req->uploads || [] };
	return (undef, 'no picture') unless @uploads;
	require File::Temp;
	my ($fh, $path) = File::Temp::tempfile('jawnos-crest-XXXXXX', TMPDIR => 1, UNLINK => 0, SUFFIX => '.img');
	return (undef, 'no temporary file') unless $fh && $path;
	binmode $fh;
	print $fh $uploads[0]->asset->slurp;
	close $fh;
	return ($path, undef);
}

sub people_crest_card {
	my ($c, $construct_app) = @_;
	my $suds = &subs::session_suds($c);
	my $construct = defined $construct_app && length $construct_app ? $construct_app : '';
	my $crest = $construct ? &subs::construct_crest_record_read($construct) : &subs::crest_record_read();
	return undef unless $crest->{'uuid'} && $suds;
	my $device = $crest->{'device'} || &subs::device_setter();
	my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard', device => $device }) || 'aes-256-ctr';
	my $file = &subs::crest_image_file($crest, 'image');
	my $image = $file ? &subs::crest_image_data_uri($file, $suds, $standard, 512) : undef;
	my @vouches;
	unless ($construct) {
		my $peers = &subs::crest_peer_list_read();
		my %seen_vouch;
		foreach my $vouch ( @{ &subs::crest_incoming_vouch_list_read() } ) {
			next unless ref $vouch eq 'HASH' && &subs::crest_vouch_verify($vouch);
			next unless ($vouch->{'to_uuid'} || '') eq ($crest->{'uuid'} || '');
			next unless ($vouch->{'to_pubkey'} || '') eq ($crest->{'pubkey'} || '');
			next if $seen_vouch{ $vouch->{'sig'} || '' }++;
			push @vouches, $vouch;
		}
		foreach my $entry ( @{$peers} ) {
			next unless ref $entry eq 'HASH' && ref $entry->{'vouch'} eq 'HASH';
			my $vouch = $entry->{'vouch'};
			next unless &subs::crest_vouch_verify($vouch);
			next unless ($vouch->{'from_uuid'} || '') eq ($crest->{'uuid'} || '');
			next if $seen_vouch{ $vouch->{'sig'} || '' }++;
			push @vouches, $vouch;
		}
	}
	my $card = { format => 'jawnos-crest-card', card_version => 1, crest => $crest, vouches => \@vouches };
	$card->{'image'} = $image if defined $image;
	my $config = &subs::config_reader();
	# The card is handed to another house, so name the address they can reach:
	# a loopback domain on a laptop would point them at their own machine.
	my $origin = &subs::crest_origin();
	my $host = $config->{'domain'} || $c->req->url->base->host;
	my $port = $config->{'port'} || 3000;
	my $working = $config->{'working_port'} || $port;
	$origin ||= "https://$host:$working";
	$card->{'endpoints'} = {
		home => $origin . '/',
		store => $origin . '/store',
		manager => $origin . '/manager',
		signatorial => &subs::signatorial_designer(),
	};
	# The machines that back the crest, each with its own signed statement. The
	# crest record is the signed part of the card; a recipient can check each
	# statement against the key it carries. Cosignatures back the house crest,
	# not a construct's.
	$card->{'cosignatures'} = &subs::crest_member_cosig_list($crest, { include_local => 1 }) unless $construct;
	return $card;
}

sub people_crest_import_code {
	my ($c, $code) = @_;
	return { ok => 0, error => 'citizen only' } unless (($c->session('privilege') || '') eq 'citizen');
	my $record = &subs::crest_code_parse($code);
	return { ok => 0, error => 'the crest code is not readable' } unless ref $record eq 'HASH';
	return { ok => 0, error => 'the crest record does not verify' } unless &subs::crest_verify_record($record);
	# A construct crest names a construct, not a house. A tag for one of this
	# house's own constructs opens it; another house's construct is not a house
	# crest and there is nothing here to import it into.
	if (length($record->{'construct'} || '')) {
		my $local = &construct_crest_find_by_uuid($record->{'uuid'});
		if ($local) {
			return {
				ok => 1,
				crest => $record,
				construct_app => $local->{'app'},
				construct_name => $record->{'name'} || $local->{'crest'}->{'name'} || '',
				known => 1,
			};
		}
		my $imported = &foreign_construct_import($record);
		return { ok => 0, error => $imported->{'error'} || 'the construct could not be imported' }
			unless $imported->{'ok'};
		return {
			ok => 1,
			crest => $record,
			construct_app => $imported->{'app'},
			construct_name => $imported->{'name'} || $record->{'name'} || '',
			house_name => $imported->{'house_name'},
			foreign => 1,
		};
	}
	my $own = &subs::crest_record_read();
	return { ok => 0, error => 'that is this house\'s own crest' } if $own->{'uuid'} && $record->{'uuid'} && $own->{'uuid'} eq $record->{'uuid'};
	my $existing = &subs::crest_peer_find($record->{'uuid'});
	my $entry = {
		crest => $record,
		device => &subs::device_setter(),
		imported_at => &subs::rightNow(),
		status => 'imported',
		vouches => [],
	};
	my $known = $existing ? 1 : 0;
	if ($existing) {
		$entry->{'imported_at'} = $existing->{'imported_at'} || $entry->{'imported_at'};
		$entry->{'vouch'} = $existing->{'vouch'} if ref $existing->{'vouch'} eq 'HASH';
		$entry->{'met_at'} = $existing->{'met_at'} if defined $existing->{'met_at'};
		$entry->{'status'} = $existing->{'status'} if (($existing->{'status'} || '') eq 'met');
		$entry->{'image_file'} = $existing->{'image_file'} if $existing->{'image_file'};
		$entry->{'image_data'} = $existing->{'image_data'} if defined $existing->{'image_data'};
		$entry->{'endpoints'} = $existing->{'endpoints'} if ref $existing->{'endpoints'} eq 'HASH';
	}
	return { ok => 0, error => 'the crest could not be stored' } unless &subs::crest_peer_upsert($entry);
	return { ok => 1, crest => $record, entry => $entry, known => $known };
}

# The note an appointment window is still typing is a draft. It is the same
# notes table the Notes app reads, which already rides the generic peer sync, so
# a refresh, a crash or another machine finds the words again. The row's name is
# derived from the app name, so every peer converges on one draft per app rather
# than making a note for each keystroke. An empty text clears the draft once the
# note has been filed on the appointment; the row is kept (and hidden) rather
# than deleted, because a notes deletion is not carried by the sync tombstones.
sub app_draft_uuid($app, $field) {
	my $name = $app . '_' . $field;
	if (length($name) > 150) {
		require Digest::MD5;
		utf8::encode($name) if utf8::is_utf8($name);
		$name = Digest::MD5::md5_hex($name);
	}
	return 'appdraft_' . $name;
}

sub notification_grabber($data) {

	my $timestamp = &subs::rightNow();
	my @notifications;
	my $settings = &subs::settings_grabber({ app => 'notifications', benign => 1 });
	my $notifications = { titles => [], apps => [], settings => $settings };
	my ($db,$database,$sql) = &subs::database_grabber();
	my ($fresh_count,$booked) = (0,0);
	if ($device eq 'mobile') {
		# The listener answers only after the person grants notification access;
		# without the grant there is nothing to read, so the list stays empty.
		my $bridge_nl = &subs::device_call('notification.list');
		my $notifications = ($bridge_nl && ref $bridge_nl->{'notifications'} eq 'ARRAY')
			? $bridge_nl->{'notifications'}
			: [];
		my @fresh;
		foreach my $n ( @{$notifications} ) {
			next unless $n->{'title'};
			# An ongoing or foreground-service notice (GPS, media playback, the
			# overlay warning, JawnOS's own service status) is a persistent tile in
			# the shade, not a notice that arrived. Android reposts it with a new
			# posting time, so ingesting it would write a fresh row on every poll.
			next if $n->{'ongoing'};
			# JawnOS's own status notices are not the person's phone notices.
			next if defined $n->{'package'} && $n->{'package'} eq &subs::app_package();
			# SystemUI's media-carrier host (the MediaOngoingActivity tile behind the
			# browser/social media controls) is persistent system chrome, not a notice that
			# arrived. The platform reports it isOngoing() false and it has no transport
			# category or MediaSession token, so the ongoing skip above and the on-device
			# media filter both miss it; Android reposts it with a fresh time and it would be
			# stored as a new row on every poll. Drop that known artifact by package + title.
			next if defined $n->{'package'} && $n->{'package'} eq 'com.android.systemui' &&
				$n->{'title'} =~ /MediaOngoing/i;
			# The app bridge returns the package, not a termux key. Synthesize the
			# key once, before the row is stored, so attribution, the bill's uuid and
			# the "already booked" check all see the same bank.
			my $key = &notification_bridge_key($n);
			# The drawer only holds what is still posted, so a notice seen once stays
			# seen however old its posting time makes it; checking the whole table
			# keeps an older notice from being re-inserted once 100 newer rows pass it.
			my $seen;
			if (defined $key && length $key) {
				$seen = &subs::db_query('select 1 from notifications where key = ? limit 1', $key)->hashes->[0];
			}
			elsif (defined $n->{'id'}) {
				$seen = &subs::db_query('select 1 from notifications where id = ? limit 1', $n->{'id'})->hashes->[0];
			}
			next if $seen;
			my $ts = &subs::epoch_or_span($n->{'when'}, $timestamp);
			&subs::db_insert('notifications', {
				id => $n->{'id'},
				app => &subs::unformat_name($n->{'title'}),
				timestamp => $ts,
				tag => $n->{'tag'},
				message => $n->{'content'},
				title => $n->{'title'},
				key => $key,
				image => "/images/make believe/face.png",
				uuid => &subs::random_string_creator(20)
			});
			push @fresh, { key => $key, message => $n->{'content'}, title => $n->{'title'}, timestamp => $ts };
			$fresh_count++;
		}
		# a payment the phone has announced is booked as it lands, not when a
		# screen is opened later
		$booked = &notification_payable_autobook(\@fresh) if scalar @fresh;
	}
	# The Alarm watcher only wants the ingestion and the booking; skip the list
	# markup and the second query it would never read.
	if ($data->{'ingest'}) {
		return { fresh => $fresh_count, booked => $booked };
	}

	my $q = &subs::db_query('select * from notifications order by timestamp DESC');
	my $more_notifications = $q->hashes;

	foreach my $m ( @{$more_notifications}) {
		push @{$notifications->{'apps'}}, $m->{'app'} unless grep { $m->{'app'} eq $_ } @{$notifications->{'apps'}};
	}

	if ($settings->{'filter'} && $settings->{'filter'} ne '' && $settings->{'filter'} ne 'all') {
		@{$more_notifications} = grep { $_->{'app'} eq $settings->{'filter'} } @{$more_notifications};
	}
	if ($settings->{'search'} && $settings->{'search'} ne '') {
		my $search = $settings->{'search'};
		@{$more_notifications} = grep { $_->{'app'} =~ /\Q$search/gi ||  $_->{'message'} =~ /\Q$search/gi } @{$more_notifications};
	}
	if ($data->{'scroll'} eq 'down') {
		my @now_notifications = splice @{$more_notifications}, $data->{'position'} * 100;
		@{$more_notifications} = @now_notifications;

	}
	unless ($data->{'delete'}) {
		splice @{$more_notifications}, 100;
	}
	my $content;

	my $c = &subs::controller_builder();
	foreach my $m ( @{$more_notifications}) {
		$notifications->{'content'} .= $c->render_to_string(
			n => $m,
			template => 'notification',
		);
	}
	$notifications->{'list'} = $more_notifications;
	$notifications->{'fresh'} = $fresh_count;
	$notifications->{'booked'} = $booked;
	return $notifications;
}

# The phone's notification shade is the bank's own record of a payment. A notice
# the person swipes away is gone, so a lazy read at the next screen open is not
# enough: the Alarm server asks once a minute while this machine is the phone.
sub notification_watcher {
	return 0 unless ($device || '') eq 'mobile';
	my $result = &notification_grabber({ ingest => 1 });
	return 0 unless ref $result eq 'HASH';
	return ($result->{'fresh'} || 0) + 0;
}

# The phone's accessibility service keeps a snapshot for every tracked app.
# When a new snapshot lands (one per window change, debounced in the app), each
# tracked app is read by its mode: ledger runs the screen-to-ledger check (Libro
# parser for ca.libro, the generic parser for other bank/receipt apps), selection
# offers quiet actions on the picked text, and transcript appends only new clean
# lines to the transcript note. Suggestions merge into the companion payload so
# one app's update does not erase another's waiting card. This runs in the same
# minute tick as the notification watcher, only on the phone.
sub accessibility_watcher {
	my $is_mobile = ($device || '') eq 'mobile';
	return 0 unless $is_mobile || &subs::accessibility_linux_supported();
	my $cfg = eval { &subs::accessibility_for(&subs::signatorial_designer()) } || {};
	my @apps = grep { ref $_ eq 'HASH' && length($_->{'package'} || '') } @{ $cfg->{'apps'} || [] };
	return 0 unless $is_mobile || ($cfg->{'enabled'} && @apps);
	@apps = ({ package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => '' }) unless @apps;
	my $now = eval { &subs::rightNow() } || 0;
	my @new_suggestions;
	my @replace_ids;
	my %ledger_kind = ( record_line => 1, ledger_only => 1, balance_delta => 1 );
	my %refreshed_ledger;
	my $ledger_meta;
	my $ledger_meta_package = '';
	my $changed = 0;
	my (%transcript_state, %transcript_state_key);
	foreach my $entry ( @apps ) {
		my $package = $entry->{'package'} || '';
		my $mode = lc($entry->{'mode'} || 'ledger');
		next unless $mode eq 'ledger' || $mode eq 'selection' || $mode eq 'transcript';
		my @snaps;
		if ($is_mobile) {
			# A scroll is a sequence of viewports and the app's ring already holds
			# them. Ask for the sequence; the one-snapshot call stays only as the
			# fallback for a build that predates the fan-out.
			my $many = eval {
				&subs::accessibility_bridge_call('accessibility.snapshots',
					{ package => $package, mode => $mode, limit => 20 }, 5);
			};
			if (ref $many eq 'HASH' && $many->{'ok'} && ref $many->{'result'} eq 'HASH'
				&& ref $many->{'result'}->{'snapshots'} eq 'ARRAY') {
				@snaps = grep { ref $_ eq 'HASH' && length($_->{'text'} || '') }
					@{ $many->{'result'}->{'snapshots'} };
			}
			else {
				my $got = eval { &subs::accessibility_bridge_call('accessibility.snapshot', { package => $package, mode => $mode }, 5) };
				$snaps[0] = $got->{'result'}->{'snapshot'}
					if ref $got eq 'HASH' && $got->{'ok'} && ref $got->{'result'} eq 'HASH';
			}
		}
		else {
			my %lopts = ( app_mode => $mode );
			$lopts{'package'} = $package if length $package && $package ne 'ca.libro.android';
			my $linux = eval { &subs::accessibility_linux_snapshot(\%lopts) };
			$snaps[0] = {
				text         => $linux->{'text'},
				package      => $linux->{'package'} || $package,
				at           => $linux->{'at'} || 0,
				label        => $linux->{'label'},
				window_title => $linux->{'window_title'},
			} if ref $linux eq 'HASH' && $linux->{'ok'} && length($linux->{'text'} || '');
		}
		next unless @snaps;
		$package = $snaps[-1]{'package'} if defined $snaps[-1]{'package'} && length $snaps[-1]{'package'};
		my $last_key = 'last_snapshot_' . &subs::md5_sum($package . '|' . $mode);
		my $last = eval { &subs::setting_grabber({ app => 'accessibility', setting => $last_key }) };
		my $since = (defined $last && !ref $last && $last =~ /^\d+$/) ? $last + 0 : -1;
		# The ledger and the selection describe the screen as it is now, so they
		# read the newest frame. The transcript is a sequence and is read oldest
		# first, which is what makes the diff against the previous viewport line
		# up with the scroll the person actually made.
		@snaps = ( $snaps[-1] ) unless $mode eq 'transcript';
		my $newest = -1;
		foreach my $snap ( @snaps ) {
			next unless ref $snap eq 'HASH' && length($snap->{'text'} || '');
			my $at = ($snap->{'at'} || 0) + 0;
			next if $at <= $since;
			$newest = $at if $at > $newest;
			my %base = (
				package      => $package,
				text         => $snap->{'text'},
				snapshot_at  => $at,
				entry        => $entry,
				label        => $snap->{'label'},
				window_title => $snap->{'window_title'},
			);
			if ($mode eq 'ledger') {
				my $res = eval {
					&accessibility_ledger_check({
						package     => $package,
						text        => $snap->{'text'},
						snapshot_at => $at,
						no_write    => 1,
					});
				};
				if (ref $res eq 'HASH' && $res->{'ok'}) {
					push @new_suggestions, @{ $res->{'suggestions'} || [] };
					$refreshed_ledger{$package} = 1;
					if (!$ledger_meta) {
						$ledger_meta = $res;
						$ledger_meta_package = $package;
					}
				}
			}
			elsif ($mode eq 'selection') {
				my $res = eval { &accessibility_selection_offer(\%base) };
				if (ref $res eq 'HASH' && $res->{'ok'} && ref $res->{'suggestion'} eq 'HASH') {
					push @new_suggestions, $res->{'suggestion'};
					push @replace_ids, $res->{'suggestion'}->{'id'};
				}
				elsif (ref $res eq 'HASH' && !$res->{'ok'}) {
					# an empty selection clears the previous card for this app
					push @replace_ids, 'sel:' . &subs::md5_sum($package);
				}
			}
			elsif ($mode eq 'transcript') {
				# carry the buffer across the viewports of one scroll and write it
				# back once, after the loop
				my %pass = %base;
				$pass{'defer_write'} = 1;
				$pass{'state'} = $transcript_state{$package} if ref $transcript_state{$package} eq 'HASH';
				my $res = eval { &accessibility_transcript_ingest(\%pass) };
				if (ref $res eq 'HASH' && $res->{'ok'}) {
					$transcript_state{$package} = $res->{'state'} if ref $res->{'state'} eq 'HASH';
					$transcript_state_key{$package} = $res->{'state_key'} if length($res->{'state_key'} || '');
					if (ref $res->{'suggestion'} eq 'HASH') {
						push @new_suggestions, $res->{'suggestion'};
						push @replace_ids, $res->{'suggestion'}->{'id'};
					}
				}
			}
		}
		next if $newest < 0;
		if (ref $transcript_state{$package} eq 'HASH' && length($transcript_state_key{$package} || '')) {
			my $encoded = eval { encode_json($transcript_state{$package}) };
			eval { &subs::setting_setter({ app => 'accessibility', setting => $transcript_state_key{$package}, value => $encoded }) }
				if defined $encoded;
		}
		eval { &subs::setting_setter({ app => 'accessibility', setting => $last_key, value => $newest }) };
		$changed++;
	}
	# One viewport of a scroll is not one card: keep the last card per id (its
	# transcript is the most complete) in the position the first one took.
	my (%card_at, @card_order);
	foreach my $card ( @new_suggestions ) {
		next unless ref $card eq 'HASH' && length($card->{'id'} || '');
		push @card_order, $card->{'id'} unless exists $card_at{ $card->{'id'} };
		$card_at{ $card->{'id'} } = $card;
	}
	@new_suggestions = map { $card_at{$_} } @card_order;
	return 0 unless $changed;
	my $payload = eval { &subs::accessibility_suggestions_read() } || {};
	$payload = {} unless ref $payload eq 'HASH';
	my @existing = @{ ref $payload->{'suggestions'} eq 'ARRAY' ? $payload->{'suggestions'} : [] };
	my %replace = map { $_ => 1 } @replace_ids;
	@existing = grep {
		ref $_ eq 'HASH'
			&& !$replace{ $_->{'id'} || '' }
			&& !($ledger_kind{ $_->{'kind'} || '' }
				&& ($refreshed_ledger{ $_->{'package'} || '' } || !length($_->{'package'} || '')))
	} @existing;
	push @existing, @new_suggestions;
	$payload->{'suggestions'} = \@existing;
	$payload->{'count'} = scalar @existing;
	$payload->{'at'} = $now;
	if (ref $ledger_meta eq 'HASH') {
		for my $key (qw(package account checked_at source snapshot_at lines_count matched_count unmatched_count covered_count delta_defined delta statement_balance ledger_balance)) {
			$payload->{$key} = $ledger_meta->{$key} if exists $ledger_meta->{$key};
		}
	}
	eval { &subs::accessibility_suggestions_write($payload) };
	return 1;
}

sub travel_speed_calculator($data) {
	my $distance = $data->{'distance'};
	my $start = $data->{'start'};
	my $end = $data->{'end'};
	my $time_diff = $end - $start;
	if ($start > $end) {
		$time_diff = $start - $end;
	}
	my $speed;
	if ($distance > 0 && $time_diff != 0) {
		$speed = sprintf("%.2f", $distance / (( abs ($time_diff) / 1000) / 3600));
	}

	return $speed;
}

sub centre_view_grabber($data) {
	my $c = $data->{'c'} || &subs::controller_builder();
	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'};
	my $jp_report = $data->{'jp_report'} || [];
	$app = &subs::unformat_name($app);
	my $server_time = &subs::rightNow();

	if ($app) {
		my $appointments = [ $app ];
		# The wrapper is cached by template signature, but what it may draw also
		# depends on this screen's private grant and the app's own level. Put both
		# in the key, so a wrapper built while private was open is not served after
		# the grant closes (and one built before it opens is not reused).
		my $private_open = (&subs::private_reachable_now() && &subs::private_revealed()) ? 1 : 0;
		my $signature = &subs::render_signature() . '|vis:' . &subs::app_visibility_value($app) . '|open:' . $private_open;
		# A cached wrapper belongs to a window that was allowed when it was built.
		# Private is a lock, so a hidden app never reads the cache: the request
		# falls through to log_reader, which draws the denial for this moment.
		if (!&subs::app_hidden_now($app)) {
			if (my $cache_data = &subs::cache_get({ context => 'template', app => $app })) {
				if (($cache_data->{'signature'} || '') eq $signature && ($data->{'cached'} ne 'no' || $cache_data->{'timestamp'} + 200 > $server_time)) {
					# The body may be cached, but the header is a living part of the
					# window: a relayed write or a merge changes it without touching this
					# wrapper, and a cached empty strip is exactly what a reopened window
					# shows. Draw the strip again and splice it into the cached view, so
					# opening a window is always the moment the header catches up - without
					# paying for the whole window render the cache exists to avoid.
					my $cached_ref = $cache_data->{'contents'};
					my $cached = ref $cached_ref ? "$cached_ref" : ($cached_ref // '');
					my $fresh = &subs::appt_header_printer({
						app => $app,
						timestamp => $timestamp || &subs::rightNow(),
						source => 'centre_view_grabber',
						broadcast => 'no',
						header_only => 1,
					});
					$fresh = "$fresh" if ref $fresh;
					if (defined $fresh && length $fresh
						&& $cached =~ s{<div class="appointment_header_background"[\s\S]*?</div>}{$fresh}e) {
						my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => $app, contents => $cached }, $timestamp);
						return $window;
					}
					# a wrapper with no strip to replace is not trusted as a shortcut:
					# fall through and render the whole window from the rows
				}
			}
		}
		my $string;
		my $appointment = &subs::db_query('select app,server_time,timestamp from appointments where app=? LIMIT 1',$app);
		# the header worker hands its appointments over so this render does not
		# fetch the same set again
		my $appts = $data->{'appts'} || &log_reader({ app => $app, view => 'centre_view'  });
		if (!$appts->{$app}) {
			# A private app the person may unlock here (a private place with no
			# enemy) gets the same fingerprint padlock the media apps carry, under
			# the denial picture. Outside such a place there is nothing to unlock,
			# so the plain denial stays.
			my $private_denial = (&subs::app_private_now($app) && &subs::private_reachable_now()) ? 1 : 0;
			# The denial template reads these from the stash (render_to_string args
			# are template locals), so set them here before it is drawn.
			$c->stash(
				private_denial => $private_denial,
				denial_app => $app,
				denial_timestamp => $timestamp,
			);
			$string = $c->render_to_string(
				template => 'denial',
				private_denial => $private_denial,
				denial_app => $app,
				denial_timestamp => $timestamp,
			);
			$app = 'Denied';
		} else {
			# a header-only log_reader skipped the pos/mab markers; the wrapper's
			# details form needs them, so build them once here
			my $markers = (ref $appts->{'__specs'} eq 'HASH') ? ($appts->{'__specs'}->{'markers'} || '') : '';
			&appts_marker_builder($appts) if $markers ne 'yes';
			$appts->{$app}->{'setting'}->{'app_measures'} = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
			# The header and the centre view must come from the same rows. A cached
			# header can be another device's state - a start that never reached this
			# server's cache - and would show the old session beside a started view.
			# Render it here; the header printer still caches it for a reconnect's
			# catch-up. The caller's response carries this header, so it does not
			# broadcast or re-arm the alarms.
			my $header = $data->{'header'};
			unless ($header) {
				$header = &subs::appt_header_printer({
					appts => $appts,
					app => $app,
					timestamp => $timestamp,
					source => 'centre_view_grabber',
					broadcast => 'no',
					header_only => 1,
				});
			}
			$string = $c->render_to_string(
				template => 'appointment_wrapper',
				appts => $appts,
				appointments => $appointments,
				header => $header,
				timestamp => $timestamp,
				device => $device,
				from => 'centre_view',
				config => &subs::config_reader(),
				measures => $gb::measures,
				server_time => $server_time,
				jp_report => $jp_report
			);
		}
		my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => $app, contents => $string, source => 'centre_view_grabber', settings => $appts->{$app}->{'setting'} }, $timestamp);
		# One write against this process's own cached database handle, so the
		# template goes into the cache here instead of in a forked child - the fork
		# was the entire cost of the write. The eval keeps a failed write from
		# taking the window down with it, as the child's own eval used to.
		my $template_cached = eval { &subs::cache_set({app => $app, context => 'template', warranty => '-10d' }, { contents => $string, settings => $window->{'settings'}, signature => $signature }) };
		if ($@) {
			eval { &subs::log_writer('centre view cache set failed: ' . ($@ =~ s/\s+/ /gr)) };
		}
		return $window->{'window'};
	}
}

# The entry a setting wears for this device: the device's own row, then the
# house-wide ('all') one, then whatever row there is.
sub search_index_setting($set, $device) {
	return undef unless ref $set eq 'HASH' && scalar keys %{$set};
	return (defined $device && exists $set->{$device}) ? $set->{$device}
		: (exists $set->{'all'} ? $set->{'all'} : (values %{$set})[0]);
}

# Has anything the search list draws changed? Every write through setting_setter
# stamps a fresh server_time, and a delete (a removed app or its last setting)
# moves the count, so these two aggregates are the cheap watch. The icon set is
# included because the row pictures follow it; manager_background_colour picks
# the light or dark cut of that set.
sub search_index_signature($device = undef) {
	my $s = &subs::db_query("select count(*) as n, max(cast(server_time as integer)) as t from settings where setting in ('pos','visible','main_image','aka','icon_set','manager_background_colour')")->hashes->[0] || {};
	my $g = &subs::db_query('select count(*) as n, max(cast(server_time as integer)) as t from appointments where account = ?', 'gallery')->hashes->[0] || {};
	# The private grant changes what the list may name without touching either
	# table, so it is part of the version: a dock checking for change notices
	# an unlock or a relock even when nothing was written.
	my $private = '0';
	if (defined $device && length $device) {
		$private = eval { &subs::private_revealed($device) } ? '1' : '0';
	}
	return join ':', ($s->{'n'} // 0), ($s->{'t'} // 0), ($g->{'n'} // 0), ($g->{'t'} // 0), $private;
}

# The picture an app's search row wears: the same one its window does - the
# app's own main image first, then the built-in drawing, then the pos tile.
sub search_index_icon($data) {
	my $app = $data->{'app'};
	my $main_image = $data->{'main_image'} || '';
	if (length $main_image) {
		# the same rule the gallery and the icon use: an existing path as it
		# stands, a foreign one mapped onto this machine, or a data URI as-is
		my $src = &subs::main_image_src($main_image, $app, 1, 1, 1);
		if (length $src) {
			# the setting's own stamp keeps a replaced picture from being read
			# back out of the browser's cache under the same path
			my $stamp = $data->{'stamp'} || '';
			$src .= '&v=' . $stamp if length $stamp && $src =~ m{\A/file_open\?};
			return $src;
		}
	}
	if ($gb::known_appts->{$app} && $gb::known_appts->{$app}->{'icon'}) {
		return &subs::icon_for($gb::known_appts->{$app}->{'icon'});
	}
	if (length($data->{'pos'} || '') && -e 'public/icons/pos/' . $data->{'pos'} . '.png') {
		return &subs::icon_for('/icons/pos/' . $data->{'pos'} . '.png');
	}
	return &subs::icon_for('/images/decipherable/gear.png');
}

# The Apps tab. An app matches when its own name (or the name a person reads)
# carries the words, or when one of the akas the house was taught for it does,
# and it is one the house knows: an appointment record, a visible app, or a
# built-in the menu opens.
sub search_app_matches($search, $device = undef) {
	$search = &subs::unformat_name($search || '');
	return [] unless length $search;
	my $like = '%' . $search . '%';
	my $plain = sub { my $s = lc($_[0] // ''); $s =~ s/_/ /g; return $s };
	my $needle = $plain->($search);
	# Music plays are filed under the track's own name with account gallery
	# (historical rows may carry only source music); those pseudo-apps belong
	# to the Media tab, never the Apps tab. A built-in the house knows by
	# name keeps its place, the dock's rule in action_26091.
	my %gallery_only;
	my $gallery_rows = eval { &subs::db_query("select distinct app from appointments where (account = ? or source = ?) and app is not null and app != ''", 'gallery', 'music')->hashes } || [];
	foreach my $row ( @{$gallery_rows} ) {
		my $gapp = $row->{'app'};
		$gallery_only{$gapp} = 1 if defined $gapp && length $gapp && !$gb::known_appts->{$gapp};
	}
	my %aka_only;
	my %seen;
	my @apps;
	my $push = sub {
		my ($app) = @_;
		return unless defined $app && length $app;
		return if $app =~ /^__/;
		return if $gallery_only{$app};
		return if $seen{$app}++;
		# A hidden app stays out until this screen's own reveal says otherwise;
		# the private Unlock mints exactly that grant, so the app comes back
		# once it is live and leaves again when it closes.
		return if &help_app_hidden($app)
			&& !(defined $device && length $device && &help_app_visible($app, $device));
		push @apps, $app;
	};
	foreach my $row ( @{ &subs::db_query('select distinct app from appointments where app is not null and app != ? and app like ?', '', $like)->hashes || [] } ) {
		$push->($row->{'app'});
	}
	foreach my $row ( @{ &subs::db_query("select distinct app from settings where app is not null and app != '' and app like ? and setting in ('visible','main_image')", $like)->hashes || [] } ) {
		$push->($row->{'app'});
	}
	# the akas are the other words the house was taught for an app ("zzz" for
	# sleep). $push still applies the hidden/private rule, so an app the person
	# may not see cannot leak through one of its names either.
	foreach my $row ( @{ &subs::db_query("select distinct app from settings where app is not null and app != '' and setting = 'aka' and value like ?", $like)->hashes || [] } ) {
		my $app = $row->{'app'};
		$aka_only{$app} = 1 if defined $app && length $app && index($plain->($app), $needle) < 0;
		$push->($app);
	}
	foreach my $app ( keys %{$gb::known_appts} ) {
		$push->($app) if $app =~ /\Q$search\E/i;
	}
	@apps = sort {
		my $na = $plain->($a); my $nb = $plain->($b);
		my $ra = ($na eq $needle) ? 0 : (index($na, $needle) == 0 ? 1 : 2);
		my $rb = ($nb eq $needle) ? 0 : (index($nb, $needle) == 0 ? 1 : 2);
		($aka_only{$a} ? 1 : 0) <=> ($aka_only{$b} ? 1 : 0) || $ra <=> $rb || $na cmp $nb
	} @apps;
	splice @apps, 40 if scalar @apps > 40;
	my @out;
	foreach my $app ( @apps ) {
		push @out, {
			app => $app,
			name => &subs::format_name($app),
			icon => &search_index_icon({ app => $app })
		};
	}
	return \@out;
}

# The Media tab. A play is an appointment the music player wrote under the
# track's own name (account gallery, or the older source music rows), so the
# stats are read from those rows grouped by the file's digest when the row
# carries one: the same song moved to a new path is one group, and the path
# it wears is the newest play's. Plays are the count, last the newest play,
# frac the average listen-through where a position was kept, month the
# busiest month and tod_min the average minute of the day, both read in the
# house zone. A hidden (private) track stays out until this screen's reveal.
sub search_media_matches($search, $device = undef) {
	$search = &subs::unformat_name($search || '');
	return [] unless length $search;
	my $like = '%' . $search . '%';
	# The group's identity: the digest a play carries, then a media key, then
	# the file (or the track's name when there is no file). json_valid keeps a
	# row whose data is not JSON a row, grouped by its file, instead of an
	# error that empties the whole answer.
	my $key = q{coalesce(case when json_valid(data) then json_extract(data,'$.digest') end, case when json_valid(data) then json_extract(data,'$.media_key') end, nullif(file,''), app)};
	my $frac = q{case when json_valid(data) and json_type(data,'$.pos_s') in ('integer','real') and json_type(data,'$.dur_s') in ('integer','real') and json_extract(data,'$.dur_s') > 0 then min(1.0, max(0.0, json_extract(data,'$.pos_s') * 1.0 / json_extract(data,'$.dur_s'))) end};
	# A play counts once it passed the house's floor: ten seconds watched or
	# ten percent of the file, whichever is lower, judged on the watched
	# reading when the row carries one (a watched reading under the floor
	# never counts, whatever flag an older build wrote). For a row written
	# before watched readings existed, its own readings clearing the same
	# floor, or the played flag the server wrote while it ran, count it. Only
	# the count, the listen-through and the month skip a play that never got
	# that far.
	my $counted = q{case when not json_valid(data) then 0 when json_type(data,'$.watched_s') in ('integer','real') and json_type(data,'$.dur_s') in ('integer','real') and json_extract(data,'$.dur_s') > 0 then case when json_extract(data,'$.watched_s') * 1.0 >= min(10.0, 0.10 * json_extract(data,'$.dur_s')) then 1 else 0 end when json_extract(data,'$.played') = 1 then 1 when json_type(data,'$.pos_s') in ('integer','real') and json_type(data,'$.dur_s') in ('integer','real') and json_extract(data,'$.dur_s') > 0 and json_extract(data,'$.pos_s') * 1.0 >= min(10.0, 0.10 * json_extract(data,'$.dur_s')) then 1 else 0 end};
	my $pred = q{(account = ? or source = ?) and (app like ? or file like ? or notes like ?)};
	my @pred_params = ('gallery', 'music', $like, $like, $like);
	# SQLite's localtime buckets follow the process zone, so adopt the house
	# zone for the reads below and put the old one back afterwards.
	my $zone = eval { &subs::clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $restore = eval { &subs::clock_zone_adopt($zone) };
	my @out;
	{
		# Bare app/file come from the row that carries the one max() - the
		# newest play - which is the group may be read under (checked in
		# t/1407 against a moved file). The wider limit leaves room for
		# hidden groups the rule below drops before the cap of 40.
		my $sql = "select app, file, $key as gk, sum($counted) as plays, max(cast(timestamp as integer)) as last, avg(case when $counted then $frac end) as frac, avg(case when $counted then (case when cast(timestamp as integer) > 0 then cast(strftime('%H', cast(timestamp as integer) / 1000, 'unixepoch', 'localtime') as integer) * 60 + cast(strftime('%M', cast(timestamp as integer) / 1000, 'unixepoch', 'localtime') as integer) end) end) as tod from appointments where $pred group by gk order by plays desc, last desc limit 120";
		my $res = eval { &subs::db_query($sql, @pred_params) };
		my @rows;
		if ($res) {
			my $h = eval { $res->hashes };
			@rows = @{$h} if defined $h;
		}
		my @groups;
		foreach my $row ( @rows ) {
			my $app = $row->{'app'};
			next unless defined $app && length $app;
			next if &help_app_hidden($app)
				&& !(defined $device && length $device && &help_app_visible($app, $device));
			push @groups, $row;
			last if scalar @groups >= 40;
		}
		if (@groups) {
			# the busiest month per group, read over the capped groups only
			my %month_of;
			my $ph = join ',', ('?') x scalar @groups;
			my $msql = "select gk, cast(strftime('%m', cast(timestamp as integer) / 1000, 'unixepoch', 'localtime') as integer) as m, count(*) as n from (select $key as gk, timestamp, $counted as counted from appointments where $pred) where gk in ($ph) and cast(timestamp as integer) > 0 and counted = 1 group by gk, m";
			my $mres = eval { &subs::db_query($msql, @pred_params, map { $_->{'gk'} } @groups) };
			my @mrows;
			if ($mres) {
				my $mh = eval { $mres->hashes };
				@mrows = @{$mh} if defined $mh;
			}
			if (@mrows) {
				my %best;
				foreach my $mr ( @mrows ) {
					my $gk = $mr->{'gk'};
					my $m = $mr->{'m'};
					next unless defined $gk && defined $m && $m >= 1 && $m <= 12;
					my $cur = $best{$gk};
					if (!$cur || $mr->{'n'} > $cur->{'n'} || ($mr->{'n'} == $cur->{'n'} && $m < $cur->{'m'})) {
						$best{$gk} = { m => 0 + $m, n => $mr->{'n'} };
					}
				}
				%month_of = map { $_ => $best{$_}{'m'} } keys %best;
			}
			my $icon = &search_index_icon({ app => 'music' });
			foreach my $row ( @groups ) {
				push @out, {
					name => &subs::format_name($row->{'app'}),
					app => $row->{'app'},
					file => ($row->{'file'} // ''),
					plays => 0 + ($row->{'plays'} // 0),
					last => 0 + ($row->{'last'} // 0),
					frac => defined $row->{'frac'} ? 0 + $row->{'frac'} : undef,
					month => exists $month_of{$row->{'gk'}} ? $month_of{$row->{'gk'}} : undef,
					tod_min => defined $row->{'tod'} ? int($row->{'tod'} + 0.5) : undef,
					icon => $icon,
				};
			}
		}
	}
	if (ref $restore eq 'CODE') {
		eval { $restore->() };
	}
	return \@out;
}

# ---- search engines -------------------------------------------------------
# The engines live in code (gb.pl) and the person's own are in one setting:
# which are on, and any added from the Browser. `device => 'all'` keeps the
# choice for the whole house, like the language.
sub search_engine_state {
	my $raw = &subs::setting_grabber({ app => 'search', setting => 'engines', device => 'all' });
	my $state = eval { decode_json $raw } || {};
	$state->{'custom'} = [] unless ref $state->{'custom'} eq 'ARRAY';
	# no stored choice means the defaults; an empty list is the person turning
	# every engine off, which is a real choice and stays empty
	$state->{'enabled'} = [ @gb::search_default_engines ] unless ref $state->{'enabled'} eq 'ARRAY';
	return $state;
}

sub search_engine_all {
	my $state = &search_engine_state();
	my %enabled = map { $_ => 1 } @{ $state->{'enabled'} };
	my %custom = map { $_->{'id'} => 1 } grep { ref $_ eq 'HASH' } @{ $state->{'custom'} };
	my @out;
	foreach my $e ( @gb::search_engines ) {
		next if $custom{$e->{'id'}};
		my $group = &search_engine_group($e->{'group'});
		push @out, { %$e, group => $group, group_label => &subs::lang("search.group.$group"), enabled => $enabled{$e->{'id'}} ? 1 : 0, custom => 0 };
	}
	foreach my $e ( @{ $state->{'custom'} } ) {
		next unless ref $e eq 'HASH' && ($e->{'id'} // '') ne '';
		my $group = &search_engine_group($e->{'group'});
		push @out, { %$e, group => $group, group_label => &subs::lang("search.group.$group"), enabled => $enabled{$e->{'id'}} ? 1 : 0, custom => 1 };
	}
	return (\@out, $state);
}

# The five catalogue sections, plus custom for a site added from the Browser.
# The label is a core interface label so it comes back in the house language.
sub search_engine_group($group) {
	return (defined $group && $group =~ /^(?:general|reference|media|shopping|news|custom)$/) ? $group : 'custom';
}

sub search_engine_save($state) {
	&subs::setting_setter({ app => 'search', setting => 'engines', value => encode_json($state), device => 'all' });
}

sub search_engine_url($engine, $q, $type = 'web') {
	my $url = $engine->{'url'} // '';
	if (defined $type && $type eq 'images' && ($engine->{'image_url'} // '') ne '') { $url = $engine->{'image_url'}; }
	elsif (defined $type && $type eq 'videos' && ($engine->{'video_url'} // '') ne '') { $url = $engine->{'video_url'}; }
	my $esc = url_escape($q);
	return $url =~ /\{q\}/ ? ($url =~ s/\{q\}/$esc/gr) : $url . $esc;
}

# An engine that has no image or video vertical is left out of that search
# rather than asked its web form, so an Images tab does not show web links from
# an engine that cannot answer it. A plain web search supports every engine.
sub search_engine_supports($engine, $type) {
	return 1 unless defined $type && length $type && $type ne 'web';
	my $key = $type eq 'images' ? 'image_url' : ($type eq 'videos' ? 'video_url' : '');
	return 0 unless length $key;
	return (($engine->{$key} // '') ne '') ? 1 : 0;
}

# Append the date and SafeSearch refinements an engine understands. The maps
# live on the engine entry beside its URL, so an engine without them is simply
# asked its plain form. Values are escaped: Bing's filter value carries quotes.
sub search_engine_refine_url($url, $engine, $date, $safe) {
	return $url unless defined $url && length $url;
	my @params;
	if (defined $date && length $date && ref $engine->{'date_map'} eq 'HASH') {
		my $param = $engine->{'date_param'} // '';
		my $value = $engine->{'date_map'}{$date};
		push @params, $param . '=' . url_escape($value)
			if length $param && defined $value && length $value;
	}
	my $safe_param = $engine->{'safe_param'} // '';
	if (length $safe_param) {
		my $key = $safe ? 'safe_on' : 'safe_off';
		my $value = $engine->{$key};
		push @params, $safe_param . '=' . url_escape($value)
			if defined $value && length $value;
	}
	return $url unless @params;
	my $sep = $url =~ /\?/ ? '&' : '?';
	return $url . $sep . join('&', @params);
}

# The engines the Web tab asks, in the order they sit in the settings panel.
sub search_enabled_engines {
	my ($all) = &search_engine_all();
	return [ grep { $_->{'enabled'} } @{$all} ];
}

1;
