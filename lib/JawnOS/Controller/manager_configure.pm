#!/usr/bin/perl
package Manager;

# manager_configure: route actions moved out of Manager.pl, one sub per route so a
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

# POST /manager/configure/attribute_copy
sub action_6572 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $att = $c->param('att');
	my $app = &subs::unformat_name($c->param('app'));
	my $pre_app = &subs::unformat_name($c->param('pre_app'));
	my $returner = { app => $app, att => $att, uuid => $uuid, pre_app => $pre_app };

	my $attribute = &subs::db_select($att, undef, { uuid => $uuid, app => $pre_app })->hashes->[0];
	$attribute->{'characteristics'} = eval { return decode_json $attribute->{'characteristics'} } || [];
	if ($att eq 'option') {
		my @category = grep { $_->{'name'} eq 'option_category' } @{$attribute->{'characteristics'}};
		my $cat = $category[0];
		my $oc = &subs::db_select('option_category', undef, { app => $pre_app, uuid => $cat->{'value'} })->hashes->[0];

		my $oc_check = &subs::db_select('option_category', undef, { app => $app, name => $oc->{'name'} })->hashes;

		unless ( scalar @{$oc_check} > 0 ) {
			$oc->{'app'} = $app;
			$oc->{'server_time'} = &subs::rightNow();
			$oc->{'uuid'} = &subs::random_string_creator(100);
			&subs::db_insert('option_category', $oc);

		}
		else {
			$oc = $oc_check->[0];
		}
		$cat->{'value'} = $oc->{'uuid'};

		$returner->{'option_category'} = $oc;
	}
	$attribute->{'characteristics'} = encode_json $attribute->{'characteristics'};
	$attribute->{'server_time'} = &subs::rightNow();
	$attribute->{'uuid'} = &subs::random_string_creator(101);
	$attribute->{'app'} = $app;

	my $att_check = &subs::db_select($att, undef, { name => $attribute->{'name'}, app => $app })->hashes;

	if (scalar @{$att_check} > 0 ) {
		my $ac = $att_check->[0];
		$attribute->{'uuid'} = $ac->{'uuid'};
		&subs::db_update($att, $attribute, { uuid => $ac->{'uuid'}, app => $ac->{'app'}, name => $ac->{'name'} });
	}
	else {
		&subs::db_insert($att, $attribute);
	}
	$returner->{'template'} = $c->render_to_string(template => 'pos/attributes', att => $att, app => $app);

	$returner->{'attribute'} = $attribute;

	$c->render(json => $returner);

}

# POST /manager/configure/attribute_upload
sub action_6704 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $attribute = $c->param('attribute');
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my @uploads = @{$c->req->uploads};
	my $image;
	my $returner;
	my $att_files = &subs::db_select($attribute, undef, { uuid => $uuid, app => $app })->hashes->[0];
	my $atf = eval { return decode_json $att_files->{'file'} } || [];
	my (@uploaded_files,$linux_file,$upload_type);
	my $appt_uuid = &subs::random_string_creator(20);
	foreach my $u ( @uploads ) {

		my $server_time = &subs::rightNow();
		$timestamp++;
		my $filen = &subs::unformat_name($u->filename);
		my @f = split /\./, $filen;
		my $ext = pop @f;
		$filen = join '.', @f;
		my $fn = $filen . '_' . $timestamp . '.' . $ext;

		my $upload = {
			type => $u->headers->content_type,
			path => $u->asset->path,
			filename => $fn,
			size => $u->size,
		};

		$app = &subs::unformat_name($app);
		my $init = &subs::setting_initializer($app,$timestamp);
		$app = $init->{'app'};
		my $app_path = &subs::path_name($app);
		push @uploaded_files, $upload;
		my ($folder,$location);
		# What the file really is and where it belongs, read from its first bytes
		# before the browser's Content-Type gets a vote; the header is the
		# fallback when the bytes are unrecognised. The same sniff names the
		# type the filing records, so an attribute image sent as
		# application/octet-stream still lands in Photos.
		my $family = &subs::upload_family(&subs::upload_head_bytes($upload->{'path'}), $upload->{'type'}, $filen);
		$upload_type = $family->{'type'};
		$folder = &subs::misc_machine_setting($family->{'folder'});
		$location = &subs::home($folder) . '/' . $app_path;
		require File::Path;
		File::Path::make_path($location) unless -e $location;
		# The browser picks the upload name; it is one component, never a path.
		my $safe_name = &subs::path_name($upload->{'filename'});
		my $filename = $location . '/' . $safe_name;
		$u->move_to($filename);
		my $file_command = 'file ' . &subs::shell_quote($filename);
		$linux_file .= `$file_command`;
		my $risk = &subs::upload_risk($filename, &subs::upload_head_bytes($filename), $safe_name, $upload->{'type'});
		if ($risk->{'level'} ne 'clean') {
			$linux_file .= "\n" . $risk->{'level'} . ': ' . join('; ', @{$risk->{'reasons'} || []});
		}
		my $filing = { f => $filename, att => $attribute, att_uuid => $uuid, uuid => &subs::random_string_creator(18), type => $upload_type, mime => ($family->{'mime'} || ''), risk => $risk->{'level'}, scan => $risk->{'scan'}, app => $app, app_uuid => $appt_uuid, server_time => &subs::rightNow() };
		$filing->{'risk_reasons'} = $risk->{'reasons'} if $risk->{'reasons'} && @{$risk->{'reasons'}};
		$filing->{'scan_detail'} = $risk->{'scan_detail'} if $risk->{'scan_detail'} && $risk->{'scan'} eq 'infected';
		$filing->{'name'} = $safe_name;
		push @{$returner}, $filing;
		push @{$atf}, $filing;


	}

	my $jfile = encode_json $returner;
	my $jafile = encode_json $atf;
	&subs::db_update($attribute, { file => $jafile, server_time => &subs::rightNow() }, { uuid => $uuid, app => $app });
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		notes => &subs::note_encrypter(&subs::session_suds($c),$linux_file),
		type => $upload_type,
		file => $jfile,
		uuid => $appt_uuid,
		duration => '1000'
	};
	&appointment_writer($c,$write);
	&subs::file_encrypter({ app => $app });
	$c->render(json => $returner);
}

