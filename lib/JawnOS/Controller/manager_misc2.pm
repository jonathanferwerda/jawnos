package Manager;

# manager_misc2: route actions moved out of Manager.pl, one sub per route so a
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
use Digest::SHA qw(sha1_hex);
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

# POST /manager/magazine/publishing_receive
sub action_7112 {
	my $c = shift;
	my $articles = eval { return decode_json $c->param('articles') } || {};
	my $nonpublished = eval { return decode_json $c->param('nonpublished') };
	my $timestamp = &subs::rightNow();
	my ($db,$database,$sql) = &subs::database_grabber();
	foreach my $a ( @{$articles} ) {
		# A publish can arrive from a resident or a peer, so its content is
		# untrusted exactly like an editor save: clean it before it is stored.
		$a->{'content'} = &subs::article_html_clean($a->{'content'}) if exists $a->{'content'};
		my $q = &subs::db_query('select * from magazine where uuid=?', $a->{'uuid'});
		my $prev = $q->hashes;
		my $category = &subs::setting_grabber({ app => $a->{'category'}, setting => 'pos' });
		unless ($category eq 'category') {
			my $pillow = &subs::unformat_name($a->{'category'} . ' category');
			my $init = &subs::setting_initializer($pillow,$timestamp);
			$a->{'category'} = $init->{'app'};
			my $ass = &appointment_writer($c,{
				app => $a->{'category'},
				type => 'text',
				timestamp => $timestamp,
			});
		}
		if ($prev->[0]->{'uuid'}) {
			&subs::db_update('magazine', $a, { uuid => $a->{'uuid'} });
		}
		else {
			my $insert = &subs::db_insert('magazine', $a);
		}
	}
	foreach my $a (@{$nonpublished}) {
		&subs::db_query('update magazine set status=? where uuid=?', $a->{'status'}, $a->{'uuid'});
	}
	$c->render('text' => 'success');
}

# POST /manager/editor/save
sub action_7170 {
	my $c = shift;
	my ($db,$database,$sql) = &subs::database_grabber();
	my $scope = $c->param('scope');
	my $server_time = &subs::rightNow();
	my $title = $c->param('title');
	my $content = &subs::article_html_clean($c->param('content'));
	my $teaser = &subs::teaser_name($c->param('teaser')) . '...' || "";
	my $uuid = $c->param('article_uuid');
	my $text_colour = $c->param('text_colour');
	my $background_colour = $c->param('background_colour');
	my $status = $c->param('status');
	my $category = $c->param('category');
	my $image = $c->param('image');
	my $warranty = &subs::ago_calc($c->param('warranty') || &subs::setting_grabber({ app => 'me', setting => 'warranty' }), $server_time);
	my $previous_edition;
	if ($uuid ne 'none') {
		my $previous_editionq = &subs::db_query('select * from magazine where uuid=?', $uuid);
		$previous_edition = $previous_editionq->hashes->[0];

	}
	my $timestamp = &subs::ago_calc($c->param('timestamp'), $server_time) || $server_time;


	my $article = {
		uuid => $uuid,
		title => $title,
		content => $content,
		timestamp => $timestamp,
		manager_file => &manager_file_maker($c->session('name')),
		status => $status,
		text_colour => $text_colour,
		background_colour => $background_colour,
		server_time => $server_time,
		category => $category,
		warranty => $warranty,
		image => $image,
		teaser => $teaser
	};
	if (!$previous_edition->{'uuid'} || $uuid eq 'none') {
		$article->{'uuid'} = &subs::random_string_creator(100);
		$uuid = $article->{'uuid'};
		&subs::db_insert('magazine', $article);
	}
	else {
		&subs::db_update('magazine', $article, { uuid => $uuid });
	}
	if (($status ne 'publish') || ( $timestamp >= $server_time || $warranty <= $server_time )) {
		&paperRoute({ uuid => $article->{'uuid'}, remove => 'yes' });
	}
	elsif ($status eq 'publish') {
		$article->{'art'} = $c->render_to_string(template => 'article', art => $article);
		&paperRoute($article);
	}
	$c->render(json => { uuid => $uuid });
}

# POST /manager/editor/delete
sub action_7226 {
	my $c = shift;
	my $uuid = $c->param('article_uuid');
	my ($db,$database,$sql) = &subs::database_grabber();
	&subs::db_query('delete from magazine where uuid = ?', $uuid);
	$c->render('text' => 'ok');
}

# POST /manager/editor/ai_generate
#
# An AI block in the Editor asks one prompt and fills its space with the answer.
# The prompt is plain text and the answer comes back as plain text; the page
# builds the paragraphs itself, so the model cannot inject markup into the
# article. A model can take a minute, so the call runs in the child and the
# worker stays free. The house's Chat role is asked first; a desk with no Chat
# model falls back to the Guide's role.
sub action_99990 {
	my $c = shift;
	my $prompt = $c->param('prompt');
	$prompt = '' unless defined $prompt && !ref $prompt;
	$prompt =~ s/\A\s+|\s+\z//g;
	$prompt = substr($prompt, 0, 8000);
	if (!length $prompt) {
		$c->render(json => { ok => 0, error => 'Type a prompt for the AI block.' });
		return;
	}
	my ($chat) = &subs::ai_role_models('chatbot_model');
	my ($guide) = &subs::ai_role_models('help_assistant');
	# Neither of the house's writing roles has a model: say so in the words the
	# block itself shows, instead of failing inside the call with a role name.
	if (!((defined $chat && length $chat) || (defined $guide && length $guide))) {
		$c->render(json => { ok => 0, code => 'ai_model_none', error => 'AI Model not selected' });
		return;
	}
	my $role = (defined $chat && length $chat) ? 'chatbot_model' : 'help_assistant';
	my $thinking = eval { &subs::ai_role_thinking_effective($role) } || '';
	my @messages = (
		{ role => 'system', content => 'You are the house\'s writing assistant inside the magazine Editor. Answer the prompt directly as article-ready prose. Do not mention that you are an AI. Use plain paragraphs; no markdown headings or code fences.' },
		{ role => 'user', content => $prompt },
	);
	&subs::render_in_subprocess($c, sub {
		my ($text, $err) = &subs::ai_chat_role($role, \@messages, $thinking);
		return { text => (defined $text ? $text : ''), err => $err };
	}, sub {
		my ($c, $r) = @_;
		$r ||= {};
		if ($r->{'err'} || !length($r->{'text'} // '')) {
			my $err = $r->{'err'} || 'The AI did not answer.';
			if ($err =~ /no \S+ model is set/i) {
				$c->render(json => { ok => 0, code => 'ai_model_none', error => 'AI Model not selected' });
				return;
			}
			$c->render(json => { ok => 0, error => $err });
			return;
		}
		$c->render(json => { ok => 1, text => $r->{'text'}, role => $role });
	});
}

# GET /manager/debrief_grabber
sub action_7767 {
	my $c = shift;
	# a debrief is this browser's own store - personal data. Only an authenticated
	# session gets it back, and only its own ticket's snapshot; anyone at the gate
	# gets nothing.
	unless ($c->session('authentication') eq 'approved' && $c->session('ticket_uuid')) {
		$c->render(json => {});
		return;
	}
	my $ticket_uuid = $c->session('ticket_uuid');
	$c->render(json => &subs::debrief_read($ticket_uuid));
}

# POST /manager/close_all
sub action_7783 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $browser_tab_id = $c->param('browser_tab_id');
	# The bird clears every window in the tab, so its saved tab row must not
	# hand the same windows back on a reload or a new tab. Clear this tab's
	# saved list before fanning the console command out to the other tabs;
	# each of those clears its own row when it runs the same function.
	my $ticket_uuid = $c->session('ticket_uuid');
	if (defined $browser_tab_id && length $browser_tab_id
		&& defined $ticket_uuid && length $ticket_uuid) {
		eval {
			&subs::db_query(
				q{update websockets set windows = ? where app = ? and browser_tab_id = ? and ticket_uuid = ?},
				'', 'tab', $browser_tab_id, $ticket_uuid
			);
		};
	}
	&Websocket::send('server',{ not_me => 1, browser_tab_id => $browser_tab_id, 'console' => 'close_all();', timestamp => $timestamp });
	$c->render('text' => 'closed.');
}

# GET /manager/network
sub action_7845 {
	my $c = shift;
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	# The Controller partial is included, so its sockets must ride the stash
	# rather than a lexical in the parent template.
	my $browser_tab_id = $c->param('browser_tab_id') || '';
	my $websockets = eval { &subs::db_query('select * from websockets where browser_tab_id = ?', $browser_tab_id)->hashes } || [];
	# The management checkbox is drawn from the saved setting, so a page opened
	# after a toggle shows the truth without waiting for the status beat. The
	# domain may not be present on a bare tree; zero is the safe start.
	my $manage_on = eval { &subs::network_config()->{'manage'} } || 0;
	$c->stash('manage_on' => $manage_on);
	# The public-relay state is a house setting the machine that can reach
	# Headscale writes; every device reads it here without a round trip. The
	# chosen regions are kept beside it, and the select's choices come from the
	# map cached on this machine, so drawing the page never waits on the public
	# map. The status route fetches it when the cache is cold.
	my $derp_public = eval { &subs::setting_grabber({ app => 'network', setting => 'derp_public_relay', device => 'all' }) };
	$derp_public = '' unless defined $derp_public;
	my $derp_regions = eval { &subs::setting_grabber({ app => 'network', setting => 'derp_public_regions', device => 'all' }) };
	$derp_regions = eval { &crew::derp_regions_clean($derp_regions) };
	$derp_regions = 'all' unless defined $derp_regions && length $derp_regions;
	my $derp_choices = eval { &crew::derp_region_catalog() } || [];
	$derp_choices = [] unless ref $derp_choices eq 'ARRAY';
	$c->stash('derp_public' => $derp_public);
	$c->stash('derp_regions' => $derp_regions);
	$c->stash('derp_choices' => $derp_choices);
	my $content = $c->render_to_string(template => 'apps/network', websockets => $websockets, derp_public => $derp_public, derp_regions => $derp_regions, derp_choices => $derp_choices);
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'network',
		title => &subs::lang('network'),
		contents => $content
	}, $timestamp);
	$c->render(text => $contents);
}

# GET /manager/controller/snapshot
# The Controller's first paint. The heartbeat saves the last full picture for
# Music, Server and Tab in the house's cache; this hands it back at once, so
# opening the tab does not wait for the next socket beat. The live beat follows
# and replaces it.
sub action_7846 {
	my $c = shift;
	my %beats;
	my $browser_tab_id = $c->param('browser_tab_id') || '';
	if (length $browser_tab_id) {
		# Same digest the beat writes: one cache row per app, per browser tab.
		my $key = 't' . substr(sha1_hex($browser_tab_id), 0, 24);
		foreach my $app ( qw/music server tab/ ) {
			my $snap = &subs::cache_get({ app => 'controller', context => 'beat_' . $app, subcontext => $key });
			$beats{$app} = $snap if ref $snap eq 'HASH';
		}
	}
	$c->render(json => { beats => \%beats });
}