# GET /manager/configure/store_list
sub action_7061 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $store = &store_setting_list();
	$c->render(
		template => 'configure/store_setting_list',
		store => $store,
		pos_list => $gb::pos
	);
}

# GET /manager/configure/device_lister
sub action_7789 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $load_type = $c->param('load_type');
	my $ip = $c->param('host');
	my $ping_scan = $c->param('ping_scan');
	# The host box beside Ping and Scan is one field with two buttons: only Ping
	# used to record it, so clearing the box and pressing Scan redrew it from the
	# value still on record and the clear looked like it never saved. Record the
	# box here too, before the panel is drawn, so what is drawn is what was typed.
	&subs::setting_setter({ app => 'misc', setting => 'ping', value => $ip }) if (($load_type // '') eq 'scan' && defined $ip);
	my $devices = &subs::device_lister($timestamp,$load_type,$ip);
	my $networks = &subs::network_groups($devices);
	my $remote_machines = &subs::remote_machine_orphans($devices);
	my $ble_devices = &subs::ble_device_listing();
	my $routers = &subs::router_list();
	# Lost/stolen shun card: the paired devices with their active shun record
	# (house-wide, keyed by paired uuid and any strong peer identity).
	my $paired_devices = &subs::db_select('paired_devices', undef, { status => 'active' })->hashes || [];
	my $device_shuns = &subs::device_shun_list();
	my $paired_people = &subs::db_select('people', undef, { status => 'active' })->hashes || [];
	my $ping = &subs::setting_grabber({ app => 'misc', setting => 'ping' });
	# The queues are not read here: lpstat talks to cupsd and a machine with a
	# network printer can take seconds to answer, which used to hold the whole
	# panel. The card draws at once and fills from printer_list (queues_only)
	# once the panel is on screen. The saved default is a settings read, so it is
	# cheap enough to draw with the card.
	my $default_printer = &subs::printer_default_saved();

	$c->render(
		template => 'configure/device_lister',
		devices => $devices,
		networks => $networks,
		remote_machines => $remote_machines,
		ble_devices => $ble_devices,
		routers => $routers,
		paired_devices => $paired_devices,
		device_shuns => $device_shuns,
		people => $paired_people,
		default_printer => $default_printer,
		ping => $ping,
		ping_scan => $ping_scan,
		ip => $ip,
		load_type => $load_type
	);
}

# A printer's own ink and toner, asked over IPP when its row in the Dev panel
# opens. A separate call, so a printer that is off cannot stall the whole device
# listing - the readout fills in a moment later, or says the printer is away.
# GET /manager/configure/printer_ink
sub action_7966 {
	my $c = shift;
	$c->render(json => &subs::printer_ink_levels($c->param('ip')));
}

# GET /manager/configure/printer_list
sub action_52020 {
	my $c = shift;
	my $printers = &subs::cups_printers();
	my $default = &subs::printer_default_get($printers);
	# The Dev panel fills its card with this after the panel is open. Only a
	# person pressing Find printers should sweep the network (ippfind takes its
	# own timeout), so queues_only skips that discovery.
	my $queues_only = $c->param('queues_only') ? 1 : 0;
	$c->render(json => {
		printers => $printers,
		default => $default,
		discovered => $queues_only ? [] : &subs::cups_discovered_printers(),
		# The printers the house can already see on a network, read from the
		# stored device listing: the select offers them before a queue exists,
		# and choosing one adds it (printer_default_network). This is a table
		# read, not a scan, so the card still draws at once.
		network_printers => &subs::printer_network_printers(),
	});
}

# POST /manager/configure/printer_default
sub action_52021 {
	my $c = shift;
	my $ip = $c->param('printer_ip') || '';
	return $c->render(json => &subs::printer_default_network($ip, $c->param('printer_name')))
		if length $ip;
	$c->render(json => &subs::printer_default_set($c->param('printer')));
}

# POST /manager/configure/printer_sync
sub action_52022 {
	my $c = shift;
	$c->render(json => &subs::cups_sync_printers());
}

# POST /manager/configure/device_purpose
sub action_7970 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $ip = $c->param('ip');
	my $mac = $c->param('mac');
	my $uuid = $c->param('uuid');
	my $purpose = $c->param('purpose');
	my $dev = &subs::db_query('select * from devices where uuid=?',$uuid);
	my $devices = $dev->hashes;
	foreach my $d ( @{$devices} ) {
		my $address = decode_json $d->{'address'};
		foreach my $nic ( keys %{$address} ) {
			foreach my $neigh ( @{$address->{$nic}->{'neigh'}} ) {
				if ($neigh->{'ip'} eq $ip && $neigh->{'mac'} eq $mac) {
					$neigh->{'purpose'} = $purpose;
				}
			}
		}
		my $json_address = encode_json $address;
		&subs::db_update('devices', { address => $json_address }, { uuid => $uuid });
	}
	$c->render('text' => 'done');
}

# GET /manager/configure/me_settings
sub action_8043 {
	my $c = shift;
	my $pos = &subs::setting_grabber({ app => 'me', setting => 'pos' });
	my $me = &me_setting_list();
	$c->render(
		template => 'configure/me_setting_list',
		me => $me,
		pos_list => $gb::pos,
		timezones => &subs::clock_zone_list()
	);
}

# The Platform panel: every AI model choice and provider credential in one place.
# GET /manager/configure/plat_setting_list
sub action_8054 {
	my $c = shift;
	$c->render(template => 'configure/plat_setting_list');
}

# The Test button beside a model. For a language agent it runs the intelligence
# test and reports the score, so a model that merely answers is not mistaken for
# one that is useful; choosing a model runs the same test (the day's answer is
# kept, so only the first pick of a model costs a call). Generation and vision
# keep their own connection tests.
# POST /manager/configure/ai_model_test
sub action_9542 {
	my $c = shift;
	my $model = $c->param('model') // '';
	my $role = $c->param('setting') // '';
	if ($c->param('qualify')) {
		unless ($c->param('force')) {
			my $cached = &subs::ai_qualify_cached($role, $model);
			return $c->render(json => $cached) if $cached;
		}
		# a model call can take a minute; the worker answers the rest of the panel
		&subs::render_in_subprocess($c, sub {
			return &subs::ai_model_qualify($model, $role);
		}, sub {
			my ($c, $result) = @_;
			$result ||= { ok => 0, error => 'the test did not finish' };
			&subs::ai_qualify_store($role, $model, $result) if $result->{'ok'};
			$c->render(json => $result);
		});
		return;
	}
	my ($ok, $message) = &subs::ai_model_test($model, $role);
	$c->render(json => { ok => ($ok ? 1 : 0), message => $message });
}

# ---- crypto (Configure -> Plat -> Crypto) -----------------------------------
# Wallets are ordinary account apps; this panel owns the assets, the live rates
# and how a wallet is valued. It never holds a key: only an address is stored.
# GET /manager/configure/crypto_panel
sub action_8061 {
	my $c = shift;
	$c->render(text => $c->render_to_string('configure/crypto_setting_list'));
}

# POST /manager/configure/crypto_refresh
sub action_8065 {
	my $c = shift;
	my $result = eval { &subs::crypto_rates_refresh({ force => 1 }) } || { ok => 0, error => 'the refresh failed' };
	$c->render(json => $result);
}

# ---- pay (Configure -> Plat -> Pay) ----------------------------------------
# The panel is one page: Crypto first, then the hosted checkouts and Interac.
# A provider's keys are sealed the same way an AI key is; a blank secret field
# means "keep what is saved", so the panel never has to carry a key back out.
# GET /manager/configure/pay_panel
sub action_8074 {
	my $c = shift;
	$c->render(text => $c->render_to_string('configure/pay_setting_list'));
}

# ---- OAuth2 clients (Configure -> Plat -> OAuth2) ---------------------------
# One entry per app registration; several mail accounts can share one.
# GET /manager/configure/oauth_panel
sub action_8791 {
	my $c = shift;
	$c->render(text => $c->render_to_string('configure/oauth_clients'));
}