# GET /manager/network/p2p
sub action_7847 {
	my $c = shift;
	unless (&health_allowed($c)) { $c->rendered(403); return; }
	my $zones = $c->param('local') ? [] : (eval { &subs::p2p_network_zones() } || []);
	my $map = eval { &subs::p2p_network_map({ zones => $zones }) };
	$map = { ok => 0, error => 'The P2P map could not be read.' } unless ref $map eq 'HASH';
	$c->render(json => $map);
}

# GET /manager/network/bluetooth/status
sub action_7849 {
	my $c = shift;
	my $answer = eval { &bluetooth_helper(['status']) };
	$answer = { ok => 0, error => 'The Bluetooth status could not be read.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/bluetooth/scan
sub action_7852 {
	my $c = shift;
	my $state = $c->param('state') // '';
	unless ($state =~ /^(?:on|off)$/) {
		$c->render(json => { ok => 0, error => 'Scanning can only be turned on or off.' });
		return;
	}
	my $answer = eval { &bluetooth_helper(['scan', $state]) };
	$answer = { ok => 0, error => 'The scan could not be run.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/bluetooth/action
sub action_7855 {
	my $c = shift;
	my $action = $c->param('action') // '';
	my $answer;
	if ($action eq 'power') {
		my $state = $c->param('state') // '';
		unless ($state =~ /^(?:on|off)$/) {
			$c->render(json => { ok => 0, error => 'The adapter can only be turned on or off.' });
			return;
		}
		$answer = eval { &bluetooth_helper(['power', $state]) };
	}
	else {
		my $address = $c->param('address') // '';
		unless ($action =~ /^(?:pair|connect|disconnect|trust|remove)$/) {
			$c->render(json => { ok => 0, error => 'The Bluetooth action is not valid.' });
			return;
		}
		unless ($address =~ /^[0-9A-Fa-f:]{17}$/) {
			$c->render(json => { ok => 0, error => 'That device address is not valid.' });
			return;
		}
		$answer = eval { &bluetooth_helper([$action, $address]) };
	}
	$answer = { ok => 0, error => 'The Bluetooth request could not be completed.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# GET /manager/network/status
sub action_7857 {
	my $c = shift;
	# The domain's answer already carries the helper's interfaces/wifi/vpn plus
	# the saved config, last application, manager and secret status. One helper
	# read per poll instead of a second status subprocess.
	#
	# Every open window asks for this, and the reading forks two helpers, so it
	# is taken once and shared for a few seconds (see subs::poll_snapshot). A
	# POST under /manager/network drops it, so a change shows at once.
	my $answer = &subs::poll_snapshot({
		name  => 'network_status',
		ttl   => 3,
		build => sub {
			my $read = eval { &subs::network_status() };
			if (ref $read ne 'HASH' || !$read->{'ok'}) {
				$read = eval { &network_helper(['status']) };
			}
			$read = { ok => 0, error => 'The network status could not be read.' } unless ref $read eq 'HASH';
			return $read;
		},
	});
	$answer = { ok => 0, error => 'The network status could not be read.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/wifi_scan
sub action_7863 {
	my $c = shift;
	my $interface = $c->param('interface') // '';
	if (length $interface && $interface !~ /^[A-Za-z0-9_.:-]{1,32}$/) {
		$c->render(json => { ok => 0, error => 'That interface name is not valid.' });
		return;
	}
	my $answer = eval { &network_helper(['wifi_scan', $interface]) };
	$answer = { ok => 0, error => 'The scan could not be run.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/manage
#
# The master switch over the stack. On takes the machine's networking into
# JawnOS's hands; off stores the setting and leaves the system in charge.
sub action_7865 {
	my $c = shift;
	my $manage = ($c->param('manage') || '') =~ /^(?:1|yes|on|true)$/i ? 1 : 0;
	my $result = eval { &subs::network_manage_set($manage) };
	$c->render(json => $result || { ok => 0, error => 'The setting could not be saved.' });
}

# POST /manager/network/profile
#
# The saved address and DNS for one network, keyed by interface and network.
# The watch and "Apply now" read it; a connect saves it as it goes.
#
# kind=default edits the block that every network without a profile of its own
# follows, so the panel can offer one row for the whole machine.
sub action_7867 {
	my $c = shift;
	my $kind = $c->param('kind') // '';
	my $result = eval {
		lc($kind) eq 'default'
			? &subs::network_default_set(
				$c->param('method'),
				$c->param('address'),
				$c->param('prefix'),
				$c->param('gateway'),
				$c->param('dns'),
			)
			: &subs::network_profile_set(
				$kind,
				$c->param('key'),
				$c->param('interface'),
				$c->param('method'),
				$c->param('address'),
				$c->param('prefix'),
				$c->param('gateway'),
				$c->param('dns'),
			);
	};
	$c->render(json => $result || { ok => 0, error => 'The profile could not be saved.' });
}

# POST /manager/network/profile/remove
sub action_7869 {
	my $c = shift;
	my $result = eval {
		&subs::network_profile_delete(
			$c->param('kind'),
			$c->param('key'),
			$c->param('interface'),
		);
	};
	$c->render(json => $result || { ok => 0, error => 'The profile could not be removed.' });
}

# Resolve a spoken network name ("office wifi") to the saved profile's kind and
# key. The profile map is keyed by kind:SSID (or kind:interface), so compare the
# words against the key, the SSID and the interface, ignoring case and
# punctuation. An exact name wins over a substring; nothing else is guessed.
sub _network_profile_named($want) {
	my $needle = &subs::unformat_name($want // '');
	return ('', '') unless length $needle;
	# A person says "office wifi"; the saved profile is named "office". Drop the
	# words that name the kind of network rather than the place.
	my %generic = map { $_ => 1 } qw(wifi wi_fi wireless network saved the my our this that);
	my @tokens = grep { length && !$generic{$_} } split /_+/, $needle;
	@tokens = ($needle) unless @tokens;
	my $config = eval { &subs::network_config() } || {};
	my $profiles = ref $config->{'profiles'} eq 'HASH' ? $config->{'profiles'} : {};
	my @matches;
	foreach my $profile_key ( sort keys %{$profiles} ) {
		my $stored = $profiles->{$profile_key};
		next unless ref $stored eq 'HASH';
		my $key = $stored->{'key'} // '';
		my $ssid = $stored->{'ssid'} // ($key =~ /^wifi:(.*)$/s ? $1 : '');
		my $interface = $stored->{'interface'} // ($key =~ /^ethernet:(.*)$/ ? $1 : '');
		my @names = grep { length } ($key, $ssid, $interface,
			($key =~ /^[a-z]+:(.*)$/s ? $1 : ''));
		my $hit = 0;
		foreach my $candidate ( @names ) {
			my $shape = &subs::unformat_name($candidate);
			next unless length $shape;
			if ($shape eq $needle) { $hit = 1; last; }
			my $all = 1;
			foreach my $token ( @tokens ) {
				$all = 0 unless index($shape, $token) >= 0;
			}
			if ($all) { $hit = 1; last; }
		}
		push @matches, $stored if $hit;
	}
	return ('', '') unless @matches;
	my ($exact) = grep {
		my $k = $_->{'key'} // '';
		my $s = $_->{'ssid'} // ($k =~ /^wifi:(.*)$/s ? $1 : '');
		&subs::unformat_name($k) eq $needle || &subs::unformat_name($s) eq $needle;
	} @matches;
	my $pick = $exact || $matches[0];
	my $kind = $pick->{'kind'} // '';
	$kind = $1 if !length $kind && ($pick->{'key'} // '') =~ /^([a-z]+):/;
	return ($kind, $pick->{'key'} // '');
}

# POST /manager/network/apply
#
# "Apply now" applies the live network's effective profile. A kind and key
# name one saved profile instead, so a person can configure a wired interface
# while a different network is the one carrying the machine.
sub action_7871 {
	my $c = shift;
	my $kind = $c->param('kind') // '';
	my $key = $c->param('key') // '';
	my $name = $c->param('name') // '';
	# A spoken turn names the saved network; the profile holds its kind and key,
	# so the controller supplies them and the person never says a passphrase.
	if (!length $kind && !length $key && length $name) {
		my ($found_kind, $found_key) = &_network_profile_named($name);
		unless (length $found_key) {
			$c->render(json => { ok => 0, error => 'I could not find a saved network named ' . $name . '.' });
			return;
		}
		$kind = $found_kind;
		$key = $found_key;
	}
	my $result = eval {
		length($kind)
			? &subs::network_apply_saved($kind, $key)
			: &subs::network_apply_current();
	};
	$c->render(json => $result || { ok => 0, error => 'The saved network could not be applied.' });
}

# POST /manager/network/wifi_connect
sub action_7874 {
	my $c = shift;
	my $interface = $c->param('interface') // '';
	my $ssid = $c->param('ssid') // '';
	my $passphrase = $c->param('passphrase') // '';
	my $method = lc($c->param('method') // '');
	$method = 'dhcp' unless length $method;
	my $address = $c->param('address') // '';
	my $prefix = $c->param('prefix') // '';
	my $gateway = $c->param('gateway') // '';
	my $dns = $c->param('dns') // '';
	foreach my $value ($address, $prefix, $gateway, $dns) {
		$value =~ s/^\s+|\s+$//g;
	}
	my $error;
	$error = 'That interface name is not valid.' unless $interface =~ /^[A-Za-z0-9_.:-]{1,32}$/;
	$error = 'That network name is not valid.'
		unless $error || (length $ssid && length($ssid) <= 32 && $ssid !~ /[\x00-\x1f\x7f]/);
	$error = 'The passphrase must be 8 to 63 printable characters, or 64 hexadecimal digits.'
		if !$error && length $passphrase
			&& !($passphrase =~ /^[\x20-\x7e]{8,63}$/ || $passphrase =~ /^[0-9A-Fa-f]{64}$/);
	$error = 'The addressing method is DHCP or static.'
		unless $error || $method =~ /^(?:dhcp|static)$/;
	if (!$error && $method eq 'static') {
		$error = 'The address is not a valid IPv4 address.'
			unless $address =~ /^(?:\d{1,3}\.){3}\d{1,3}$/
				&& !grep { $_ > 255 } split /\./, $address;
		$error = 'The prefix length must be 1 to 32.'
			unless $error || ($prefix =~ /^\d{1,2}$/ && $prefix >= 1 && $prefix <= 32);
		$error = 'The gateway is not a valid IPv4 address.'
			if !$error && length $gateway
				&& !($gateway =~ /^(?:\d{1,3}\.){3}\d{1,3}$/
					&& !grep { $_ > 255 } split /\./, $gateway);
	}
	if (!$error && length $dns) {
		require Socket;
		my @servers = grep { length } split /[,\s]+/, $dns;
		$error = 'At most four DNS servers can be given.' if @servers > 4;
		unless ($error) {
			foreach my $server (@servers) {
				my $ipv4 = eval { Socket::inet_pton(Socket::AF_INET(), $server) };
				my $ipv6 = $ipv4 ? 1 : eval { Socket::inet_pton(Socket::AF_INET6(), $server) };
				unless ($ipv4 || $ipv6) {
					$error = 'The DNS server is not a valid address.';
					last;
				}
			}
		}
	}
	if ($error) {
		$c->render(json => { ok => 0, error => $error });
		return;
	}
	# Which credential the helper keeps: managed means JawnOS stores it encrypted;
	# unmanaged leaves it with the network stack. A scanned open network sends
	# secure=0 and needs no stored secret. A saved row leaves secure unset, so an
	# empty passphrase tries the keyring first; the helper falls back to the stack
	# when there is no stored key.
	my $manage = eval { &subs::network_config()->{'manage'} } ? 1 : 0;
	my $secure = ($c->param('secure') // '1') =~ /^(?:1|yes|on|true)$/i ? 1 : 0;
	my $mode;
	if (length $passphrase) { $mode = $manage ? 'store' : 'none'; }
	elsif ($manage && $secure) { $mode = 'use'; }
	else { $mode = 'none'; }
	my $answer = eval { &network_helper(
		['wifi_connect', $interface, $ssid, $method, $address, $prefix, $gateway, $dns, $mode], $passphrase) };
	$answer = { ok => 0, error => 'The connection could not be attempted.' } unless ref $answer eq 'HASH';
	# When JawnOS owns the stack the profile is saved here too, so the watch can
	# reapply this address and DNS after a boot or a resume.
	if ($answer->{'ok'}) {
		eval { &subs::network_profile_set('wifi', $ssid, $interface, $method, $address, $prefix, $gateway, $dns) };
	}
	$c->render(json => $answer);
}

# POST /manager/network/wifi_disconnect
sub action_7894 {
	my $c = shift;
	my $forget = $c->param('forget') // '';
	my $answer;
	if ($forget eq '1') {
		my $ssid = $c->param('ssid') // '';
		unless (length $ssid && length($ssid) <= 32 && $ssid !~ /[\x00-\x1f\x7f]/) {
			$c->render(json => { ok => 0, error => 'That network name is not valid.' });
			return;
		}
		$answer = eval { &network_helper(['wifi_forget', $ssid]) };
	}
	else {
		my $interface = $c->param('interface') // '';
		unless ($interface =~ /^[A-Za-z0-9_.:-]{1,32}$/) {
			$c->render(json => { ok => 0, error => 'That interface name is not valid.' });
			return;
		}
		$answer = eval { &network_helper(['wifi_disconnect', $interface]) };
	}
	$answer = { ok => 0, error => 'The request could not be completed.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/radio
sub action_7917 {
	my $c = shift;
	my $state = $c->param('state') // '';
	unless ($state =~ /^(?:on|off)$/) {
		$c->render(json => { ok => 0, error => 'The radio can only be turned on or off.' });
		return;
	}
	my $answer = eval { &network_helper(['radio', $state]) };
	$answer = { ok => 0, error => 'The radio could not be changed.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/interface
sub action_7928 {
	my $c = shift;
	my $action = $c->param('action') // '';
	my $name = $c->param('name') // '';
	unless ($action =~ /^(?:up|down)$/ && $name =~ /^[A-Za-z0-9_.:-]{1,32}$/) {
		$c->render(json => { ok => 0, error => 'The interface action is not valid.' });
		return;
	}
	my $answer = eval { &network_helper(['interface', $action, $name]) };
	$answer = { ok => 0, error => 'The interface could not be changed.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/vpn
sub action_7940 {
	my $c = shift;
	my $action = $c->param('action') // '';
	my $answer;
	if ($action eq 'tailscale_up' || $action eq 'tailscale_down') {
		$answer = eval { &network_helper(['vpn_tailscale', $action eq 'tailscale_up' ? 'up' : 'down']) };
	}
	elsif ($action eq 'vpn_start' || $action eq 'vpn_stop') {
		my $kind = $c->param('kind') // '';
		my $name = $c->param('name') // '';
		unless ($kind =~ /^(?:wg|openvpn)$/ && $name =~ /^[A-Za-z0-9_=+.-]{1,64}$/) {
			$c->render(json => { ok => 0, error => 'The VPN configuration is not valid.' });
			return;
		}
		$answer = eval { &network_helper(['vpn_unit', $action eq 'vpn_start' ? 'start' : 'stop', $kind, $name]) };
	}
	else {
		$c->render(json => { ok => 0, error => 'The VPN action is not valid.' });
		return;
	}
	$answer = { ok => 0, error => 'The VPN request could not be completed.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# GET /manager/network/public_ip
#
# This machine's own globally routable address, read from its interfaces: no
# outbound request and nothing to cache. A machine behind NAT has none, and
# says so rather than guessing at the router's address.
sub action_7943 {
	my $c = shift;
	my $answer = eval { &network_helper(['public_ip']) };
	$answer = { ok => 0, error => 'The public address could not be read.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/network/public_ip_lookup
#
# The outward address behind NAT can only be learned from outside, so this is a
# separate, explicit request (the panel's Look up button) and the answer is
# cached for ten minutes. A failure is not cached, so a later press retries.
sub action_7944 {
	my $c = shift;
	my $cached = eval { &subs::cache_get({ app => 'network', context => 'public_ip_lookup' }) };
	if (ref $cached eq 'HASH' && $cached->{'ok'} && ($cached->{'at'} || 0) > &subs::rightNow() - 600000) {
		$c->render(json => $cached);
		return;
	}
	my $answer = eval { &network_helper(['public_ip_lookup']) };
	$answer = { ok => 0, error => 'The public address could not be read.' } unless ref $answer eq 'HASH';
	if ($answer->{'ok'}) {
		$answer->{'at'} = &subs::rightNow();
		eval { &subs::cache_set({ app => 'network', context => 'public_ip_lookup', warranty => '-15m' }, $answer) };
	}
	$c->render(json => $answer);
}

# GET /manager/network/derp_public
#
# The public (Tailscale-hosted) DERP relay, as the house last set it, with the
# chosen regions and the regions the public map offers. The value is a house
# setting written by whichever machine can reach Headscale, so every device
# shows the same state without a round trip. The choices are cached; a cold
# cache is filled here, on the one request that can afford the fetch.
sub action_7946 {
	my $c = shift;
	my $state = eval { &subs::setting_grabber({ app => 'network', setting => 'derp_public_relay', device => 'all' }) };
	my $regions = eval { &subs::setting_grabber({ app => 'network', setting => 'derp_public_regions', device => 'all' }) };
	$regions = eval { &crew::derp_regions_clean($regions) };
	$regions = 'all' unless defined $regions && length $regions;
	my $choices = eval { &crew::derp_region_catalog({ fetch => 1 }) } || [];
	$choices = [] unless ref $choices eq 'ARRAY';
	$c->render(json => {
		ok      => 1,
		public  => (($state // '') eq 'on' ? 1 : (($state // '') eq 'off' ? 0 : undef)),
		regions => $regions,
		choices => $choices,
	});
}

# POST /manager/network/derp_public
#
# Turn the public relay on or off. The work is a Crew job, so the machine that
# can reach Headscale runs it: pressed on a device that cannot, the job is
# placed on the peer that advertises the `headscale` ability.
sub action_7947 {
	my $c = shift;
	my $state = $c->param('state') // '';
	my $regions = &crew::derp_regions_clean($c->param('regions'));
	unless ($state =~ /^(?:on|off)$/) {
		$c->render(json => { ok => 0, error => 'The public relay can only be turned on or off.' });
		return;
	}
	unless (defined $regions) {
		$c->render(json => { ok => 0, error => 'The chosen regions must be all or a list of region ids.' });
		return;
	}
	# The apply edits a config and restarts Headscale, so it runs in a child and
	# cannot hold this worker's event loop.
	&subs::render_in_subprocess($c, sub {
		return &crew::dispatch('derp.public', { state => $state, regions => $regions });
	}, sub {
		my ($c, $outcome) = @_;
		my $answer = { ok => 0, error => 'The public relay could not be changed.' };
		if (ref $outcome eq 'HASH' && $outcome->{'ok'} && ref $outcome->{'result'} eq 'HASH') {
			$answer = $outcome->{'result'};
		}
		elsif (ref $outcome eq 'HASH' && ($outcome->{'error'} // '') ne '') {
			$answer = { ok => 0, error => $outcome->{'error'} };
		}
		$c->render(json => $answer);
	});
}

# GET /manager/time_jump
sub action_7994 {
	my $c = shift;
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	my $filter = $c->param('filter');
	my $type = $c->param('type');
	my $app = $c->param('app');
	my $query;
	my $date = localtime( time() )->strftime('%a %B %d %Y %I:%M%P');
	# cast: the column is text, so a plain < compares lexicographically and finds
	# nothing once the view is before 1970 (a negative timestamp)
	# The walkman steps to the app's previous or next record, so the pivot is
	# that record's own timestamp. The old code used the view's span as a margin
	# (a span before for prev, two spans after for next), which skipped the
	# adjacent record and landed on the one after next.
	if ($type eq 'prev') {
		if ($filter ne 'all') {
			$query = &subs::db_query('select timestamp from appointments where app=? and type=? and cast(timestamp as integer) < ? order by cast(timestamp as integer) DESC LIMIT 1',
				$app,$filter,$timestamp);
		}
		else {
			$query = &subs::db_query('select timestamp from appointments where app=? and cast(timestamp as integer) < ? order by cast(timestamp as integer) DESC LIMIT 1',
				$app,$timestamp);
		}
	}
	elsif ($type eq 'next') {
		if ($filter ne 'all') {
			$query = &subs::db_query('select timestamp from appointments where app=? and type=? and cast(timestamp as integer) > ? order by cast(timestamp as integer) ASC LIMIT 1',
				$app,$filter,$timestamp);
		}
		else {
			$query = &subs::db_query('select timestamp from appointments where app=? and cast(timestamp as integer) > ? order by cast(timestamp as integer) ASC LIMIT 1',
				$app,$timestamp);
		}
	}

	my $res = $query->hashes;

	unless (defined $res->[0] && defined $res->[0]->{'timestamp'}) {
		$query = &subs::db_query('select timestamp from appointments where app=? and cast(timestamp as integer) = ? order by cast(timestamp as integer) ASC LIMIT 1',
			$app,$timestamp);
		$res = $query->hashes;
	}

	$date = &subs::iso_local($res->[0]->{'timestamp'}) if defined $res->[0] && defined $res->[0]->{'timestamp'};

	$c->render(json => { date => $date, sent_timestamp => $timestamp, new_timestamp => (defined $res->[0] ? $res->[0]->{'timestamp'} : undef) });

}

# POST /manager/pay/setting
sub action_8094 {
	my $c = shift;
	my $name = $c->param('setting') || '';
	unless (pay_setting_allowed($name)) {
		return $c->render(json => { ok => 0, error => 'that setting is not part of Pay' });
	}
	my $value = $c->param('value');
	$value = '' unless defined $value;
	if ($name eq 'interac_currency') {
		$value = uc($value);
		$value = 'CAD' unless $value =~ /^[A-Z]{3}$/;
	}
	if ($name eq 'base_url' && length $value) {
		$value =~ s{/+$}{};
		unless ($value =~ m{^https?://}i) {
			return $c->render(json => { ok => 0, error => 'the public address must start with http:// or https://' });
		}
	}
	my $sealed = 0;
	if (grep { $_ eq $name } &subs::pay_secret_names()) {
		if (length $value) {
			my $s = eval { &subs::note_encrypter(&subs::suds_grabber(), $value) };
			return $c->render(json => { ok => 0, error => 'the vault is locked, so the value cannot be sealed' }) unless defined $s && length $s;
			$value = $s;
			$sealed = 1;
		}
	}
	&subs::setting_setter({
		app => 'pay', setting => $name, value => $value,
		device => 'all', timestamp => $c->param('timestamp'),
	});
	$c->render(json => { ok => 1, setting => $name, sealed => $sealed });
}

# POST /manager/pay/test
sub action_8127 {
	my $c = shift;
	$c->render(json => &subs::pay_test_provider($c->param('provider') || ''));
}

# POST /manager/pay/interac/scan
sub action_8131 {
	my $c = shift;
	$c->render(json => &subs::pay_interac_scan());
}

# POST /manager/pay/interac/record
sub action_8135 {
	my $c = shift;
	$c->render(json => &subs::pay_interac_record($c->param('id') || '', $c->param('uuid') || '', $c->session('name') || ''));
}

# POST /manager/pay/interac/ignore
sub action_8139 {
	my $c = shift;
	$c->render(json => &subs::pay_interac_ignore($c->param('id') || ''));
}

# POST /manager/pay/interac/token
sub action_8143 {
	my $c = shift;
	my $token = &subs::random_string_creator(40);
	my $sealed = eval { &subs::note_encrypter(&subs::suds_grabber(), $token) };
	unless (defined $sealed && length $sealed) {
		return $c->render(json => { ok => 0, error => 'the vault is locked, so the token cannot be sealed' });
	}
	&subs::setting_setter({
		app => 'pay', setting => 'interac_hook_token',
		value => $sealed, device => 'all',
	});
	$c->render(json => { ok => 1 });
}

# GET /manager/webauthn/list
sub action_8965 {
	my $c = shift;
	return $c->render(json => { ok => 0, error => 'not signed in' }) unless ($c->session('authentication') || '') eq 'approved';
	my $p = &webauthn_person($c);
	my @out = map {
		{
			id          => $_->{'id'},
			name        => $_->{'name'} || 'Passkey',
			person_uuid => $_->{'person_uuid'} || '',
			person_name => $_->{'person_name'} || '',
			created     => $_->{'created'} || 0,
			last_used   => $_->{'last_used'} || 0,
			mine        => ($p && ($_->{'person_uuid'} || '') eq $p->{'uuid'}) ? 1 : 0,
		}
	} @{ &webauthn::credentials() };
	$c->render(json => {
		ok          => 1,
		rp          => &webauthn::rp_id(),
		person      => ($p ? { uuid => $p->{'uuid'}, name => $p->{'name'} } : undef),
		credentials => \@out,
	});
}

# POST /manager/webauthn/register/begin
sub action_8987 {
	my $c = shift;
	return $c->render(json => { ok => 0, error => 'not signed in' }) unless ($c->session('authentication') || '') eq 'approved';
	return $c->render(json => { ok => 0, error => 'confirm with your fingerprint first', need_biometric => 1 }) unless &security_action_open($c);
	my $p = &webauthn_person($c);
	return $c->render(json => { ok => 0, error => 'this device is not assigned to a person yet - assign it in Security -> People first' }) unless $p;
	my $rp = &webauthn::rp_id();
	return $c->render(json => { ok => 0, error => 'set the house domain first (Configure -> Plat -> DNS)' }) unless length $rp;
	my $challenge = &webauthn::challenge_put('register', { person_uuid => $p->{'uuid'} });
	my @exclude = map { { type => 'public-key', id => $_->{'id'}, transports => [ qw(usb nfc ble) ] } }
		grep { ($_->{'person_uuid'} || '') eq $p->{'uuid'} } @{ &webauthn::credentials() };
	$c->render(json => {
		ok => 1,
		publicKey => {
			rp => { name => 'JawnOS', id => $rp },
			user => { id => &webauthn::user_handle($p->{'uuid'}), name => $p->{'name'}, displayName => $p->{'name'} },
			challenge => $challenge,
			pubKeyCredParams => [ { type => 'public-key', alg => -7 }, { type => 'public-key', alg => -8 } ],
			timeout => 300000,
			attestation => 'none',
			authenticatorSelection => { authenticatorAttachment => 'cross-platform', residentKey => 'preferred', userVerification => 'preferred' },
			excludeCredentials => \@exclude,
		},
	});
}

# POST /manager/webauthn/register/finish
sub action_9012 {
	my $c = shift;
	return $c->render(json => { ok => 0, error => 'not signed in' }) unless ($c->session('authentication') || '') eq 'approved';
	return $c->render(json => { ok => 0, error => 'confirm with your fingerprint first', need_biometric => 1 }) unless &security_action_open($c);
	my $p = &webauthn_person($c);
	return $c->render(json => { ok => 0, error => 'no person' }) unless $p;
	my $cd = $c->param('client_data') || '';
	my $jd = eval { decode_json(&webauthn::b64u_decode($cd)) } || {};
	my $challenge = $jd->{'challenge'} || '';
	my $payload = &webauthn::challenge_take('register', $challenge);
	return $c->render(json => { ok => 0, error => 'the challenge expired - try again' }) unless $payload && ($payload->{'person_uuid'} || '') eq $p->{'uuid'};
	my ($reg, $err) = &webauthn::verify_registration($cd, $c->param('attestation'), $challenge, &webauthn::origin_of($c));
	return $c->render(json => { ok => 0, error => $err }) unless $reg;
	my $transports = $c->param('transports') || '';
	return $c->render(json => { ok => 0, error => 'that was this device\'s own reader or a phone, not a security key - plug in a USB key and try again' })
		if &webauthn::platform_transport_only($transports);
	my $name = $c->param('name') || 'Passkey';
	$name =~ s/^\s+|\s+$//g;
	$name = 'Passkey' unless length $name;
	$name = substr($name, 0, 60);
	my $list = &webauthn::credentials();
	@{$list} = grep { ($_->{'id'} || '') ne $reg->{'id'} } @{$list};
	push @{$list}, {
		id          => $reg->{'id'},
		key         => $reg->{'key'},
		person_uuid => $p->{'uuid'},
		person_name => $p->{'name'},
		name        => $name,
		sign_count  => $reg->{'sign_count'},
		aaguid      => $reg->{'aaguid'},
		transports  => $transports,
		created     => &subs::rightNow(),
		last_used   => 0,
	};
	&webauthn::credentials_store($list);
	$log->info('webauthn: registered a passkey for ' . $p->{'name'} . ' (' . $reg->{'id'} . ')');
	$c->render(json => { ok => 1, id => $reg->{'id'} });
}

# POST /manager/webauthn/remove
sub action_9050 {
	my $c = shift;
	return $c->render(json => { ok => 0, error => 'not signed in' }) unless ($c->session('authentication') || '') eq 'approved';
	return $c->render(json => { ok => 0, error => 'confirm with your fingerprint first', need_biometric => 1 }) unless &security_action_open($c);
	my $p = &webauthn_person($c);
	my $id = $c->param('id') || '';
	return $c->render(json => { ok => 0, error => 'no person' }) unless $p;
	my $list = &webauthn::credentials();
	my ($cred) = grep { ($_->{'id'} || '') eq $id } @{$list};
	return $c->render(json => { ok => 0, error => 'no such passkey' }) unless $cred;
	return $c->render(json => { ok => 0, error => 'that passkey belongs to someone else' }) unless ($cred->{'person_uuid'} || '') eq $p->{'uuid'};
	@{$list} = grep { ($_->{'id'} || '') ne $id } @{$list};
	&webauthn::credentials_store($list);
	$log->info('webauthn: removed a passkey for ' . $p->{'name'});
	$c->render(json => { ok => 1 });
}

# ---- enrollment in a real browser ----------------------------------------
# The installed app lives on 127.0.0.1, which no authenticator accepts as an
# origin. This mints a five-minute, single-use link that a browser opens on the
# house name; the page makes the credential and the link is spent.
# POST /manager/webauthn/enroll_link
sub action_9070 {
	my $c = shift;
	return $c->render(json => { ok => 0, error => 'not signed in' }) unless ($c->session('authentication') || '') eq 'approved';
	my $p = &webauthn_person($c);
	return $c->render(json => { ok => 0, error => 'this device is not assigned to a person yet' }) unless $p;
	my $host = &subs::public_origin_host();
	return $c->render(json => { ok => 0, error => 'set the house domain and this machine\'s name first' }) unless length $host;
	my $token = &webauthn::enroll_new({
		person_uuid => $p->{'uuid'},
		name        => $p->{'name'},
		device_uuid => ($c->session('app_device') || $c->session('device_uuid') || ''),
	});
	my $base = &webauthn::house_link_base($c);
	$c->render(json => {
		ok      => 1,
		url     => $base . '/passkey?t=' . $token,
		expires => 300,
	});
}

# POST /manager/webauthn/login/begin
sub action_9172 {
	my $c = shift;
	my $rp = &webauthn::rp_id();
	my @keys = grep { !&webauthn::platform_transport_only($_->{'transports'}) } @{ &webauthn::credentials() };
	return $c->render(json => { ok => 0, error => 'no passkeys on this house' }) unless length $rp && scalar @keys;
	my $challenge = &webauthn::challenge_put('login', {});
	my @allow = map { { type => 'public-key', id => $_->{'id'}, transports => [ qw(usb nfc ble) ] } } @keys;
	$c->render(json => {
		ok => 1,
		publicKey => {
			challenge => $challenge,
			rpId => $rp,
			timeout => 300000,
			userVerification => 'preferred',
			allowCredentials => \@allow,
		},
	});
}

# POST /manager/webauthn/login/finish
sub action_9190 {
	my $c = shift;
	my $ip = $c->tx->remote_address || '?';
	my $fails = &subs::db_query('select count(*) as n from cache where context = ? and uuid like ? and server_time > ?', 'webauthn_fail', $ip . ':%', &subs::rightNow() - 300000)->hash->{'n'} || 0;
	return $c->render(json => { ok => 0, error => 'too many attempts - wait five minutes' }) if $fails >= 10;
	my $id = $c->param('id') || '';
	my $cred = &webauthn::credential_by_id($id);
	if (!$cred) { &subs::db_insert('cache', { uuid => $ip . ':' . &subs::random_string_creator(12), context => 'webauthn_fail', app => '__president', server_time => &subs::rightNow(), timestamp => &subs::rightNow() }); return $c->render(json => { ok => 0, error => 'no such passkey' }); }
	my $cd = $c->param('client_data') || '';
	my $jd = eval { decode_json(&webauthn::b64u_decode($cd)) } || {};
	my $challenge = $jd->{'challenge'} || '';
	my $payload = &webauthn::challenge_take('login', $challenge);
	return $c->render(json => { ok => 0, error => 'the challenge expired - try again' }) unless $payload;
	my ($res, $err) = &webauthn::verify_assertion($cred, $cd, $c->param('auth_data'), $c->param('signature'), $challenge, &webauthn::origin_of($c));
	if (!$res) {
		&subs::db_insert('cache', { uuid => $ip . ':' . &subs::random_string_creator(12), context => 'webauthn_fail', app => '__president', server_time => &subs::rightNow(), timestamp => &subs::rightNow() });
		$log->info('webauthn: login refused for ' . $id . ' from ' . $ip . ': ' . $err);
		return $c->render(json => { ok => 0, error => $err });
	}
	my $list = &webauthn::credentials();
	foreach my $row ( @{$list} ) {
		next unless ($row->{'id'} || '') eq $id;
		$row->{'sign_count'} = $res->{'sign_count'};
		$row->{'last_used'} = &subs::rightNow();
	}
	&webauthn::credentials_store($list);
	my $p = &subs::db_select('people', undef, { uuid => $cred->{'person_uuid'}, status => 'active' })->hash;
	my $now = &subs::rightNow();
	my ($db, $database) = &subs::database_grabber();
	my $warranty = &subs::ago_calc(&subs::setting_grabber({ app => 'me', setting => 'login_warranty' }) || '-12h', $now);
	my $warranty_span = $warranty - $now;
	$c->session(authentication => 'approved');
	$c->session(webauthn => 1);
	$c->session(source => 'webauthn');
	$c->session(bootstrap => undef);
	$c->session(person_uuid => $cred->{'person_uuid'});
	$c->session(name => ($p ? $p->{'name'} : $cred->{'person_name'}));
	$c->session(privilege => ($p && $p->{'privilege'}) ? $p->{'privilege'} : 'guest');
	$c->session(warranty => $warranty);
	$c->session(warranty_span => ($warranty_span > 0 ? $warranty_span : undef));
	$c->session(server_time => $now);
	$c->session(string => &subs::random_string_creator());
	$c->session(database => $database) if $database;
	my $suds = eval { &subs::suds_grabber() };
	$c->session(suds_id => &subs::suds_id($suds)) if $suds;
	$c->session('app' => undef);
	$c->session('app_device' => undef);
	&subs::db_query('delete from cache where context = ? and uuid like ?', 'webauthn_fail', $ip . ':%');
	$log->info('webauthn: login for ' . ($p ? $p->{'name'} : $cred->{'person_name'} || '?') . ' from ' . $ip . ' clone=' . ($res->{'clone'} ? 1 : 0));
	$c->render(json => { ok => 1, redirect => '/manager', person => ($p ? $p->{'name'} : $cred->{'person_name'}), clone => ($res->{'clone'} ? 1 : 0) });
}

# Issue or renew from the panel. Local only and signatorial-gated: the run
# writes DNS records and restarts the tree when the certificate changes.
# POST /manager/tls/issue
sub action_9241 {
	my $c = shift;
	my $sig = $c->param('signatorial') || '';
	return $c->render(json => { ok => 0, error => 'not authorised' }) unless length $sig && $sig eq &subs::signatorial_designer();
	my $ip = $c->tx->remote_address || '';
	return $c->render(json => { ok => 0, error => 'local only' }) unless $ip eq '127.0.0.1' || $ip eq '::1' || $ip eq '::ffff:127.0.0.1';
	&tls::tls_status_write({ at => POSIX::strftime('%Y-%m-%d %H:%M', localtime), ok => 0, message => 'issuing' });
	&subs::subprocessor(sub {
		system($^X, 'scripts/tls_issue.pl', '--renew');
	}, { name => 'tls issue' });
	$c->render(json => { ok => 1 });
}

# GET /manager/tls/status
sub action_9253 {
	my $c = shift;
	$c->render(json => &tls::tls_status_read());
}

# A pinned key is required: a known signatorial is not secret, so a stranger
# could otherwise claim it and receive or replace the tree on first contact.
# GET /manager/rsync_pack
sub action_9711 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $tar = &code_sync_tar(&subs::home('~/'));
	$c->res->headers->content_type('application/x-gtar');
	$c->render(data => $tar);
}

# POST /manager/rsync_unpack
sub action_9720 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	my $body = $c->req->body;
	$body = $body->slurp if ref $body;
	my $limit = 256 * 1024 * 1024;
	unless (defined $body && length($body) && length($body) <= $limit) {
		$c->rendered(length($body // '') > $limit ? 413 : 400);
		return;
	}
	my $home = &subs::home('~/');
	my $tmp = &subs::home('~/.president/rsync_recv_' . &subs::random_string_creator(8) . '.tgz');
	write_file($tmp, $body);
	my $ok = &code_sync_unpack($tmp, $home);
	unlink $tmp;
	unless ($ok) { $c->rendered(400); return; }
	$c->render(text => 'unpacked ' . length($body));
}

# The peer half of the DB backup: serve an encrypted archive by path, so the
# backup can ride http instead of sshpass+rsync. Authorized by the caller's
# signatorial; only *.enc files are ever served.
# GET /manager/backup_serve
sub action_9743 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) { $c->rendered(403); return; }
	&subs::sync_pull_touch();
	my $path = &subs::home($c->param('file') || '');
	my @roots = grep { defined && length } (&subs::backups_dir(), &subs::home('~/.president'));
	my $within = grep { &subs::path_is_within($path, $_) } @roots;
	unless ($within && $path =~ /\.enc$/ && -f $path) { $c->rendered(404); return; }
	# A remote backup's archive is a one-shot temp under ~/.president, made for
	# this pull; delete it once the body is on the wire rather than leave it for
	# the next boot's ~/.president wipe. Durable backups live beside the database
	# and are never touched here.
	# A puller that has been through the async build fetches the archive in
	# ranges, so a dropped tunnel resumes at the byte it reached instead of
	# starting the whole snapshot again. Only the full (non-range) reply deletes
	# the one-shot temp; a ranged reply leaves it for the confirm or the boot
	# wipe.
	my $size = -s $path;
	$c->res->headers->accept_ranges('bytes');
	my $range = $c->req->headers->range || '';
	if ($range && $range =~ /^bytes=(\d*)-(\d*)$/) {
		my ($start, $end) = ($1, $2);
		$start = 0 if $start eq '';
		$end = $size - 1 if $end eq '';
		if ($start > $end || $start >= $size || $end >= $size) {
			$c->res->headers->content_range("bytes */$size");
			$c->rendered(416);
			return;
		}
		my $len = $end - $start + 1;
		my $buf = '';
		if (open my $fh, '<:raw', $path) {
			sysseek($fh, $start, 0);
			sysread($fh, $buf, $len);
			close $fh;
		}
		$c->res->headers->content_type('application/octet-stream');
		$c->res->headers->content_range("bytes $start-$end/$size");
		$c->res->headers->content_length(length $buf);
		$c->res->body($buf);
		$c->rendered(206);
		return;
	}
	if ($path =~ m{/\.president/}) {
		$c->on(finish => sub { unlink $path; });
	}
	$c->res->headers->content_type('application/octet-stream');
	$c->res->headers->content_length($size);
	$c->res->content->asset(Mojo::Asset::File->new(path => $path));
	$c->rendered(200);
}

# GET /manager/debrief
sub action_9001 {
	my $c = shift;
	# The debrief is this browser's own store - personal data. The gate and the
	# ticket are the same pair the old grabber checked.
	unless ($c->session('authentication') eq 'approved' && $c->session('ticket_uuid')) {
		$c->render(json => {});
		return;
	}
	$c->render(json => &subs::debrief_read($c->session('ticket_uuid')));
}

# POST /manager/debrief
sub action_9002 {
	my $c = shift;
	unless ($c->session('authentication') eq 'approved' && $c->session('ticket_uuid')) {
		$c->render(json => { saved => 0 });
		return;
	}
	my $debrief = $c->param('debriefer');
	my $saved = &subs::debrief_store($c->session('ticket_uuid'), $debrief);
	# The citizen's audit copy is the old heartbeat's second write, kept here
	# so the save has one home.
	if ($saved && $c->session('privilege') eq 'citizen') {
		my $hostname = `hostname`;
		chomp $hostname;
		&subs::setting_setter({ app => '__DEBRIEFING__', setting => $hostname, value => $debrief });
	}
	$c->render(json => { saved => $saved ? 1 : 0 });
}

our %remote_relay;

# The agent's pass is a bearer URL: the agent presents it directly at the room
# socket, where it is verified but never spent. It must therefore not outlive
# the handshake, so it gets its own short life, well inside the room and the
# viewer grant. Every caller that mints or stores the pass uses this one value.
our $REMOTE_PASS_TTL = 900; # default: 15 minutes
# The pass and its invite code can be as short as a minute or as long as the
# room itself. The choices are even 15-minute steps; the first is the short
# floor. A value not in this list is ignored, so a hand-made request cannot
# mint a pass that outlives the room.
our @REMOTE_PASS_TTL_CHOICES = (60, 900, 1800, 2700, 3600, 4500, 5400, 6300, 7200);
our %REMOTE_PASS_TTL_OK = map { $_ => 1 } @REMOTE_PASS_TTL_CHOICES;
our $REMOTE_PASS_TTL_MAX = 7200;

# GET /manager/remote
# The House half of the remote desktop: a citizen mints a switch room and a
# one-use pass for the agent, joins that room as this House, and watches the
# endpoint's DIVM Motion JPEG frames here. The switch is only the rendezvous;
# no viewer and no picture ever live on it. The page also takes a plain ws://
# address for a loopback test, which is how the viewer is proved without one.
sub action_9301 {
	my $c = shift;
	# Citizen-only. The route sits under /manager, which the gate already calls
	# resident; this is the second lock, the same shape the settings desk uses.
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(template => 'guest_layouts/denial', layout => undef,
			message => '... access denied.', status => 403);
	}
	$c->stash(
		remote_pass_ttls => \@REMOTE_PASS_TTL_CHOICES,
		remote_pass_ttl => $REMOTE_PASS_TTL,
	);
	# A confirm (action_9309) opens this page pre-joined: carry the viewer socket,
	# the House grant and the one-use revoke id from the query string so the page
	# connects itself instead of asking the operator to paste a long URL. A value
	# that is not a websocket address is dropped rather than shown as real.
	my $remote_ws = $c->param('ws') || '';
	$remote_ws = '' unless $remote_ws =~ /\Awss?:\/\//i;
	# The appointment whose Connect group opened this viewer; the plain Remote
	# screen (the start menu) records under the app itself. A desktop session is
	# written as this app's own type=desktop row, not the app's start.
	my $remote_appt_app = &subs::unformat_name($c->param('appt_app') || '');
	$remote_appt_app =~ s/[\x00-\x1f]//g;
	$remote_appt_app = substr($remote_appt_app, 0, 300);
	$remote_appt_app = 'remote' unless length $remote_appt_app;
	$c->stash(
		remote_ws => $remote_ws,
		remote_grant => ($c->param('grant') || ''),
		remote_revoke_id => ($c->param('revoke_id') || ''),
		remote_appt_app => $remote_appt_app,
	);
	my $content = $c->render_to_string(template => 'apps/remote');
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'remote',
		title => &subs::ui('Remote screen'),
		contents => $content,
	}, $c->param('timestamp'));
	$c->render(text => $contents);
}

# POST /manager/remote/start
# Two ways to get a transport. `switch` is the real one: register a fresh room,
# mint a one-use pass for the agent, then join the room with this House's own
# grant. `local` mints a session token for the House-local relay below, a
# deliberate test path that needs no switch at all.
sub action_9302 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $mode = $c->param('mode') || 'switch';
	$mode = 'switch' unless $mode =~ /^(?:switch|local)$/;
	my $until = time + 7200;
	# The room and the viewer grant live two hours. The agent's pass is chosen
	# on the page, from one minute to the same two hours; an unlisted value is
	# ignored so a hand-made request cannot outlive the room. The pass is
	# accepted as the socket grant and never spent there, so its life is the
	# whole window in which a leaked URL works.
	my $pass_ttl = $c->param('pass_ttl');
	$pass_ttl = $REMOTE_PASS_TTL
		unless defined $pass_ttl && $pass_ttl =~ /^\d+$/ && $REMOTE_PASS_TTL_OK{$pass_ttl + 0};
	my $pass_until = time + $pass_ttl;

	if ($mode eq 'local') {
		my $session = &subs::random_string_creator(24);
		my $base = $c->req->url->base->to_string;
		$base =~ s{/+\z}{};
		# Both sockets have to land on one listener to meet in this worker's
		# memory. The plain loopback listener is the one the agent may dial
		# without a trusted certificate; without it the page's own origin is the
		# best a test can do.
		my $plain = $ENV{'PORT_WS_PLAIN'} || '';
		my $ws = $plain ? "ws://127.0.0.1:$plain" : do { my $b = $base; $b =~ s{^http}{ws}; $b };
		$ws =~ s{/+\z}{};
		# One token on both URLs. The viewer is on an https page, so a Secure
		# session cookie is not sent to a plain ws:// loopback listener; the
		# token is the local test's credential instead. The plain websocket
		# listener runs one worker, so the two sockets meet in its memory.
		my $tail = '/manager/remote/ws?session=' . $session . '&grant=' . $session;
		return $c->render(json => {
			ok => 1,
			mode => 'local',
			session => $session,
			viewer_ws => "$ws$tail&role=viewer",
			agent_ws => "$ws$tail&role=agent",
			expires => $until,
			test => 1,
		});
	}

	my $crest = &subs::crest_record_read();
	my $handle = &jg_handle($crest);
	return $c->render(json => { ok => 0, error => 'this house has no switch identity yet' }) unless length $handle;
	my $room = &jg_room_slug('remote-' . substr(&subs::random_string_creator(12), 0, 12) . '-' . time);
	my $made = &jg_room_register($c, $handle, $room,
		name => 'Remote screen', policy => 'invite', max => 2, expires => $until);
	return $c->render(json => { ok => 0, error => ($made->{'error'} || 'the switch did not register the room') })
		if $made->{'error'};
	my $pass = &jg_room_pass($c, $handle, $room,
		uses => 1, expires => $pass_until, meta => { purpose => 'remote-desktop' });
	return $c->render(json => { ok => 0, error => ($pass->{'error'} || 'the switch did not mint a pass') })
		if $pass->{'error'};
	my $pass_token = $pass->{'ticket'} || $pass->{'pass'} || $pass->{'grant'} || '';
	return $c->render(json => { ok => 0, error => 'the switch returned an empty pass' })
		unless length $pass_token;
	my $pass_jti = $pass->{'jti'} || '';

	# The House participant spends its own grant, not the agent's one-use pass.
	my $joined = &jg_join($c, $handle, $room, '');
	my $grant = $joined->{'grant'} || '';
	my $switch = &jg_url();
	my $ws = $switch;
	$ws =~ s{^http}{ws};
	$ws =~ s{/+\z}{};
	my $room_path = '/v1/rooms/' . $handle . '/' . $room . '/ws';
	# The pass is a bearer URL accepted directly at the room socket. Keep its
	# switch jti behind a random id the viewer spends once: when the agent's
	# hello arrives (or the page goes away), this revokes the pass at the switch,
	# so it stops working well before its chosen expiry. The browser never sees
	# the jti; it only sends this id back.
	my $revoke_id = '';
	if (length $pass_jti) {
		my $now_ms = &subs::rightNow();
		&subs::db_query('delete from cache where context = ? and server_time < ?',
			'remote_revoke', $now_ms - ($REMOTE_PASS_TTL_MAX * 1000));
		$revoke_id = &subs::random_string_creator(24);
		my $kept = &subs::db_insert('cache', {
			uuid => &subs::random_string_creator(18),
			context => 'remote_revoke',
			subcontext => $revoke_id,
			app => '__president',
			data => encode_json({
				handle => $handle,
				room => $room,
				jti => $pass_jti,
				expires => $pass_until,
			}),
			server_time => $now_ms,
			timestamp => $now_ms,
		});
		$revoke_id = '' unless $kept;
	}
	# A short, read-aloud code the customer types into the launcher, which fetches
	# it back from the public /invite/<code> route. It is only useful once the House
	# has joined (a room with no House participant has nothing to show), so it is
	# minted beside the pass and never carries the pass in the viewer's own URL.
	#
	# The address the customer types into the launcher. The page itself is often
	# opened at a loopback address by the desktop shell, which no customer can
	# reach, so the crest origin (the configured domain, else this machine's LAN
	# address on the working port) is what the card names and the invite URL uses.
	my $house_origin = &remote_house_origin($c);
	my $invite = length($grant)
		? &remote_invite_create($c, {
			handle => $handle,
			room => $room,
			pass => $pass_token,
			switch => $switch,
			expires => $pass_until,
			origin => $house_origin,
		})
		: {};
	$c->render(json => {
		ok => (length($grant) ? 1 : 0),
		mode => 'switch',
		switch => $switch,
		handle => $handle,
		room => $room,
		pass => $pass_token,
		expires => $until,
		viewer_ws => (length($grant) ? "$ws$room_path?grant=" . url_escape($grant) : ''),
		agent_ws => "$ws$room_path?grant=" . url_escape($pass_token),
		grant => $grant,
		jti => $joined->{'jti'} || '',
		revoke_id => $revoke_id,
		invite_code => ($invite->{'code'} || ''),
		invite_url => ($invite->{'url'} || ''),
		house_address => $house_origin,
		error => (length($grant) ? undef : ($joined->{'error'} || 'the house could not join its own room')),
	});
}

# POST /manager/remote/revoke
# The viewer sends only the random id from Start, once, when the agent's hello
# arrives or the page goes away. The House still holds the handle, room and
# switch jti, so the pass never returns to the browser. The row is deleted
# before the switch call, so a retry or a double press cannot spend it twice;
# a missing id answers the same way and is harmless.
sub action_9306 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $id = $c->param('revoke_id') || '';
	return $c->render(json => { ok => 0, error => 'no revoke id' })
		unless $id =~ /\A[A-Za-z0-9]{16,64}\z/;
	my $row = &subs::db_select('cache', undef,
		{ context => 'remote_revoke', subcontext => $id })->hashes->[0];
	return $c->render(json => { ok => 1, already => 1 }) unless $row;
	my $data = eval { decode_json($row->{'data'} || '') } || {};
	&subs::db_delete('cache', { uuid => $row->{'uuid'} });
	my $revoked = &jg_room_revoke($c, $data->{'handle'}, $data->{'room'},
		$data->{'jti'}, $data->{'expires'});
	return $c->render(json => {
		ok => ($revoked->{'error'} ? 0 : 1),
		error => $revoked->{'error'},
	});
}

# POST /manager/remote_access/generate
# Remote access is the customer's half of a switch room: the House mints the
# room and a one-use pass, registers a short code with the switch, and keeps
# only where that code belongs. The customer types the code at
# thejunderground.com and the downloaded agent spends it there; the pass never
# reaches this House's cache. Nothing is shared until the operator confirms the
# waiting session (action_9309).
sub action_9307 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	# The switch returns its errors as an object; flatten it for the page.
	my $switch_error = sub {
		my ($res, $fallback) = @_;
		my $err = $res->{'error'};
		$err = $err->{'code'} if ref $err eq 'HASH';
		return (defined $err && length $err) ? $err : $fallback;
	};
	my $app = $c->param('app') || '';
	my $label = $c->param('label') || '';
	$label = 'Remote screen' unless length $label;
	my $pass_ttl = $c->param('pass_ttl');
	$pass_ttl = $REMOTE_PASS_TTL
		unless defined $pass_ttl && $pass_ttl =~ /^\d+$/ && $REMOTE_PASS_TTL_OK{$pass_ttl + 0};
	my $until = time + 7200;
	my $pass_until = time + $pass_ttl;

	my $crest = &subs::crest_record_read();
	my $handle = &jg_handle($crest);
	return $c->render(json => { ok => 0, error => 'this house has no switch identity yet' })
		unless length $handle;

	my $room = &jg_room_slug('remote-' . substr(&subs::random_string_creator(12), 0, 12) . '-' . time);
	my $made = &jg_room_register($c, $handle, $room,
		name => 'Remote screen', policy => 'invite', max => 2, expires => $until);
	&subs::log_writer('remote access generate: room register failed: ' . $switch_error->($made, 'unknown'))
		if $made->{'error'};
	return $c->render(json => { ok => 0, error => $switch_error->($made, 'the switch did not register the room') })
		if $made->{'error'};
	my $pass = &jg_room_pass($c, $handle, $room,
		uses => 1, expires => $pass_until, meta => { purpose => 'remote-access' });
	&subs::log_writer('remote access generate: pass mint failed: ' . $switch_error->($pass, 'unknown'))
		if $pass->{'error'};
	return $c->render(json => { ok => 0, error => $switch_error->($pass, 'the switch did not mint a pass') })
		if $pass->{'error'};
	my $pass_token = $pass->{'ticket'} || $pass->{'pass'} || $pass->{'grant'} || '';
	return $c->render(json => { ok => 0, error => 'the switch returned an empty pass' })
		unless length $pass_token;
	my $pass_jti = $pass->{'jti'} || '';

	# Eight characters from 36: high entropy and short-lived, spent at the switch.
	my $code = &subs::random_string_creator(8, 'A-Z0-9');

	my $registered = &jg_remote_register($c,
		handle => $handle,
		code => $code,
		room => $room,
		pass => $pass_token,
		expires => $pass_until,
		label => $label,
	);
	&subs::log_writer('remote access generate: code register failed: ' . $switch_error->($registered, 'unknown'))
		if $registered->{'error'};
	return $c->render(json => { ok => 0, error => $switch_error->($registered, 'the switch did not register the code') })
		if $registered->{'error'};

	# Mirror action_9302: keep the switch pass jti behind a random id the viewer
	# spends once, so the pass stops working when the agent's hello arrives. The
	# remote_revoke row is what action_9306 spends; the same id is also kept in
	# the remote_access row so Confirm can hand it to the viewer without a lookup.
	my $now_ms = &subs::rightNow();
	my $revoke_id = '';
	if (length $pass_jti) {
		&subs::db_query('delete from cache where context = ? and server_time < ?',
			'remote_revoke', $now_ms - ($REMOTE_PASS_TTL_MAX * 1000));
		$revoke_id = &subs::random_string_creator(24);
		my $kept = &subs::db_insert('cache', {
			uuid => &subs::random_string_creator(18),
			context => 'remote_revoke',
			subcontext => $revoke_id,
			app => '__president',
			data => encode_json({
				handle => $handle,
				room => $room,
				jti => $pass_jti,
				expires => $pass_until,
			}),
			server_time => $now_ms,
			timestamp => $now_ms,
		});
		$revoke_id = '' unless $kept;
	}

	# Where the code belongs, for the Waiting list. The pass is deliberately absent;
	# the revoke id is kept so Confirm can hand it to the viewer.
	&subs::db_query('delete from cache where context = ? and server_time < ?',
		'remote_access', $now_ms - ($REMOTE_PASS_TTL_MAX * 1000));
	my $stored = &subs::db_insert('cache', {
		uuid => &subs::random_string_creator(18),
		context => 'remote_access',
		subcontext => $code,
		app => '__president',
		data => encode_json({
			app => $app,
			label => $label,
			room => $room,
			expires => $pass_until,
			revoke_id => $revoke_id,
		}),
		server_time => $now_ms,
		timestamp => $now_ms,
	});
	return $c->render(json => { ok => 0, error => 'the code could not be stored' })
		unless $stored;

	return $c->render(json => {
		ok => 1,
		code => $code,
		# The customer site is fixed; this House only names it, never the switch URL.
		url => 'https://thejunderground.com',
		expires => $pass_until,
		revoke_id => $revoke_id,
		app => $app,
	});
}

# GET /manager/remote_access/pending
# The Waiting list: the House's own codes, joined by code to what the switch
# says is waiting. A switch that cannot answer falls back to the local rows so a
# minted code is never hidden. The pass is never selected or returned.
sub action_9308 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $now = time;
	my $now_ms = &subs::rightNow();
	&subs::db_query('delete from cache where context = ? and server_time < ?',
		'remote_access', $now_ms - ($REMOTE_PASS_TTL_MAX * 1000));

	my %local;
	my $rows = &subs::db_select('cache', undef, { context => 'remote_access' })->hashes;
	foreach my $row (@{ $rows || [] }) {
		my $data = eval { decode_json($row->{'data'} || '') } || {};
		next if ($data->{'expires'} || 0) && $now > $data->{'expires'};
		my $code = $row->{'subcontext'} || '';
		next unless length $code;
		$local{$code} = {
			code => $code,
			room => $data->{'room'} || '',
			label => $data->{'label'} || '',
			app => $data->{'app'} || '',
			expires => $data->{'expires'} || 0,
			at => int(($row->{'server_time'} || 0) / 1000),
		};
	}

	my $switch = &jg_remote_pending($c);
	my %by_code;
	if (ref $switch eq 'HASH' && !$switch->{'error'}) {
		foreach my $req (@{ $switch->{'requests'} || [] }) {
			my $code = $req->{'code'} || '';
			next unless length $code && $local{$code};
			$by_code{$code} = {
				%{ $local{$code} },
				room => ($req->{'room'} || $local{$code}{'room'}),
				label => ($req->{'label'} || $local{$code}{'label'}),
				redeemed => ($req->{'redeemed'} ? 1 : 0),
				expires => ($req->{'expires'} || $local{$code}{'expires'} || 0),
			};
		}
	}
	else {
		%by_code = map { $_ => { %{ $local{$_} }, redeemed => 0 } } keys %local;
	}

	my @requests = map { $by_code{$_} }
		sort { ($by_code{$a}{'at'} || 0) <=> ($by_code{$b}{'at'} || 0) } keys %by_code;
	return $c->render(json => { ok => 1, requests => \@requests });
}

# POST /manager/remote_access/confirm
# The operator accepted the waiting session: the House joins the room the agent
# already sits in (that is what puts the picture on screen), the local row is
# marked, and the switch is told so it can let the House in. The reply is the
# same shape Start returns, so the existing viewer consumes it unchanged.
sub action_9309 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $code = uc($c->param('code') || '');
	$code =~ s/\s+//g;
	return $c->render(json => { ok => 0, error => 'that is not a code' })
		unless $code =~ /\A[A-Z0-9]{8}\z/;
	my $row = &subs::db_select('cache', undef,
		{ context => 'remote_access', subcontext => $code })->hashes->[0];
	return $c->render(json => { ok => 0, error => 'this code has expired or was already used' })
		unless $row;
	my $data = eval { decode_json($row->{'data'} || '') } || {};
	my $room = $data->{'room'} || '';
	my $app = $data->{'app'} || '';
	return $c->render(json => { ok => 0, error => 'this code names no room' })
		unless length $room;

	my $crest = &subs::crest_record_read();
	my $handle = &jg_handle($crest);
	return $c->render(json => { ok => 0, error => 'this house has no switch identity yet' })
		unless length $handle;

	# Join the room as this House. The agent is already there; the viewer's grant
	# is what completes the pair.
	my $joined = &jg_join($c, $handle, $room, '');
	my $grant = $joined->{'grant'} || '';
	return $c->render(json => { ok => 0, error => ($joined->{'error'} || 'the house could not join the room') })
		unless length $grant;

	# Mark the row confirmed; it stays until its own expiry for the Waiting list.
	$data->{'confirmed'} = time;
	&subs::db_update('cache',
		{ data => encode_json($data), server_time => ($row->{'server_time'} || &subs::rightNow()) },
		{ uuid => $row->{'uuid'} });

	# Tell the switch the operator accepted this request.
	my $confirmed = &jg_remote_confirm($c, $code);
	my $switch_error = $confirmed->{'error'};
	$switch_error = $switch_error->{'code'} if ref $switch_error eq 'HASH';

	# The revoke id the viewer spends when the agent's hello arrives; it was kept
	# in this row at generate, so no scan of remote_revoke rows is needed.
	my $revoke_id = $data->{'revoke_id'} || '';

	my $switch = &jg_url();
	my $ws = $switch;
	$ws =~ s{^http}{ws};
	$ws =~ s{/+\z}{};
	my $room_path = '/v1/rooms/' . $handle . '/' . $room . '/ws';
	return $c->render(json => {
		ok => 1,
		app => $app,
		handle => $handle,
		room => $room,
		switch => $switch,
		viewer_ws => "$ws$room_path?grant=" . url_escape($grant),
		grant => $grant,
		jti => $joined->{'jti'} || '',
		revoke_id => $revoke_id,
		expires => ($data->{'expires'} || 0),
		switch_confirmed => ($switch_error ? 0 : 1),
		switch_error => $switch_error,
	});
}

# POST /manager/remote/help
# A customer starts the session: they mint a short code at the customer site,
# read it to the operator, and the operator types it here. This House signs the
# redeem with its own crest, so the switch answers only for an approved House,
# and returns the same room socket and grant Confirm returns - the viewer opens
# unchanged and waits for the customer's agent. The customer's Allow on their own
# agent stays the final gate, and only the operator's browser ever receives the
# viewer grant. The code, the pass and the grant are not logged.
sub action_9310 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $code = uc($c->param('code') || '');
	$code =~ s/\s+//g;
	return $c->render(json => { ok => 0, error => 'that is not a code' })
		unless $code =~ /\A[A-Z0-9]{8}\z/;

	# The appointment whose Connect group asked for this viewer owns the running
	# desktop session; the plain Remote screen records under the app itself. Same
	# sanitising as the viewer page (action_9301).
	my $appt_app = &subs::unformat_name($c->param('appt_app') || '');
	$appt_app =~ s/[\x00-\x1f]//g;
	$appt_app = substr($appt_app, 0, 300);
	$appt_app = 'remote' unless length $appt_app;

	my $switch = &jg_help_redeem($c, $code);
	my $err = $switch->{'error'};
	$err = $err->{'code'} if ref $err eq 'HASH';
	return $c->render(json => { ok => 0, error => ($err || 'the switch did not redeem the code') })
		if defined $err && length $err;

	# The redeem is House-signed, so the answer must name this House. A mismatch
	# would mean the switch handed back someone else's room; refuse it rather than
	# open a viewer on it.
	my $crest = &subs::crest_record_read();
	my $handle = &jg_handle($crest);
	my $got_handle = &jg_slug($switch->{'handle'} || '');
	return $c->render(json => { ok => 0, error => 'the switch answered for another house' })
		if length $handle && length $got_handle && $got_handle ne $handle;

	my $viewer_ws = $switch->{'viewer_ws'} || '';
	my $grant = $switch->{'grant'} || '';
	return $c->render(json => { ok => 0, error => 'the switch returned no room' })
		unless length $viewer_ws;

	return $c->render(json => {
		ok => 1,
		viewer_ws => $viewer_ws,
		grant => $grant,
		handle => $switch->{'handle'} || $handle,
		name => $switch->{'name'} || '',
		room => $switch->{'room'} || '',
		expires => $switch->{'expires'} || 0,
		app => $appt_app,
	});
}

# WEBSOCKET /manager/remote/ws
# TEST PATH ONLY - not the production transport. A two-socket relay for a
# loopback agent and the viewer page: the session token in the URL names the
# pair, and a text or binary frame is copied to the other socket. It stores
# nothing and has no room rules; use the switch room for a real session. The
# pair must reach the same worker, which is why this is loopback-only.
sub action_9303 {
	# TEST PATH ONLY: a loopback two-socket relay, never the production transport.
	my $c = shift;
	my $ip = $c->tx->remote_address || '';
	unless ($ip eq '127.0.0.1' || $ip eq '::1' || $ip eq '::ffff:127.0.0.1') {
		$c->rendered(403);
		return;
	}
	my $session = $c->param('session') || '';
	my $role = $c->param('role') || '';
	unless ($session =~ /^[A-Za-z0-9]{8,64}$/ && ($role eq 'viewer' || $role eq 'agent')) {
		$c->rendered(400);
		return;
	}
	# The token is the local test's credential for both roles. It was minted by
	# the citizen-only start route and is loopback-only; neither side needs a
	# cookie, which a Secure session cookie would not carry to a plain ws://
	# listener. The agent appends its own --grant, so any grant in the list may
	# be the one that matches.
	my @grants = $c->every_param('grant');
	unless (grep { defined $_ && $_ eq $session } @grants) { $c->rendered(403); return; }
	my $tx = $c->tx;
	my $entry = $remote_relay{$session} ||= {};
	my $other = $role eq 'viewer' ? 'agent' : 'viewer';
	$entry->{$role} = $tx;
	$c->on(text => sub {
		my ($self, $text) = @_;
		my $peer = $entry->{$other};
		return unless $peer;
		eval { $peer->send({text => $text}); 1 };
	});
	$c->on(binary => sub {
		my ($self, $bytes) = @_;
		my $peer = $entry->{$other};
		return unless $peer;
		eval { $peer->send({binary => $bytes}); 1 };
	});
	$c->on(finish => sub {
		delete $entry->{$role} if $entry->{$role} && $entry->{$role} == $tx;
		delete $remote_relay{$session} unless %{$entry};
	});
}

# The address a customer types into the launcher: this House's public origin.
# A request that arrived over loopback (the desktop shell opens the page at
# 127.0.0.1) names an address no customer can call, so the crest origin wins:
# the configured domain, else the machine's LAN address on the working port.
# The request base is only a trial fallback when the House has neither.
sub remote_house_origin {
	my ($c) = @_;
	my $origin = eval { &subs::crest_origin() } || '';
	if (!length $origin && $c) {
		$origin = eval { $c->req->url->base->to_string } || '';
	}
	$origin =~ s{/+\z}{};
	return $origin;
}

# ------------------------------------------------------------------ invites
# The customer's machine has no JawnOS and no session: it runs the standalone
# agent, which needs only a switch room and a one-use pass. Reading them out of
# the viewer means typing a long wss:// URL and a pass token by hand. Instead
# the operator's Start mints a short code, and the customer types that code,
# with the House address the card names, into the launcher, which fetches the
# room and pass back from this public route.
#
# The code is high-entropy (eight characters from 36) and short-lived, and it is
# good exactly once: redemption deletes the row, so a second fetch (or a browser
# prefetch that got there first) finds nothing. Only the code, the room and the
# pass it names are stored - never the viewer's grant, never the customer's IP
# in a form that outlives the rate-limit window. The pass is handed back once and
# is never written to the log.
sub remote_invite_create {
	my ($c, $info) = @_;
	my $now = &subs::rightNow();
	my $code = &subs::random_string_creator(8, 'A-Z0-9');
	# Prune anything older than the longest pass life so the cache does not grow
	# with dead codes. A row's own `expires` is the real limit, and the redeem
	# guard re-checks it; this only bounds the table.
	&subs::db_query('delete from cache where context = ? and server_time < ?',
		'remote_invite', $now - ($REMOTE_PASS_TTL_MAX * 1000));
	my $data = {
		room => $info->{'room'} || '',
		handle => $info->{'handle'} || '',
		pass => $info->{'pass'} || '',
		switch => $info->{'switch'} || '',
		expires => $info->{'expires'} || (time + $REMOTE_PASS_TTL),
		issued => int($now / 1000),
	};
	my $stored = &subs::db_insert('cache', {
		uuid => &subs::random_string_creator(18),
		context => 'remote_invite',
		subcontext => $code,
		app => '__president',
		data => encode_json($data),
		server_time => $now,
		timestamp => $now,
	});
	# A code the cache did not keep is worse than no code: the viewer would show
	# digits that redeem to nothing. Hand back an empty invite instead.
	return {} unless $stored;
	my $base = $info->{'origin'} || '';
	$base =~ s{/+\z}{};
	$base = &remote_house_origin($c) unless length $base;
	return { code => $code, url => (length($base) ? "$base/invite/$code" : "/invite/$code") };
}

sub remote_invite_redeem {
	my ($c, $raw_code) = @_;
	my $now_ms = &subs::rightNow();
	my $now = time;
	my $code = uc($raw_code // '');
	$code =~ s/\s+//g;
	# A code is eight upper-case letters and digits. Anything else is a typo, not
	# a lookup: refuse it before it touches the database or the rate budget.
	return { status => 400, json => { ok => 0, error => 'that is not an invite code' } }
		unless $code =~ /\A[A-Z0-9]{8}\z/;
	my $caller = $c->tx->remote_address // '';
	# Rate limit per caller so a bot cannot walk the 36^8 space from one address.
	# Thirty tries in ten minutes is far more than a person reading a code needs.
	my $recent = &subs::db_query(
		'select count(*) as c from cache where context = ? and subcontext = ? and server_time > ?',
		'remote_invite_hit', $caller, $now_ms - 600_000
	)->hashes->[0];
	if ($recent && ($recent->{'c'} || 0) >= 30) {
		&subs::log_writer('remote invite: rate limit from ' . $caller);
		return { status => 429, json => { ok => 0, error => 'too many tries; wait and ask for a new code' } };
	}
	&subs::db_query('delete from cache where context = ? and server_time < ?',
		'remote_invite_hit', $now_ms - 600_000);
	&subs::db_insert('cache', {
		uuid => &subs::random_string_creator(18),
		context => 'remote_invite_hit',
		subcontext => $caller,
		app => '__president',
		server_time => $now_ms,
		timestamp => $now_ms,
	});
	my $row = &subs::db_select('cache', undef,
		{ context => 'remote_invite', subcontext => $code })->hashes->[0];
	return { status => 404, json => { ok => 0, error => 'this code has expired or was already used' } }
		unless $row;
	my $data = eval { decode_json $row->{'data'} } || {};
	unless (($data->{'room'} || '') ne '' && ($data->{'pass'} || '') ne '') {
		&subs::db_delete('cache', { uuid => $row->{'uuid'} });
		return { status => 404, json => { ok => 0, error => 'this code has expired or was already used' } };
	}
	# The row expires with the pass, not with the room: a pass that is past its
	# short life is refused here too, so a redeemed code cannot hand out a dead one.
	if (($data->{'expires'} || 0) && $now > $data->{'expires'}) {
		&subs::db_delete('cache', { uuid => $row->{'uuid'} });
		return { status => 404, json => { ok => 0, error => 'this code has expired or was already used' } };
	}
	# One use: delete first and act on the row count, so two racing fetches cannot
	# both redeem the same code. The loser sees a used code, not a second session.
	my $del = &subs::db_delete('cache', { uuid => $row->{'uuid'} });
	unless ($del && $del->rows) {
		return { status => 404, json => { ok => 0, error => 'this code has expired or was already used' } };
	}
	# The audit line names the code and the room, never the pass. The customer's
	# address is the only other fact recorded, and the rate-limit rows expire.
	&subs::log_writer('remote invite: redeemed ' . $code . ' room=' . ($data->{'room'} || '')
		. ' from ' . ($caller ne '' ? $caller : '?'));
	my $ws = $data->{'switch'} || '';
	$ws =~ s{^http}{ws};
	$ws =~ s{/+\z}{};
	my $ws_room = $data->{'handle'} ne ''
		? "$ws/v1/rooms/$data->{'handle'}/$data->{'room'}/ws"
		: '';
	return { status => 200, json => {
		ok => 1,
		room => $ws_room,
		agent_ws => ($ws_room ne '' ? "$ws_room?grant=" . url_escape($data->{'pass'}) : ''),
		pass => $data->{'pass'},
		handle => $data->{'handle'},
		switch => $data->{'switch'},
		expires => $data->{'expires'},
	} };
}

# GET /invite/:code
# Public but code-gated. The customer has no session, so this route answers a
# one-time code with the switch room and pass the agent needs, then forgets it.
# It is exempt from the app and login gates in app_public_path and hooks.pl; the
# code itself is the only credential and it is spent here.
sub action_9305 {
	my $c = shift;
	my $code = $c->param('code') // $c->stash('code') // '';
	my $r = &remote_invite_redeem($c, $code);
	$c->res->code($r->{'status'} || 200);
	$c->render(json => $r->{'json'});
}
# GET /manager/volume
# The house volume relay's reading: the same output level a watch or deck tap
# moves, read from this machine's own mixer. The voice bridge asks for it.
sub action_45411 {
	my $c = shift;
	my $level = &subs::clock_system_volume_get();
	unless (defined $level) {
		return $c->render(json => { ok => 0, error => 'this machine has no mixer' });
	}
	$c->render(json => { ok => 1, volume => int($level) });
}

# POST /manager/volume/set
# Apply a level, or a step from the level the room is on now, through the same
# relay a Pico tap uses, so a spoken change reaches the house and not only one
# machine's sink.
sub action_45412 {
	my $c = shift;
	my $volume = $c->param('volume');
	my $delta = $c->param('delta');
	my $target = $c->param('target');
	$target = 'all' unless defined $target && length $target;
	# A target is a word the shared resolver understands: self, all, a device
	# type ("computers", "computer devices"), or a machine name/signatorial.
	# Pass it through; volume_relay resolves it. Only an unparseable target that
	# applied nothing falls back to this machine's own sink.
	# A leading plus is what people and models say for "up": "+10" is 10. Take
	# it before the relay, which expects a signed integer with no plus.
	my $have_volume = defined $volume && $volume =~ /^\+?\d+$/;
	my $have_delta = defined $delta && $delta =~ /^[+-]?\d+$/;
	unless ($have_volume || $have_delta) {
		return $c->render(json => { ok => 0, error => 'I need a level or a change' });
	}
	$volume =~ s/^\+// if $have_volume;
	$delta =~ s/^\+// if $have_delta;
	my $data = $have_volume ? { volume => $volume } : { delta => $delta };
	my $result = &subs::volume_relay({ to => $target, data => $data });
	if (ref $result eq 'HASH'
		&& !$result->{'ok'}
		&& ($result->{'error'} || '') eq 'unknown_target'
		&& $target ne 'self' && $target ne 'all') {
		my $self_result = &subs::volume_relay({ to => 'self', data => $data });
		if (ref $self_result eq 'HASH' && $self_result->{'ok'}) {
			$self_result->{'fallback_target'} = $target;
			$result = $self_result;
		}
	}
	$c->render(json => $result || { ok => 0, error => 'the volume could not be set' });
}


# GET /manager/network/internet
# Whether this machine can reach outside the house. A TCP connect to a public
# resolver, tried twice over a short timeout, is enough to tell "the internet is
# up" from "the house network is up but the world is not". It changes nothing.
sub action_99757 {
	my $c = shift;
	require IO::Socket::INET;
	my $online = 0;
	foreach my $target ([ '1.1.1.1', 53 ], [ '8.8.8.8', 53 ]) {
		my $sock = IO::Socket::INET->new(
			PeerAddr => $target->[0],
			PeerPort => $target->[1],
			Proto    => 'tcp',
			Timeout  => 2,
		);
		next unless $sock;
		close $sock;
		$online = 1;
		last;
	}
	$c->render(json => { ok => 1, online => $online });
}

# POST /manager/remote_engine
# The video engine's remote-desktop viewer transport. The page brokers the
# room signaling itself (the switch socket needs no RTC) and this action
# passes the SDP/ICE strings and JRC1 relays to the engine session, which
# terminates the data channel -- so the viewer works in an engine with no
# RTCPeerConnection. Body: {action: begin|answer|ice|input|camera|poll|
# close, ...}; the reply is the engine's, relayed as-is.
sub action_9311 {
	my $c = shift;
	unless (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $body = eval { $c->req->json } || {};
	$body = {} unless ref $body eq 'HASH';
	my $action = $body->{'action'} || $c->param('action') || '';
	require JawnOS::Video::Engine;
	my $reply;
	if ($action eq 'begin') {
		$reply = JawnOS::Video::Engine::video_engine_remote_begin($body->{'ice_servers'});
	}
	elsif ($action eq 'answer') {
		$reply = JawnOS::Video::Engine::video_engine_remote_answer($body->{'sdp'});
	}
	elsif ($action eq 'ice') {
		$reply = JawnOS::Video::Engine::video_engine_remote_ice($body->{'candidate'});
	}
	elsif ($action eq 'input') {
		$reply = JawnOS::Video::Engine::video_engine_remote_input($body->{'message'});
	}
	elsif ($action eq 'camera') {
		$reply = JawnOS::Video::Engine::video_engine_remote_camera($body->{'jpeg_b64'});
	}
	elsif ($action eq 'poll') {
		$reply = JawnOS::Video::Engine::video_engine_remote_poll();
	}
	elsif ($action eq 'close') {
		$reply = JawnOS::Video::Engine::video_engine_remote_close();
	}
	else {
		$reply = { ok => 0, error => 'unknown remote engine action' };
	}
	$c->render(json => $reply);
}

1;