# POST /manager/configure/oauth_client/add
sub action_8794 {
	my $c = shift;
	my $clients = &subs::oauth_clients();
	push @{$clients}, { uuid => &subs::random_string_creator(15), name => 'New client', provider => 'microsoft' };
	&subs::oauth_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# POST /manager/configure/oauth_client/save
sub action_8800 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $field = $c->param('field') || '';
	my $value = $c->param('value');
	$value = '' unless defined $value;
	my $clients = &subs::oauth_clients();
	my ($client) = grep { ($_->{'uuid'} || '') eq $uuid } @{$clients};
	return $c->render(json => { result => 'no client' }) unless $client;
	return $c->render(json => { result => 'bad field' }) unless $field =~ /^(name|provider|client_id|client_secret|tenant|scope)$/;
	$value = &subs::note_encrypter(&subs::session_suds($c), $value) if $field eq 'client_secret';
	$client->{$field} = $value;
	&subs::oauth_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# POST /manager/configure/oauth_client/remove
sub action_8814 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $clients = &subs::oauth_clients();
	@{$clients} = grep { ($_->{'uuid'} || '') ne $uuid } @{$clients};
	&subs::oauth_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# ---- DNS credentials (Configure -> Plat -> DNS) ----------------------------
# The provider a certificate is issued through. A wildcard can only be proved
# by DNS-01, which needs no inbound port - the only challenge a machine behind
# NAT can pass. The token is sealed with the house key, the same as an OAuth
# client secret, so it syncs as ciphertext and is never shown again.
# GET /manager/configure/dns_panel
sub action_8827 {
	my $c = shift;
	$c->render(text => $c->render_to_string('configure/dns_clients'));
}

# POST /manager/configure/dns_client/add
sub action_8831 {
	my $c = shift;
	my $clients = &tls::dns_clients();
	push @{$clients}, { uuid => &subs::random_string_creator(15), name => 'New provider', provider => 'cloudflare', zone => '' };
	&tls::dns_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# POST /manager/configure/dns_client/save
sub action_8838 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $field = $c->param('field') || '';
	my $value = $c->param('value');
	$value = '' unless defined $value;
	my $clients = &tls::dns_clients();
	my ($client) = grep { ($_->{'uuid'} || '') eq $uuid } @{$clients};
	return $c->render(json => { result => 'no client' }) unless $client;
	return $c->render(json => { result => 'bad field' }) unless $field =~ /^(name|provider|zone|token|key|secret)$/;
	if ($field =~ /^(?:token|key|secret)$/) {
		return $c->render(json => { result => 'empty' }) unless length $value;
		$value = &tls::dns_seal($value, &subs::session_suds($c));
	}
	$client->{$field} = $value;
	# A different provider cannot use the old one's secrets: drop them so a
	# Cloudflare token is never sent to GoDaddy by accident.
	if ($field eq 'provider') {
		foreach my $k ( qw/token key secret/ ) { $client->{$k} = ''; }
	}
	&tls::dns_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# POST /manager/configure/dns_client/remove
sub action_8861 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $clients = &tls::dns_clients();
	@{$clients} = grep { ($_->{'uuid'} || '') ne $uuid } @{$clients};
	&tls::dns_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# POST /manager/configure/dns_client/test
sub action_8869 {
	my $c = shift;
	my $client = &tls::dns_client($c->param('uuid') || '');
	return $c->render(json => { result => 'no client' }) unless $client;
	my ($ok, $message) = &tls::dns_check($client);
	$c->render(json => { result => ($ok ? 'ok' : 'error'), message => $message });
}

# Cloudflare is the one provider the AI panel also holds a token for, so either
# direction copies it, sealed. No other provider's credential is shared.
# POST /manager/configure/dns_client/from_ai
sub action_8878 {
	my $c = shift;
	my $client = &tls::dns_client($c->param('uuid') || '');
	return $c->render(json => { result => 'no client' }) unless $client;
	return $c->render(json => { result => 'error', message => 'Cloudflare only' }) unless ($client->{'provider'} || '') eq 'cloudflare';
	my $suds = &subs::session_suds($c);
	my $stored = &subs::setting_grabber({ app => 'mail', setting => 'cloudflare_token' });
	return $c->render(json => { result => 'error', message => 'no Cloudflare token under Plat -> AI' }) unless length $stored;
	my $plain = eval { &subs::note_decrypter($suds, $stored) } || '';
	$plain = $stored unless length $plain;
	my $clients = &tls::dns_clients();
	my ($row) = grep { ($_->{'uuid'} || '') eq $client->{'uuid'} } @{$clients};
	$row->{'token'} = &tls::dns_seal($plain, $suds);
	&tls::dns_clients_store($clients);
	$c->render(json => { result => 'ok' });
}

# POST /manager/configure/dns_client/to_ai
sub action_8894 {
	my $c = shift;
	my $client = &tls::dns_client($c->param('uuid') || '');
	return $c->render(json => { result => 'no client' }) unless $client;
	return $c->render(json => { result => 'error', message => 'Cloudflare only' }) unless ($client->{'provider'} || '') eq 'cloudflare';
	my $plain = &tls::dns_plain($client->{'token'});
	return $c->render(json => { result => 'error', message => 'save a token first' }) unless length $plain;
	my $suds = &subs::session_suds($c);
	&subs::setting_setter({ app => 'mail', setting => 'cloudflare_token', value => &subs::note_encrypter($suds, $plain) });
	$c->render(json => { result => 'ok' });
}

# ---- the house's public names ----------------------------------------------
# config.json's `domain` stays the loopback the house calls itself on. These two
# routes own the public side: the zone (which is also the WebAuthn RP ID) and the
# name each machine answers on, keyed by signatorial so one machine can name all
# of them.
# POST /manager/configure/domain/house
sub action_8910 {
	my $c = shift;
	my $v = $c->param('domain') || '';
	$v =~ s/^\s+|\s+$//g;
	$v =~ s{^https?://}{}i;
	$v =~ s{/.*$}{};
	$v =~ s{:\d+$}{};
	return $c->render(json => { result => 'error', message => 'a domain like example.com' }) unless $v =~ /^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/i;
	$v = lc $v;
	&subs::setting_setter({ app => '__president', setting => 'house_domain', device => 'all', value => $v });
	$c->render(json => { result => 'ok', domain => $v });
}

# POST /manager/configure/domain/host
sub action_8922 {
	my $c = shift;
	my $sig = $c->param('signatorial') || '';
	my $host = $c->param('host') || '';
	$host =~ s/^\s+|\s+$//g;
	$host =~ s{^https?://}{}i;
	$host =~ s{/.*$}{};
	$host =~ s{:\d+$}{};
	$host = lc $host;
	my $house = &subs::house_domain();
	return $c->render(json => { result => 'error', message => 'set the house domain first' }) unless length $house;
	$sig = lc $sig;
	return $c->render(json => { result => 'error', message => 'not a signatorial' }) unless $sig =~ /^[0-9a-f]{8,64}$/;
	if (length $host) {
		return $c->render(json => { result => 'error', message => 'must be under ' . $house }) unless $host eq $house || $host =~ /\.\Q$house\E$/;
		return $c->render(json => { result => 'error', message => 'letters, digits, dots and hyphens only' }) unless $host =~ /^[a-z0-9.-]+$/;
	}
	my $map = &subs::device_hosts();
	if (length $host) { $map->{$sig} = $host; }
	else { delete $map->{$sig}; }
	&subs::setting_setter({ app => '__president', setting => 'device_hosts', device => 'all', value => encode_json($map) });
	$c->render(json => { result => 'ok', host => $host });
}

# POST /manager/configure/me_setting
sub action_9257 {
	my $c = shift;
	my $value = $c->param('value');
	if ($value =~ /\%$/gi) {
		$value =~ s/\%$//gi;
		$value = ($value / 100) + 1;
	}
	my $setting = &subs::setting_setter({
		app => 'me',
		setting => $c->param('setting'),
		value => $value,
		device => $c->param('device'),
		timestamp => $c->param('timestamp')
	});
	$c->render(json => $setting);
}

# POST /manager/configure/mugshot_upload
sub action_9304 {
	my $c = shift;
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $dev = $c->param('device') || $device;
	my @uploads = @{$c->req->uploads};
	my $image;
	if (scalar @uploads > 0) {
		# The mugshot is a picture, so it is stored like one: sealed under the photo
		# location's `me` folder. It used to be a multi-megabyte data URI in the
		# settings table, which every load and every sync paid for.
		my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $dev });
		my $location = &subs::home($folder) . '/me';
		system('mkdir', '-p', $location) unless -e $location;
		foreach my $u ( @uploads ) {
			my $ass = $u->asset->slurp;
			my $raw = $location . '/mugshot.png';
			write_file($raw, $ass);
			my $secret = &subs::suds_grabber();
			my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
			my $sealed = "mugshot.$dev.png.enc";
			&subs::openssl_file_crypt('e', $standard, $secret, $raw, "$location/$sealed", 0, 1);
			system('shred', '-u', $raw);
			&subs::setting_setter({ app => 'me', setting => 'mugshot', device => $dev, value => $sealed });
			$image = &Manager::mugshot_source($dev);
		}
	}
	$c->render(text =>  $image );
}

# POST /manager/configure/logo_upload
sub action_9374 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my @uploads = @{$c->req->uploads};
	my $image;
	my $ass;
	my $old_logo;
	if (scalar @uploads > 0) {
		$old_logo = &subs::setting_grabber({ app => 'me', setting => 'logo' });
		foreach my $u ( @uploads ) {
		  $ass = $u->asset->slurp;
			$image = 'data:image/png;base64,' . encode_base64($ass);
			&subs::setting_setter({ app => 'me', setting => 'logo', value => $image });
		}
	}
	# The old logo's cached JPEGs go with it; the new one is drawn on the next
	# paper, where the engine asks the cache for it.
	if (defined $old_logo && length $old_logo) {
		my $old_source = &subs::paper_image_source($old_logo, 'me');
		&subs::paper_image_forget($old_source) if defined $old_source && length $old_source;
		&subs::paper_image_forget($old_logo);
	}
	$c->render(text =>  $image );
}

# GET /manager/configure/misc_setting_list
sub action_9391 {
	my $c = shift;
	our $voice_synced_at;
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	# Gather the voice models alongside this panel, the way the Plat panel reads
	# the AI model lists when it opens - on demand, not on a timer. Background, and
	# at most once a minute, so opening Configure never waits on a peer.
	unless ($voice_synced_at && (&subs::rightNow() - $voice_synced_at) < 60000) {
		$voice_synced_at = &subs::rightNow();
		&subs::subprocessor(sub { Mojo::IOLoop->reset; eval { &subs::voice_sync(); }; }, { name => 'voice sync' });
	}
	my $settings = &misc_setting_list();
	# only the standards this house can actually seal with (the AES family runs
	# in-process, the rest through openssl); `openssl enc -ciphers` offered every
	# cipher openssl lists, most of which the scheme cannot use
	my @encryption_standards = @{ &subs::note_encryption_standards() };
	$c->render(
		template => 'configure/misc_setting_list',
		settings => $settings,
		encryption_standards => \@encryption_standards,
		photo_sizes => $gb::photo_sizes,
		thumbnail_sizes => $gb::thumbnail_sizes,
		folders => $config->{'folders'},
		translation_languages => &subs::translation_languages(),
		translation_model => &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }),
		translation_model_fallback => &subs::setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' }),
		config => &subs::config_reader()
	);
}

# POST /manager/configure/misc_setting
sub action_9421 {
	my $c = shift;
	&subs::cache_delete({ app => '__president', context => 'config' });
	my $signatorial = &subs::signatorial_designer();
	my $device = $c->param('device');
	my $returner = [];
	if ($device eq &subs::device_setter()) {
		my $data = {
			app => 'misc',
			setting => $c->param('setting'),
			value => $c->param('value'),
			device => $signatorial,
			timestamp => $c->param('timestamp')
		};
		push @{$returner}, $data;
		&subs::setting_setter($data);
	}

	my $data = {
		app => 'misc',
		setting => $c->param('setting'),
		value => $c->param('value'),
		device => $c->param('device'),
		timestamp => $c->param('timestamp')
	};
	push @{$returner}, $data;
	&subs::setting_setter($data);
	$c->render(json => $returner);
}

# A colour scheme changes every misc surface at once. Posting each swatch's own
# change event meant ~23 requests and ~46 writes for one pick, and each response
# repainted the desktop: on the WebKitGTK desktop that held the CPU for tens of
# seconds. The scheme picker sends this one batch instead, so the server clears
# the config cache once and the browser repaints once.
# POST /manager/configure/misc_settings
sub action_9455 {
	my $c = shift;
	my $signatorial = &subs::signatorial_designer();
	my $device = $c->param('device') || &subs::device_setter();
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $settings = eval { decode_json($c->param('settings') || '{}') } || {};
	return $c->render(json => { error => 'no settings' }) unless ref $settings eq 'HASH' && scalar keys %{$settings};
	&subs::cache_delete({ app => '__president', context => 'config' });
	my @applied;
	foreach my $setting ( keys %{$settings} ) {
		my $value = $settings->{$setting};
		if ($device eq &subs::device_setter()) {
			&subs::setting_setter({ app => 'misc', setting => $setting, value => $value, device => $signatorial, timestamp => $timestamp });
			push @applied, { setting => $setting, value => $value, device => $signatorial };
		}
		&subs::setting_setter({ app => 'misc', setting => $setting, value => $value, device => $device, timestamp => $timestamp });
		push @applied, { setting => $setting, value => $value, device => $device };
	}
	$c->render(json => \@applied);
}

# ---- named themes ----------------------------------------------------------
# A theme is the whole dressing (paint, icons, cursor, material, face, corner); these
# routes save and remove the ones a person names. Presets live in
# subroutines.pl::theme_presets and can never be overwritten. A saved theme is
# one house-wide settings row, so an appointment may name it on any machine.
# POST /manager/configure/theme_save
sub action_9480 {
	my $c = shift;
	my $name = $c->param('name') // '';
	$name =~ s/^\s+|\s+$//g;
	return $c->render(json => { error => 'a theme needs a name' }) unless length $name && length($name) <= 60;
	my $slug = $c->param('slug') // '';
	unless ($slug =~ /^[a-z0-9][a-z0-9_-]{0,39}$/) {
		$slug = lc $name;
		$slug =~ s/[^a-z0-9]+/-/g;
		$slug =~ s/^-+|-+$//g;
		$slug = 'theme' unless length $slug;
		$slug = substr($slug, 0, 40);
	}
	# a saved theme must not take a preset's name: the preset is the house's own
	$slug = 'custom-' . $slug if $subs::theme_presets{$slug};
	# a new theme with a name already in use gets its own slug rather than
	# silently overwriting the older theme
	unless (length($c->param('slug') // '')) {
		my $base = $slug;
		my $n = 2;
		while ( &subs::db_query('select 1 from settings where app = ? and setting = ? and subsetting = ?', 'misc', 'appearance_theme_custom', $slug)->hashes->[0] ) {
			$slug = $base . '-' . $n++;
		}
	}
	my $scheme = $c->param('scheme') // '';
	$scheme = '' unless $subs::colour_schemes{$scheme};
	my $icon_set = $c->param('icon_set') // '';
	$icon_set = '' unless grep { $_ eq $icon_set } @gb::icon_sets;
	my $cursor_set = $c->param('cursor_set') // '';
	$cursor_set = '' unless grep { $_ eq $cursor_set } @gb::cursor_sets;
	my $texture = $c->param('texture') // '';
	$texture = '' unless grep { $_ eq $texture } @gb::textures;
	my $wallpaper = &subs::theme_safe_wallpaper($c->param('wallpaper'));
	if ($c->param('use_current_wallpaper')) {
		my $current = &subs::wallpaper_current_for_theme();
		$wallpaper = $current if length $current;
	}
	my $font = &subs::theme_safe_font($c->param('font'));
	my $corner = &subs::theme_safe_corner($c->param('corner'));
	my $text_size = &subs::theme_safe_text_size($c->param('text_size'));
	my $heading_size = &subs::theme_safe_heading_size($c->param('heading_size'));
	my $small_size = &subs::theme_safe_small_size($c->param('small_size'));
	# The broad colour strokes a theme may carry: its desktop background,
	# panel, window, accent and text colour. Invalid values are dropped rather
	# than stored.
	my %colour;
	foreach my $field ( qw(background panel window accent text) ) {
		my $value = $c->param($field) // '';
		$value = '' unless $value =~ /^\#?([0-9a-fA-F]{6})$/;
		$value = '#' . lc $1 if length $value;
		$colour{$field} = $value;
	}
	my $now = &subs::rightNow();
	my $value = encode_json({
		name => $name, scheme => $scheme, icon_set => $icon_set,
		cursor_set => $cursor_set, texture => $texture, wallpaper => $wallpaper,
		font => $font, corner => $corner,
		text_size => $text_size, heading_size => $heading_size, small_size => $small_size,
		background => $colour{'background'}, panel => $colour{'panel'},
		window => $colour{'window'}, accent => $colour{'accent'},
		text => $colour{'text'},
	});
	my $existing = &subs::db_query(
		'select rowid from settings where app = ? and setting = ? and subsetting = ?',
		'misc', 'appearance_theme_custom', $slug
	)->hashes->[0];
	if ($existing) {
		&subs::db_update('settings', {
			value => $value, device => 'all', timestamp => $now, server_time => $now,
		}, { rowid => $existing->{'rowid'} });
	}
	else {
		&subs::db_insert('settings', {
			app => 'misc', setting => 'appearance_theme_custom', subsetting => $slug,
			device => 'all', value => $value, timestamp => $now, server_time => $now,
		});
	}
	&subs::icon_set_forget();
	&subs::cache_delete({ context => 'template' });
	&subs::cache_delete({ context => 'header' });
	&subs::appointment_theme_push();
	$c->render(json => { slug => $slug, name => $name, bundle => &subs::theme_bundle($slug) });
}

# POST /manager/configure/theme_delete
sub action_9541 {
	my $c = shift;
	my $slug = $c->param('slug') // '';
	return $c->render(json => { error => 'no theme' }) unless $slug =~ /^[a-z0-9][a-z0-9_-]{0,39}$/;
	return $c->render(json => { error => 'a preset cannot be deleted' }) if $subs::theme_presets{$slug};
	&subs::db_delete('settings', { app => 'misc', setting => 'appearance_theme_custom', subsetting => $slug });
	# a desk wearing the theme falls back to the Misc surfaces rather than to a
	# name that no longer resolves
	my $chosen = &subs::db_query(
		'select rowid from settings where app = ? and setting = ? and value = ?',
		'misc', 'appearance_theme', $slug
	)->hashes;
	foreach my $row ( @{$chosen} ) {
		&subs::db_update('settings', { value => '', server_time => &subs::rightNow() }, { rowid => $row->{'rowid'} });
	}
	&subs::icon_set_forget();
	&subs::cache_delete({ context => 'template' });
	&subs::cache_delete({ context => 'header' });
	&subs::appointment_theme_push();
	$c->render(json => { deleted => 1, slug => $slug });
}

# ---- Accessibility tab: phone sensors and the Android accessibility service --
# The phone's DeviceService bridge answers these over loopback. device_call
# returns undef when no phone bridge is connected, so every route below degrades
# to a plain JSON { ok => 0, error => 'bridge_unavailable' } rather than dying.
# The lister itself never calls the bridge: the panel draws at once and fills
# its readings from the lightweight endpoints on demand.
sub accessibility_bridge_hash {
	my ($method, $args, $wait) = @_;
	my $result = eval { &subs::device_call($method, $args, $wait) };
	return (ref $result eq 'HASH') ? $result : undef;
}

# GET /manager/configure/accessibility_lister
sub action_99818 {
	my $c = shift;
	$c->render(template => 'configure/accessibility');
}

# GET /manager/configure/accessibility_state
# One combined read for the page: accessibility state plus the current sensor
# snapshot, the full sensor inventory, Wi-Fi info and device state. Location is
# deliberately left to the on-demand route, so opening the tab never waits on a
# GPS fix. The inventory travels with the state so the panel can draw every
# sensor the phone reports without a second round trip.
sub action_99819 {
	my $c = shift;
	# The service state and the sensor snapshot are independent: a slow or
	# refused sensor read must not blank the accessibility status, and a missing
	# service must not blank the phone's sensors. Only a bridge that answered
	# neither is unavailable.
	my $accessibility = &accessibility_bridge_hash('accessibility.get', {}, 2);
	my $snapshot = &accessibility_bridge_hash('sensor.snapshot', { timeout_ms => 1500 }, 4);
	unless (defined $accessibility || defined $snapshot) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	my $inventory = &accessibility_bridge_hash('sensor.list', {}, 3);
	my $wifi = &accessibility_bridge_hash('wifi.info', {}, 2);
	my $device = &accessibility_bridge_hash('device.state', {}, 2);
	my $sensors = (defined $inventory && ref $inventory->{'sensors'} eq 'ARRAY') ? $inventory->{'sensors'} : [];
	$c->render(json => {
		ok => 1,
		accessibility => $accessibility,
		snapshot => $snapshot,
		sensors_ok => (defined $snapshot ? 1 : 0),
		inventory => $inventory,
		sensors => $sensors,
		wifi => $wifi,
		device => $device,
	});
}

# GET /manager/configure/accessibility_sensors
# The lightweight refresh: the continuous snapshot and the inventory, without
# the accessibility service state. Trigger sensors are not read here; they only
# answer when the phone reports a change.
sub action_99820 {
	my $c = shift;
	my $snapshot = &accessibility_bridge_hash('sensor.snapshot', { timeout_ms => 1500 }, 4);
	unless (defined $snapshot) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	my $inventory = &accessibility_bridge_hash('sensor.list', {}, 3);
	my $wifi = &accessibility_bridge_hash('wifi.info', {}, 2);
	my $device = &accessibility_bridge_hash('device.state', {}, 2);
	my $sensors = (defined $inventory && ref $inventory->{'sensors'} eq 'ARRAY') ? $inventory->{'sensors'} : [];
	$c->render(json => {
		ok => 1,
		snapshot => $snapshot,
		inventory => $inventory,
		sensors => $sensors,
		wifi => $wifi,
		device => $device,
	});
}

# GET /manager/configure/accessibility_sensor_list
sub action_99821 {
	my $c = shift;
	my $result = &accessibility_bridge_hash('sensor.list', {}, 3);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, sensors => $result->{'sensors'} || [] });
}

# POST /manager/configure/accessibility_read_sensor
sub action_99822 {
	my $c = shift;
	my $type = $c->param('type');
	$type = '' unless defined $type;
	$type =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'missing_type' }) unless length $type;
	my %args = (type => ($type =~ /^\d+$/ ? int($type) : $type));
	my $name = $c->param('name');
	$args{'name'} = $name if defined $name && length $name;
	my $exact_name = $c->param('exact_name');
	$args{'exact_name'} = $exact_name if defined $exact_name && length $exact_name;
	my $timeout_ms = $c->param('timeout_ms');
	if (defined $timeout_ms && $timeout_ms =~ /^\d+$/) {
		$timeout_ms = 100 if $timeout_ms < 100;
		$timeout_ms = 10000 if $timeout_ms > 10000;
		$args{'timeout_ms'} = int($timeout_ms);
	}
	my $wait = defined $args{'timeout_ms'} ? int($args{'timeout_ms'} / 1000) + 2 : 3;
	$wait = 2 if $wait < 2;
	$wait = 12 if $wait > 12;
	my $reading = &accessibility_bridge_hash('sensor.read', \%args, $wait);
	unless (defined $reading) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, reading => $reading });
}

# GET /manager/configure/accessibility_location
sub action_99823 {
	my $c = shift;
	my $provider = $c->param('provider') // 'gps';
	$provider = 'gps' unless $provider =~ /^[a-z_]+$/;
	my $timeout_ms = $c->param('timeout_ms');
	$timeout_ms = 1000 unless defined $timeout_ms && $timeout_ms =~ /^\d+$/;
	$timeout_ms = 500 if $timeout_ms < 500;
	$timeout_ms = 20000 if $timeout_ms > 20000;
	my $wait = int($timeout_ms / 1000) + 1;
	$wait = 20 if $wait > 20;
	my $location = &accessibility_bridge_hash(
		'location.current',
		{ provider => $provider, timeout_ms => int($timeout_ms) },
		$wait
	);
	unless (defined $location) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, location => $location });
}

# GET /manager/configure/accessibility_wifi_scan
sub action_99824 {
	my $c = shift;
	my %args;
	my $limit = $c->param('limit');
	if (defined $limit && $limit =~ /^\d+$/) {
		$limit = 1 if $limit < 1;
		$limit = 100 if $limit > 100;
		$args{'limit'} = int($limit);
	}
	my $result = &accessibility_bridge_hash('wifi.scan', \%args, 6);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	my %out = (ok => 1, networks => $result->{'networks'} || []);
	$out{'error'} = $result->{'error'} if defined $result->{'error'};
	$c->render(json => \%out);
}

# POST /manager/configure/accessibility_audio_level
sub action_99825 {
	my $c = shift;
	my $duration_ms = $c->param('duration_ms');
	$duration_ms = 1000 unless defined $duration_ms && $duration_ms =~ /^\d+$/;
	$duration_ms = 100 if $duration_ms < 100;
	$duration_ms = 5000 if $duration_ms > 5000;
	my $wait = int($duration_ms / 1000) + 2;
	$wait = 8 if $wait > 8;
	my $level = &accessibility_bridge_hash('audio.level', { duration_ms => int($duration_ms) }, $wait);
	unless (defined $level) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, level => $level });
}

# POST /manager/configure/accessibility_save
sub action_99826 {
	my $c = shift;
	my $raw = $c->param('config');
	$raw = '' unless defined $raw;
	my $config = eval { decode_json($raw) };
	if (ref $config ne 'HASH') {
		return $c->render(json => { ok => 0, error => 'invalid_config' });
	}
	my $result = &accessibility_bridge_hash('accessibility.set', { config => $config }, 4);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, accessibility => $result });
}

# POST /manager/configure/accessibility_open_settings
sub action_99827 {
	my $c = shift;
	my $result = &accessibility_bridge_hash('accessibility.open_settings', {}, 2);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => {
		ok => 1,
		opened => ($result->{'opened'} ? 1 : 0),
		result => $result,
	});
}

# GET /manager/configure/accessibility_apps
sub action_99828 {
	my $c = shift;
	my $result = &accessibility_bridge_hash('accessibility.apps', {}, 4);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, apps => $result->{'apps'} || [] });
}

# POST /manager/configure/accessibility_open_permissions
# Opens the phone app's own permission screen so a person can grant the physical
# activity permission the step counter and step detector need. An older app that
# does not know the method refuses it, which the bridge reports as no answer, so
# the page keeps its existing note rather than pretending the screen opened.
sub action_99829 {
	my $c = shift;
	my %args;
	my $permission = $c->param('permission');
	if (defined $permission) {
		$permission =~ s/^\s+|\s+$//g;
		$args{'permission'} = $permission
			if length $permission && $permission =~ /^[A-Za-z0-9_.]+$/;
	}
	my $result = &accessibility_bridge_hash('permissions.open', \%args, 4);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => {
		ok => 1,
		opened => ($result->{'opened'} ? 1 : 0),
		result => $result,
	});
}

# POST /manager/configure/device_capability
# One authenticated door for the native Android capabilities the app gained
# besides sensors and accessibility: media session, BLE presence, Health
# Connect, passkeys, NFC, USB, OCR, playback capture, displays, UWB, VoIP,
# device owner and live updates. The method must be on the list below; args is
# a JSON object. The manager session and the phone's bridge token are both
# already required, and each phone verb keeps its own device-side gates.
sub action_99830 {
	my $c = shift;
	my $method = $c->param('method') // '';
	$method =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'method_required' })
		unless length $method;
	my %allowed = map { $_ => 1 } qw(
		media.nowplaying media.control
		ble.presence_start ble.presence_stop ble.presence_status ble.associate ble.associations
		health.status health.permissions health.read health.request_permissions health.open_settings
		auth.passkey_available auth.passkey_create auth.passkey_get auth.passkey_result auth.strongbox_available
		nfc.hce_status nfc.card_get nfc.card_set nfc.card_clear nfc.reader_start nfc.reader_stop nfc.reader_status
		usb.list usb.request_permission usb.open usb.bulk usb.control usb.close
		image.ocr image.ocr_base64
		audio.playback_capture audio.playback_capture_status
		display.list display.present display.dream_status
		uwb.status uwb.range_start uwb.range_stop uwb.range_status
		voip.register voip.call voip.answer voip.end voip.status
		device.owner_status device.owner_lock_task device.owner_grant device.owner_revoke
		device.owner_install_ca device.owner_reboot device.owner_remove
		notification.progress_start notification.progress_update notification.progress_end
		notification.assistant_status notification.assistant_get notification.assistant_set
		activity.start activity.stop activity.status activity.probe
	);
	unless ($allowed{$method}) {
		return $c->render(json => { ok => 0, error => 'method_not_allowed', method => $method });
	}
	my $args = eval { decode_json($c->param('args') // '{}') };
	$args = {} unless ref $args eq 'HASH';
	my $wait = $c->param('wait') // 8;
	$wait = 8 unless defined $wait && $wait =~ /^\d+(?:\.\d+)?$/ && $wait >= 1 && $wait <= 30;
	my $result = &accessibility_bridge_hash($method, $args, $wait);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable', method => $method });
	}
	$c->render(json => { ok => 1, method => $method, result => $result });
}

# GET sibling of action_99830: the Guide's read action is a GET, and a route id
# must match the action it names.
sub action_99834 {
	return &action_99830(@_);
}

# GET /manager/configure/ble_presence_check
# The app's presence scanner cues the house when a filtered beacon or tag
# appears. The sighting belongs to the app (ble.presence_status); this reads it
# once and keeps the last answer for the Devices view. A phone with no BLE, or
# a scan that has seen nothing, still answers ok.
sub action_99831 {
	my $c = shift;
	my $result = &accessibility_bridge_hash('ble.presence_status', {}, 4);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	&subs::cache_set({ app => '__president', context => 'ble_presence', subcontext => 'last', warranty => '1h' }, $result);
	$c->render(json => { ok => 1, presence => $result });
}

# GET /manager/configure/activity_check
# A walk/run/cycle/still/vehicle transition arrived. activity.status is the
# app's own last transition; keep it for the House and Health views.
sub action_99832 {
	my $c = shift;
	my $result = &accessibility_bridge_hash('activity.status', {}, 4);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	&subs::cache_set({ app => '__president', context => 'activity', subcontext => 'last', warranty => '1h' }, $result);
	my $applied = eval { &subs::activity_appointments_apply($result) } || {};
	$c->render(json => { ok => 1, activity => $result, applied => $applied });
}

# GET /manager/configure/activity_probe
# A probe re-registers the phone's transitions and reports what the app really
# holds: the Play Services Task result, the broadcast counter, the last
# transition and the burst. It applies the burst it finds, so a drive that
# arrived while the house was away is not lost, then answers with the applied
# burst id and the recent activity rows.
sub action_99843 {
	my $c = shift;
	my $probe = &accessibility_bridge_hash('activity.probe', {}, 8);
	unless (defined $probe) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	&subs::cache_set({ app => '__president', context => 'activity', subcontext => 'last', warranty => '1h' }, $probe);
	my $applied = eval { &subs::activity_appointments_apply($probe) } || {};
	my $sig = &subs::signatorial_designer();
	my $seen = '';
	if (defined $sig && length $sig) {
		$seen = eval { &subs::setting_grabber({ app => '__president', setting => 'activity_burst_id', device => $sig }) } // '';
	}
	my $recent = eval {
		&subs::db_query(q{select app, type, datetime(cast(timestamp as integer)/1000,'unixepoch','localtime') as started, case when stop_timestamp is null or stop_timestamp='' then '' else datetime(cast(stop_timestamp as integer)/1000,'unixepoch','localtime') end as ended from appointments where subtype='activity' order by cast(timestamp as integer) desc limit 5})->hashes;
	} || [];
	$c->render(json => {
		ok => 1, probe => $probe, applied => $applied,
		applied_burst_id => $seen, recent => $recent, at => &subs::rightNow(),
	});
}

# GET /manager/configure/uwb_check
# A UWB range result arrived. The app owns the session; this keeps the last
# range for the Travel and Devices views. A phone without UWB answers
# supported:false rather than failing.
sub action_99833 {
	my $c = shift;
	my $result = &accessibility_bridge_hash('uwb.range_status', {}, 4);
	unless (defined $result) {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	&subs::cache_set({ app => '__president', context => 'uwb', subcontext => 'last', warranty => '1h' }, $result);
	$c->render(json => { ok => 1, range => $result });
}

# POST /manager/configure/chirp_enable
# POST /manager/configure/chirp_disable
# POST /manager/configure/chirp_beacon_enable
# POST /manager/configure/chirp_beacon_disable
# The ultrasonic chirp mesh switches now live in the Network app's P2P tab.
# Each writes __president's chirp_mesh (the mesh) or chirp_send (the beacon) on
# this machine's own device row (device_setter, the row the checkboxes write);
# unset reads as on in ChirpAudio::chirp_setting_on, so the off value is what
# holds the microphone, speaker or beacon quiet.
sub _configure_chirp_setting {
	my ($c, $setting, $value) = @_;
	my $saved = eval { &subs::setting_setter({ app => '__president', setting => $setting, value => $value }) };
	unless ($saved) {
		$c->render(json => { ok => 0, error => 'the chirp setting could not be saved' });
		return;
	}
	$c->render(json => { ok => 1, value => $value, setting => $setting, device => &subs::device_setter() });
}

sub action_99844 {
	my $c = shift;
	return &_configure_chirp_setting($c, 'chirp_mesh', 'on');
}

sub action_99845 {
	my $c = shift;
	return &_configure_chirp_setting($c, 'chirp_mesh', 'off');
}

sub action_99846 {
	my $c = shift;
	return &_configure_chirp_setting($c, 'chirp_send', 'on');
}

sub action_99847 {
	my $c = shift;
	return &_configure_chirp_setting($c, 'chirp_send', 'off');
}

1;
