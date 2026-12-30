#!/usr/bin/perl
package Manager;

# manager_misc9: route actions moved out of Manager.pl, one sub per route so a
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
use Mojo::JSON ();
use Cwd ();
use POSIX ();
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
use File::Spec ();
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
use IPC::Open3 qw(open3);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# GET /manager/terminal
sub action_27642 {
	my $c = shift;

	my $timestamp = $c->param('timestamp');
	my $whoami = `whoami`;
	chomp $whoami;
	my $hostname = `hostname`;
	chomp $hostname;
	my $settings = &subs::settings_grabber({ app => 'terminal' });
	$settings->{'errors'} = eval { return decode_json $settings->{'errors'} } || [];
	$settings->{'log'} = eval { return decode_json $settings->{'log'} } || [];
	$settings->{'errors'} = [] unless ref $settings->{'errors'} eq 'ARRAY';
	$settings->{'log'} = [] unless ref $settings->{'log'} eq 'ARRAY';
	# The files can grow for months. A reader shows the newest page, not the whole
	# archive: hundreds of stale entries made the window slow to draw and hid the
	# one that matters. The counts stay truthful, and the stored arrays are
	# capped where they are written.
	my $errors_total = scalar(@{$settings->{'errors'}});
	my $logs_total = scalar(@{$settings->{'log'}});
	$settings->{'errors'} = [ @{$settings->{'errors'}}[-200 .. -1] ] if $errors_total > 200;
	$settings->{'log'} = [ @{$settings->{'log'}}[-150 .. -1] ] if $logs_total > 150;
	# A fresh terminal used to render every view hidden (the saved view was unset),
	# so the window opened completely blank. Default to the live shell.
	my $view = $settings->{'view'} || 'interactive_terminal';
	$view = 'interactive_terminal' unless grep { $_ eq $view } qw/interactive_terminal terminal errors log js_console/;
	$settings->{'view'} = $view;
	my $font_size = $settings->{'font_size'};
	$font_size = 15 unless (defined $font_size && $font_size =~ /^\d+$/ && $font_size >= 10 && $font_size <= 32);
	# The machine list for the configuration panel. A remote's own stored user and
	# port win; otherwise this machine's login name and the sshd port JawnOS uses.
	my $remote_settings = eval { return decode_json($settings->{'remotes'} || '') } || {};
	my @remotes;
	my %seen_remote;
	foreach my $rm ( @{ &subs::remote_machine_lister({ self => 'no' }) } ) {
		my $host = $rm->{'lan_ip'} || $rm->{'ip'} || $rm->{'fqdn'} || $rm->{'hostname'} || '';
		next unless $host ne '';
		next if $host =~ /^(?:127\.0\.0\.1|localhost|::1)$/i;
		my $key = $rm->{'uuid'} || $rm->{'signatorial'} || $host;
		next if $seen_remote{$key}++;
		my $saved = $remote_settings->{$key} || {};
		push @remotes, {
			key => $key,
			host => $host,
			address => $rm->{'fqdn'} || $rm->{'lan_ip'} || $rm->{'ip'} || $host,
			name => $rm->{'hostname'} || $rm->{'fqdn'} || $host,
			device => $rm->{'device'} || '',
			connection => $rm->{'connection'} || '',
			user => (defined $saved->{'user'} && $saved->{'user'} =~ /^[A-Za-z0-9._@\-]+$/) ? $saved->{'user'} : $whoami,
			port => (defined $saved->{'port'} && $saved->{'port'} =~ /^\d+$/ && $saved->{'port'} > 0 && $saved->{'port'} < 65536) ? $saved->{'port'} : 8022
		};
	}
	@remotes = sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @remotes;
	# One pty per window: the client names the session, the websocket worker keeps
	# it alive. The route only needs an id it can put on the window.
	my $terminal_id = $c->param('terminal_id') // '';
	$terminal_id =~ s/[^A-Za-z0-9_\-]//g;
	$terminal_id = substr($terminal_id, 0, 64);
	$terminal_id = 't' . &subs::random_string_creator(12) if length($terminal_id) < 4;
	my $window_name = $c->param('window_name') // '';
	$window_name =~ s/[<>\r\n]//g;
	$window_name = substr($window_name, 0, 80);
	$window_name = &subs::ui('Terminal') unless length $window_name;
	my $session_host = $c->param('session_host') // '';
	$session_host = '' unless $session_host =~ /^[A-Za-z0-9._:\-\[\]]{1,255}$/;
	my $session_user = $c->param('session_user') // '';
	$session_user = '' unless $session_user =~ /^[A-Za-z0-9._\-]{1,64}$/;
	my $session_port = $c->param('session_port') // '';
	$session_port = '' unless $session_port =~ /^\d+$/ && $session_port > 0 && $session_port < 65536;
	my $session_kind = $c->param('session_kind') // '';
	$session_kind = ($session_kind eq 'js') ? 'js' : '';
	# Sessions the websocket worker started and has not seen end. Opening one makes
	# a window that attaches to the pty still running on the server.
	my $session_map = &subs::cache_get({ app => 'terminal', context => 'sessions' }) || {};
	my @open_sessions;
	if (ref $session_map eq 'HASH') {
		foreach my $sid ( keys %{$session_map} ) {
			my $s = $session_map->{$sid};
			next unless ref $s eq 'HASH';
			next unless $sid =~ /^[A-Za-z0-9_\-]{4,64}$/;
			push @open_sessions, {
				id => $sid,
				label => $s->{'label'} || $sid,
				host => $s->{'host'} || '',
				user => $s->{'user'} || '',
				port => $s->{'port'} || '',
				kind => $s->{'kind'} || '',
				state => $s->{'state'} || 'open',
				at => $s->{'at'} || 0
			};
		}
	}
	@open_sessions = sort { $b->{'at'} <=> $a->{'at'} } @open_sessions;
	splice @open_sessions, 20;
	my $local = { user => $whoami, host => $hostname, label => $whoami . '@' . $hostname, local => 1 };
	my $current = $local;
	$current = { user => $whoami, host => '', label => &subs::ui('JawnJS console'), kind => 'js', local => 1 }
		if $session_kind eq 'js';
	my $contents = $c->render_to_string(
		template => 'terminal/terminal',
		window_maker => 'yes',
		whoami => $whoami,
		hostname => $hostname,
		settings => $settings,
		view => $view,
		font_size => $font_size,
		remotes => \@remotes,
		local => $local,
		current => $current,
		errors_total => $errors_total,
		logs_total => $logs_total,
		terminal_id => $terminal_id,
		window_name => $window_name,
		session_host => $session_host,
		session_user => $session_user,
		session_port => $session_port,
		session_kind => $session_kind,
		open_sessions => \@open_sessions
	);
	if ($c->param('window_maker') eq 'yes') {
		my $website = &Manager::window_maker({
			user_agent => $c->param('user_agent'),
			app => 'terminal',
			terminal_id => $terminal_id,
			window_name => $window_name,
			contents => $contents
		}, $timestamp);
		$c->render(text => $website);
	}
	else {
		$c->render(text => $contents);
	}
}

# POST /manager/terminal/error_report
sub action_27770 {
	my $c = shift;
	# The browser's own failures (a route that answered 500, a script that threw)
	# join the same log the server writes to. Keep it bounded and small: this is a
	# reader for a person, not an archive.
	my $errors = eval { return decode_json $c->param('errors') } || [];
	if (ref $errors eq 'ARRAY' && scalar @{$errors} > 0) {
		my $old_errors = eval { return decode_json &subs::setting_grabber({ app => 'terminal', setting => 'errors' }) } || [];
		foreach my $e ( @{$errors} ) {
			next unless ref $e eq 'HASH';
			push @{$old_errors}, {
				timestamp => &subs::rightNow(),
				code => substr($e->{'code'} // 'browser', 0, 40),
				msg => substr($e->{'msg'} // $e->{'message'} // 'unknown browser error', 0, 4000),
				uuid => &subs::random_string_creator(12)
			};
		}
		splice @{$old_errors}, 0, scalar(@{$old_errors}) - 200 if scalar @{$old_errors} > 200;
		&subs::setting_setter({ app => 'terminal', setting => 'errors', value => encode_json $old_errors });
	}
	$c->render(json => []);
}

# POST /manager/window_closer
sub action_27792 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	# Closing the app closes its padlock: the grant is dropped before the window
	# goes, so reopening it (or the app after a restart) opens locked.
	if (grep { $_ eq $app } @media_unlock_apps) {
		my $device = &media_unlock_device($c);
		&media_unlock_clear($device, $app) if length $device;
	}
	# Closing a private app relocks private at once: the device grant goes and
	# any other private window in this tab closes, so the next look needs a
	# fresh fingerprint (the same rule Gallery already follows).
	if (&subs::app_private_now($app) && &subs::private_revealed()) {
		&private_relock($c, $c->param('browser_tab_id'), { skip_app => $app, only_if_last => 1 });
	}
	&subs::window_closer($app, $c->param('browser_tab_id'));
	my $settings = &subs::settings_grabber({ app => &subs::unformat_name($app) });

	if ($settings->{'enc'} eq 'on') {
		&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => &subs::session_suds($c) });
	}
	else {
		&subs::file_decrypter({ app => $app, timestamp => $timestamp, suds => &subs::session_suds($c) });
	}
	$c->render('text' => 'ok');
}

# POST /manager/terminal
sub action_27819 {
	my $c = shift;
	# A shell command is the trusted rung of the peer ladder: a resident peer
	# session reaches /manager but may not run one here.
	unless (&peer_action_gate($c, 'command')) {
		$c->rendered(403);
		return;
	}
	my $timestamp = $c->param('timestamp');
	$c->render(text => 'ok');

	if ($c->param('command') eq 'telephone') {
		&subs::telephone_contacts_check();
		&subs::telephone_call_log_check();
	}
	else {
		my $return = &subs::run_command('terminal',$c->param('command'),$timestamp,{ terminal => 1 });
	}
	$c->render('text' => 'ok');
}

# GET /manager/file/information
sub action_28093 {
	my $c = shift;
	my $file = $c->param('file');
	my $app = $c->param('app');
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $mouse = eval { return decode_json $c->param('mouse') } || {};
	my $scope = $c->param('scope');
	my $timestamp = $c->param('timestamp');
	my $uuid = &subs::random_string_creator(12);
	my $appt = &subs::db_select('appointments', undef, { uuid => $app_uuid, app => $app })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];
	@{$files} = grep { $_->{'uuid'} eq $file_uuid } @{$files};
	$file = $files->[0];
	if ($file->{'ocr'}) {
		$file->{'ocr'} = &subs::note_decrypter(&subs::session_suds($c), $file->{'ocr'}, $file->{'server_time'});
		$file->{'ocr'} = &subs::html_text($file->{'ocr'});
		$file->{'ocr'} =~ s/\n/<br>/gi;
	}


	my $returner = { app => $app, mouse => $mouse, uuid => $uuid, file => $file, appt => $appt };
	$returner->{'appts'} = &log_reader({ app => $app, timestamp => $appt->{'timestamp'}, filter => 'all', scope => $scope, view => 'appointment_details' });
	$c->param('duty' => 'information');
	my $job = &rock_and_roll($c);

	$returner->{'id'} = 'file_information_' . $uuid;
	$returner->{'html'} = $c->render_to_string(
		template => 'file_information',
		file => $file,
		app => $app,
		mouse => $mouse,
		uuid => $uuid,
		job => $job,
		appt => $appt,
		appts => $returner->{'appts'},
	);
	$c->render(json => $returner);
}

# POST /manager/file/information_updater
sub action_28131 {
	my $c = shift;
	my $attribute = $c->param('attribute');
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $app = $c->param('app');
	my $value = $c->param('value');

	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];

	foreach my $f ( @{$files} ) {
		if ($file_uuid eq $f->{'uuid'}) {
			if ($attribute eq 'warranty') {
				$value = &subs::ago_calc($value, &subs::rightNow());
				$appt->{'warranty'} = $value;
			}
		}
	}
	my $jf = encode_json $files;
	&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $jf, warranty => $appt->{'warranty'} }, { uuid => $appt->{'uuid'}, app => $appt->{'app'} });

	$c->render(json => { value => $value, files => $files, appt => $appt });

}

# GET /manager/cards
sub action_28156 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $mode = &subs::setting_grabber({ app => 'cards', setting => 'mode' });
	my $history = &subs::cards_list($mode);
	my $variant = &subs::setting_grabber({ app => 'cards', setting => 'variant' });
	my $bank = &subs::setting_grabber({ app => 'cards', setting => 'solitaire_bank' });
	my $blackjack_bank = &subs::setting_grabber({ app => 'cards', setting => 'blackjack_bank' });
	my $contents = $c->render_to_string(
		template => 'cards',
		history => $history,
		mode => $mode,
		variant => $variant,
		bank => $bank,
		blackjack_bank => $blackjack_bank
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'cards', contents => $contents }, $timestamp);
	$c->render('text' => $website);
}

# GET /manager/card_picker
sub action_28170 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $new_card = $c->param('new_card');
	my $tree = &subs::inventory_grabber();

	# The mode bar sends the mode it just chose, so the reply does not depend on
	# that choice's setting write having landed first; a touch on the card passes
	# no mode and reads the stored one.
	my $mode = $c->param('mode');
	$mode = &subs::setting_grabber({ app => 'cards', setting => 'mode' })
		unless defined $mode && length $mode;


	my $history = [];

	if ($mode && $mode ne 'all') {
		$history = &subs::cards_list($mode);
	}
	elsif ($mode eq 'all') {
		my $cards = `ls ./public/images/cards`;
		my @cards = split /\n/, $cards;
		foreach my $ca ( @cards ) {
			my @ca = split /\./, $ca;
			my @stat = stat './public/images/cards/' . $ca;
			push @{$history}, { title => $ca[0], timestamp => $stat[10] * 1000 };
		}
	}

	my ($card,$stream,$title,$spread_cards);
	if ($new_card eq 'new') {
		if ($mode eq 'day') {
			$card = &card_of_the_day();
			$title = $card;
			$title =~ s/.png$//gi;
		}
		elsif ($mode eq 'week') {
			$card = &card_of_the_week();
			$title = $card;
			$title =~ s/.png$//gi;
		}
		elsif ($mode eq 'month') {
			$card = &card_of_the_month();
			$title = $card;
			$title =~ s/.png$//gi;
		}
		elsif ($mode eq 'year') {
			$card = &card_of_the_year();
			$title = $card;
			$title =~ s/.png$//gi;
		}
		elsif ($mode eq 'spread') {
			my (@cards, @names, @labels);
			for (my $n = 0; $n <= 2; $n++) {
				my ($ca,$car);

				$ca = &random_card_picker();
				$car = './public/images/cards/' . $ca;
				while (grep { $car eq $_ } @cards) {

					$ca = &random_card_picker();
					$car = './public/images/cards/' . $ca;

				}

				$cards[$n] = $car;
				(my $name = $car) =~ s{^\./public/images/cards/}{};
				push @names, $name;
				(my $label = $ca) =~ s/.png$//gi;
				push @labels, &subs::format_name($label);
			}
			# The spread is three deck files side by side. The reply carries the
			# names and the browser draws three pictures; the old montage needed
			# an image tool and silently lost cards when it was missing.
			$title = join(' - ', @labels);
			splice @{$history}, 10;
			$spread_cards = \@names;
		}
		else {
			$card = &random_card_picker();
			$title = $card;
			$title =~ s/.png$//gi;
		}
		# The day/week/month/year writers store the draw themselves, after the
		# history above was read. Read it again so this reply's rail carries the
		# new draw now, instead of showing it only on the next click.
		$history = &subs::cards_list($mode) if ($mode // '') =~ /^(?:day|week|month|year)$/;
	}
	else {
		my $latest = (ref $history->[0] eq 'HASH') ? $history->[0] : undef;
		if (!$latest) {
			# A first open has no history yet; show the deck's own cover.
			$card = 'title.png';
		}
		elsif ($latest->{'stream'}) {
			$stream = $latest->{'stream'};
			$title = $latest->{'title'};
		}
		elsif (ref $latest->{'cards'} eq 'ARRAY') {
			$spread_cards = $latest->{'cards'};
			$title = $latest->{'title'};
		}
		else {
			$card = $latest->{'title'} . '.png';
			$title = $latest->{'title'};
		}
	}

	if (($mode eq 'free' || $mode eq 'cycle' || $mode eq 'spread') && $new_card eq 'new') {
		splice @{$history}, 40;
		my %entry = ( title => $title, timestamp => $timestamp );
		if (ref $spread_cards eq 'ARRAY') { $entry{'cards'} = $spread_cards }
		else { $entry{'stream'} = $stream }
		unshift @{$history}, \%entry;
		&subs::cards_list_write($mode, $history);
	}

	# The info button reads the deck's own text for the card(s) on the table. A
	# spread carries one entry per card so each name keeps its meaning.
	my @descriptions;
	if (ref $spread_cards eq 'ARRAY') {
		foreach my $name ( @{$spread_cards} ) {
			(my $label = $name) =~ s/\.png$//i;
			push @descriptions, { name => &subs::format_name($label), text => ($tree->{$name} // '') };
		}
	}
	elsif (defined $card && defined $tree->{$card} && length $tree->{$card}) {
		push @descriptions, { name => &subs::format_name($title), text => $tree->{$card} };
	}

	foreach my $h ( @{$history} ) {
		$h->{'description'} = $tree->{$h->{'title'} . '.png'};
		if (ref $h->{'cards'} eq 'ARRAY') {
			$h->{'descriptions'} = [ map {
				(my $label = $_) =~ s/\.png$//i;
				{ name => &subs::format_name($label), text => ($tree->{$_} // '') }
			} @{$h->{'cards'}} ];
		}
	}
	my $html = $c->render_to_string(
		template => 'cards',
		history => $history,
		mode => $mode,
		variant => &subs::setting_grabber({ app => 'cards', setting => 'variant' }),
		bank => &subs::setting_grabber({ app => 'cards', setting => 'solitaire_bank' }),
		blackjack_bank => &subs::setting_grabber({ app => 'cards', setting => 'blackjack_bank' })
	);
	$c->render(json => {
		html => $html,
		description => (defined $card ? $tree->{$card} : undef),
		title => &subs::format_name($title),
		filename => $card,
		history => $history,
		mode => $mode,
		stream => $stream,
		cards => $spread_cards,
		descriptions => \@descriptions
	});
}

# GET /manager/synth
sub action_28384 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $settings = &subs::settings_grabber({ app => 'synth' });
	my $piano = $gb::piano;
	my $ratio = $piano->[0]->{'__specs'}->{'ratio'};



	for (my $n = 2; $n <= 13; $n++) {
		$piano->[$n]->{'freq'} = $piano->[$n - 1]->{'freq'} * $ratio;
	}


	my $contents = $c->render_to_string(
		template => 'synth',
		window_maker => $c->param('window_maker'),
		piano => $piano,
		settings => $settings
	);
	my $website = &Manager::window_maker({ settings => $settings, user_agent => $c->param('user_agent'), app => 'synth', contents => $contents }, $timestamp);
	$c->render('text' => $website);
#	&appointment_writer($c, {
#		app => 'synth',
#		timestamp => $timestamp,
#		type => 'open',
#	});
}

# GET /manager/studio
sub action_28412 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $songs = &subs::db_select('appointments', undef, { type => 'studio' })->hashes;
	my $settings = &subs::settings_grabber({ app => 'studio' });
	my $data = eval { return decode_json $c->param('data') } || {};
	my $last_song;
	if ($data->{'settings'}) {
		foreach my $s ( @{$data->{'settings'}} ) {
			if ($s->{'setting'} && $s->{'value'}) {
				$settings->{$s->{'setting'}} = $s->{'value'};
				&subs::setting_setter({ app => 'studio', setting => $s->{'setting'}, value => $s->{'value'} });
			}
		}
	}
	# The pedalboard library is house-wide, but an older Studio kept it on this
	# machine's device row. Publish the library this page shows to the house row
	# once, so the other machines see the boards that were already saved here;
	# a house row that exists is never overwritten by this migration.
	if (defined $settings->{'pedalboards'} && length $settings->{'pedalboards'}) {
		my $house = eval { &subs::setting_grabber({ app => 'studio', setting => 'pedalboards', device => &subs::warranty_device() }) };
		if (!defined $house || !length $house) {
			&subs::setting_setter({ app => 'studio', setting => 'pedalboards', value => $settings->{'pedalboards'} });
		}
	}
	# A save may have merged a board saved on another machine into the house
	# library. Answer with what the house now holds, so the page's Saved
	# pedalboards list can pick up the union without a reload.
	$settings = &subs::settings_grabber({ app => 'studio' }) if $data->{'settings'};


	if ($data->{'last_song'}) {
		$last_song = $data->{'last_song'};
		$settings->{'last_song'} = $data->{'last_song'};
		&subs::setting_setter({ app => 'studio', setting => 'last_song', value => $data->{'last_song'} });
	}

	foreach my $song ( @{$songs} ) {
		$song->{'data'} = eval { return decode_json $song->{'data'} } || {};
		if ($song->{'uuid'} eq $settings->{'last_song'}) {
			$last_song = $song;
			if (grep { $_->{'setting'} ne 'channel_count' } @{$data->{'settings'}} ) {
				$settings->{'channel_count'} = $last_song->{'data'}->{'admin'}->{'settings'}->{'channel_count'} || $settings->{'channel_count'};
			}
		}
	}
	my $contents = $c->render_to_string(
		template => 'studio/studio',
		window_maker => $c->param('window_maker'),
		songs => $songs,
		settings => $settings,
		last_song => $last_song
	);
	my $html = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'studio', contents => $contents }, $timestamp);
	$c->render(json => {
		html => $html,
		settings => $settings
	});
}

# GET /manager/studio/plug/select
sub action_28457 {
	my $c = shift;
	my $constraints = eval { return decode_json $c->param('constraints') } || {};
	my $apps = eval { return decode_json $c->param('apps') } || [];
	my $screen_share = $c->param('screenShare');
	my $channel = $c->param('channel');
	my $direction = $c->param('direction');
	my $information = eval { return decode_json $c->param('information') } || {};
	$information = {} unless ref $information eq 'HASH';
	my $channels = eval { return decode_json $c->param('channels') } || [];
	$channels = [] unless ref $channels eq 'ARRAY';
	$channels = [ grep { defined $_ && !ref $_ && $_ =~ /\A\d+\z/ } @{$channels} ];

	# An input's picker also offers this machine's capture sources, so a take
	# can name the microphone it means instead of taking the default. The plan
	# is the truth: the source the channel's input number already names is the
	# one the picker opens on.
	my $sources = [];
	my $input_node = '';
	my $input = $information->{'input'};
	$input = 0 unless defined $input && !ref $input && $input =~ /\A\d+\z/;
	if (defined $direction && $direction eq 'input') {
		$sources = eval { &subs::audio_capture_sources() } || [];
		my $plan = eval { &subs::audio_plan_read() } || { sources => [] };
		# A source is this machine's when it names no machine, or names this
		# one: Sound's form and the engine both write the hostname.
		require JawnOS::Audio::Plan;
		my ($source) = grep {
			($_->{'kind'} || '') eq 'input'
				&& JawnOS::Audio::Plan::audio_plan_on_this_machine($_->{'machine'})
				&& ($_->{'channel'} || 0) == $input
		} @{ $plan->{'sources'} || [] };
		$input_node = $source ? ($source->{'node'} || '') : '';
	}

	my $html = $c->render_to_string(
		template => 'studio/plug_selection',
		constraints => $constraints,
		channel => $channel,
		screen_share => $screen_share,
		apps => $apps,
		channels => $channels,
		direction => $direction,
		information => $information,
		sources => $sources,
		input => $input,
		input_node => $input_node,
	);
	$c->render(json => {
		constraints => $constraints,
		channel => $channel,
		apps => $apps,
		screen_share => $screen_share,
		html => $html,
	});
}

# POST /manager/studio/input/node
# The input picker's save: the plan's input source on this device channel now
# captures the named PipeWire/Pulse source (or the machine's default, when the
# name is empty). The answer is the saved plan, so the page never guesses.
sub action_28458 {
	my $c = shift;
	my $answer = eval {
		&subs::audio_plan_source_node_write($c->param('channel'), $c->param('node'))
	};
	$answer = { ok => 0, error => ($@ ? "$@" : 'the input source could not be saved') }
		unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# The take-file contract. The engine writes a WAV; a browser video recording is
# uploaded as one of four containers. Both live as one direct child of the
# recording folder named `studio-take-<epoch>-<n>[-ch<ch>].<ext>`, and the name
# alone decides the type the route serves and the engine may read.
our %studio_take_content_type = (
	wav  => 'audio/wav',
	webm => 'video/webm',
	mp4  => 'video/mp4',
	mkv  => 'video/x-matroska',
	mov  => 'video/quicktime',
);

# A browser video take is uploaded as plain container bytes: the engine reads
# the file directly, so it is never encrypted. One take is capped at 1 GiB,
# which holds a long 1080p recording at the page's default bit rate and stays
# well inside the app's request limit.
our %studio_video_take_ext = map { $_ => 1 } qw(webm mp4 mkv mov);
our $studio_video_take_max_bytes = 1024 * 1024 * 1024;

# Map an uploaded take's declared type (codec parameters dropped) or its file
# name to one of the four video extensions. Undefined means "not a video take".
sub studio_video_take_extension {
	my ($type, $name) = @_;
	my %by_type = (
		'video/webm'       => 'webm',
		'video/mp4'        => 'mp4',
		'video/matroska'   => 'mkv',
		'video/x-matroska' => 'mkv',
		'video/quicktime'  => 'mov',
	);
	if (defined $type && !ref $type && length $type) {
		my $base = lc $type;
		$base =~ s/;.*//s;
		$base =~ s/\A\s+|\s+\z//g;
		return $by_type{$base} if $by_type{$base};
	}
	if (defined $name && !ref $name && $name =~ /\.([A-Za-z0-9]+)\z/) {
		my $ext = lc $1;
		return $ext if $studio_video_take_ext{$ext};
	}
	return undef;
}

# The engine writes a take inside the recording folder. Saving the song adopts
# that file into the song's own folder, on this server: one copy per distinct
# source, one uuid shared by every take that indexes the same audio, and the
# engine's original handed back for removal once the copy is encrypted. A
# source outside the take-file rule is left alone, so a hand-edited song cannot
# make Save read or delete an arbitrary file.
#
# The path is the take-file URL's own `file` argument, not a request field. The
# route that serves a take and this adoption therefore agree on exactly one
# shape: a direct child of the recording folder named `studio-take-*.<ext>`,
# where the extension is the engine's WAV or a browser video container.
sub studio_engine_take_source_path {
	my ($src) = @_;
	return undef unless defined $src && !ref $src && length $src;
	return undef unless $src =~ m{\A/manager/studio/take_file\?(?:.*&)?file=([^&]+)};
	my $path = uri_decode($1);
	my $folder = &studio_take_folder();
	return undef unless defined $folder && length $folder;
	my ($volume, $dir, $base) = File::Spec->splitpath($path);
	return undef unless defined $dir && length $dir
		&& $base =~ /\Astudio-take-\d+-\d+(?:-ch\d+)?\.(?:wav|webm|mp4|mkv|mov)\z/;
	my $parent = Cwd::abs_path($dir);
	my $root = Cwd::abs_path($folder);
	return undef unless defined $parent && defined $root && $parent eq $root;
	my $abs = Cwd::abs_path($path);
	return (defined $abs && -f $abs && -r $abs) ? $abs : undef;
}

# Adopt every unsaved engine take in `$data` into `$location`. Returns the
# count adopted and the original paths to remove after the song is encrypted.
# A take that already has a uuid, or whose source is not an engine take-file,
# is untouched.
sub studio_engine_take_adopt {
	my ($data, $location, $app, $server_time, $files) = @_;
	my $answer = { adopted => 0, remove => [] };
	return $answer unless ref $data eq 'HASH' && ref $files eq 'ARRAY';
	return $answer unless defined $location && length $location && defined $app;
	my $app_path = &subs::path_name($app);
	my (%known, %originals);
	foreach my $channel (sort { $a <=> $b } grep { /\A\d+\z/ } keys %{$data}) {
		my $takes = $data->{$channel}->{'mixer'}->{'out'};
		next unless ref $takes eq 'ARRAY';
		for my $index (0 .. $#$takes) {
			my $take = $takes->[$index];
			next unless ref $take eq 'HASH' && !$take->{'uuid'};
			my $source = &studio_engine_take_source_path($take->{'src'});
			next unless defined $source;
			if ($known{$source}) {
				$take->{'uuid'} = $known{$source}{'uuid'};
				$take->{'src'} = $known{$source}{'src'};
				next;
			}
			require File::Path;
			File::Path::make_path($location) unless -d $location;
			my $source_ext = 'wav';
			if ($source =~ /\.([A-Za-z0-9]+)\z/ && $studio_take_content_type{lc $1}) {
				$source_ext = lc $1;
			}
			my $stem = $app_path . '_' . $server_time . '_' . $channel . '_' . $index;
			my $target = File::Spec->catfile($location, $stem . '.' . $source_ext);
			my $n = 1;
			while (-e $target) {
				$target = File::Spec->catfile($location, $stem . '-' . $n . '.' . $source_ext);
				$n++;
			}
			next unless copy($source, $target);
			my $take_uuid = &subs::random_string_creator(17);
			my $url = '/file_open?file=' . uri_encode($target)
				. '&app=' . $app . '&timestamp=' . ($server_time // '');
			$take->{'uuid'} = $take_uuid;
			$take->{'src'} = $url;
			push @{$files}, { f => $target, uuid => $take_uuid, type => 'recording' };
			$known{$source} = { uuid => $take_uuid, src => $url };
			$originals{$source} = 1;
			$answer->{'adopted'}++;
		}
	}
	$answer->{'remove'} = [ sort keys %originals ];
	return $answer;
}

# POST /manager/studio/save
sub action_28480 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app')) || 'studio';
	my $app_path = &subs::path_name($app);
	my $timestamp = $c->param('timestamp');
	my $name = $c->param('name');
	my $init = &subs::setting_initializer($app,$timestamp);
	my $jdata = $c->param('studio');
	my $data = eval { decode_json $jdata };
	my $duration = $c->param('duration');
	my $notepad = $c->param('notepad');
	my $uuid = &subs::random_string_creator(20);
	my @files;
	my $rec_folder = &subs::misc_machine_setting('rec_location');
	my $rec_home = &subs::home($rec_folder);
	my $take_location = (defined $rec_home && length $rec_home) ? $rec_home . '/' . $app_path : '';
	foreach my $u ( @{$c->req->uploads} ) {
		my $location = length $take_location ? $take_location : (&subs::home($rec_folder) . '/' . $app_path);
		my $take_uuid = &subs::random_string_creator(17);
		my @filename = split '_', (split /\./, $u->filename)[0];
		my $channel = $filename[-2];
		my $take = $filename[-1];
		$data->{$channel}->{'mixer'}->{'out'}->[$take]->{'uuid'} = $take_uuid;
		my $filename = $location . '/' . &subs::path_name($u->filename);
		system('mkdir', '-p', $location) unless -e $location;
		$u->move_to($filename);
		push @files, { f => $filename, uuid => $take_uuid, type => 'recording' };
	}
	my $server_time = &subs::rightNow();
	# An engine take already lives on this server. Save adopts it in place: the
	# WAV is copied into the song's folder, gets a uuid and a portable
	# /file_open URL, and the engine's temporary copy is removed after the song
	# is encrypted. No take travels through the browser twice.
	my $adopted = length $take_location
		? &studio_engine_take_adopt($data, $take_location, $app, $server_time, \@files)
		: { adopted => 0, remove => [] };
	# An import lives in the recording folder already; Save adopts it into the
	# song's file list (and seals it) exactly like a recorded take. A malformed
	# entry, a path outside the recording folder, or a uuid the song already
	# names is dropped rather than trusted.
	my $imports = eval { decode_json($c->param('imports_json') // '') };
	$imports = [] unless ref $imports eq 'ARRAY';
	my $jfile = encode_json \@files;

	$jdata = encode_json $data;
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		data => $jdata,
		notes => &subs::note_encrypter(&subs::session_suds($c),$notepad),
		type => 'studio',
		file => $jfile,
		uuid => $uuid,
		duration => $duration || '1000',
		server_time => $server_time
	};

#	&appointment_writer($c,$write);

	if ($c->param('uuid') && $c->param('uuid') ne 'undefined') {
		$uuid = $c->param('uuid');
		$write->{'uuid'} = $uuid;
		my $song_saved = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
		my $old_files = eval { return decode_json $song_saved->{'file'} } || [];
		my $old_data = eval { decode_json($song_saved->{'data'} // '') };
		if (ref $old_data eq 'HASH' && ref $old_data->{'admin'} eq 'HASH'
			&& ref $old_data->{'admin'}->{'note_chart'} eq 'HASH') {
			$data->{'admin'} = {} unless ref $data->{'admin'} eq 'HASH';
			$data->{'admin'}->{'note_chart'} = $old_data->{'admin'}->{'note_chart'}
				unless ref $data->{'admin'}->{'note_chart'} eq 'HASH';
		}
		push @files, @{$old_files};
		&studio_media_import_collect($imports, $take_location, &studio_take_folder(), \@files);
	 	$write->{'file'} = encode_json \@files;
		&studio_notes_song_attach($data, \@files) if defined &studio_notes_song_attach;
		$write->{'data'} = encode_json $data;
		&subs::db_update('appointments', $write, { uuid => $uuid, app => $app });
	}
	else {
		&studio_media_import_collect($imports, $take_location, &studio_take_folder(), \@files);
		$write->{'file'} = encode_json \@files;
		&studio_notes_song_attach($data, \@files) if defined &studio_notes_song_attach;
		$write->{'data'} = encode_json $data;
		&appointment_writer($c,$write);
	}

	&subs::setting_setter({ app => 'studio', setting => 'last_song', value => $uuid });
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => &subs::session_suds($c) });
	# The adopted copies are encrypted and the song is written; the engine's
	# temporary WAV is now a duplicate, so it goes. A path shared by two takes
	# was copied once and is removed once here.
	foreach my $path ( @{ $adopted->{'remove'} || [] } ) {
		unlink $path if defined $path && -f $path;
	}
	my $songs = &subs::db_select('appointments', undef, { type => 'studio' })->hashes;
	my $song_select = $c->render_to_string(
		template => 'studio/song_select',
		songs => $songs,
		last_song => $uuid
	);
	$c->render(json => { app => $app, uuid => $uuid, studio => $data, songs => $songs, song_select => $song_select });
}

# GET /manager/studio/load
sub action_28546 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $song = &subs::db_select('appointments', undef, { type => 'studio', uuid => $uuid })->hashes->[0];
	my $data = decode_json $song->{'data'};
	my $misc_settings = &misc_setting_list();
	$data->{'admin'}->{'name'} = $song->{'app'};
	$data->{'admin'}->{'uuid'} = $song->{'uuid'};
	my $files = eval { return decode_json $song->{'file'} } || [];
	foreach my $d ( keys %{$data} ) {
		if ($data->{$d}->{'mixer'}) {
			if (eval { @{$data->{$d}->{'mixer'}->{'out'}} }) {
				my $out = $data->{$d}->{'mixer'}->{'out'};
				foreach my $o ( @{$out} ) {
					if ($o->{'uuid'}) {
						my @files = grep { $_->{'uuid'} eq $o->{'uuid'} } @{$files};
						my $file = $files[0];
						$o->{'src'} = '/file_open?file=' . uri_encode $file->{'f'} . '&app=' . $song->{'app'} . '&timestamp=' . $song->{'server_time'};

					}
				}
			}
		}
	}
	&subs::setting_setter({ app => 'studio', setting => 'last_song', value => $uuid });
	$c->render(json => { app => $song->{'app'}, uuid => $song->{'uuid'}, studio => $data, song => $song });
}

# GET /manager/studio/last_song
#
# The song this machine opened last, for the Guide's app-action bridge and the
# spoken "load my last song". The Studio window already keeps the uuid in its
# `last_song` setting when it loads a song; this reads the same setting and the
# song row it names, without opening a window or changing the setting. No saved
# song, or a uuid whose row is gone, is an honest zero rather than a guess.
sub action_28547 {
	my $c = shift;
	my $uuid = &subs::setting_grabber({ app => 'studio', setting => 'last_song' }) || '';
	$uuid = '' unless $uuid =~ /^[A-Za-z0-9_\-]+$/;
	my $song = length $uuid
		? &subs::db_select('appointments', undef, { type => 'studio', uuid => $uuid })->hashes->[0]
		: undef;
	unless ($song) {
		$c->render(json => { ok => 0, error => 'There is no last song yet.' });
		return;
	}
	my $name = $song->{'app'} // '';
	$name = &subs::format_name($name) if length $name;
	$c->render(json => {
		ok => 1,
		uuid => $song->{'uuid'},
		app => ($song->{'app'} // ''),
		name => $name,
	});
}

# POST /manager/studio/delete
sub action_28573 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $studio = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid, type => 'studio' })->hashes->[0];
	my $deleter = &delete_app($studio->{'app'},$studio->{'uuid'},$studio->{'server_time'},'studio delete');
	$c->render(json => { 'status' => 'ok' });
}

# GET /manager/twirl
sub action_29083 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $contents = $c->render_to_string(
		settings => &subs::settings_grabber({ app => 'twirl' }),
		template => 'twirl',
		window_maker => $c->param('window_maker')
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'twirl', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# GET /manager/ide
sub action_30779 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');

	my $website = &ide_opener({ timestamp => $timestamp });
	$c->render(json => $website);
}

# POST /manager/ide/folder_selector
sub action_30859 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $folder = $c->param('folder');
	my $search = $c->param('search');
	my $previous = &subs::setting_grabber({ app => 'ide', setting => 'folder_selector' });
	# a chosen root that actually changed starts clean: folders remembered under the
	# old root have no rows here to unfold into. An empty folder is the start-menu
	# open, which keeps whatever the person had unfolded.
	if (defined $folder && length $folder && $folder ne ($previous // '')) {
		&subs::setting_setter({ app => 'ide', setting => 'open_folders', value => '[]' });
	}
	&subs::setting_setter({ app => 'ide', setting => 'folder_selector', value => $folder });
	my $website = &ide_opener({ timestamp => $timestamp, folder => $folder, search => $search });
	$c->render(json => $website);
}

# POST /manager/ide/folder_open
sub action_30875 {
	my $c = shift;
	my $folder = &subs::home($c->param('folder'));
	unless (&subs::path_is_under($folder, &subs::home('~'), '/sdcard', '/storage')) {
		return $c->render(json => { html => '' }, status => 403);
	}
	my $files = &subs::ide_folder_listing($folder);
	my $html = $c->render_to_string(template => 'apps/ide_files', files => $files);
	$c->render(json => { html => $html });
}

# POST /manager/ide/mode
# Which surface the IDE shows: the project tree and editor (files), the
# conversation rail and inline chat (agent), or the shared claim board (claims).
# The landing queue is the Claims pane's Land subpill now; a legacy 'land'
# request maps to claims. The value is a closed set, so a misspelled mode cannot
# leave the window with no surface.
sub action_30891 {
	my $c = shift;
	my $mode = $c->param('mode') // '';
	unless ($mode eq 'files' || $mode eq 'agent' || $mode eq 'claims' || $mode eq 'land') {
		$c->render(json => { ok => 0, error => 'mode must be files, agent or claims' }, status => 400);
		return;
	}
	$mode = 'claims' if $mode eq 'land';
	&subs::setting_setter({ app => 'ide', setting => 'mode', value => $mode });
	$c->render(json => { ok => 1, mode => $mode });
}

# POST /manager/ide/claims/vote
# The house person's thumbs up or down on a job in the IDE's Claims pane, so it
# can be prioritized in the Audit panel. A vote of none clears it.
sub action_30892 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $vote = lc($c->param('vote') // '');
	$vote = 'none' if $vote eq '' || $vote eq 'clear';
	unless ($id =~ /^\d{1,12}$/ && ($vote eq 'up' || $vote eq 'down' || $vote eq 'none')) {
		$c->render(json => { ok => 0, error => 'id and vote (up, down or none) are required' }, status => 400);
		return;
	}
	my $r = eval { &subs::intelligence_claim_job_vote($id, $vote) };
	$r = { ok => 0, error => 'could not save the vote' } unless ref $r eq 'HASH';
	if ($r->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => { ok => 1, id => ($r->{'id'} // $id), vote => ($r->{'vote'} // $vote) });
		return;
	}
	$c->render(json => { ok => 0, error => ($r->{'error'} // 'could not save the vote') }, status => 400);
}

# POST /manager/ide/claims/delete
# Remove a job and its slices from the shared board (the Claims pane's trash can,
# after its confirmation).
sub action_30893 {
	my $c = shift;
	my $id = $c->param('id') // '';
	unless ($id =~ /^\d{1,12}$/) {
		$c->render(json => { ok => 0, error => 'id is required' }, status => 400);
		return;
	}
	my $r = eval { &subs::intelligence_claim_job_delete($id) };
	$r = { ok => 0, error => 'could not remove the job' } unless ref $r eq 'HASH';
	if ($r->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		my $removed = ref $r->{'removed'} eq 'ARRAY' ? $r->{'removed'} : [ ($r->{'id'} // $id) ];
		$c->render(json => { ok => 1, id => ($r->{'id'} // $id), removed => $removed });
		return;
	}
	$c->render(json => { ok => 0, error => ($r->{'error'} // 'could not remove the job') }, status => 400);
}

# GET /manager/controller
# The handheld's home: eight tiles for the apps it is allowed to reach, so the
# controller opens on a launcher instead of a desk full of windows.
sub action_44001 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $contents = $c->render_to_string(
		template => 'apps/controller',
		window_maker => $c->param('window_maker'),
		power_actions => [ &subs::power_actions() ],
		power_status => eval { &subs::power_status() } || {},
		sound_status => eval { &subs::sound_status() } || {},
		clock_zone => (&subs::misc_setting('clock_timezone') || 'America/New_York')
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'controller', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# GET /manager/controller/volume
# The launcher's volume panel: the master output this machine plays through and
# the three source channels the house mixes into it. A channel is a gain its
# player multiplies in, so it survives a machine with no card; master writes the
# machine's own mixer and says so when there is none.
sub action_44002 {
	my $c = shift;
	my $status = eval { &subs::sound_status() } || { ok => 0, error => 'the sound reading failed' };
	$status->{'channels'} = eval { &subs::sound_channels() } || {}
		unless ref $status->{'channels'} eq 'HASH';
	$c->render(json => $status);
}

# POST /manager/controller/volume
sub action_44003 {
	my $c = shift;
	my $channel = $c->param('channel') // '';
	my $volume = $c->param('volume');
	my $muted = $c->param('muted');
	my $answer;
	if ($channel eq 'master') {
		my $status = eval { &subs::sound_status() } || {};
		my $output = ref $status->{'output'} eq 'HASH' ? $status->{'output'} : undef;
		if (!$status->{'ok'} || !$output) {
			$c->render(json => { ok => 0, supported => 0, error => 'No sound card',
				channels => eval { &subs::sound_channels() } || {} });
			return;
		}
		if (defined $volume && length $volume) {
			$answer = eval { &subs::sound_set('output', $output->{'id'}, $volume) };
		}
		elsif (defined $muted && length $muted) {
			$answer = eval { &subs::sound_mute('output', $output->{'id'}, $muted eq '1' ? 1 : 0) };
		}
		else {
			$answer = { ok => 0, error => 'nothing to change' };
		}
	}
	else {
		$answer = eval { &subs::sound_channel_set($channel, $volume, $muted) };
		if (ref $answer eq 'HASH' && $answer->{'ok'}) {
			my $status = eval { &subs::sound_status() } || {};
			$answer = { %{$status}, %{$answer} };
		}
	}
	$answer = { ok => 0, error => 'The volume could not be set.' } unless ref $answer eq 'HASH';
	$answer->{'channels'} = eval { &subs::sound_channels() } || {}
		unless ref $answer->{'channels'} eq 'HASH';
	$c->render(json => $answer);
}

# GET /manager/games
# The Controller's Games tile lands on the shelf itself: the house's own games
# run from here, most recently played first, then the ROMs found under ~/roms
# with the two install buttons above them. The house games' recency comes from
# the play ledger. The scan is cheap (one directory walk) and every card carries
# the id the launch route checks against it.
sub action_44004 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $library = eval { &subs::game_library() } || { ok => 0, games => [], systems => [] };
	# One tile per house game, the card games sharing the recency of the table
	# played last. rank is the fixed tie-break, so a shelf nobody has touched
	# still reads Cards, Twirl, Pipedream, Minesweeper.
	my @jawnos_games = (
		{ key => 'cards', title => 'Cards', note => 'The card room: solitaire, spider, mahjong and blackjack',
			icon => '/images/decipherable/cards.png', rank => 0,
			projects => [ 'Solitaire', 'Spider Solitaire', 'Mahjong', 'Blackjack' ] },
		{ key => 'twirl', title => 'Twirl', note => 'The falling-block puzzle: A turns one way and B the other',
			icon => '/images/decipherable/tetris.png', rank => 1, projects => [ 'Twirl' ] },
		{ key => 'pipedream', title => 'Pipedream', note => 'Place the pipes before the liquid spills',
			icon => '/images/decipherable/tunnel.png', rank => 2, projects => [ 'Pipedream' ] },
		{ key => 'minesweeper', title => 'Minesweeper', note => 'Clear the field without hitting a mine',
			icon => '/images/decipherable/marker.png', rank => 3, projects => [ 'Minesweeper' ] },
	);
	# The play ledger writes a games appointment per game, its project the
	# name the game reports. A game with no row is simply unplayed (0).
	my $played = {};
	my $rows = eval {
		&subs::db_query(
			"select project, max(cast(timestamp as integer)) as last_at from appointments"
				. " where app = 'games' and project is not null and project != '' group by project"
		)->hashes;
	} || [];
	$played->{ $_->{'project'} } = $_->{'last_at'} // 0 for grep { ref $_ eq 'HASH' && defined $_->{'project'} } @{ $rows };
	for my $game (@jawnos_games) {
		$game->{'last_at'} = 0;
		for my $project (@{ $game->{'projects'} }) {
			my $at = $played->{$project} // 0;
			$game->{'last_at'} = $at if $at > $game->{'last_at'};
		}
	}
	@jawnos_games = sort {
		($b->{'last_at'} <=> $a->{'last_at'}) || ($a->{'rank'} <=> $b->{'rank'})
	} @jawnos_games;
	for my $game (@jawnos_games) {
		delete $game->{'projects'};
		delete $game->{'rank'};
	}
	my $contents = $c->render_to_string(
		template => 'apps/games',
		library => $library,
		emulators => &subs::game_emulator_present(),
		jawnos_games => \@jawnos_games,
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'games', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# GET /manager/games/library
# `revision=1` answers only the shelf's change marker, so an open page can poll
# it without a scan; the page reloads itself when the marker moves.
sub action_44005 {
	my $c = shift;
	if ($c->param('revision')) {
		my $revision = eval { &subs::game_revision() };
		return $c->render(json => { ok => 1, revision => (defined $revision ? $revision : '0') });
	}
	$c->render(json => eval { &subs::game_library() } || { ok => 0, games => [], systems => [] });
}

# GET /manager/games/art
# The picture beside a title, if the ROM folder has one. The path comes from the
# scan's index, never from the request: the id is the only thing a browser sends.
# The index is what keeps a page of cards from pinning the request loop: a scan
# behind every image is a tree walk per card.
sub action_44006 {
	my $c = shift;
	my $path = eval { &subs::game_art($c->param('id') // '') };
	unless (defined $path && length $path && -f $path) {
		$c->render(text => '', status => 404);
		return;
	}
	my ($suffix) = $path =~ /\.([^.]+)$/;
	my %type = (png => 'image/png', jpg => 'image/jpeg', jpeg => 'image/jpeg', webp => 'image/webp');
	$c->res->headers->content_type($type{lc($suffix // '')} // 'application/octet-stream');
	# A cover changes only when it is fetched again, so a revisit draws it from
	# the browser's own cache instead of asking this route for every card.
	$c->res->headers->cache_control('private, max-age=300');
	# reply->file finishes the response. Setting the content asset alone left
	# the request open, so every card waited five minutes for a cover that had
	# already been found.
	$c->reply->file($path);
}

# A game outlives the request that starts it: the kiosk has to stop, the
# emulator has to run, and the request is gone long before it ends. The
# subprocessor supervisor puts a warranty on a command and kills it when that
# expires, which left the kiosk stopped and the panel dark. A double fork under
# its own session hands the helper to init, where no request owns it.
sub game_helper_start {
	my ($script, @arguments) = @_;
	return 0 unless defined $script && length $script;
	my $pid = fork();
	return 0 unless defined $pid;
	if ($pid) {
		waitpid($pid, 0);
		return 1;
	}
	POSIX::setsid();
	my $child = fork();
	POSIX::_exit(0) if $child;
	open(STDIN, '<', '/dev/null');
	open(STDOUT, '>', '/dev/null');
	open(STDERR, '>', '/dev/null');
	no warnings 'exec';
	exec('sudo', '-n', $^X, $script, @arguments);
	POSIX::_exit(127);
}

# POST /manager/games/install
sub action_44007 {
	my $c = shift;
	my $what = $c->param('what') // '';
	unless ($what =~ /^(?:emulators|roms)$/) {
		$c->render(json => { ok => 0, error => 'The shelf offers only emulators and roms.' });
		return;
	}
	my $script = Cwd::abs_path('scripts/jawnos_game_install.pl');
	my $started = eval { &game_helper_start($script, $what) };
	$c->render(json => $started ? { ok => 1, what => $what } : { ok => 0, error => 'The installer could not start.' });
}

# GET /manager/games/install_status
# The helper runs detached, so it reports through one JSON row in /run. A row
# that is missing (or unreadable) is 'idle', not an error.
sub action_44008 {
	my $c = shift;
	my $status = { state => 'idle' };
	my $path = '/run/jawnos-games/install.json';
	if (-f $path) {
		my $raw = '';
		if (open(my $fh, '<', $path)) { local $/; $raw = <$fh> // ''; close $fh; }
		my $parsed = eval { Mojo::JSON->new->decode($raw) };
		$status = $parsed if ref $parsed eq 'HASH';
	}
	$status->{'installed'} = &subs::game_emulator_present() ? 1 : 0;
	$c->render(json => $status);
}

# POST /manager/games/launch
# The launcher is torn down when the kiosk stops, so the answer only says the
# helper started; if the library or the emulator is missing the page is told
# before anything is stopped.
sub action_44009 {
	my $c = shift;
	my $game = eval { &subs::game_by_id($c->param('id') // '') };
	unless (ref $game eq 'HASH') {
		$c->render(json => { ok => 0, error => 'That game is not in the library.' });
		return;
	}
	my $runner = &subs::game_runner($game->{'system'});
	unless (ref $runner eq 'HASH') {
		$c->render(json => { ok => 0, error => 'There is no emulator for this system.' });
		return;
	}
	if ($runner->{'missing'}) {
		$c->render(json => { ok => 0, error => 'Install the emulators first.' });
		return;
	}
	if ($runner->{'kind'} eq 'retroarch' && !&subs::game_emulator_present()) {
		$c->render(json => { ok => 0, error => 'Install the emulators first.' });
		return;
	}
	my $script = Cwd::abs_path('scripts/jawnos_game_launch.pl');
	# The runner id travels with the launch so the helper runs the same emulator
	# the route checked, not merely the system's default one.
	my $started = eval { &game_helper_start($script, $game->{'id'}, $runner->{'id'}) };
	$c->render(json => $started ? { ok => 1, title => $game->{'title'} } : { ok => 0, error => 'The emulator could not start.' });
}

# POST /manager/games/emulator
# The Systems picker saves one emulator per system. The choice is a house
# setting on this device, and the domain refuses any runner this machine cannot
# actually run, so a crafted request cannot store a broken pick.
sub action_44015 {
	my $c = shift;
	my $body = eval { $c->req->json } || {};
	$body = {} unless ref $body eq 'HASH';
	my $system = defined $body->{'system'} ? $body->{'system'} : $c->param('system');
	my $runner = defined $body->{'runner'} ? $body->{'runner'} : $c->param('runner');
	my $answer = eval { &subs::game_runner_choose($system // '', $runner // '') };
	$answer = { ok => 0, error => 'The emulator could not be saved.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# POST /manager/games/covers
# One detached helper looks up covers for the whole shelf. This request only
# starts it: the shelf's scan and the downloads belong to the helper, so a press
# never holds the manager's one request loop while a cover is fetched. A helper
# already running is not started twice: the page is told to keep polling its row.
sub action_44016 {
	my $c = shift;
	my $path = '/run/jawnos-games/covers.json';
	if (-f $path) {
		my $raw = '';
		if (open(my $fh, '<', $path)) { local $/; $raw = <$fh> // ''; close $fh; }
		my $status = eval { Mojo::JSON->new->decode($raw) };
		if (ref $status eq 'HASH' && ($status->{'state'} // '') eq 'running') {
			$c->render(json => { ok => 1, state => 'running' });
			return;
		}
	}
	my $script = Cwd::abs_path('scripts/rom_covers.pl');
	my $started = eval { &game_helper_start($script) };
	$c->render(json => $started ? { ok => 1 } : { ok => 0, error => 'The cover lookup could not start.' });
}

# GET /manager/games/covers/status
# The helper writes one JSON row in /run; a missing or unreadable row is
# 'idle', exactly as the install row behaves.
sub action_44017 {
	my $c = shift;
	my $status = { state => 'idle' };
	my $path = '/run/jawnos-games/covers.json';
	if (-f $path) {
		my $raw = '';
		if (open(my $fh, '<', $path)) { local $/; $raw = <$fh> // ''; close $fh; }
		my $parsed = eval { Mojo::JSON->new->decode($raw) };
		$status = $parsed if ref $parsed eq 'HASH';
	}
	$c->render(json => $status);
}

# GET /manager/games/launch_status
# The launch helper writes one row in /run before it hides the kiosk. The page
# reads it back, so a helper that failed on the way to the emulator says why
# instead of leaving "Starting..." on screen. A missing row is 'idle'.
sub action_44018 {
	my $c = shift;
	my $status = { state => 'idle' };
	my $path = '/run/jawnos-games/launch.json';
	if (-f $path) {
		my $raw = '';
		if (open(my $fh, '<', $path)) { local $/; $raw = <$fh> // ''; close $fh; }
		my $parsed = eval { Mojo::JSON->new->decode($raw) };
		$status = $parsed if ref $parsed eq 'HASH';
	}
	$c->render(json => $status);
}

# POST /manager/game_play
# A browser game reports its own touch, pause and stop. The domain keeps the
# same appointment shape the Gou's tick uses, so play time from the desk, the
# phone and the handheld all sit in one ledger.
sub action_44019 {
	my $c = shift;
	my $body = eval { $c->req->json } || {};
	$body = {} unless ref $body eq 'HASH';
	my $game = defined $body->{'game'} ? $body->{'game'} : $c->param('game');
	my $state = defined $body->{'state'} ? $body->{'state'} : $c->param('state');
	my $at = defined $body->{'at'} ? $body->{'at'} : $c->param('at');
	my $answer = eval { &subs::browser_game_play({ game => $game // '', state => $state // 'play', at => $at // 0 }) };
	$answer = { ok => 0, error => 'The play session could not be saved.' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# GET /manager/games/play
# A desk or a phone has no DOSBox of its own, so a DOS card opens the same game
# in js-dos: DOSBox compiled for the browser. The page is a window of its own,
# and only the card's id travels; the bundle route re-finds that id in the
# library. The native shelf remains the handheld's way in, so this is offered
# on the two devices that do not have one.
sub action_44024 {
	my $c = shift;
	my $game = eval { &subs::game_by_id($c->param('id') // '') };
	my $timestamp = $c->param('timestamp');
	unless (ref $game eq 'HASH' && &subs::game_browser_runnable($game)) {
		my $contents = '<div style="padding:22px;line-height:1.5;max-width:640px;">'
			. &subs::ui('That game cannot run in this browser.')
			. '</div>';
		my $website = &Manager::window_maker({
			user_agent => $c->param('user_agent'), app => 'dos',
			window_name => 'DOS', title => 'DOS', contents => $contents,
		}, $timestamp);
		$c->render(text => $website);
		return;
	}
	my $contents = $c->render_to_string(template => 'apps/games/player', game => $game);
	my $website = &Manager::window_maker({
		user_agent => $c->param('user_agent'), app => 'dos',
		window_name => $game->{'title'}, title => $game->{'title'}, contents => $contents,
	}, $timestamp);
	$c->render(text => $website);
}

# GET /manager/games/dos_bundle
# The game's own folder as a js-dos bundle: a zip whose .jsdos/dosbox.conf
# mounts C: and runs the card. The id is the only request value, and it is
# re-found in the library before any path is used; the bundle itself is built
# under the person's cache and served from there.
sub action_44025 {
	my $c = shift;
	my $bundle = eval { &subs::game_browser_bundle($c->param('id') // '') };
	unless (ref $bundle eq 'HASH' && $bundle->{'ok'}
		&& defined $bundle->{'path'} && length $bundle->{'path'} && -f $bundle->{'path'}) {
		my $error = (ref $bundle eq 'HASH' && defined $bundle->{'error'} && length $bundle->{'error'})
			? $bundle->{'error'} : 'The game bundle could not be made.';
		$c->render(text => $error, status => 404);
		return;
	}
	$c->res->headers->content_type('application/zip');
	$c->res->headers->cache_control('private, max-age=0');
	$c->reply->file($bundle->{'path'});
}

# GET /manager/controller/config
# The Configuration tile used to open the house's Configure app, which is a desk
# of settings a handheld cannot comfortably use. It opens this sublauncher
# instead: four machine settings and the emulator's own knobs, one press each.
sub action_44010 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $contents = $c->render_to_string(template => 'controller/config');
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'controller', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# GET /manager/controller/time
# Time settings for the handheld: the zone the launcher and the taskbar read,
# and what the machine's own clock is doing. The zone is a house setting, and
# saving it also writes it into the operating system (through timedatectl, or
# the /etc/localtime link when that is absent), so the box and every surface
# agree on the person's time.
sub action_44011 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $zone = &subs::misc_setting('clock_timezone');
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $system_zone = '';
	if (open(my $fh, '<', '/etc/timezone')) { $system_zone = <$fh> // ''; close $fh; $system_zone =~ s/\s+$//; }
	unless (length $system_zone) {
		my $link = readlink('/etc/localtime');
		($system_zone) = ($link // '') =~ m{zoneinfo/(.+)$};
		$system_zone = '' unless defined $system_zone;
	}
	my @zones = (
		'America/New_York', 'America/Chicago', 'America/Denver', 'America/Los_Angeles',
		'America/Anchorage', 'Pacific/Honolulu', 'America/Toronto', 'America/Phoenix',
		'Europe/London', 'Europe/Paris', 'Europe/Berlin', 'Asia/Tokyo', 'Australia/Sydney', 'UTC',
	);
	unshift @zones, $zone unless grep { $_ eq $zone } @zones;
	my $contents = $c->render_to_string(
		template => 'controller/time',
		zone => $zone,
		zones => \@zones,
		system_zone => $system_zone,
		synchronized => (-e '/run/systemd/timesync/synchronized' ? 1 : 0),
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'controller', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# POST /manager/controller/time
sub action_44012 {
	my $c = shift;
	my $zone = $c->param('timezone') // '';
	my $ok = ($zone eq 'local')
		|| ($zone =~ m{^[A-Za-z0-9_+\-/]+$} && $zone !~ m{\.\.} && -e "/usr/share/zoneinfo/$zone");
	unless ($ok) {
		$c->render(json => { ok => 0, error => 'That is not a time zone this machine knows.' });
		return;
	}
	my $saved = &subs::setting_setter({ app => 'misc', setting => 'clock_timezone', value => $zone });
	my $zone_os = ref $saved eq 'HASH' ? $saved->{'timezone_os'} : undef;
	$c->render(json => { ok => 1, timezone => $zone, ($zone_os ? (timezone_os => $zone_os) : ()) });
}

# GET /manager/controller/retroarch
# The emulator's knobs, read from and written back to the same files RetroArch
# loads. Audio and video are here because a rebuilt frontend can pitch-shift or
# stutter on the handheld's single sound card; the two 3D cores carry the frame
# skip and threading that decide whether a game is playable.
sub action_44013 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $settings = eval { &subs::retroarch_settings() } || { ok => 0, error => 'The RetroArch settings could not be read.' };
	my $contents = $c->render_to_string(template => 'controller/retroarch', settings => $settings);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'controller', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# POST /manager/controller/panel
#
# The idle timeout's dark, and the press that brings it back. A word from the
# page, never a path: blank or unblank, nothing else.
sub action_44020 {
	my $c = shift;
	my $on = ($c->param('action') || '') eq 'unblank' ? 1 : 0;
	my $result = eval { &subs::panel_blank($on) } || { ok => 0, error => 'the panel could not be changed' };
	$c->render(json => $result);
}

# GET /manager/controller/power
#
# The desk's Power page, rendered inside a controller window. The CPU plan and
# the two timeouts are the same controls, reading and writing the same rows.
# The controller wrapper is what hides the desk's title bar (whose app glyph
# is drawn at its natural size on a page without the desk's stylesheet) and
# carries the way back; without it the page arrived as a giant power logo over
# a control set with nothing to drive it.
sub action_44021 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $status = eval { &subs::power_status() } || {};
	my $power = $c->render_to_string(template => 'apps/power', status => $status);
	my $contents = $c->render_to_string(template => 'controller/power', contents => $power);
	my $website = &Manager::window_maker({
		user_agent => $c->param('user_agent'), app => 'power', contents => $contents,
	}, $timestamp);
	$c->render(text => $website);
}

# POST /manager/controller/retroarch
sub action_44014 {
	my $c = shift;
	my $answer;
	if (my $preset = $c->param('preset')) {
		$answer = eval { &subs::retroarch_preset($preset) };
	}
	else {
		$answer = eval { &subs::retroarch_set($c->param('key'), $c->param('value'), $c->param('core')) };
	}
	$answer = { ok => 0, error => 'The setting could not be changed.' } unless ref $answer eq 'HASH';
	$answer->{'settings'} = eval { &subs::retroarch_settings() } || { ok => 0 };
	$c->render(json => $answer);
}

# POST /manager/studio/latency
#
# The backend picker beside Studio's round-trip meter. `javascript` is the
# browser's own probe and is deliberately refused here (400): the page calls
# studioLatencyMeter() for it, so this route must never start a process for a
# path the browser already measures. The native names run the staged engine
# once, with a fixed argv and a hard timeout.
sub action_44022 {
	my $c = shift;
	my ($status, $data) = &studio_latency_engine($c->param('backend'));
	$c->render(json => $data, status => $status);
}

my %studio_latency_backend = map { $_ => 1 } qw(alsa pipewire jack javascript);

# POST /manager/studio/take
#
# Studio's transport for the engine's control socket: start a take, ask how it
# is going, move one strip knob, or stop it. `action=upload` is the browser
# recorder's own path: a video take's container bytes become a plain file in the
# recording folder the take_file route serves, so the engine can preview it. A
# take's name is the server's, not the browser's: the request carries a length
# and a start position only, so no parameter can name a path, reach a shell or
# reach an argv. `status`, `stop` and `param` relay whatever the engine says,
# including "not running" and "no take is running", because either is a usable
# answer. A `param`'s name must have the contract's shape
# (`<insert>.<control>`, or `gain`/`pan`); whether that insert is armed and that
# control exists is the engine's answer, relayed unchanged. A `target` of
# `listen`, `master`, `input` or `transport` names the strip the change belongs
# to; a transport address also carries the 0-based Studio channel, so a stomp
# reaches the clip strips without a plan update.
sub action_44023 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $action = $c->param('action');
	$action = '' unless defined $action;

	# A browser-recorded video arrives as its container bytes. The route writes
	# it as a direct child of the recording folder, plain and unsealed, so the
	# engine and the take_file route read the same file.
	if ($action eq 'upload') {
		&studio_video_take_upload($c);
		return;
	}

	# Video bounce: pull the audio from a video take, then mux the browser's
	# rendered Out chain back onto the engine's silent recording. Both actions
	# take a take URL, never a path.
	if ($action eq 'extract') {
		&studio_video_take_extract($c);
		return;
	}
	if ($action eq 'bounce_video') {
		&studio_video_take_bounce($c);
		return;
	}
	if ($action eq 'bounce_engine') {
		&studio_engine_take_bounce($c);
		return;
	}
	if ($action eq 'bounce_status') {
		&studio_engine_bounce_status($c);
		return;
	}
	if ($action eq 'bounce_abort') {
		&studio_engine_bounce_abort($c);
		return;
	}

	# Montage: trim several takes onto one canvas and concatenate them, with
	# black gaps, into one temporary video the browser records through the
	# engine. Cleanup removes that temporary when the mux is done.
	if ($action eq 'montage') {
		&studio_video_take_montage($c);
		return;
	}

	# A mixed range is rendered as several runs. Every run is already the
	# montage's 1280x720/15 VP9, so joining them copies the picture instead of
	# encoding it again.
	if ($action eq 'concat') {
		&studio_video_take_concat($c);
		return;
	}
	if ($action eq 'cleanup') {
		&studio_video_take_cleanup($c);
		return;
	}

	if ($action eq 'status') {
		# The Studio polls this while its window is open, which is a person
		# using the patch: it renews the engine's capture lease rather than
		# probing it.
		my $status = &JawnOS::Audio::Engine::audio_engine_status({ probe => 0 });
		$status = {} unless ref $status eq 'HASH';
		# A take that ends on its own reports `done` here. Re-arm the house
		# patch the take suspended, but never while a take still records.
		eval { &subs::audio_take_patch_restore({ only_if_idle => 1, status => $status }) };
		# `installed` is the machine's engine, not this take: a staged binary
		# that is not running is still the capture path the page must use
		# instead of the browser microphone. `available` is the live socket.
		my $binary = &JawnOS::Audio::Engine::audio_engine_binary();
		$status->{'installed'} = (defined $binary && length $binary && -x $binary) ? 1 : 0;
		$status->{'available'} = &JawnOS::Audio::Engine::audio_engine_available() ? 1 : 0;
		$c->render(json => $status);
		return;
	}
	if ($action eq 'stop') {
		my $answer = &JawnOS::Audio::Engine::audio_engine_record_stop();
		# Stop is the take's end whether it was asked for or had already
		# happened, so the patch this take suspended is re-armed here.
		eval { &subs::audio_take_patch_restore() };
		$c->render(json => $answer);
		return;
	}
	if ($action eq 'param') {
		my $target = $c->param('target');
		if (defined $target && $target eq 'listen') {
			my ($error, $name, $value) = &studio_listen_param(
				$c->param('name'), $c->param('value'),
			);
			if (defined $error) {
				$c->render(json => { ok => 0, error => $error }, status => 400);
				return;
			}
			my $strip = $c->param('strip');
			if (defined $strip && length $strip && $strip !~ /\A\d+\z/) {
				$c->render(json => { ok => 0, error => 'strip must be a whole, non-negative number' }, status => 400);
				return;
			}
			$c->render(json => &JawnOS::Audio::Engine::audio_engine_param(
				undef, $name, $value, 'listen', $strip,
			));
			return;
		}
		if (defined $target && $target eq 'master') {
			my ($error, $name, $value) = &studio_master_param(
				$c->param('name'), $c->param('value'),
			);
			if (defined $error) {
				$c->render(json => { ok => 0, error => $error }, status => 400);
				return;
			}
			$c->render(json => &JawnOS::Audio::Engine::audio_engine_param(
				undef, $name, $value, 'master',
			));
			return;
		}
		if (defined $target && $target eq 'input') {
			my ($error, $name, $value) = &studio_input_param(
				$c->param('name'), $c->param('value'),
			);
			if (defined $error) {
				$c->render(json => { ok => 0, error => $error }, status => 400);
				return;
			}
			$c->render(json => &JawnOS::Audio::Engine::audio_engine_param(
				undef, $name, $value, 'input',
			));
			return;
		}
		if (defined $target && $target eq 'transport') {
			my ($error, $track, $name, $value) = &studio_take_param(
				$c->param('track'), $c->param('name'), $c->param('value'),
			);
			if (defined $error) {
				$c->render(json => { ok => 0, error => $error }, status => 400);
				return;
			}
			$c->render(json => &JawnOS::Audio::Engine::audio_engine_param(
				$track, $name, $value, 'transport',
			));
			return;
		}
		my ($error, $track, $name, $value) = &studio_take_param(
			$c->param('track'), $c->param('name'), $c->param('value'),
		);
		if (defined $error) {
			$c->render(json => { ok => 0, error => $error }, status => 400);
			return;
		}
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_param($track, $name, $value));
		return;
	}
	if ($action eq 'loop') {
		my $target = $c->param('target');
		$target = '' unless defined $target;
		my $command = $c->param('command');
		$command = '' unless defined $command;
		my %actions = map { $_ => 1 } qw(record finish stop play dub clear cancel);
		if (!length $command || !$actions{$command}) {
			$c->render(json => { ok => 0, error => 'choose a loop action: record, finish, stop, play, dub, clear or cancel' }, status => 400);
			return;
		}
		my $length = &studio_loop_seconds($c->param('length'), 180);
		if (!defined $length) {
			$c->render(json => { ok => 0, error => 'length must be a non-negative number of seconds' }, status => 400);
			return;
		}
		my $delay = &studio_loop_seconds($c->param('delay'), 60);
		if (!defined $delay) {
			$c->render(json => { ok => 0, error => 'delay must be a non-negative number of seconds' }, status => 400);
			return;
		}
		my $track;
		if ($target ne 'listen') {
			my $raw = $c->param('track');
			if (!defined $raw || $raw !~ /\A\s*\+?(\d+)\s*\z/ || $1 >= $Manager::studio_take_tracks_max) {
				$c->render(json => { ok => 0, error => 'loop track must be a whole number inside the take' }, status => 400);
				return;
			}
			$track = $1 + 0;
		}
		my $strip = $c->param('strip');
		if (defined $strip && length $strip && $strip !~ /\A\d+\z/) {
			$c->render(json => { ok => 0, error => 'strip must be a whole, non-negative number' }, status => 400);
			return;
		}
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_loop(
			$track, $command, $length, $delay, ($target eq 'listen' ? 'listen' : ''), $strip,
		));
		return;
	}
	if ($action eq 'listen_start') {

		my $raw_master = $c->param('master_json');
		$raw_master = $c->param('master') unless defined $raw_master && length $raw_master;
		my $raw_values = $c->param('master_values_json');
		$raw_values = $c->param('master_values') unless defined $raw_values && length $raw_values;
		my ($status, $answer) = &studio_listen_start(
			$c->param('channel'),
			$c->param('gain'),
			$c->param('pan'),
			$c->param('inserts'),
			$c->param('system'),
			$raw_master,
			$raw_values,
			$c->param('channels'),
			$c->param('strips_json') // $c->param('strips'),
		);
		$c->render(json => $answer, status => $status);
		return;
	}
	if ($action eq 'listen_stop') {
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_listen_stop());
		return;
	}
	unless ($action eq 'start') {
		$c->render(json => { ok => 0, error => 'choose an action: start, stop or status, listen_start or listen_stop, or param' }, status => 400);
		return;
	}

	my ($status, $answer) = &studio_take_start(
		$c->param('seconds'),
		$c->param('start_at'),
		$c->param('tracks'),
		$c->param('inputs'),
		$c->param('inserts'),
		$c->param('tracks_json'),
		$c->param('master_json'),
		$c->param('monitor_input'),
		$c->param('monitor_gain'),
		$c->param('click_json'),
		$c->param('bus'),
		$c->param('monitor_track'),
		$c->param('align_samples'),
		$c->param('calibrate'),
		$c->param('monitor_tracks'),
	);
	$c->render(json => $answer, status => $status);
	return;
}

# GET /manager/studio/cameras
#
# The Studio camera picker's native V4L2 devices, read from the video engine.
# A missing engine is its usual {ok:0,error} sentence; the page falls back to
# the browser camera path when the list is unavailable.
#
# A controller naming another machine (`target`) relays the read over the signed
# peer rail, so the picker can offer that machine's engine cameras as remote
# sources. The target's answer is its own `remoted=yes` read, proved by the
# caller's pinned peer signature, never by the browser's session; a relayed
# request answers with the target's cameras and never relays again.
sub action_44047 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	if ($remoted) {
		if (!&studio_remote_peer_ok($c)) {
			$c->render(json => { ok => 0, error => 'a relayed request must come from a linked machine' }, status => 403);
			return;
		}
	}
	elsif (($c->session('authentication') || '') ne 'approved') {
		$c->render(json => { ok => 0, error => 'sign in to read this machine\'s cameras' }, status => 403);
		return;
	}
	if (!$remoted && defined $target && !ref $target && length $target && $target ne 'local') {
		my $peer = &studio_remote_peer($target);
		unless ($peer) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
			return;
		}
		$c->req->query_params->append(target => $target) unless defined $c->param('target');
		$c->param('remote_uuid' => $peer->{'uuid'});
		$c->render(json => &studio_remote_relay($c));
		return;
	}
	require JawnOS::Video::Engine;
	my $answer = eval { &JawnOS::Video::Engine::video_engine_cameras() };
	$answer = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
		unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

# GET /manager/studio/take_file
#
# Serve one take the engine or the browser recorded for this Studio. The engine
# answers a take with an absolute path, and the browser fetches that path by
# name, so this route is the authority on what may be read: a direct child of
# the recording folder whose name is the take's own
# `studio-take-<epoch>-<n>.<ext>` (or its per-track `-ch<n>` form), where the
# extension is the engine's WAV or a browser video container. The extension
# decides the content type, so a video take previews in the browser the same way
# the engine reads it. Nothing else on disk is reachable here, and the `file`
# argument cannot name a directory, a prefix or a traversal.
sub action_44045 {
	my $c = shift;
	my $asked = $c->param('file');
	my $folder = &studio_take_folder();
	my $path;
	if (length $folder && defined $asked && !ref $asked && length $asked) {
		my ($volume, $dir, $base) = File::Spec->splitpath($asked);
		my $parent = defined $dir && length $dir ? Cwd::abs_path($dir) : undef;
		my $root = Cwd::abs_path($folder);
		if (defined $parent && defined $root && $parent eq $root
			&& $base =~ /\Astudio-take-\d+-\d+(?:-ch\d+)?\.(?:wav|webm|mp4|mkv|mov)\z/) {
			$path = Cwd::abs_path($asked);
		}
	}
	unless (defined $path && -f $path && -r $path) {
		$c->render(json => { ok => 0, error => 'no such recorded take on this machine' }, status => 404);
		return;
	}
	my ($ext) = $path =~ /\.([A-Za-z0-9]+)\z/;
	$c->res->headers->content_type($studio_take_content_type{lc($ext // '')} || 'audio/wav');
	# A finished take is written once and read once; never let a browser cache
	# turn a second fetch of the same name into the previous take's bytes.
	$c->res->headers->cache_control('private, no-store');
	$c->reply->file($path);
}

# POST /manager/studio/import
#
# Bring a file an appointment already holds, or a path Folders shows, into the
# song as a take without making the source a channel input. The bytes are
# copied into the recording folder's `studio` drawer under a server-chosen
# name, so Save can seal the copy like any recording while the original is left
# untouched. Only audio and video are taken: a picture or a document is refused
# here rather than becoming a take the transport cannot play. A Folders path
# must be an existing regular file under the house roots, and a `.enc` source
# is decrypted to a scratch copy for the duration of the copy.
sub action_44046 {
	my $c = shift;
	require File::Path;

	my $file_uuid = $c->param('file_uuid');
	my $path = $c->param('path');
	$file_uuid = '' unless defined $file_uuid && !ref $file_uuid;
	$path = '' unless defined $path && !ref $path;
	$file_uuid =~ s/\A\s+|\s+\z//g;
	$path =~ s/\A\s+|\s+\z//g;

	if (!length $file_uuid && !length $path) {
		$c->render(json => { ok => 0, error => 'name an appointment file or a folder path to import' }, status => 400);
		return;
	}

	my ($source, $name, $duration, $entry);
	# An appointment file is resolved by its uuid, never by a path the request
	# names: the row is the authority on where its bytes live.
	if (length $file_uuid) {
		my ($f) = &attachment_resolve({ uuid => $file_uuid });
		if (defined $f && length $f && -f $f) {
			$source = $f;
			my $row = &subs::db_query('select * from appointments where file like ? limit 1', '%' . $file_uuid . '%')->hashes->[0];
			if ($row) {
				my $files = eval { return decode_json $row->{'file'} } || [];
				$files = [ $files ] if eval { $files->{'f'} };
				($entry) = grep { ($_->{'uuid'} || '') eq $file_uuid } @{$files};
			}
			if ($entry && ref $entry eq 'HASH') {
				$name = $entry->{'of'} || $entry->{'name'} || '';
				my $info = ref $entry->{'info'} eq 'HASH' ? $entry->{'info'} : {};
				$duration = $info->{'duration'};
				$duration = $entry->{'duration'}
					if (!defined $duration || !length $duration) && defined $entry->{'duration'};
			}
			$duration = 0 unless defined $duration && $duration =~ /\A\d+(?:\.\d+)?\z/;
		}
	}
	# A Folders row names its file directly, and so does a Music row: neither has
	# a uuid the appointment filing knows. The path is the house's own media or it
	# is refused.
	if (!defined $source && length $path) {
		my $abs = File::Spec->file_name_is_absolute($path) ? Cwd::abs_path($path) : undef;
		unless (defined $abs && -f $abs && -r $abs
			&& &subs::path_is_under($abs, &subs::home('~'), '/sdcard', '/storage')) {
			$c->render(json => { ok => 0, error => 'that file is not a readable file in this house' }, status => 404);
			return;
		}
		$source = $abs;
	}

	unless (defined $source && length $source && -f $source && -r $source) {
		$c->render(json => { ok => 0, error => 'that file is not on this machine' }, status => 404);
		return;
	}

	$name = '' unless defined $name;
	if (!length $name) {
		(my $base = $source) =~ s{.*[\\/]}{};
		$base =~ s/\.enc\z//i;
		$name = $base;
	}
	# The extension is read from the original name first: an encrypted file is
	# `<random>.<ext>.enc`, so the path's own tail is not the name it arrived
	# under.
	my ($ext) = $name =~ /\.([A-Za-z0-9]+)\z/;
	if (!defined $ext) {
		(my $stripped = $source) =~ s/\.enc\z//i;
		($ext) = $stripped =~ /\.([A-Za-z0-9]+)\z/;
	}
	$ext = lc($ext // '');
	my $mime = ($ext && $media_type_for_ext{$ext}) ? $media_type_for_ext{$ext} : '';
	unless ($mime =~ m{\A(?:audio|video)/}) {
		$c->render(json => { ok => 0, error => 'only an audio or video file can be imported' }, status => 400);
		return;
	}
	my $kind = $mime =~ m{\Avideo/} ? 'video' : 'audio';

	# A sealed source is decrypted to the house's scratch drawer for the copy,
	# then removed: the original stays where the appointment keeps it.
	my ($temp, $sealed);
	if ($source =~ /\.enc\z/i) {
		$sealed = $source;
		my $plain = &attachment_plain_path({ f => $source, name => $name });
		unless (defined $plain && length $plain && -f $plain && -r $plain) {
			$c->render(json => { ok => 0, error => 'that sealed file could not be read' }, status => 400);
			return;
		}
		$temp = $plain;
		$source = $plain;
	}

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so an import has nowhere to go' }, status => 503);
		return;
	}
	my $drawer = File::Spec->catdir($folder, 'studio');
	my $ready = eval { File::Path::make_path($drawer); 1 };
	unless ($ready && -d $drawer) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created' }, status => 503);
		return;
	}

	my ($copy_error, $target) = &studio_media_import_copy($source, $drawer, $ext);
	if (defined $temp && defined $sealed && $temp ne $sealed && -f $temp) {
		unlink $temp;
	}
	if (defined $copy_error) {
		$c->render(json => { ok => 0, error => $copy_error }, status => 500);
		return;
	}

	my $uuid = &subs::random_string_creator(17);
	$c->render(json => {
		ok       => 1,
		uuid     => $uuid,
		f        => $target,
		src      => '/file_open?file=' . uri_encode($target),
		name     => $name,
		type     => $kind,
		encoding => $mime,
		duration => $duration || 0,
	});
}

# Reserve and write one imported file inside the recording folder's studio
# drawer. The epoch and the first free n are chosen here and O_EXCL creates the
# name, so two imports in the same second cannot overwrite one another.
sub studio_media_import_copy {
	my ($source, $folder, $ext) = @_;
	$ext = 'bin' unless defined $ext && $ext =~ /\A[A-Za-z0-9]+\z/;
	my $epoch = time();
	my $n = 1;
	while (1) {
		my $path = File::Spec->catfile($folder, &subs::path_name("studio-import-$epoch-$n.$ext"));
		if (sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0666)) {
			close $fh;
			unless (copy($source, $path)) {
				my $why = $!;
				unlink $path;
				return ("the imported file could not be copied: $why", undef);
			}
			return (undef, $path);
		}
		if ($!{EEXIST}) { $n++; next; }
		return ("the recording folder could not reserve the import: $!", undef);
	}
}

# Append the saved song's imported takes to its file list. An entry must name a
# uuid-shaped id and an absolute file that resolves inside the recording
# folder, and a uuid the list does not already hold. The check is the guard
# that keeps a hand-edited Save from making the house seal an arbitrary file.
sub studio_media_import_collect {
	my ($imports, $take_location, $import_folder, $files) = @_;
	return unless ref $imports eq 'ARRAY' && ref $files eq 'ARRAY';
	my @roots = grep { defined $_ && length $_ } (
		(defined $take_location && length $take_location) ? Cwd::abs_path($take_location) : undef,
		(defined $import_folder && length $import_folder)
			? Cwd::abs_path(File::Spec->catdir($import_folder, 'studio')) : undef,
	);
	return unless @roots;
	my %have = map { ($_->{'uuid'} || '') => 1 } @{$files};
	foreach my $entry ( @{$imports} ) {
		next unless ref $entry eq 'HASH';
		my $uuid = $entry->{'uuid'};
		next unless defined $uuid && !ref $uuid && $uuid =~ /\A[A-Za-z0-9]{17}\z/;
		next if $have{$uuid};
		my $f = $entry->{'f'};
		next unless defined $f && !ref $f && length $f && File::Spec->file_name_is_absolute($f);
		my $abs = Cwd::abs_path($f);
		next unless defined $abs && -f $abs && -r $abs;
		next unless grep { &subs::path_is_under($abs, $_) } @roots;
		push @{$files}, { f => $abs, uuid => $uuid, type => 'recording' };
		$have{$uuid} = 1;
	}
}

# POST /manager/studio/transport
#
# The engine's transport, which owns the browser transport's clock and
# metronome: start, stop, seek, update or status, with positions in seconds on
# the song timeline. The route validates every field before the engine is
# dialled, so a malformed request is this route's 400 rather than a socket line
# the engine has to refuse; the engine is still the authority and its answer is
# relayed unchanged. It never names a path, a device or a process.
sub action_44033 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $action = $c->param('action');
	$action = '' unless defined $action;

	if ($action eq 'status') {
		my $answer = &JawnOS::Audio::Engine::audio_engine_transport('status');
		# A transport still starting is busy exactly like a playing one: its
		# build will own the output, so the house mixer stays suspended
		# until it settles stopped or playing.
		my $playing = (ref $answer eq 'HASH' && ref $answer->{'transport'} eq 'HASH'
			&& (($answer->{'transport'}{'state'} // '') eq 'playing'
				|| ($answer->{'transport'}{'state'} // '') eq 'starting'));
		# A stopped transport owes the house mixer back, but a take that still
		# records owns the engine: only an idle engine re-arms the plan. The
		# engine status is fetched once here and handed to the restore so the
		# poll never dials the socket twice for the same decision.
		unless ($playing) {
			my $engine = eval { &JawnOS::Audio::Engine::audio_engine_status() };
			if (ref $engine eq 'HASH' && ($engine->{'state'} // '') ne 'recording'
				&& ($engine->{'state'} // '') ne 'patching') {
				eval { &subs::audio_take_patch_restore({ only_if_idle => 1, status => $engine }) };
			}
		}
		$c->render(json => $answer);
		return;
	}
	if ($action eq 'stop') {
		my $answer = &JawnOS::Audio::Engine::audio_engine_transport('stop');
		# Stop is the end of playback whether it was asked for or not, so the
		# patch the start put down is re-armed here. A take that still records
		# keeps the plan owed. The transport's own answer is not an engine
		# status shape (its state sits under `transport`), so unless it carries
		# a top-level `state` the restore dials the engine itself.
		my %opts = (only_if_idle => 1);
		$opts{'status'} = $answer
			if ref $answer eq 'HASH' && defined $answer->{'state'} && !ref $answer->{'state'};
		eval { &subs::audio_take_patch_restore(\%opts) };
		$c->render(json => $answer);
		return;
	}
	unless ($action eq 'start' || $action eq 'seek' || $action eq 'update') {
		$c->render(json => { ok => 0, error => 'choose a transport action: start, stop, seek, update or status' }, status => 400);
		return;
	}

	my ($error, $fields) = &studio_transport_fields($c, $action);
	if (defined $error) {
		$c->render(json => { ok => 0, error => $error }, status => 400);
		return;
	}
	if ($action eq 'start') {
		# Play needs the output a standalone Listen owns. A Listen already riding
		# a playing transport is left alone: that start only retunes it. The page
		# re-arms its Listen on the running transport; the engine's own answer is
		# still the one relayed below.
		my $current = &JawnOS::Audio::Engine::audio_engine_transport('status');
		# A start still building counts as playing here: the Listen was
		# already stopped and the mixer already suspended for it, and this
		# start retunes or supersedes that build rather than taking the
		# output again.
		my $playing = (ref $current eq 'HASH' && ref $current->{'transport'} eq 'HASH'
			&& (($current->{'transport'}{'state'} // '') eq 'playing'
				|| ($current->{'transport'}{'state'} // '') eq 'starting'));
		eval { &JawnOS::Audio::Engine::audio_engine_listen_stop() } unless $playing;
		my $suspended = 0;
		unless ($playing) {
			# Play needs the engine's one output, so the house mixer goes down.
			my $put = eval { &subs::audio_take_patch_suspend() };
			$suspended = (ref $put eq 'HASH' && $put->{'suspended'}) ? 1 : 0;
		}
		# The engine acks `starting` at once and builds off-socket; poll
		# here so the page still receives the one playing fragment it
		# always saw (its apply drops any other state). 180 seconds is the
		# deadline the Music transport starts carry.
		my $answer = &JawnOS::Audio::Engine::audio_engine_transport_start($fields, 180);
		# The start never happened, so nothing is playing and no take owns the
		# engine: pick the plan up at once. A failure here is still the engine's
		# answer, never a refusal of its own.
		if ($suspended && !(ref $answer eq 'HASH' && $answer->{'ok'})) {
			eval { &subs::audio_take_patch_restore() };
		}
		$c->render(json => $answer);
		return;
	}
	$c->render(json => &JawnOS::Audio::Engine::audio_engine_transport($action, $fields));
	return;
}

# POST /manager/studio/clip
#
# Stage one browser take as a plain WAV the engine can read. The page decodes a
# take to an AudioBuffer anyway; it exports that buffer to WAV, posts it here
# once, and keeps the absolute path for its clip plan. The file lives in a
# hidden `.engine` folder under the recording location and is deliberately
# never encrypted: the engine reads raw PCM, and a sealed take would be a
# silent clip. A stable `key` names the take, so re-posting overwrites the
# same file instead of growing the folder.
sub action_44034 {
	my $c = shift;
	require File::Spec;

	my $key = $c->param('key');
	$key = '' unless defined $key && !ref $key;
	$key =~ s/\A\s+|\s+\z//g;
	unless (length $key) {
		$c->render(json => { ok => 0, error => 'a clip needs "key": a stable take name' }, status => 400);
		return;
	}

	my $upload = $c->req->uploads('clip')->[0];
	unless ($upload) {
		$c->render(json => { ok => 0, error => 'a clip needs an uploaded WAV in "clip"' }, status => 400);
		return;
	}
	my $type = $upload->headers->content_type || '';
	my $said = $upload->filename || '';
	unless ($type =~ m{audio/(?:wav|x-wav|x-pn-wav)}i || $said =~ /\.wav\z/i) {
		$c->render(json => { ok => 0, error => 'a clip must be a WAV file' }, status => 400);
		return;
	}

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a clip has nowhere to go' }, status => 400);
		return;
	}

	my $dir = File::Spec->catdir($folder, 'studio', '.engine');
	system('mkdir', '-p', $dir) unless -e $dir;
	my $name = &subs::path_name($key) . '.wav';
	my $path = File::Spec->catfile($dir, $name);
	unless ($upload->move_to($path)) {
		$c->render(json => { ok => 0, error => 'the clip could not be written' }, status => 500);
		return;
	}

	$c->render(json => { ok => 1, file => $path });
	return;
}

# GET /manager/studio/ai/state
#
# Read-only describe for the Studio AI panel and Guide tools: the control schema,
# live transport/engine status and the last song. It never opens a window or
# changes the session; an engine that is not running is an honest unavailable,
# never a 500.
sub action_44048 {
	my $c = shift;
	$c->render(json => &studio_ai_state());
	return;
}

sub studio_ai_state {
	require JawnOS::Audio::Engine;

	my $transport = eval { &JawnOS::Audio::Engine::audio_engine_transport('status') };
	$transport = { ok => 0, error => 'the audio engine did not answer' }
		unless ref $transport eq 'HASH';

	my $available = eval { &JawnOS::Audio::Engine::audio_engine_available() };
	$available = (defined $available && !ref $available && $available) ? 1 : 0;

	my $last = {};
	my $uuid = eval { &subs::setting_grabber({ app => 'studio', setting => 'last_song' }) };
	if (defined $uuid && !ref $uuid && $uuid =~ /^[A-Za-z0-9_-]+$/) {
		my $song = eval {
			&subs::db_select('appointments', undef, { type => 'studio', uuid => $uuid })->hashes->[0];
		};
		if (ref $song eq 'HASH') {
			my $name = $song->{'app'} // '';
			$name = &subs::format_name($name) if length $name;
			$last = { uuid => $song->{'uuid'}, app => ($song->{'app'} // ''), name => $name };
		}
	}

	return {
		ok        => 1,
		schema    => &subs::studio_ai_schema(),
		transport => $transport,
		engine    => { available => $available },
		last_song => $last,
	};
}

# POST /manager/studio/ai/command
#
# The model/Guide batch control API. The whole batch is planned and validated by
# the StudioAI domain core before anything is applied; each op then rides the same
# engine path the Studio page uses, with per-op read-back and a reverse undo plan.
# Live in-session ops only (param.set, synth note/all_off, transport status/update/
# seek); transport start/stop and the take/listen/drums lifecycle keep their own
# orchestrated routes with mixer lease and restore, so the batch never bypasses
# that suspend/restore.
#
# Modes (job 00000576 remainder): no mode applies immediately (auto-apply) and
# returns the inline undo ops plus a server undo_token. mode=propose validates,
# stores the cleaned plan under a token and applies nothing; mode=confirm with
# that token applies it; mode=reject drops it. mode=undo with an undo_token
# applies the stored reverse ops once. A whole-plan replacement (transport
# update/seek carrying clips/synth_clips/drums) is confirm-gated: immediate
# calls without confirm=1 get needs_confirm instead of applying.
sub action_44049 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $raw = eval { $c->req->json };
	$raw = {} unless ref $raw eq 'HASH';
	my $mode = lc($raw->{mode} // $c->param('mode') // '');
	my $token = $raw->{token} // $raw->{undo_token} // $c->param('token') // '';
	my $confirm = ($raw->{confirm} || $c->param('confirm')) ? 1 : 0;

	if ($mode eq 'reject') {
		my $dropped = &subs::studio_ai_pending_drop($token);
		$c->render(json => { ok => $dropped ? 1 : 0, rejected => $dropped ? 1 : 0 });
		return;
	}

	my $commands;
	my $pending_kind = '';
	if ($mode eq 'confirm' || $mode eq 'undo') {
		my $pending = &subs::studio_ai_pending_get($token);
		unless (ref $pending eq 'HASH') {
			$c->render(json => { ok => 0, error => 'no live proposed batch for that token (it expired or was already used)' }, status => 400);
			return;
		}
		$pending_kind = $pending->{kind} // '';
		$commands = ($mode eq 'undo') ? $pending->{undo} : $pending->{plan};
		unless (($mode eq 'confirm' && $pending_kind eq 'propose') || ($mode eq 'undo' && $pending_kind eq 'undo')) {
			$c->render(json => { ok => 0, error => 'that token is not a ' . $mode . ' token' }, status => 400);
			return;
		}
		&subs::studio_ai_pending_drop($token);
		$confirm = 1;
	}
	else {
		$commands = $raw->{commands};
		if (ref $commands ne 'ARRAY') {
			my $j = $c->param('commands_json') // $c->param('commands');
			if (defined $j && length $j) {
				$commands = eval { decode_json($j) };
			}
		}
	}
	unless (ref $commands eq 'ARRAY') {
		$c->render(json => { ok => 0, error => 'a command batch needs a JSON commands array' }, status => 400);
		return;
	}

	my ($error, $plan, $index) = &subs::studio_ai_plan($commands);
	if (defined $error) {
		$c->render(json => { ok => 0, error => $error, index => $index }, status => 400);
		return;
	}

	if ($mode eq 'propose') {
		my $ptoken = &subs::studio_ai_pending_put({ kind => 'propose', plan => $plan });
		$c->render(json => {
			ok => ($ptoken ne '') ? 1 : 0, proposed => 1, token => $ptoken,
			commands => $plan, needs_confirm => 1,
			($ptoken ne '' ? () : (error => 'the proposal store is unavailable')),
		});
		return;
	}

	if (!$confirm && &subs::studio_ai_batch_needs_confirm($plan)) {
		$c->render(json => {
			ok => 0, needs_confirm => 1, commands => $plan,
			error => 'this batch replaces the running plan (clips/synth_clips/drums); propose it or resend with confirm=1',
		});
		return;
	}

	my $before = &studio_ai_before_state();

	my @results;
	my $all_ok = 1;
	for my $op (@{$plan}) {
		my $res = &studio_ai_apply_safe($op);
		$all_ok = 0 unless $res->{ok};
		push @results, {
			%{$res},
			op => $op->{op},
			(defined $op->{action} ? (action => $op->{action}) : ()),
		};
	}

	my $undo = &subs::studio_ai_reverse($plan, $before);
	my $undo_token = '';
	if ($mode ne 'undo' && ref $undo eq 'ARRAY' && @{$undo}) {
		$undo_token = &subs::studio_ai_pending_put({ kind => 'undo', undo => $undo });
	}
	$c->render(json => {
		ok      => $all_ok ? 1 : 0,
		results => \@results,
		undo    => $undo,
		undo_token => $undo_token,
		before  => $before,
		readback => &studio_ai_before_state(),
	});
	return;
}

# POST /manager/studio/ai/ask
#
# The Studio panel's chat bridge (job 00000645): one question to the Guide role
# with the live studio state as context, mirroring /manager/travel/ask. If the
# model proposes commands, the server validates the whole batch here and stores
# it as a proposal token; the ask itself applies nothing. The panel confirms
# the token through /ai/command (auto-apply when its Configure toggle is on,
# Apply button when off), and Reject drops it.
# POST /manager/studio/player: the browser tap's half of the P5 player bridge.
# The page sends interleaved stereo f32 little-endian samples as base64 for a
# routed `player` source (`source` names the plan's player id); the engine's
# patchbay pops the ring on its own clock. `action=silence` silences the source.
sub action_44059 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $raw = eval { $c->req->json };
	$raw = {} unless ref $raw eq 'HASH';
	my $source = $raw->{source} // $c->param('source') // '';
	my $action = $raw->{action} // $c->param('action') // 'push';
	my $pcm = $raw->{pcm} // $c->param('pcm') // '';
	unless (defined $source && !ref $source && $source =~ /\A[A-Za-z0-9_.-]{1,64}\z/) {
		$c->render(json => { ok => 0, error => 'a player source id is 1-64 letters, digits, dot, dash or underscore' }, status => 400);
		return;
	}
	if ($action eq 'silence') {
		my $answer = eval { JawnOS::Audio::Engine::audio_engine_player_silence($source) };
		$answer = { ok => 0, error => 'the engine did not answer' } unless ref $answer eq 'HASH';
		$c->render(json => $answer);
		return;
	}
	unless ($action eq 'push') {
		$c->render(json => { ok => 0, error => 'a player action is push or silence' }, status => 400);
		return;
	}
	unless (defined $pcm && !ref $pcm && length $pcm) {
		$c->render(json => { ok => 0, error => 'a player push needs base64 f32le stereo pcm' }, status => 400);
		return;
	}
	unless ($pcm =~ /\A[A-Za-z0-9+\/=_-]+\z/) {
		$c->render(json => { ok => 0, error => 'player pcm is not base64' }, status => 400);
		return;
	}
	# 48 kHz stereo f32 is 384 kB a second; a tap block is a few tens of ms.
	# Cap the encoded body well above that and below a whole song.
	if (length($pcm) > 2_000_000) {
		$c->render(json => { ok => 0, error => 'the player pcm block is too large' }, status => 413);
		return;
	}
	my $answer = eval { JawnOS::Audio::Engine::audio_engine_player_push($source, $pcm) };
	$answer = { ok => 0, error => 'the engine did not answer' } unless ref $answer eq 'HASH';
	$c->render(json => $answer);
}

sub action_44055 {
	my $c = shift;
	my $question = $c->param('question') // '';
	my $model = $c->param('model') // '';
	my $state = &studio_ai_state();
	my $res = eval { &subs::studio_ai_ask($question, $state, $model) };
	if ($@ || ref $res ne 'HASH') {
		$c->render(json => { ok => 0, error => 'the studio assistant could not be reached', answer => '' });
		return;
	}
	my %out = (ok => length ($res->{answer} // '') ? 1 : 0, answer => $res->{answer} // '', role => $res->{role} // '');
	$out{error} = $res->{error} if defined $res->{error} && length $res->{error};
	if (ref $res->{commands} eq 'ARRAY') {
		my ($error, $plan, $index) = &subs::studio_ai_plan($res->{commands});
		if (defined $error) {
			$out{commands_error} = $error;
		}
		else {
			my $token = &subs::studio_ai_pending_put({ kind => 'propose', plan => $plan });
			$out{proposed} = { token => $token, commands => $plan, needs_confirm => &subs::studio_ai_batch_needs_confirm($plan) ? 1 : 0 };
		}
	}
	elsif (defined $res->{commands_error}) {
		$out{commands_error} = $res->{commands_error};
	}
	$c->render(json => \%out);
	return;
}

# --- media generation jobs (job 00000578) ------------------------------------
# POST /manager/studio/ai/generate -> forked child runs the existing
# ai_text_to_media (which polls its provider inside), writes the bytes plus a
# status file; GET .../generate/status is polled by the panel;
# POST .../generate/adopt copies the result into the studio drawer in the
# exact shape /manager/studio/import returns, so the page adds it as a take
# unchanged. A paid model needs confirm=1 here even when the panel applies
# automatically. Job dirs sweep away after two days, like the controller
# upload jobs.
sub studio_ai_gen_root {
	my $dir = &subs::home('~/.president/studio_gen');
	eval { File::Path::make_path($dir) } unless -d $dir;
	return -d $dir ? $dir : '';
}

sub studio_ai_gen_job_ok {
	my $job = shift // '';
	return ($job =~ /^[A-Za-z0-9_-]{8,64}$/) ? $job : '';
}

sub studio_ai_gen_dir {
	my $job = &studio_ai_gen_job_ok($_[0]);
	return '' unless length $job;
	my $root = &studio_ai_gen_root();
	return '' unless length $root;
	return $root . '/' . $job;
}

sub studio_ai_gen_status_read {
	my ($jobdir) = @_;
	my $path = $jobdir . '/status.json';
	return { state => 'idle' } unless -f $path;
	my $raw = '';
	if (open(my $fh, '<', $path)) { local $/; $raw = <$fh> // ''; close $fh; }
	my $status = eval { decode_json($raw) };
	return ref $status eq 'HASH' ? $status : { state => 'idle' };
}

sub studio_ai_gen_status_write {
	my ($jobdir, $status) = @_;
	my $path = $jobdir . '/status.json';
	my $tmp = $path . '.' . $$ . '.tmp';
	return 0 unless open(my $fh, '>', $tmp);
	print {$fh} encode_json($status);
	close $fh;
	return rename($tmp, $path) ? 1 : 0;
}

sub studio_ai_gen_sweep {
	my ($root) = @_;
	return unless defined $root && length $root && opendir(my $dh, $root);
	my @old = grep {
		!/^\./ && -d "$root/$_" && (time - ((stat("$root/$_"))[9] // 0)) > 2 * 86400
	} readdir $dh;
	closedir $dh;
	foreach my $dir (@old) { system('rm', '-rf', '--', "$dir"); }
}

# The catalogue model ids for one generation cap, for the request check.
sub studio_ai_gen_catalogue_values {
	my ($kind) = @_;
	my $cap = $kind eq 'audio' ? 'audio-gen' : 'video-gen';
	my $cat = eval { &subs::ai_model_catalogue($cap) };
	my @values;
	if (ref $cat eq 'ARRAY') {
		for my $group (@{$cat}) {
			next unless ref $group eq 'HASH' && ref $group->{models} eq 'ARRAY';
			push @values, map { $_->{value} } grep { ref $_ eq 'HASH' && defined $_->{value} } @{ $group->{models} };
		}
	}
	return \@values;
}

# Resolve the model a generation will spend on: the requested catalogue
# model, or the Plat generation setting for the kind. Returns (model, error).
sub studio_ai_gen_resolve_model {
	my ($kind, $requested) = @_;
	if (defined $requested && length $requested) {
		my $error = &subs::studio_ai_media_model_error($kind, $requested, &studio_ai_gen_catalogue_values($kind));
		return (undef, $error) if defined $error;
		return ($requested, undef);
	}
	my $setting = $kind eq 'audio' ? 'text_to_audio_assistant' : 'text_to_video_assistant';
	my $model = eval { &subs::setting_grabber({ app => 'mail', setting => $setting }) };
	$model = '' unless defined $model && !ref $model;
	return (undef, "no $kind generation model is set (Configure, Plat)") unless length $model;
	return ($model, undef);
}

sub studio_ai_gen_is_paid {
	my ($model) = @_;
	my $paid = eval { &subs::ai_model_paid($model) };
	return ($@ || !defined $paid || ref $paid) ? 0 : ($paid ? 1 : 0);
}

# The confirm gate, pure so the test pins it without a provider: a paid model
# without confirm never forks a job, whatever the caller would auto-apply.
sub studio_ai_gen_needs_confirm {
	my ($paid, $confirm) = @_;
	return ($paid && !$confirm) ? 1 : 0;
}

sub studio_ai_gen_ext_for_mime {
	my ($mime) = @_;
	my %ext = (
		'audio/mpeg' => 'mp3', 'audio/mp3' => 'mp3', 'audio/wav' => 'wav',
		'audio/x-wav' => 'wav', 'audio/ogg' => 'ogg', 'audio/mp4' => 'm4a',
		'video/mp4' => 'mp4', 'video/webm' => 'webm',
	);
	$mime = '' unless defined $mime && !ref $mime;
	return $ext{lc $mime} // '';
}

# The detached child: run the generator, keep the bytes and the honest status.
sub studio_ai_gen_run {
	my ($job) = @_;
	my $jobdir = &studio_ai_gen_dir($job);
	return unless length $jobdir;
	my $meta = &studio_ai_gen_status_read($jobdir);
	my $req = ref $meta->{request} eq 'HASH' ? $meta->{request} : {};
	&studio_ai_gen_status_write($jobdir, { state => 'running', kind => $req->{kind}, model => $req->{model}, created => $meta->{created} });
	my ($bytes, $mime, $error) = eval { &subs::ai_text_to_media($req->{kind}, $req) };
	$error = $@ if $@ && !defined $error;
	if (!defined $bytes || !length $bytes) {
		&studio_ai_gen_status_write($jobdir, {
			state => 'failed', kind => $req->{kind}, model => $req->{model},
			error => $error || 'the generation model returned nothing', created => $meta->{created},
		});
		return;
	}
	my $ext = &studio_ai_gen_ext_for_mime($mime);
	$ext = $req->{kind} eq 'video' ? 'mp4' : 'mp3' unless length $ext;
	open(my $fh, '>', "$jobdir/out.$ext") or do {
		&studio_ai_gen_status_write($jobdir, { state => 'failed', error => 'the generated file could not be stored', created => $meta->{created} });
		return;
	};
	binmode $fh;
	print {$fh} $bytes;
	close $fh;
	&studio_ai_gen_status_write($jobdir, {
		state => 'done', kind => $req->{kind}, model => $req->{model},
		file => "$jobdir/out.$ext", mime => $mime, ext => $ext, created => $meta->{created},
	});
}

sub action_44056 {
	my $c = shift;
	require File::Path;
	my $raw = eval { $c->req->json };
	$raw = {} unless ref $raw eq 'HASH';
	my %req = (
		kind    => $raw->{kind} // $c->param('kind') // '',
		prompt  => $raw->{prompt} // $c->param('prompt') // '',
		model   => $raw->{model} // $c->param('model') // '',
	);
	$req{duration} = $raw->{duration} // $c->param('duration') if defined($raw->{duration} // $c->param('duration'));
	$req{voice} = $raw->{voice} // $c->param('voice') if defined($raw->{voice} // $c->param('voice'));
	my $confirm = ($raw->{confirm} || $c->param('confirm')) ? 1 : 0;

	my ($error, $clean) = &subs::studio_ai_clean_media(\%req);
	if (defined $error) {
		$c->render(json => { ok => 0, error => $error }, status => 400);
		return;
	}
	my ($model, $model_error) = &studio_ai_gen_resolve_model($clean->{kind}, $clean->{model});
	if (defined $model_error) {
		$c->render(json => { ok => 0, error => $model_error }, status => 400);
		return;
	}
	my $paid = &studio_ai_gen_is_paid($model);
	if (&studio_ai_gen_needs_confirm($paid, $confirm)) {
		$c->render(json => {
			ok => 0, needs_confirm => 1, kind => $clean->{kind}, model => $model, paid => 1,
			error => "the $model generation model is paid; resend with confirm=1 to spend on it",
		});
		return;
	}

	my $root = &studio_ai_gen_root();
	unless (length $root) {
		$c->render(json => { ok => 0, error => 'the generation job folder is unavailable' }, status => 503);
		return;
	}
	&studio_ai_gen_sweep($root);
	my $job = 'stgen_' . substr(&subs::random_string_creator(20), 0, 20);
	my $jobdir = &studio_ai_gen_dir($job);
	eval { File::Path::make_path($jobdir) };
	unless (length $jobdir && -d $jobdir) {
		$c->render(json => { ok => 0, error => 'the generation job folder could not be created' }, status => 503);
		return;
	}
	my %stored = %{$clean};
	$stored{model} = $model;
	delete $stored{op};
	&studio_ai_gen_status_write($jobdir, { state => 'queued', kind => $clean->{kind}, model => $model, request => \%stored, created => time });

	my $pid = fork();
	unless (defined $pid) {
		$c->render(json => { ok => 0, error => 'the generation job could not start' }, status => 503);
		return;
	}
	if ($pid) {
		$c->render(json => { ok => 1, job => $job, state => 'queued', kind => $clean->{kind}, model => $model, paid => $paid });
		return;
	}
	POSIX::setsid();
	require JawnOS::Platform::Process;
	eval { JawnOS::Platform::Process::release_listeners() };
	open(STDIN, '<', '/dev/null');
	open(STDOUT, '>', $jobdir . '/log.txt');
	open(STDERR, '>&', \*STDOUT);
	eval { &studio_ai_gen_run($job) };
	POSIX::_exit(0);
}

sub action_44057 {
	my $c = shift;
	my $job = &studio_ai_gen_job_ok($c->param('job'));
	unless (length $job) {
		$c->render(json => { ok => 0, error => 'bad job' }, status => 400);
		return;
	}
	my $jobdir = &studio_ai_gen_dir($job);
	my $status = (length $jobdir && -d $jobdir) ? &studio_ai_gen_status_read($jobdir) : { state => 'idle' };
	$c->render(json => {
		ok => 1, job => $job, state => ($status->{state} // 'idle'),
		kind => $status->{kind}, model => $status->{model},
		(defined $status->{error} ? (error => $status->{error}) : ()),
		(defined $status->{mime} ? (mime => $status->{mime}) : ()),
	});
	return;
}

sub action_44058 {
	my $c = shift;
	require File::Path;
	my $job = &studio_ai_gen_job_ok($c->param('job'));
	unless (length $job) {
		$c->render(json => { ok => 0, error => 'bad job' }, status => 400);
		return;
	}
	my $jobdir = &studio_ai_gen_dir($job);
	my $status = (length $jobdir && -d $jobdir) ? &studio_ai_gen_status_read($jobdir) : {};
	unless (($status->{state} // '') eq 'done') {
		$c->render(json => { ok => 0, error => 'that generation has not finished' }, status => 400);
		return;
	}
	if (ref $status->{adopted} eq 'HASH' && length($status->{adopted}{f} // '')) {
		$c->render(json => { ok => 1, %{ $status->{adopted} } });
		return;
	}
	my $source = $status->{file} // '';
	unless (length $source && -f $source) {
		$c->render(json => { ok => 0, error => 'that generated file is no longer there' }, status => 400);
		return;
	}
	my $ext = $status->{ext} // '';
	$ext = 'mp4' if !length $ext && ($status->{kind} // '') eq 'video';
	$ext = 'mp3' if !length $ext;
	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so the generated file has nowhere to go' }, status => 503);
		return;
	}
	my $drawer = File::Spec->catdir($folder, 'studio');
	my $ready = eval { File::Path::make_path($drawer); 1 };
	unless ($ready && -d $drawer) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created' }, status => 503);
		return;
	}
	my ($copy_error, $target) = &studio_media_import_copy($source, $drawer, $ext);
	if (defined $copy_error) {
		$c->render(json => { ok => 0, error => $copy_error }, status => 500);
		return;
	}
	my $mime = $status->{mime} // (($status->{kind} // '') eq 'video' ? 'video/mp4' : 'audio/mpeg');
	my $name = 'Generated ' . ($status->{kind} // 'media') . ' track';
	my %adopted = (
		uuid     => &subs::random_string_creator(17),
		f        => $target,
		src      => '/file_open?file=' . uri_encode($target),
		name     => $name,
		type     => $status->{kind} // 'audio',
		encoding => $mime,
		duration => 0,
	);
	$status->{adopted} = \%adopted;
	&studio_ai_gen_status_write($jobdir, $status);
	$c->render(json => { ok => 1, %adopted });
	return;
}

# Best-effort transport before-state for undo. The engine owns live param values;
# arbitrary dotted params have no bulk read-back, so param reverses need prior
# values the panel/Guide already holds (a later undo token). Transport scalar
# fields come back from status.
sub studio_ai_before_state {
	my $st = eval { &JawnOS::Audio::Engine::audio_engine_transport('status') };
	return {} unless ref $st eq 'HASH';
	my $t = $st->{transport};
	return {} unless ref $t eq 'HASH';
	my %f;
	for my $k (qw(bpm gain beats_per_bar loop_start loop_end position)) {
		$f{$k} = $t->{$k} if defined $t->{$k} && !ref $t->{$k};
	}
	return { transport => \%f, params => {} };
}

# Apply one cleaned op, never throwing into the request: validator errors and an
# engine that is down both come back as a structured not-ok result.
sub studio_ai_apply_safe {
	my ($op) = @_;
	my $res = eval { &studio_ai_apply_op($op) };
	if ($@) {
		return { ok => 0, error => 'apply failed: ' . $@ };
	}
	return $res if ref $res eq 'HASH';
	return { ok => 0, error => 'the audio engine did not answer' };
}

sub studio_ai_apply_op {
	my ($op) = @_;
	my $kind = $op->{op} // '';

	if ($kind eq 'param.set') {
		my $target = $op->{target} // '';
		my ($error, $name, $value);
		if ($target eq 'listen') {
			($error, $name, $value) = &studio_listen_param($op->{name}, $op->{value});
			return { ok => 0, error => $error } if defined $error;
			return &JawnOS::Audio::Engine::audio_engine_param(undef, $name, $value, 'listen', $op->{strip});
		}
		if ($target eq 'master') {
			($error, $name, $value) = &studio_master_param($op->{name}, $op->{value});
			return { ok => 0, error => $error } if defined $error;
			return &JawnOS::Audio::Engine::audio_engine_param(undef, $name, $value, 'master');
		}
		if ($target eq 'input') {
			($error, $name, $value) = &studio_input_param($op->{name}, $op->{value});
			return { ok => 0, error => $error } if defined $error;
			return &JawnOS::Audio::Engine::audio_engine_param(undef, $name, $value, 'input');
		}
		return { ok => 0, error => 'param.set target must be listen, master or input (got ' . $target . ')' };
	}

	if ($kind eq 'synth') {
		my $action = $op->{action} // '';
		if ($action eq 'note') {
			return &JawnOS::Audio::Engine::audio_engine_synth('note', {
				note => $op->{note}, velocity => $op->{velocity}, on => $op->{on},
			});
		}
		if ($action eq 'all_off') {
			return &JawnOS::Audio::Engine::audio_engine_synth('all_off');
		}
		return { ok => 0, error => 'synth ' . $action . ' patch/routing rides /manager/studio/synth with its decoded patch; the batch applies note and all_off' };
	}

	if ($kind eq 'transport') {
		my $action = $op->{action} // '';
		if ($action eq 'status') {
			return &JawnOS::Audio::Engine::audio_engine_transport('status');
		}
		if ($action eq 'update' || $action eq 'seek') {
			my %fields;
			for my $k (qw(position bpm beats_per_bar gain loop_start loop_end clips sends master master_values drums synth_clips)) {
				$fields{$k} = $op->{$k} if exists $op->{$k};
			}
			return &JawnOS::Audio::Engine::audio_engine_transport($action, \%fields);
		}
		return { ok => 0, error => 'transport ' . $action . ' is a session lifecycle action; POST /manager/studio/transport owns mixer suspend/restore for start/stop' };
	}

	if ($kind eq 'drums') {
		return { ok => 0, error => 'drums audition lifecycle is not in the AI batch yet; use /manager/studio/drums' };
	}

	if ($kind eq 'media.generate') {
		return { ok => 0, error => 'media generation is a job, not a batch op: POST /manager/studio/ai/generate, then adopt the result' };
	}

	return { ok => 0, error => 'unknown studio op ' . $kind };
}

# POST /manager/studio/synth
#
# The Synth app's voices when the engine owns the transport. The page hands its
# patch over once (`patch`), then one key event per note, and `all_off` when it
# lets go. The engine refuses all three while no transport plays: its output
# belongs to the song, not to a stopped page.
sub action_44035 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $action = $c->param('action');
	$action = '' unless defined $action && !ref $action;

	if ($action eq 'all_off') {
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_synth('all_off'));
		return;
	}

	if ($action eq 'routing') {
		my $raw = $c->param('routing_json');
		$raw = $c->param('routing') unless defined $raw && length $raw;
		unless (defined $raw && length $raw) {
			$c->render(json => { ok => 0, error => 'a synth routing needs "routing_json": the channel taps' }, status => 400);
			return;
		}
		my $data = eval { decode_json $raw };
		my ($routing_error, $routing) = &studio_app_routing_data($data, 'synth routing');
		unless (defined $routing) {
			$c->render(json => { ok => 0, error => $routing_error }, status => 400);
			return;
		}
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_synth('routing', { routing => $routing }));
		return;
	}

	if ($action eq 'note') {
		my $note = &studio_transport_decimal($c->param('note'));
		unless (defined $note && $note == int($note) && $note >= 0 && $note <= 127) {
			$c->render(json => { ok => 0, error => 'a synth note needs "note": a whole number from 0 to 127' }, status => 400);
			return;
		}
		my $velocity = &studio_transport_decimal($c->param('velocity'));
		$velocity = 1 unless defined $velocity;
		unless ($velocity >= 0 && $velocity <= 1) {
			$c->render(json => { ok => 0, error => 'a synth note "velocity" must be a number from 0 to 1' }, status => 400);
			return;
		}
		my $on = $c->param('on');
		my $pressed = (defined $on && $on =~ /\A\s*(?:1|true)\s*\z/i) ? 1 : 0;
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_synth('note', {
			note => int($note), velocity => $velocity, on => $pressed,
		}));
		return;
	}

	if ($action eq 'patch') {
		my $raw = $c->param('patch_json');
		$raw = $c->param('patch') unless defined $raw && length $raw;
		unless (defined $raw && length $raw) {
			$c->render(json => { ok => 0, error => 'a synth patch needs "patch_json": the browser patch object' }, status => 400);
			return;
		}
		# A patch is a handful of numbers; anything larger is not one.
		unless (length $raw <= 16_384) {
			$c->render(json => { ok => 0, error => 'a synth patch is too large' }, status => 400);
			return;
		}
		my $patch = eval { decode_json $raw };
		unless (ref $patch eq 'HASH') {
			$c->render(json => { ok => 0, error => 'a synth patch must be a JSON object' }, status => 400);
			return;
		}
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_synth('patch', { patch => $patch }));
		return;
	}

	$c->render(json => { ok => 0, error => 'choose a synth action: patch, note, all_off or routing' }, status => 400);
	return;
}

# POST /manager/studio/drums
#
# The engine's kit while the song is stopped: `open` takes the output for pad
# auditions (a one-step silent chart with the kit and its channel routing),
# `hit` sounds one voice on whichever machine owns the output, and `close`
# releases the device. The chart the transport plays still rides its plan.
sub action_44036 {
	my $c = shift;
	require JawnOS::Audio::Engine;

	my $action = $c->param('action');
	$action = '' unless defined $action && !ref $action;
	if ($action eq 'open') {
		my ($drums_error, $drums) = &studio_transport_drums($c);
		if (defined $drums_error) {
			$c->render(json => { ok => 0, error => $drums_error }, status => 400);
			return;
		}
		unless (defined $drums) {
			$c->render(json => { ok => 0, error => 'the live kit needs "drums": the kit and its routing' }, status => 400);
			return;
		}
		# The audition sits in the song's mix: the same mastering rack and
		# output cords a transport start carries. They share the take route's
		# validators, so a malformed rack or cord is this route's 400 before
		# the engine's device work starts.
		my $raw_master = $c->param('master_json');
		$raw_master = $c->param('master') unless defined $raw_master && length $raw_master;
		my ($master_error, $master) = &studio_master_plan($raw_master);
		if (defined $master_error) {
			$c->render(json => { ok => 0, error => $master_error }, status => 400);
			return;
		}
		my $master_values;
		my $raw_values = $c->param('master_values_json');
		$raw_values = $c->param('master_values') unless defined $raw_values && length $raw_values;
		if (defined $raw_values && length $raw_values) {
			my ($values_error, $values) = &studio_master_values($raw_values);
			if (defined $values_error) {
				$c->render(json => { ok => 0, error => $values_error }, status => 400);
				return;
			}
			$master_values = $values;
		}
		my ($sends_error, $sends) = &studio_transport_sends($c);
		if (defined $sends_error) {
			$c->render(json => { ok => 0, error => $sends_error }, status => 400);
			return;
		}
		my %fields = (drums => $drums);
		$fields{'master'} = $master if @{$master};
		$fields{'master_values'} = $master_values if defined $master_values;
		$fields{'sends'} = $sends if defined $sends;
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_drums_open(\%fields));
		return;
	}
	if ($action eq 'close') {
		$c->render(json => &JawnOS::Audio::Engine::audio_engine_drums_close());
		return;
	}
	unless ($action eq 'hit') {
		$c->render(json => { ok => 0, error => 'choose a drums action: open, close or hit' }, status => 400);
		return;
	}

	my $voice = $c->param('voice');
	unless (defined $voice && !ref $voice && $voice =~ /\A[a-z0-9_]{1,16}\z/) {
		$c->render(json => { ok => 0, error => 'a drum hit needs "voice": the row name' }, status => 400);
		return;
	}
	my $velocity = &studio_transport_decimal($c->param('velocity'));
	$velocity = 70 unless defined $velocity;
	unless ($velocity == int($velocity) && $velocity >= 1 && $velocity <= 100) {
		$c->render(json => { ok => 0, error => 'a drum hit "velocity" must be a whole number from 1 to 100' }, status => 400);
		return;
	}
	$c->render(json => &JawnOS::Audio::Engine::audio_engine_drum_hit({
		voice => $voice, velocity => int($velocity),
	}));
	return;
}

# The clip plan a transport `start` may carry: a JSON array of recorded takes.
# Each is an absolute WAV `file`, a timeline `start` (which may be negative when
# a take was pulled earlier to cancel latency), a source `offset`, an optional
# `duration` (zero means the rest of the file), `gain`, `pan`, `loop` and the
# two crossfade lengths. The route checks the shape and the numbers; the engine
# reads each file and is the authority on its rate and contents. An empty plan
# keeps the click-only transport.
# Arrangement fields on one clip (job 00000579): repeat_passes is the finite
# pass count when loop is on (absent keeps the legacy one-shot/infinite
# meaning); mute_windows are [{start,end}] silent spans measured from the
# clip's own start (beats for a synth clip, seconds for an audio clip). They
# ride the saved take and the transport plan unchanged, and the engine is the
# final authority. Returns (error, hashref-of-clean-fields).
sub studio_arrangement_fields {
	my ($clip, $unit) = @_;
	my %out;
	if (defined $clip->{'repeat_passes'}) {
		my $passes = &studio_transport_decimal($clip->{'repeat_passes'});
		return ('"repeat_passes" must be a whole number from 1 to 128', undef)
			unless defined $passes && $passes == int($passes) && $passes >= 1 && $passes <= 128;
		$out{'repeat_passes'} = int($passes);
	}
	if (defined $clip->{'mute_windows'}) {
		my $windows = $clip->{'mute_windows'};
		return ('"mute_windows" must be an array of {start,end} objects', undef)
			unless ref $windows eq 'ARRAY';
		return ('a clip may carry at most 32 mute windows', undef) if @{$windows} > 32;
		my @clean;
		for my $i (0 .. $#{$windows}) {
			my $w = $windows->[$i];
			return ("mute_windows[$i] must be an object with start and end", undef)
				unless ref $w eq 'HASH';
			my $start = &studio_transport_decimal($w->{'start'});
			my $end   = &studio_transport_decimal($w->{'end'});
			return ("mute_windows[$i] needs finite start and end ($unit from the clip start), end greater than start", undef)
				unless defined $start && defined $end && $start >= 0 && $end > $start;
			push @clean, { start => $start, end => $end };
		}
		$out{'mute_windows'} = \@clean;
	}
	return (undef, \%out);
}

sub studio_transport_clips {
	my ($c) = @_;

	my $raw = $c->param('clips_json');
	$raw = $c->param('clips') unless defined $raw && length $raw;
	return (undef, []) unless defined $raw && length $raw;

	my $data = eval { decode_json $raw };
	return ('transport clips must be a JSON array', undef) unless ref $data eq 'ARRAY';
	return ('transport clips may name at most 64 takes', undef) if @{$data} > 64;

	my @clips;
	for my $clip (@{$data}) {
		return ('each transport clip must be an object', undef) unless ref $clip eq 'HASH';

		my $file = $clip->{'file'};
		return ('a transport clip needs an absolute "file" WAV path', undef)
			unless defined $file && !ref $file && File::Spec->file_name_is_absolute($file);

		my %out = (file => $file);
		# The Studio channel the take plays on, so the engine can apply that
		# channel's output cord. Absent on an older plan, which simply has no
		# send.
		if (defined $clip->{'channel'}) {
			my $channel = $clip->{'channel'};
			return ('a transport clip "channel" must be a whole number from 1 to 32', undef)
				unless !ref $channel && $channel =~ /\A\s*\d+\s*\z/ && $channel >= 1 && $channel <= 32;
			$out{'channel'} = int($channel);
		}
		for my $key (qw(start offset duration gain pan fade_in fade_out)) {
			next unless defined $clip->{$key};
			my $value = &studio_transport_decimal($clip->{$key});
			return ("transport clip \"$key\" must be a finite number", undef)
				unless defined $value;
			$out{$key} = $value;
		}
		for my $key (qw(offset duration gain fade_in fade_out)) {
			return ("transport clip \"$key\" must not be negative", undef)
				if exists $out{$key} && $out{$key} < 0;
		}

		my $loop = $clip->{'loop'};
		# A JSON boolean decodes to a blessed scalar, so truthiness is the
		# only test that stays right; the engine accepts a number too.
		$out{'loop'} = $loop ? 1 : 0 if defined $loop;

		my ($arr_error, $arr_fields) = &studio_arrangement_fields($clip, 'seconds');
		return ($arr_error, undef) if defined $arr_error;
		$out{$_} = $arr_fields->{$_} for keys %{$arr_fields};

		my $inserts = $clip->{'inserts'};
		if (defined $inserts) {
			return ('a transport clip "inserts" must be an array of names', undef)
				unless ref $inserts eq 'ARRAY';
			my @names;
			for my $name (@{$inserts}) {
				return ('a transport clip insert must be a name', undef)
					unless defined $name && !ref $name && length $name && length $name <= 32;
				push @names, $name;
			}
			$out{'inserts'} = \@names;
		}

		push @clips, \%out;
	}

	return (undef, \@clips);
}

# The channel output cords: one destination per source, no self edge and no
# loop. The page refuses a loop before it is saved, and the engine refuses one
# again; this checks the shape so a hand-made request cannot smuggle a bad edge
# into the plan. An empty array is a real request to clear every cord.
sub studio_transport_sends {
	my ($c) = @_;

	my $raw = $c->param('sends_json');
	$raw = $c->param('sends') unless defined $raw && length $raw;
	return (undef, undef) unless defined $raw && length $raw;

	my $data = eval { decode_json $raw };
	return ('transport sends must be a JSON array', undef) unless ref $data eq 'ARRAY';
	return ('transport sends may name at most 32 cords', undef) if @{$data} > 32;

	my (@sends, %dest_of);
	for my $i (0 .. $#{$data}) {
		my $entry = $data->[$i];
		return ("transport sends\[$i\] must be an object", undef) unless ref $entry eq 'HASH';
		my ($from, $to) = ($entry->{'from'}, $entry->{'to'});
		for my $pair ([from => $from], [to => $to]) {
			my ($name, $value) = @{$pair};
			return ("transport sends\[$i\] $name must be a whole number from 1 to 32", undef)
				unless defined $value && !ref $value
					&& $value =~ /\A\s*\d+\s*\z/ && $value >= 1 && $value <= 32;
		}
		$from = int($from);
		$to = int($to);
		return ("transport sends\[$i\] cannot send a channel to itself", undef) if $from == $to;
		return ("transport sends\[$i\]: channel $from already sends to another channel", undef)
			if exists $dest_of{$from};
		$dest_of{$from} = $to;
		push @sends, { from => $from, to => $to };
	}

	# A cycle is a silent loop once the engine runs it: follow every chain and
	# name the edge that closes it.
	for my $send (@sends) {
		my (%seen, $at) = ((), $send->{'to'});
		while (defined $at && exists $dest_of{$at}) {
			return ("transport sends loop: channel $at feeds itself through another cord", undef)
				if $seen{$at}++;
			$at = $dest_of{$at};
		}
	}

	return (undef, \@sends);
}

# One app's channel taps: the Studio channels the app is patched into, each as
# the fader, pan and enabled Out inserts the engine builds a strip from. An
# empty list is "not patched": unity, centre, dry, which is how the app sounded
# before it could follow a channel. The engine is the authority on the insert
# names; this checks the shape and the ranges so a typo is a 400, not a plan
# the engine refuses line by line.
sub studio_app_routing_data {
	my ($data, $label) = @_;
	return (undef, []) unless defined $data;
	return ("$label must be an array of channel taps", undef) unless ref $data eq 'ARRAY';
	return ("$label may name at most 16 channels", undef) if @{$data} > 16;

	my @routes;
	for my $i (0 .. $#{$data}) {
		my $entry = $data->[$i];
		return ("$label\[$i\] must be an object", undef) unless ref $entry eq 'HASH';
		my %out;
		if (defined $entry->{'channel'}) {
			my $channel = $entry->{'channel'};
			return ("$label\[$i\] channel must be a whole number from 1 to 32", undef)
				unless !ref $channel && $channel =~ /\A\s*\d+\s*\z/ && $channel >= 1 && $channel <= 32;
			$out{'channel'} = int($channel);
		}
		if (defined $entry->{'gain'}) {
			my $value = &studio_transport_decimal($entry->{'gain'});
			return ("$label\[$i\] gain must be a number from 0 to 2", undef)
				unless defined $value && $value >= 0 && $value <= 2;
			$out{'gain'} = $value;
		}
		if (defined $entry->{'pan'}) {
			my $value = &studio_transport_decimal($entry->{'pan'});
			return ("$label\[$i\] pan must be a number from -1 to 1", undef)
				unless defined $value && $value >= -1 && $value <= 1;
			$out{'pan'} = $value;
		}
		if (defined $entry->{'inserts'}) {
			return ("$label\[$i\] inserts must be an array of names", undef)
				unless ref $entry->{'inserts'} eq 'ARRAY';
			return ("$label\[$i\] has more than 32 inserts", undef)
				if @{ $entry->{'inserts'} } > 32;
			my @names;
			for my $name ( @{ $entry->{'inserts'} } ) {
				return ("$label\[$i\] insert must be a name", undef)
					unless defined $name && !ref $name && $name =~ /\A[a-z0-9_]{1,24}\z/;
				push @names, $name;
			}
			$out{'inserts'} = \@names;
		}
		push @routes, \%out;
	}
	return (undef, \@routes);
}

# The drum chart rides a transport `start` and every later `update`: eight
# voice rows of sixteenth-note velocities, so the engine schedules the Studio
# kit on its own clock instead of the browser's. The shape is checked here; the
# engine is the authority on the kit name and the voices it knows (an unknown
# row is ignored there, so a future voice does not make an older engine refuse
# the whole chart).
sub studio_transport_drums {
	my ($c) = @_;

	my $raw = $c->param('drums_json');
	$raw = $c->param('drums') unless defined $raw && length $raw;
	return (undef, undef) unless defined $raw && length $raw;

	my $data = eval { decode_json $raw };
	return ('transport drums must be a JSON object', undef) unless ref $data eq 'HASH';

	my $length = $data->{'length'};
	return ('transport drums needs "length": a whole number of sixteenth steps from 1 to 128', undef)
		unless defined $length && !ref $length && $length =~ /\A\s*\d+\s*\z/
			&& $length >= 1 && $length <= 128;

	my %out = (length => int($length));

	my $kit = $data->{'kit'};
	if (defined $kit) {
		return ('transport drums "kit" must be a name', undef)
			unless !ref $kit && $kit =~ /\A[a-z0-9_]{1,32}\z/;
		$out{'kit'} = $kit;
	}

	# A JSON boolean decodes to a blessed scalar, so a number test alone would
	# refuse the page's `true`; both spellings mean the same fact.
	my $loop = $data->{'loop'};
	if (defined $loop) {
		my $on = ref $loop ? ($loop ? 1 : 0)
			: ($loop =~ /\A\s*[01]\s*\z/ ? int($loop) : undef);
		return ('transport drums "loop" must be 0 or 1', undef) unless defined $on;
		$out{'loop'} = $on;
	}

	# The player and the style are the engine's expression layer. The names are
	# the ones jawn-drums pins; an unknown one is a clear refusal here rather
	# than a socket line after the device work has started.
	my $player = $data->{'player'};
	if (defined $player) {
		return ('transport drums "player" must be a player name', undef)
			unless !ref $player && $player =~ /\A(?:studio|tuck|wren|odile|moxie|bram|dov)\z/;
		$out{'player'} = $player;
	}

	my $play_style = $data->{'style'};
	if (defined $play_style) {
		return ('transport drums "style" must be timid, soft, moderate, cool, hard or aggressive', undef)
			unless !ref $play_style && $play_style =~ /\A(?:timid|soft|moderate|cool|hard|aggressive)\z/;
		$out{'style'} = $play_style;
	}

	my $steps = $data->{'steps'};
	if (defined $steps) {
		return ('transport drums "steps" must be an object of voice rows', undef)
			unless ref $steps eq 'HASH';
		my %rows;
		for my $name (sort keys %{$steps}) {
			return ("transport drums row \"$name\" must be a name", undef)
				unless $name =~ /\A[a-z0-9_]{1,16}\z/;
			my $row = $steps->{$name};
			return ("transport drums row \"$name\" must be an array", undef)
				unless ref $row eq 'ARRAY';
			return ("transport drums row \"$name\" has more than 128 steps", undef)
				if @{$row} > 128;
			my @cells;
			for my $value (@{$row}) {
				return ("transport drums row \"$name\" holds a value that is not a velocity 0..100", undef)
					unless defined $value && !ref $value
						&& $value =~ /\A\s*\d+\s*\z/ && $value >= 0 && $value <= 100;
				push @cells, int($value);
			}
			$rows{$name} = \@cells;
		}
		$out{'steps'} = \%rows;
	}

	# The channel taps the kit follows: its patched channel's fader, pan and Out
	# inserts, so the engine's kit sits in the mix exactly where the browser's
	# would. An empty list is an unpatched kit.
	#
	# `player` and `style` ride through untouched once validated: the engine
	# reads them as the expression layer and a chart without them is the plain
	# grid, so a song saved before players existed still plays as written.
	my ($routing_error, $routing) = &studio_app_routing_data($data->{'routing'}, 'transport drums routing');
	return ($routing_error, undef) if defined $routing_error;
	$out{'routing'} = $routing;

	return (undef, \%out);
}

# The scheduled synth clips ride a transport `start` and every later `update`:
# one patch per clip, its notes in beats, and where the clip sits on the song
# timeline. The shape and ranges are checked here; the engine is the authority
# on the patch fields and the effect names. An object with no `clips` array is
# a marker (a tempo-only start) and leaves a running plan alone.
sub studio_transport_synth_clips {
	my ($c) = @_;

	my $raw = $c->param('synth_clips_json');
	$raw = $c->param('synth_clips') unless defined $raw && length $raw;
	return (undef, undef) unless defined $raw && length $raw;

	my $data = eval { decode_json $raw };
	return ('transport synth_clips must be a JSON object', undef) unless ref $data eq 'HASH';

	my %out;
	my $clips = $data->{'clips'};
	if (defined $clips) {
		return ('transport synth_clips "clips" must be an array of clip objects', undef)
			unless ref $clips eq 'ARRAY';
		return ('transport synth_clips carries more than 64 clips', undef) if @{$clips} > 64;

		my @clean;
		for my $i (0 .. $#{$clips}) {
			my $clip = $clips->[$i];
			my $label = 'transport synth_clips clip ' . ($i + 1);
			return ("$label must be an object", undef) unless ref $clip eq 'HASH';

			my %one;
			return ("$label needs a patch object", undef) unless ref $clip->{'patch'} eq 'HASH';
			$one{'patch'} = $clip->{'patch'};

			my $notes = $clip->{'notes'};
			return ("$label notes must be an array", undef) unless ref $notes eq 'ARRAY';
			return ("$label has more than 4096 notes", undef) if @{$notes} > 4096;
			my @clean_notes;
			for my $j (0 .. $#{$notes}) {
				my $note = $notes->[$j];
				my $at = "$label note " . ($j + 1);
				return ("$at must be an object", undef) unless ref $note eq 'HASH';

				my $n = $note->{'n'};
				return ("$at n must be a whole MIDI note from 0 to 127", undef)
					unless defined $n && !ref $n && $n =~ /\A\s*\d+\s*\z/ && $n >= 0 && $n <= 127;

				my $t = &studio_transport_decimal($note->{'t'});
				return ("$at t must be a number of beats, not negative", undef)
					unless defined $t && $t >= 0;

				my $d = &studio_transport_decimal($note->{'d'});
				return ("$at d must be a number of beats greater than zero", undef)
					unless defined $d && $d > 0;

				my $v = &studio_transport_decimal($note->{'v'});
				return ("$at v must be a number from 0 to 1", undef)
					unless defined $v && $v >= 0 && $v <= 1;

				push @clean_notes, { n => int($n), t => $t, d => $d, v => $v };
			}
			$one{'notes'} = \@clean_notes;

			my $start = &studio_transport_decimal($clip->{'start'});
			return ("$label start must be a finite number of seconds, not negative", undef)
				unless defined $start && $start >= 0;
			$one{'start'} = $start;

			my $beats = &studio_transport_decimal($clip->{'beats'});
			return ("$label beats must be a finite number greater than zero", undef)
				unless defined $beats && $beats > 0;
			$one{'beats'} = $beats;

			my $loop = $clip->{'loop'};
			if (defined $loop) {
				my $on = ref $loop ? ($loop ? 1 : 0)
					: ($loop =~ /\A\s*[01]\s*\z/ ? int($loop) : undef);
				return ("$label loop must be 0 or 1", undef) unless defined $on;
				$one{'loop'} = $on;
			}

			my ($arr_error, $arr_fields) = &studio_arrangement_fields($clip, 'beats');
			return ($arr_error, undef) if defined $arr_error;
			$one{$_} = $arr_fields->{$_} for keys %{$arr_fields};

			if (defined $clip->{'channel'}) {
				my $channel = $clip->{'channel'};
				return ("$label channel must be a whole number from 1 to 32", undef)
					unless !ref $channel && $channel =~ /\A\s*\d+\s*\z/ && $channel >= 1 && $channel <= 32;
				$one{'channel'} = int($channel);
			}

			if (defined $clip->{'gain'}) {
				my $gain = &studio_transport_decimal($clip->{'gain'});
				return ("$label gain must be a number from 0 to 2", undef)
					unless defined $gain && $gain >= 0 && $gain <= 2;
				$one{'gain'} = $gain;
			}

			if (defined $clip->{'pan'}) {
				my $pan = &studio_transport_decimal($clip->{'pan'});
				return ("$label pan must be a number from -1 to 1", undef)
					unless defined $pan && $pan >= -1 && $pan <= 1;
				$one{'pan'} = $pan;
			}

			if (defined $clip->{'inserts'}) {
				my $inserts = $clip->{'inserts'};
				return ("$label inserts must be an array of names", undef)
					unless ref $inserts eq 'ARRAY';
				return ("$label has more than 32 inserts", undef) if @{$inserts} > 32;
				my @names;
				for my $name (@{$inserts}) {
					return ("$label insert must be a name", undef)
						unless defined $name && !ref $name && $name =~ /\A[a-z0-9_]{1,24}\z/;
					push @names, $name;
				}
				$one{'inserts'} = \@names;
			}

			push @clean, \%one;
		}
		$out{'clips'} = \@clean;
	}

	return (undef, \%out);
}

# One transport decimal: a finite JSON number, not a ref and not an empty
# string. The exponent form is accepted, as the engine's parser accepts it.
sub studio_transport_decimal {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && length $value;
	return undef unless $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	my $number = $value + 0;
	return undef unless $number == $number && abs($number) < 1e308;
	return $number;
}

# Validate the transport's fields and return (error, hash). A `seek` needs a
# position; a `start` defaults it to zero. Tempo, signature and gain default to
# the page's 120 / 4 / 0.5 when omitted, and the engine has the same defaults.
# The loop is off unless its end is past its start. An `update` carries the
# change for a running transport: an explicit `clips` array replaces the whole
# plan (an empty one removes every take), `master` replaces the rack, and
# `master_values` moves the knobs alone, so a fader drag never re-sends the
# takes. An update must carry at least one of those.
sub studio_transport_fields {
	my ($c, $action) = @_;

	my $raw_position = $c->param('position');
	my $position = &studio_transport_decimal($raw_position);
	if (defined $raw_position && length $raw_position) {
		return ('transport position must be a finite number of seconds, not negative', undef)
			unless defined $position && $position >= 0;
	}
	elsif ($action eq 'seek') {
		return ('seek needs "position": seconds on the song timeline', undef);
	}

	my %fields;
	$fields{'position'} = defined $position ? $position : 0;

	my $raw_bpm = $c->param('bpm');
	if (defined $raw_bpm && length $raw_bpm) {
		my $bpm = &studio_transport_decimal($raw_bpm);
		return ('transport bpm must be a finite number greater than zero', undef)
			unless defined $bpm && $bpm > 0;
		$fields{'bpm'} = $bpm;
	}

	my $raw_beats = $c->param('beats_per_bar');
	if (defined $raw_beats && length $raw_beats) {
		my $beats = &studio_transport_decimal($raw_beats);
		return ('transport beats_per_bar must be a whole number from 1 to 32', undef)
			unless defined $beats && $beats == int($beats) && $beats >= 1 && $beats <= 32;
		$fields{'beats_per_bar'} = int($beats);
	}

	my $raw_gain = $c->param('gain');
	if (defined $raw_gain && length $raw_gain) {
		my $gain = &studio_transport_decimal($raw_gain);
		return ('transport gain must be a number from 0 to 1', undef)
			unless defined $gain && $gain >= 0 && $gain <= 1;
		$fields{'gain'} = $gain;
	}

	for my $key (qw(loop_start loop_end)) {
		my $raw = $c->param($key);
		next unless defined $raw && length $raw;
		my $value = &studio_transport_decimal($raw);
		return ("transport $key must be a finite number of seconds, not negative", undef)
			unless defined $value && $value >= 0;
		$fields{$key} = $value;
	}

	my $loop_start = exists $fields{'loop_start'} ? $fields{'loop_start'} : 0;
	my $loop_end = exists $fields{'loop_end'} ? $fields{'loop_end'} : 0;
	if ($loop_end > 0 && $loop_end <= $loop_start) {
		return ('transport loop_end must be greater than loop_start, or 0 for no loop', undef);
	}

	my ($clips_error, $clips) = &studio_transport_clips($c);
	return ($clips_error, undef) if defined $clips_error;
	my ($sends_error, $sends) = &studio_transport_sends($c);
	return ($sends_error, undef) if defined $sends_error;
	$fields{'sends'} = $sends if defined $sends;
	# The native drum chart: its own shape, sent beside the takes so the engine
	# plays the Studio kit from the transport's clock.
	my ($drums_error, $drums) = &studio_transport_drums($c);
	return ($drums_error, undef) if defined $drums_error;
	$fields{'drums'} = $drums if defined $drums;
	# The scheduled Studio synth clips: one patch per clip, its notes in beats
	# and where it sits on the timeline, so the engine plays the voices itself.
	my ($synth_clips_error, $synth_clips) = &studio_transport_synth_clips($c);
	return ($synth_clips_error, undef) if defined $synth_clips_error;
	$fields{'synth_clips'} = $synth_clips if defined $synth_clips;
	my $raw_clips = $c->param('clips_json');
	$raw_clips = $c->param('clips') unless defined $raw_clips && length $raw_clips;
	if (@{$clips}) {
		$fields{'clips'} = $clips;
	}
	elsif ($action eq 'update' && defined $raw_clips && length $raw_clips) {
		# An update is the whole plan: an explicit empty array is a real request
		# to remove every take. An absent `clips` is a values-only update below.
		$fields{'clips'} = [];
	}

	# The clip mix runs through the same master rack a browser take does. It
	# shares the take plan's validation, so a name the engine cannot build is a
	# 400 here rather than a socket line.
	my $raw_master = $c->param('master_json');
	$raw_master = $c->param('master') unless defined $raw_master && length $raw_master;
	if (defined $raw_master && length $raw_master) {
		my ($master_error, $master) = &studio_master_plan($raw_master);
		return ($master_error, undef) if defined $master_error;
		# An update carries the rack it is playing through, so an empty array
		# clears it; a start keeps omitting an empty rack as before.
		$fields{'master'} = $master if @{$master} || $action eq 'update';
	}

	# The rack's live knob positions. A knob turn is a values-only update: it
	# carries no clips, so a drag never re-reads the takes.
	my $raw_values = $c->param('master_values_json');
	$raw_values = $c->param('master_values') unless defined $raw_values && length $raw_values;
	if (defined $raw_values && length $raw_values) {
		my ($values_error, $values) = &studio_master_values($raw_values);
		return ($values_error, undef) if defined $values_error;
		$fields{'master_values'} = $values;
	}

	if ($action eq 'update'
		&& !exists $fields{'clips'}
		&& !exists $fields{'sends'}
		&& !exists $fields{'master'}
		&& !exists $fields{'master_values'}
		&& !exists $fields{'drums'}
		&& !exists $fields{'synth_clips'}) {
		return ('update needs "clips", "sends", "master", "master_values", "drums" or "synth_clips": the change for the running transport', undef);
	}

	return (undef, \%fields);
}

our $studio_take_seconds_default = 10;
our $studio_take_seconds_min     = 1;
our $studio_take_seconds_max     = 3600;

# A malformed length is the default rather than a refusal: the engine's own
# default is ten seconds, and a page that sends "10s" means ten. The clamp is
# the whole validation the engine needs.
sub studio_take_seconds {
	my ($value) = @_;
	$value = $studio_take_seconds_default
		unless defined $value && $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)\s*\z/;
	$value += 0;
	return $studio_take_seconds_min if $value < $studio_take_seconds_min;
	return $studio_take_seconds_max if $value > $studio_take_seconds_max;
	return $value;
}

# A start position is a whole, non-negative sample count. The engine holds it
# in a u64; a Perl NV is exact to 2^53, and a larger claim cannot be a real
# position on any house device, so it falls back to zero like a malformed one.
sub studio_take_start_at {
	my ($value) = @_;
	return 0 unless defined $value && $value =~ /\A\s*\+?(\d+)\s*\z/;
	$value = $1 + 0;
	return 0 if $value <= 0;
	return 0 if $value > 9_007_199_254_740_991;
	return int($value);
}

# A capture offset is a whole sample count. It is exact to 2^53 like the start
# stamp, but a real offset is far smaller: one minute at the engine's highest
# rate is a generous ceiling, and a larger claim is a unit mistake rather than
# a device. Absent or blank means "no declared offset".
our $studio_take_align_max = 11_520_000;

sub studio_take_align_samples {
	my ($value) = @_;
	return (undef, undef) unless defined $value && !ref $value && length $value;
	return ('align_samples must be a whole, non-negative sample count', undef)
		unless $value =~ /\A\s*\+?(\d+)\s*\z/;
	my $samples = $1 + 0;
	return ("align_samples must be from 0 to $studio_take_align_max samples", undef)
		if $samples > $studio_take_align_max;
	return (undef, int($samples));
}

# `calibrate` asks the engine to measure the capture offset once with the patch
# cable. A blank or false spelling is off; anything that is not a boolean
# spelling is a refusal rather than a guess.
sub studio_take_calibrate {
	my ($value) = @_;
	return (undef, 0) unless defined $value && !ref $value && length $value;
	(my $word = lc $value) =~ s/\A\s+|\s+\z//g;
	return (undef, 0)
		if $word eq '' || $word eq '0' || $word eq 'false' || $word eq 'no' || $word eq 'off';
	return (undef, 1)
		if $word eq '1' || $word eq 'true' || $word eq 'yes' || $word eq 'on';
	return ('calibrate must be true or false', undef);
}

# The machine's recording folder, resolved the way every other recording path
# is (misc/rec_location, then `~`), and made absolute because the engine refuses
# a relative `out`. An unset or unusable setting is the empty string, which the
# route turns into one clear refusal.
sub studio_take_folder {
	my $folder = eval { &subs::misc_machine_setting('rec_location') };
	return '' unless defined $folder && !ref $folder && length $folder;
	my $dir = eval { &subs::home($folder) };
	$dir = $folder unless defined $dir && length $dir;
	unless (File::Spec->file_name_is_absolute($dir)) {
		require JawnOS::Platform::Paths;
		my $home = JawnOS::Platform::Paths::home();
		$dir = File::Spec->catdir($home, $dir) if defined $home && length $home;
	}
	return $dir;
}

our $studio_take_tracks_max = 32;
our $studio_take_input_max  = 31;

# `studio-take-<epoch>-<n>.wav`, with n the first number in that second whose
# names are free. The engine writes the WAV, so the name is settled before the
# command and never comes from the request.
#
# The names are created here, empty and exclusive, rather than only probed. A
# multi-track take writes `-ch1` ... `-chN` and never the base, so probing the
# base alone let a second multi-track start in the same second reuse n and
# truncate the first take's files. Reserving the base is the lock that keeps n
# unique for every start in that second; the derived `-chN` names are reserved
# too, so a file the engine wrote earlier (or one left without its base) still
# occupies its number. EEXIST moves to the next n; the caller drops whatever it
# reserved when the take is refused or, for the multi-track base, once the
# engine has started. Returns (error, base path, [reserved paths]).
sub studio_take_path {
	my ($folder, $epoch, $tracks) = @_;
	$epoch = time() unless defined $epoch;
	$tracks = 1
		unless defined $tracks && !ref $tracks && $tracks =~ /\A\+?\d+\z/ && $tracks >= 1;
	$tracks = $studio_take_tracks_max if $tracks > $studio_take_tracks_max;

	my $take = 1;
	while (1) {
		my $base = "studio-take-$epoch-$take.wav";
		my @names = ($base);
		push @names, map { "studio-take-$epoch-$take-ch$_.wav" } 1 .. $tracks
			if $tracks > 1;
		my @reserved;
		my $taken = 0;
		for my $name (@names) {
			my $path = File::Spec->catfile($folder, $name);
			if (sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0666)) {
				close $fh;
				push @reserved, $path;
				next;
			}
			if ($!{EEXIST}) {
				$taken = 1;
				last;
			}
			unlink @reserved;
			return ("the recording folder could not reserve $name: $!", undef, undef);
		}
		unless ($taken) {
			return (undef, File::Spec->catfile($folder, $base), \@reserved);
		}
		unlink @reserved;
		$take++;
	}
}

# POST /manager/studio/take with `action=upload`: a browser video recording,
# sent as its container bytes. Only a whitelisted video type or extension is
# accepted, the size is bounded, and the folder is the same recording folder the
# take_file route serves. The file is written plain - the engine reads the bytes
# directly, exactly as it reads the engine's WAV - and O_EXCL reserves the name,
# so an upload can never overwrite an earlier take.
sub studio_video_take_upload {
	my ($c) = @_;
	my $upload = $c->req->uploads('video')->[0];
	unless ($upload) {
		$c->render(json => { ok => 0, error => 'a video take needs an uploaded file in "video"' }, status => 400);
		return;
	}
	my $ext = &studio_video_take_extension($upload->headers->content_type, $upload->filename);
	unless (defined $ext) {
		$c->render(json => { ok => 0, error => 'a video take must be a webm, mp4, mkv or mov file' }, status => 400);
		return;
	}
	my $size = $upload->size;
	if (!defined $size || $size < 1) {
		$c->render(json => { ok => 0, error => 'the video take is empty' }, status => 400);
		return;
	}
	if ($size > $studio_video_take_max_bytes) {
		$c->render(json => {
			ok => 0,
			error => 'the video take is larger than the 1 GiB limit',
		}, status => 413);
		return;
	}
	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a video take has nowhere to go' }, status => 503);
		return;
	}
	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	unless ($ready && -d $folder) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created' }, status => 503);
		return;
	}
	my $ch = 1;
	my $asked_ch = $c->param('channel');
	$ch = $1 if defined $asked_ch && !ref $asked_ch && $asked_ch =~ /\A\s*\+?(\d+)\s*\z/;
	my ($error, $path) = &studio_video_take_reserve($folder, $ch, $ext);
	if (defined $error) {
		$c->render(json => { ok => 0, error => $error }, status => 503);
		return;
	}
	unless ($upload->move_to($path)) {
		unlink $path;
		$c->render(json => { ok => 0, error => 'the video take could not be written' }, status => 500);
		return;
	}
	$c->render(json => {
		ok   => 1,
		src  => '/manager/studio/take_file?file=' . uri_encode($path),
		path => $path,
		type => $studio_take_content_type{$ext},
	});
}

# Reserve one direct child of the take folder for a browser video: the epoch and
# the first free n are chosen here, the name is built here, and O_EXCL creates
# the file. A second upload in the same second moves to the next n instead of
# overwriting the first take.
sub studio_video_take_reserve {
	my ($folder, $ch, $ext) = @_;
	$ch = 1 unless defined $ch && !ref $ch && $ch =~ /\A\d+\z/;
	$ext = 'webm' unless defined $ext && $studio_video_take_ext{$ext};
	my $epoch = time();
	my $n = 1;
	while (1) {
		my $name = &subs::path_name("studio-take-$epoch-$n-ch$ch.$ext");
		my $path = File::Spec->catfile($folder, $name);
		if (sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0666)) {
			close $fh;
			return (undef, $path);
		}
		if ($!{EEXIST}) { $n++; next; }
		return ("the recording folder could not reserve a video take: $!", undef);
	}
}

# Resolve a request's take reference for the video bounce. Only two URL shapes
# are considered: the take_file URL this machine serves (a direct child of the
# recording folder, through studio_engine_take_source_path), and a /file_open
# URL naming a saved take. A bare path, a data: blob or anything else is
# refused, so the request can never name an arbitrary file. A sealed (.enc)
# file is decrypted to scratch for the caller to remove, and that plain copy is
# checked against the media roots before it is used. Returns (error, path,
# scratch); the error is one clear sentence.
sub studio_video_take_source {
	my ($src) = @_;
	return ('name a take file to read') unless defined $src && !ref $src && length $src;

	my $take = &studio_engine_take_source_path($src);
	return (undef, $take, undef) if defined $take;

	return ('that is not a take file this machine serves')
		unless $src =~ m{\A/file_open\?(?:.*&)?(?:file|track)=([^&]+)};
	my $path = uri_decode($1);
	return ('that is not an absolute file this machine serves')
		unless defined $path && length $path && File::Spec->file_name_is_absolute($path);
	my $abs = Cwd::abs_path($path);
	return ('no such file in this house') unless defined $abs && -f $abs && -r $abs;
	return ('that file is not in this house\'s media')
		unless &subs::media_path_allowed($abs);
	return (undef, $abs, undef) unless $abs =~ /\.enc\z/i;

	my $plain = &attachment_plain_path({ f => $abs, name => 'take' });
	return ('that sealed take could not be read')
		unless defined $plain && length $plain && -f $plain && -r $plain;
	unless (&subs::media_path_allowed($plain)) {
		unlink $plain;
		return ('that sealed take did not decrypt into this house\'s media');
	}
	return (undef, $plain, $plain);
}

# The video extension behind a take's name, with a sealed .enc suffix ignored.
# Undefined means the file is not one of the video containers the engine and the
# browser record.
sub studio_video_take_is_video {
	my ($path) = @_;
	return undef unless defined $path && length $path;
	(my $stem = $path) =~ s/\.enc\z//i;
	my ($ext) = $stem =~ /\.([A-Za-z0-9]+)\z/;
	return undef unless defined $ext && $studio_video_take_ext{lc $ext};
	return lc $ext;
}

# The extract output is bounded like the upload: two hours of stereo PCM at
# 48 kHz is about 1.4 GiB, so 2 GiB leaves room for the container while still
# refusing something no Studio take can be.
our $studio_video_extract_max_seconds = 2 * 60 * 60;
our $studio_video_extract_max_bytes   = 2 * 1024 * 1024 * 1024;
our $studio_video_bounce_max_seconds  = 2 * 60 * 60;
our $studio_video_bounce_max_bytes    = 2 * 1024 * 1024 * 1024;
our $studio_video_montage_max_seconds  = 30 * 60;
our $studio_video_montage_max_segments = 128;
our $studio_video_concat_max_clips    = 64;
our $studio_video_concat_max_seconds  = 30 * 60;
our $studio_video_concat_max_bytes    = 2 * 1024 * 1024 * 1024;

# POST /manager/studio/take `action=extract`: pull the audio out of a video take
# so the browser can render its Out chain. The input is a take_file or
# /file_open URL, never a path. The encoder writes PCM WAV to a temp file; the route
# answers it as audio/wav and unlinks the temp when the response finishes.
#
# Optional `start` and `duration` name a source range in seconds. `-ss` goes
# before `-i` so the encoder seeks first, and `-t` after it bounds the encode;
# both are optional, so a request without them extracts the whole file as before.
sub studio_video_take_extract {
	my ($c) = @_;

	my ($range_error, $start, $duration) = &studio_video_take_range($c);
	if (defined $range_error) {
		$c->render(json => { ok => 0, error => $range_error }, status => 400);
		return;
	}

	my ($error, $path, $scratch) = &studio_video_take_source($c->param('src'));
	if (!defined $error) {
		my $ext = &studio_video_take_is_video($path);
		$error = 'that file is not a video' unless defined $ext;
	}
	if (defined $error) {
		unlink $scratch if defined $scratch && -f $scratch;
		$c->render(json => { ok => 0, error => $error }, status => 400);
		return;
	}

	my $encoder = &studio_export_ffmpeg();
	unless (length $encoder) {
		unlink $scratch if defined $scratch and -f $scratch;
		$c->render(json => { ok => 0, error => 'the video encoder is not installed on this machine' }, status => 503);
		return;
	}
	my $seconds = &studio_video_take_duration($path);
	if (!defined $duration && $seconds > $studio_video_extract_max_seconds) {
		unlink $scratch if defined $scratch && -f $scratch;
		$c->render(json => { ok => 0, error => 'that video is longer than two hours' }, status => 413);
		return;
	}

	require File::Temp;
	my ($fh, $out) = File::Temp::tempfile(
		'studio-extract-XXXXXX', TMPDIR => 1, SUFFIX => '.wav', UNLINK => 0,
	);
	unless ($fh) {
		unlink $scratch if defined $scratch && -f $scratch;
		$c->render(json => { ok => 0, error => 'the extracted audio could not be written' }, status => 503);
		return;
	}
	close $fh;

	my @command = &studio_video_extract_command($path, $out, $start, $duration);
	$command[0] = $encoder if @command;
	my ($status, $stderr) = &studio_video_encode_run(@command);
	unlink $scratch if defined $scratch && -f $scratch;

	my $size = (-e $out) ? (-s $out) : 0;
	if ($status != 0 || !$size) {
		unlink $out;
		my $no_audio = ($stderr // '') =~ /does not contain any stream|matches no streams|audio: not found/i;
		$c->render(json => {
			ok    => 0,
			error => $no_audio ? 'this video has no audio' : 'the audio could not be extracted',
		}, status => ($no_audio ? 422 : 500));
		return;
	}
	if ($size > $studio_video_extract_max_bytes) {
		unlink $out;
		$c->render(json => { ok => 0, error => 'the extracted audio is larger than 2 GiB' }, status => 413);
		return;
	}

	$c->res->headers->content_type('audio/wav');
	$c->res->headers->cache_control('private, no-store');
	$c->res->on(finish => sub { unlink $out if defined $out && -e $out; });
	$c->reply->file($out);
}

# The optional source range for an extract. Both numbers are seconds and must
# be finite; start may not be before zero, duration must be longer than zero
# and no longer than the extract cap. Undefined means the request did not ask
# for that edge, so the whole file is read.
sub studio_video_take_range {
	my ($c) = @_;
	my ($start, $duration);

	my $raw_start = $c->param('start');
	if (defined $raw_start && !ref $raw_start && length $raw_start) {
		return ('the start must be a number of seconds', undef, undef)
			unless $raw_start =~ /\A\s*[+-]?(?:\d{1,10}(?:\.\d{1,10})?|\.\d{1,10})\s*\z/;
		$start = 0 + $raw_start;
		return ('the start must not be before the beginning', undef, undef) if $start < 0;
	}

	my $raw_duration = $c->param('duration');
	if (defined $raw_duration && !ref $raw_duration && length $raw_duration) {
		return ('the duration must be a number of seconds', undef, undef)
			unless $raw_duration =~ /\A\s*[+-]?(?:\d{1,10}(?:\.\d{1,10})?|\.\d{1,10})\s*\z/;
		$duration = 0 + $raw_duration;
		return ('the duration must be longer than zero', undef, undef) if $duration <= 0;
		return ('the duration is longer than two hours', undef, undef)
			if $duration > $studio_video_extract_max_seconds;
	}

	return (undef, $start, $duration);
}

# POST /manager/studio/take `action=bounce_video`: the engine recorded video
# with no audio, the browser rendered the Out chain as WAV, and this muxes the
# two. The video must be a recording in the take folder (the engine's own
# silent take); the audio is a RIFF/WAVE upload inside the existing 1 GiB cap.
# Every failure unlinks the new file and the audio temp and leaves the input
# alone; only a successful bounce removes the input when video_temp asks.
sub studio_video_take_bounce {
	my ($c) = @_;

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a bounce has nowhere to go' }, status => 503);
		return;
	}
	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	unless ($ready && -d $folder) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created' }, status => 503);
		return;
	}

	my ($error, $video, $scratch) = &studio_video_take_source($c->param('video'));
	my $ext;
	if (!defined $error) {
		$ext = &studio_video_take_is_video($video);
		$error = 'the bounce takes a video take' unless defined $ext;
	}
	if (!defined $error) {
		my ($volume, $dir, $base) = File::Spec->splitpath($video);
		my $parent = (defined $dir && length $dir) ? Cwd::abs_path($dir) : undef;
		my $root = Cwd::abs_path($folder);
		unless (defined $parent && defined $root && $parent eq $root
			&& $base =~ /\Astudio-take-\d+-\d+(?:-ch\d+)?\.(?:webm|mp4|mkv|mov)\z/) {
			$error = 'the video to bounce must be a recording in the take folder';
		}
	}
	if (defined $error) {
		unlink $scratch if defined $scratch && -f $scratch;
		$c->render(json => { ok => 0, error => $error }, status => 400);
		return;
	}

	my $upload = $c->req->uploads('audio')->[0];
	unless ($upload) {
		$c->render(json => { ok => 0, error => 'a video bounce needs the rendered audio in "audio"' }, status => 400);
		return;
	}
	my $size = $upload->size;
	if (!defined $size || $size < 1) {
		$c->render(json => { ok => 0, error => 'the rendered audio is empty' }, status => 400);
		return;
	}
	if ($size > $studio_video_take_max_bytes) {
		$c->render(json => { ok => 0, error => 'the rendered audio is larger than the 1 GiB limit' }, status => 413);
		return;
	}

	# The audio is written beside the take so the mux reads and writes one
	# volume; the browser's upload is the only thing this route moves.
	require File::Temp;
	my ($temp_fh, $temp) = File::Temp::tempfile(
		'studio-bounce-XXXXXX', DIR => $folder, SUFFIX => '.wav', UNLINK => 0,
	);
	unless ($temp_fh) {
		$c->render(json => { ok => 0, error => 'the rendered audio could not be saved' }, status => 503);
		return;
	}
	close $temp_fh;
	unlink $temp;
	eval { $upload->move_to($temp) };
	unless (-e $temp && (-s $temp) > 0) {
		unlink $temp if -e $temp;
		$c->render(json => { ok => 0, error => 'the rendered audio could not be saved' }, status => 500);
		return;
	}
	my $header = '';
	if (open(my $afh, '<', $temp)) {
		binmode $afh;
		read($afh, $header, 12);
		close $afh;
	}
	unless (substr($header, 0, 4) eq 'RIFF' && substr($header, 8, 4) eq 'WAVE') {
		unlink $temp;
		$c->render(json => { ok => 0, error => 'the rendered audio must be a RIFF/WAVE file' }, status => 400);
		return;
	}

	my $ch = 1;
	my $asked_ch = $c->param('channel');
	$ch = $1 if defined $asked_ch && !ref $asked_ch && $asked_ch =~ /\A\s*\+?(\d+)\s*\z/;
	$ext = 'webm' unless defined $ext && ($ext eq 'webm' || $ext eq 'mp4' || $ext eq 'mov');
	my ($reserve_error, $out) = &studio_video_take_reserve($folder, $ch, $ext);
	if (defined $reserve_error) {
		unlink $temp;
		$c->render(json => { ok => 0, error => $reserve_error }, status => 503);
		return;
	}

	my $encoder = &studio_export_ffmpeg();
	unless (length $encoder) {
		unlink $out, $temp;
		$c->render(json => { ok => 0, error => 'the video encoder is not installed on this machine' }, status => 503);
		return;
	}
	my @command = &studio_video_bounce_command($video, $temp, $out, $ext);
	$command[0] = $encoder if @command;
	my ($status, $stderr) = &studio_video_encode_run(@command);
	unlink $temp if -e $temp;

	unless ($status == 0 && -e $out && (-s $out) > 0) {
		unlink $out if -e $out;
		$c->render(json => { ok => 0, error => 'the video could not be muxed' }, status => 500);
		return;
	}
	if ((-s $out) > $studio_video_bounce_max_bytes) {
		unlink $out;
		$c->render(json => { ok => 0, error => 'the bounced video is larger than 2 GiB' }, status => 413);
		return;
	}
	my $seconds = &studio_video_take_duration($out);
	if ($seconds > $studio_video_bounce_max_seconds) {
		unlink $out;
		$c->render(json => { ok => 0, error => 'the bounced video is longer than two hours' }, status => 413);
		return;
	}

	my $video_temp = $c->param('video_temp');
	$video_temp = (defined $video_temp && !ref $video_temp
		&& $video_temp =~ /\A\s*(?:1|true|yes|on)\s*\z/i) ? 1 : 0;
	unlink $video if $video_temp && -f $video;
	unlink $scratch if defined $scratch && -f $scratch;

	$c->render(json => {
		ok       => 1,
		src      => '/manager/studio/take_file?file=' . uri_encode($out),
		path     => $out,
		type     => $studio_take_content_type{$ext} || 'video/webm',
		duration => $seconds,
	});
}

# POST /manager/studio/take `action=bounce_engine`: render a transport song
# offline through the audio engine to a reserved take WAV. `song_json` is the
# object a transport start accepts -- clips, sends, drums, synth_clips,
# master, master_values, bpm, gain, position and the loop bounds -- in the
# engine's own shapes, and `start`/`duration` are optional seconds. The song
# rides FLAT on the bounce command, not nested under `song`: nesting adds a
# parser depth level a clip insert's controls object would exceed. Any
# client-sent cmd, path, song, start or duration in the song is stripped,
# and cmd/path/start/duration are set here alone, so no field in the song
# can name the output or the command. The output is reserved with
# studio_take_path, the same take reserve a recorded take uses, so it is a
# direct child of the recording folder the take_file route serves. The
# engine renders asynchronously: this action sends the bounce with a short
# timeout, answers the job number at once, and the outcome arrives through
# `action=bounce_status`. A cheap-shape refusal at the ack unlinks the
# reservation and answers fallback, so the page renders in the browser
# instead.
sub studio_engine_take_bounce {
	my ($c) = @_;

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a bounce has nowhere to go', fallback => 1 }, status => 503);
		return;
	}
	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	unless ($ready && -d $folder) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created', fallback => 1 }, status => 503);
		return;
	}

	my $raw_song = $c->param('song_json');
	$raw_song = $c->param('song') unless defined $raw_song && length $raw_song;
	my $song = (defined $raw_song && !ref $raw_song) ? eval { decode_json $raw_song } : undef;
	unless (ref $song eq 'HASH') {
		$c->render(json => { ok => 0, error => 'a bounce needs "song_json": the transport song fields as JSON', fallback => 1 }, status => 400);
		return;
	}

	my ($start, $duration);
	my $raw_start = $c->param('start');
	if (defined $raw_start && !ref $raw_start && length $raw_start) {
		$start = &studio_transport_decimal($raw_start);
		unless (defined $start && $start >= 0) {
			$c->render(json => { ok => 0, error => 'a bounce "start" must be a finite number of seconds, not negative', fallback => 1 }, status => 400);
			return;
		}
	}
	my $raw_duration = $c->param('duration');
	if (defined $raw_duration && !ref $raw_duration && length $raw_duration) {
		$duration = &studio_transport_decimal($raw_duration);
		unless (defined $duration && $duration > 0) {
			$c->render(json => { ok => 0, error => 'a bounce "duration" must be a finite number of seconds greater than zero', fallback => 1 }, status => 400);
			return;
		}
	}

	my ($reserve_error, $path, $reserved) = &studio_take_path($folder, undef, 1);
	if (defined $reserve_error) {
		$c->render(json => { ok => 0, error => $reserve_error, fallback => 1 }, status => 503);
		return;
	}

	my %command = %{$song};
	delete @command{qw(cmd path song start duration)};
	$command{'cmd'} = 'bounce';
	$command{'path'} = $path;
	$command{'start'} = $start if defined $start;
	$command{'duration'} = $duration if defined $duration;

	require JawnOS::Audio::Engine;
	# The ack only covers the cheap validation and the worker spawn; the
	# render itself is reported by bounce_status, so this wait is short
	# however long the song is.
	my $answer = eval { &JawnOS::Audio::Engine::audio_engine_command(\%command, 30) };
	$answer = { ok => 0, error => 'the audio engine did not answer' }
		unless ref $answer eq 'HASH';

	my $job = $answer->{'ok'} ? &studio_engine_bounce_job($answer->{'job'}) : undef;
	unless (defined $job) {
		unlink $path;
		unlink @{$reserved} if ref $reserved eq 'ARRAY' && @{$reserved};
		my $error = (defined $answer->{'error'} && !ref $answer->{'error'} && length $answer->{'error'})
			? $answer->{'error'}
			: 'the audio engine could not bounce';
		&studio_engine_bounce_fail($c, $error);
		return;
	}

	$c->render(json => {
		ok   => 1,
		job  => $job,
		path => $path,
		src  => '/manager/studio/take_file?file=' . uri_encode($path),
	});
}

# A bounce job number: a whole, non-negative count, as the engine allocates.
sub studio_engine_bounce_job {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && $value =~ /\A\d+\z/;
	return $value + 0;
}

# The failure every bounce action shares: the engine's sentence when it
# gave one, 503 when the engine itself is not running and 502 for every
# other refusal, always flagged fallback so the page keeps its browser
# render. Callers unlink the reservation first where they own one.
sub studio_engine_bounce_fail {
	my ($c, $error) = @_;
	$error = 'the audio engine could not bounce'
		unless defined $error && !ref $error && length $error;
	my $status = ($error eq ($JawnOS::Audio::Engine::audio_engine_not_running // "\0"))
		? 503 : 502;
	$c->render(json => { ok => 0, error => $error, fallback => 1 }, status => $status);
}

# The reserved bounce file a status or abort call may stat or unlink. The
# client names the path the start reserved, but the route re-derives it:
# the basename must be a `studio-take-<epoch>-<n>.wav` exactly as
# studio_take_path names the single-track reserve, and its parent must
# resolve to the recording folder itself. Anything else -- a traversal, a
# bare name, another folder -- is refused, so these actions can never
# unlink or stat an arbitrary client path. Returns (error, absolute path
# rebuilt from the folder and the validated basename).
sub studio_engine_bounce_file {
	my ($folder, $path) = @_;
	return ('a bounce needs "path": the reserved bounce take file', undef)
		unless defined $path && !ref $path && length $path;
	my ($volume, $dir, $base) = File::Spec->splitpath($path);
	return ('that is not a reserved bounce take file', undef)
		unless defined $base && $base =~ /\Astudio-take-\d+-\d+\.wav\z/;
	my $root = Cwd::abs_path($folder);
	my $parent = (defined $dir && length $dir) ? Cwd::abs_path($dir) : undef;
	return ('that is not a reserved bounce take file', undef)
		unless defined $parent && defined $root && $parent eq $root;
	return (undef, File::Spec->catfile($root, $base));
}

# POST /manager/studio/take `action=bounce_status`: poll one bounce job.
# Running relays its frame count; done verifies the reserved file is a
# real WAV (exists, larger than its 44-byte header) and reports it; an
# errored or cancelled job -- and an engine that stops answering mid-poll
# -- unlinks the reservation and answers fallback. The engine reports a
# terminal job once through this call, so the page polls until it leaves
# `running` and then stops.
sub studio_engine_bounce_status {
	my ($c) = @_;

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a bounce has nowhere to go', fallback => 1 }, status => 503);
		return;
	}
	my $job = &studio_engine_bounce_job($c->param('job'));
	unless (defined $job) {
		$c->render(json => { ok => 0, error => 'a bounce status needs "job": the bounce job number', fallback => 1 }, status => 400);
		return;
	}
	my $raw_path = $c->param('path');
	$raw_path = $c->param('file') unless defined $raw_path && length $raw_path;
	my ($file_error, $path) = &studio_engine_bounce_file($folder, $raw_path);
	if (defined $file_error) {
		$c->render(json => { ok => 0, error => $file_error, fallback => 1 }, status => 400);
		return;
	}

	require JawnOS::Audio::Engine;
	my $answer = eval {
		&JawnOS::Audio::Engine::audio_engine_command({ cmd => 'bounce_status', job => $job }, 30)
	};
	$answer = { ok => 0, error => 'the audio engine did not answer' }
		unless ref $answer eq 'HASH';

	my $state = ($answer->{'ok'} && defined $answer->{'state'} && !ref $answer->{'state'})
		? $answer->{'state'} : '';
	if ($state eq 'running') {
		my $frames = &studio_transport_decimal($answer->{'frames'});
		$c->render(json => {
			ok     => 1,
			state  => 'running',
			job    => $job,
			frames => defined $frames ? $frames + 0 : 0,
		});
		return;
	}
	if ($state eq 'done') {
		unless (defined $path && -f $path && (-s $path) > 44) {
			unlink $path if defined $path;
			&studio_engine_bounce_fail($c, 'the bounced take is missing or empty');
			return;
		}
		my $frames = &studio_transport_decimal($answer->{'frames'});
		my $rate = &studio_transport_decimal($answer->{'rate'});
		my $rendered = &studio_transport_decimal($answer->{'duration'});
		$rendered = ($frames / $rate)
			if !defined $rendered && defined $frames && defined $rate && $rate > 0;
		my $render_start = &studio_transport_decimal($answer->{'start'});
		$c->render(json => {
			ok       => 1,
			state    => 'done',
			job      => $job,
			path     => $path,
			src      => '/manager/studio/take_file?file=' . uri_encode($path),
			frames   => defined $frames ? $frames + 0 : 0,
			rate     => defined $rate ? $rate + 0 : 0,
			duration => defined $rendered ? $rendered + 0 : 0,
			start    => defined $render_start ? $render_start + 0 : 0,
		});
		return;
	}

	# Errored, cancelled, unknown to the engine, or the engine stopped
	# answering: the reservation is no take, so it goes.
	unlink $path;
	my $error = (defined $answer->{'error'} && !ref $answer->{'error'} && length $answer->{'error'})
		? $answer->{'error'}
		: ($state eq 'cancelled' ? 'cancelled' : 'the bounce failed');
	&studio_engine_bounce_fail($c, $error);
}

# POST /manager/studio/take `action=bounce_abort`: stop one bounce job.
# Best-effort on the engine (its answer is ignored: the job may already
# have finished), then the validated reservation is unlinked. The page
# fires this when its bounce is cancelled or its polling deadline passes.
sub studio_engine_bounce_abort {
	my ($c) = @_;

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a bounce has nowhere to go', fallback => 1 }, status => 503);
		return;
	}
	my $job = &studio_engine_bounce_job($c->param('job'));
	unless (defined $job) {
		$c->render(json => { ok => 0, error => 'a bounce abort needs "job": the bounce job number', fallback => 1 }, status => 400);
		return;
	}
	my $raw_path = $c->param('path');
	$raw_path = $c->param('file') unless defined $raw_path && length $raw_path;
	my ($file_error, $path) = &studio_engine_bounce_file($folder, $raw_path);
	if (defined $file_error) {
		$c->render(json => { ok => 0, error => $file_error, fallback => 1 }, status => 400);
		return;
	}

	require JawnOS::Audio::Engine;
	eval { &JawnOS::Audio::Engine::audio_engine_command({ cmd => 'bounce_abort', job => $job }, 30) };
	unlink $path if defined $path && -f $path;
	$c->render(json => { ok => 1, job => $job });
}

# One finite seconds value from a decoded JSON segment. A number or a numeric
# string is accepted; anything else (a reference, an exponent, an infinity) is
# undefined, so a segment can never inject a filter it did not name.
sub studio_video_seconds {
	my ($value) = @_;
	return undef if ref $value || !defined $value;
	my $text = "$value";
	return undef unless $text =~ /\A\s*[+-]?(?:\d{1,10}(?:\.\d{1,10})?|\.\d{1,10})\s*\z/;
	return 0 + $text;
}

# POST /manager/studio/take `action=montage`: trim several takes to the same
# 1280x720 canvas, join them with black gaps, and write one temporary WebM the
# browser records through the engine. `segments` is JSON, a list of
# `{src,start,duration}` clips and `{gap}` silences. Every source goes through
# the take-file resolver (a direct child of the recording folder, or a saved
# take under the media roots), every number is bounded, and the whole montage
# is capped at 30 minutes. The inputs are `-i` in source order; a gap is a
# generated colour source and takes no input. On failure the reserved output
# and any decrypted scratch are removed.
sub studio_video_take_montage {
	my ($c) = @_;

	my $raw = $c->param('segments');
	my $list = eval { decode_json(defined $raw && !ref $raw ? $raw : '') };
	unless (ref $list eq 'ARRAY') {
		$c->render(json => { ok => 0, error => 'the montage needs a list of segments' }, status => 400);
		return;
	}
	if (!@$list) {
		$c->render(json => { ok => 0, error => 'the montage needs at least one segment' }, status => 400);
		return;
	}
	if (@$list > $studio_video_montage_max_segments) {
		$c->render(json => {
			ok => 0,
			error => "the montage has more than $studio_video_montage_max_segments segments",
		}, status => 400);
		return;
	}

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a montage has nowhere to go' }, status => 503);
		return;
	}
	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	unless ($ready && -d $folder) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created' }, status => 503);
		return;
	}

	my $ch = 1;
	my $asked_ch = $c->param('channel');
	$ch = $1 if defined $asked_ch && !ref $asked_ch && $asked_ch =~ /\A\s*\+?(\d+)\s*\z/;

	my (@plan, @scratch);
	my $total = 0;
	my $clips = 0;
	my $fail = sub {
		my ($message, $status) = @_;
		unlink $_ for grep { defined $_ && -f $_ } @scratch;
		$c->render(json => { ok => 0, error => $message }, status => ($status || 400));
		return;
	};

	for my $index (0 .. $#$list) {
		my $where = 'segment ' . ($index + 1);
		my $segment = $list->[$index];
		unless (ref $segment eq 'HASH') {
			$fail->("$where is not an object");
			return;
		}

		if (defined $segment->{'gap'}) {
			my $gap = &studio_video_seconds($segment->{'gap'});
			unless (defined $gap && $gap > 0) {
				$fail->("$where has a gap that is not longer than zero");
				return;
			}
			if ($gap > $studio_video_montage_max_seconds) {
				$fail->("$where has a gap longer than 30 minutes", 413);
				return;
			}
			push @plan, { kind => 'gap', duration => $gap };
			$total += $gap;
			next;
		}

		my ($error, $path, $scratch) = &studio_video_take_source($segment->{'src'});
		if (defined $error) {
			$fail->("$where $error");
			return;
		}
		my $ext = &studio_video_take_is_video($path);
		unless (defined $ext) {
			unlink $scratch if defined $scratch && -f $scratch;
			$fail->("$where is not a video");
			return;
		}
		my $start = &studio_video_seconds($segment->{'start'});
		my $duration = &studio_video_seconds($segment->{'duration'});
		unless (defined $start && $start >= 0) {
			unlink $scratch if defined $scratch && -f $scratch;
			$fail->("$where needs a start that is not before the beginning");
			return;
		}
		unless (defined $duration && $duration > 0) {
			unlink $scratch if defined $scratch && -f $scratch;
			$fail->("$where needs a duration longer than zero");
			return;
		}
		if ($start > $studio_video_montage_max_seconds || $duration > $studio_video_montage_max_seconds) {
			unlink $scratch if defined $scratch && -f $scratch;
			$fail->("$where is longer than 30 minutes", 413);
			return;
		}
		push @plan, { kind => 'src', path => $path, start => $start, duration => $duration };
		push @scratch, $scratch if defined $scratch;
		$total += $duration;
		$clips++;
	}

	unless ($clips) {
		$fail->('the montage needs at least one video segment');
		return;
	}
	if ($total > $studio_video_montage_max_seconds) {
		$fail->('the montage is longer than 30 minutes', 413);
		return;
	}

	my $encoder = &studio_export_ffmpeg();
	unless (length $encoder) {
		$fail->('the video encoder is not installed on this machine', 503);
		return;
	}

	my ($reserve_error, $out) = &studio_video_take_reserve($folder, $ch, 'webm');
	if (defined $reserve_error) {
		$fail->($reserve_error, 503);
		return;
	}

	my @command = &studio_video_montage_command(\@plan, $out);
	$command[0] = $encoder if @command;
	my ($status, $stderr) = &studio_video_encode_run(@command);
	unlink $_ for grep { defined $_ && -f $_ } @scratch;

	unless ($status == 0 && -e $out && (-s $out) > 0) {
		unlink $out if -e $out;
		$c->render(json => { ok => 0, error => 'the montage could not be rendered' }, status => 500);
		return;
	}

	$c->render(json => {
		ok       => 1,
		src      => '/manager/studio/take_file?file=' . uri_encode($out),
		path     => $out,
		type     => $studio_take_content_type{'webm'} || 'video/webm',
		duration => $total,
	});
}

# POST /manager/studio/take `action=cleanup`: remove a temporary take the
# montage wrote. The source must resolve through the take-file rule - a
# `studio-take-*` direct child of the recording folder - so a saved take named
# by /file_open is never touched.
sub studio_video_take_cleanup {
	my ($c) = @_;
	my $path = &studio_engine_take_source_path($c->param('src'));
	unless (defined $path) {
		$c->render(json => {
			ok => 0,
			error => 'only a temporary take in the recording folder can be removed',
		}, status => 400);
		return;
	}
	unless (unlink $path) {
		$c->render(json => { ok => 0, error => 'the temporary take could not be removed' }, status => 500);
		return;
	}
	$c->render(json => { ok => 1 });
}

# POST /manager/studio/take `action=concat`: join the run videos a mixed bounce
# already rendered into one WebM. Every run is the montage's 1280x720/15 VP9,
# so the concat demuxer copies the picture and drops audio, which the browser
# renders separately. `clips` is JSON, a list of take_file URLs. Each must
# resolve to a real `studio-take-*` direct child of the recording folder, the
# same rule cleanup uses: /file_open, a bare path, a directory, a missing file
# and another folder are all refused. The temporary list lives beside the take
# and is removed on success or failure; a partial output is removed too.
sub studio_video_take_concat {
	my ($c) = @_;

	my $raw = $c->param('clips');
	my $list = eval { decode_json(defined $raw && !ref $raw ? $raw : '') };
	unless (ref $list eq 'ARRAY') {
		$c->render(json => { ok => 0, error => 'the concat needs a list of clips' }, status => 400);
		return;
	}
	if (!@$list) {
		$c->render(json => { ok => 0, error => 'the concat needs at least one clip' }, status => 400);
		return;
	}
	if (@$list > $studio_video_concat_max_clips) {
		$c->render(json => {
			ok => 0,
			error => "the concat has more than $studio_video_concat_max_clips clips",
		}, status => 400);
		return;
	}

	my $folder = &studio_take_folder();
	unless (length $folder) {
		$c->render(json => { ok => 0, error => 'no recording folder is set, so a concat has nowhere to go' }, status => 503);
		return;
	}
	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	unless ($ready && -d $folder) {
		$c->render(json => { ok => 0, error => 'the recording folder could not be created' }, status => 503);
		return;
	}

	my $ch = 1;
	my $asked_ch = $c->param('channel');
	$ch = $1 if defined $asked_ch && !ref $asked_ch && $asked_ch =~ /\A\s*\+?(\d+)\s*\z/;

	my (@paths, $seconds, $bytes);
	$seconds = 0;
	$bytes   = 0;
	for my $index (0 .. $#$list) {
		my $where = 'clip ' . ($index + 1);
		my $path = &studio_engine_take_source_path($list->[$index]);
		unless (defined $path) {
			$c->render(json => {
				ok => 0,
				error => "$where is not a recording in the take folder",
			}, status => 400);
			return;
		}
		push @paths, $path;
		$bytes   += (-s $path) // 0;
		$seconds += &studio_video_take_duration($path);
	}
	if ($bytes > $studio_video_concat_max_bytes) {
		$c->render(json => { ok => 0, error => 'the concat is larger than 2 GiB' }, status => 413);
		return;
	}
	if ($seconds > $studio_video_concat_max_seconds) {
		$c->render(json => { ok => 0, error => 'the concat is longer than 30 minutes' }, status => 413);
		return;
	}

	my $encoder = &studio_export_ffmpeg();
	unless (length $encoder) {
		$c->render(json => { ok => 0, error => 'the video encoder is not installed on this machine' }, status => 503);
		return;
	}

	require File::Temp;
	my ($list_fh, $concat_list) = File::Temp::tempfile(
		'studio-concat-XXXXXX', DIR => $folder, SUFFIX => '.txt', UNLINK => 0,
	);
	unless ($list_fh) {
		$c->render(json => { ok => 0, error => 'the concat list could not be written' }, status => 503);
		return;
	}
	my $text = join '', map { "file '" . &studio_concat_quote($_) . "'\n" } @paths;
	my $written = print {$list_fh} $text;
	$written = 0 unless close $list_fh;
	unless ($written) {
		unlink $concat_list if -e $concat_list;
		$c->render(json => { ok => 0, error => 'the concat list could not be written' }, status => 503);
		return;
	}

	my ($reserve_error, $out) = &studio_video_take_reserve($folder, $ch, 'webm');
	if (defined $reserve_error) {
		unlink $concat_list if -e $concat_list;
		$c->render(json => { ok => 0, error => $reserve_error }, status => 503);
		return;
	}

	my @command = &studio_video_concat_command($concat_list, $out);
	$command[0] = $encoder if @command;
	my ($status, $stderr) = &studio_video_encode_run(@command);
	unlink $concat_list if -e $concat_list;

	unless ($status == 0 && -e $out && (-s $out) > 0) {
		unlink $out if -e $out;
		my $sentence = defined $stderr ? $stderr : '';
		$sentence =~ s/\A\s+|\s+\z//g;
		$sentence =~ s/\s+/ /g;
		$sentence = 'the clips could not be concatenated' unless length $sentence;
		$c->render(json => { ok => 0, error => $sentence }, status => 500);
		return;
	}
	if ((-s $out) > $studio_video_concat_max_bytes) {
		unlink $out;
		$c->render(json => { ok => 0, error => 'the concatenated video is larger than 2 GiB' }, status => 413);
		return;
	}

	$c->render(json => {
		ok       => 1,
		src      => '/manager/studio/take_file?file=' . uri_encode($out),
		path     => $out,
		type     => $studio_take_content_type{'webm'} || 'video/webm',
		duration => &studio_video_take_duration($out),
	});
}

# Escape one path for the concat demuxer's single-quoted `file` line. A path
# from the take rule has a safe basename, but the recording folder itself is a
# setting, so a quote in it must still not end the line early.
sub studio_concat_quote {
	my ($path) = @_;
	return '' unless defined $path;
	$path =~ s/'/'\\''/g;
	return $path;
}

# The inserts the engine can build. `reverb2` is the web's alias for reverb and
# is not a second name; the page sends the engine's spelling. The engine's
# `InsertKind` is still the authority: this list only refuses a chain the socket
# could never build, before the engine is dialled.
our %studio_take_inserts = map { $_ => 1 } qw(
	tone distortion delay compressor reverb flanger fuzz amp limiter
	autotune equalizer maximizer tremolo stereo_panner phaser
	harmonizer de_esser modulator pitch_shift gate slider overdrive wah chorus vibrato loop
);
# The five effects the native master rack can build, in the contract's order.
# A take names the ones it wants; the engine builds them in this order whatever
# order the page sent.
our %studio_take_master_inserts = map { $_ => 1 } qw(
	master_comp master_eq master_reverb master_maximizer master_limiter
);

# The documented parameter shape (`docs/studio-effects.md`, "The control
# path"): `<insert>.<control>` in lowercase, plus the strip's own `gain` and
# `pan`. The engine is the authority on whether that insert is in the armed
# chain and that control belongs to it; checking the shape here still turns a
# mistyped key into this route's 400 instead of a line the engine has to refuse.
sub studio_param_shape {
	my ($name) = @_;
	$name = '' unless defined $name;
	return 1 if $name eq 'gain' || $name eq 'pan';
	return $name =~ /\A[a-z0-9_]+\.[a-z0-9_]+\z/ ? 1 : 0;
}

# Validate one `param` request and return (error, track, name, value). An
# undefined error means the values are ready for the engine. The name must have
# the contract's shape, the track is 0-based and inside the engine's track
# bound, and the value is a finite decimal: the exponent form is accepted, a
# NaN or an infinity is not (the engine's own rule). Nothing here can name a
# path.
sub studio_take_param {
	my ($track, $name, $value) = @_;

	return ('track must be a whole number, 0 or more')
		unless defined $track && $track =~ /\A\s*\+?(\d+)\s*\z/;
	$track = $1 + 0;
	return ('track must be a whole number, 0 or more')
		unless $track < $studio_take_tracks_max;

	$name = '' unless defined $name;
	return ("no such parameter: $name") unless &studio_param_shape($name);

	return ('value must be a finite number')
		unless defined $value
			&& $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	$value += 0;
	# NaN fails the first test and an infinity the second (x - x is NaN).
	return ('value must be a finite number')
		unless $value == $value && ($value - $value) == 0;

	return (undef, $track, $name, $value);
}

# A Loop length or delay in seconds. Absent or blank is 0, a finite
# non-negative decimal is clamped to the caller's bound, and anything else is
# refused rather than sent to the engine.
sub studio_loop_seconds {
	my ($value, $max) = @_;
	return 0 unless defined $value && length $value;
	return undef unless $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	$value += 0;
	return undef unless $value == $value && ($value - $value) == 0;
	return 0 if $value < 0;
	return $value > $max ? $max : $value;
}

# --- live listening ----------------------------------------------------------
# A listen is not a take: it names an input number (0 microphone, 1 instrument),
# a gain and pan, and the same five inserts a take can build. The browser never
# names a device or a file; the engine is already pointed at the box's inputs.

our $studio_listen_gain_default = 0.8;
our $studio_listen_gain_max     = 4;
our $studio_listen_pan_max      = 1;

# A finite decimal in the engine's own spelling; undef means it is not one.
sub studio_listen_number {
	my ($value) = @_;
	return undef
		unless defined $value
			&& $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	$value += 0;
	return undef unless $value == $value && ($value - $value) == 0;
	return $value;
}

sub studio_listen_clamp {
	my ($value, $low, $high) = @_;
	return $low if $value < $low;
	return $high if $value > $high;
	return $value;
}

# Validate one `listen` request and return [status, engine answer]. A missing
# gain takes the page's own default; a non-number is refused here so nothing bad
# reaches the socket. Extra gain is clamped rather than refused. The master rack
# rides the same two fields the transport uses (`master_json` and
# `master_values_json`), so a monitor hears the song's rack, not only its pedals.
# Parse and start a per-track listen. Each entry is one strip:
# `{"channel":0,"gain":1,"pan":0,"inserts":["tone"]}`. Duplicate channels are
# allowed because two tracks can share one input; each keeps its own chain.
sub studio_listen_strips_start {
	my ($raw, $system, $master, $master_values) = @_;

	my $decoded = eval { decode_json $raw };
	return ('strips must be a JSON array of strip objects', undef)
		unless ref $decoded eq 'ARRAY' && @{$decoded};
	return ('strips may name at most 32 strips', undef) if @{$decoded} > 32;

	my @strips;
	for my $index (0 .. $#{$decoded}) {
		my $number = $index + 1;
		my $one = $decoded->[$index];
		return ("strip $number must be an object", undef) unless ref $one eq 'HASH';
		my $channel = $one->{'channel'};
		return ("strip $number needs channel 0 (microphone) or 1 (instrument)", undef)
			unless defined $channel && !ref $channel && $channel =~ /\A\s*[01]\s*\z/;

		my $strip_gain = 1;
		if (defined $one->{'gain'} && length $one->{'gain'}) {
			$strip_gain = &studio_listen_number($one->{'gain'});
			return ("strip $number gain must be a finite number", undef)
				unless defined $strip_gain;
			$strip_gain = &studio_listen_clamp($strip_gain, 0, $studio_listen_gain_max);
		}
		my $strip_pan = 0;
		if (defined $one->{'pan'} && length $one->{'pan'}) {
			$strip_pan = &studio_listen_number($one->{'pan'});
			return ("strip $number pan must be a finite number", undef)
				unless defined $strip_pan;
			$strip_pan = &studio_listen_clamp($strip_pan, -$studio_listen_pan_max, $studio_listen_pan_max);
		}

		my @names;
		my $insert_list = $one->{'inserts'};
		if (defined $insert_list) {
			return ("strip $number inserts must be an array of names", undef)
				unless ref $insert_list eq 'ARRAY';
			for my $part (@{$insert_list}) {
				return ("strip $number insert must be a name", undef)
					unless defined $part && !ref $part && length $part;
				return ("strip $number: no such insert: $part", undef)
					unless $studio_take_inserts{$part};
				push @names, $part;
			}
		}
		push @strips, {
			channel => $channel + 0,
			gain    => $strip_gain,
			pan     => $strip_pan,
			inserts => \@names,
		};
	}

	my $system_value = 1;
	if (defined $system && length $system) {
		return ('system must be 0 or 1', undef)
			unless $system =~ /\A\s*(?:0|1|true|false)\s*\z/i;
		$system_value = ($system =~ /\A\s*(?:0|false)\s*\z/i) ? 0 : 1;
	}

	require JawnOS::Audio::Engine;
	my $answer = &JawnOS::Audio::Engine::audio_engine_listen_strips(
		\@strips, $system_value, $master, $master_values,
	);
	$answer = { ok => 0, error => 'the audio engine did not answer' }
		unless ref $answer eq 'HASH';
	return (undef, $answer);
}

sub studio_listen_start {
	my ($channel, $gain, $pan, $inserts, $system, $master_json, $master_values_json, $channels, $strips_json) = @_;

	# Per-track strips: one entry per monitored track, so two tracks may share
	# an input with different pedals. This is the shape Studio's Monitor uses
	# when more than one track is on; the single-input path below stays exactly
	# as it was.
	if (defined $strips_json && length $strips_json) {
		return (400, { ok => 0, error => 'give strips or channel/channels/inserts, not both' })
			if (defined $channel && length $channel)
				|| (defined $channels && length $channels)
				|| (defined $inserts && length $inserts);
		my ($master_error, $master) = &studio_master_plan($master_json);
		return (400, { ok => 0, error => $master_error }) if defined $master_error;
		my $master_values;
		if (defined $master_values_json && length $master_values_json) {
			my ($values_error, $values) = &studio_master_values($master_values_json);
			return (400, { ok => 0, error => $values_error }) if defined $values_error;
			$master_values = $values;
		}
		my ($error, $answer) = &studio_listen_strips_start(
			$strips_json, $system, $master, $master_values,
		);
		return (400, { ok => 0, error => $error }) if defined $error;
		return (200, $answer);
	}

	# One input is the historical `channel`; several arrive as a JSON array.
	# The engine arms one strip per input, so Studio can monitor more than one
	# track at once. The two spellings cannot both appear.
	my @channel_list;
	if (defined $channels && !ref $channels && length $channels) {
		return (400, { ok => 0, error => 'give channel or channels, not both' })
			if defined $channel && length $channel;
		my $decoded = eval { decode_json($channels) };
		return (400, { ok => 0, error => 'channels must be a JSON array of input numbers' })
			unless ref $decoded eq 'ARRAY';
		for my $one (@$decoded) {
			return (400, { ok => 0, error => 'channels must be 0 (microphone) or 1 (instrument)' })
				unless defined $one && !ref $one && $one =~ /\A\s*[01]\s*\z/;
			push @channel_list, $one + 0;
		}
		return (400, { ok => 0, error => 'channels must name at least one input' })
			unless @channel_list;
		$channel = $channel_list[0];
	}
	else {
		$channel = '' unless defined $channel;
		return (400, { ok => 0, error => 'channel must be 0 (microphone) or 1 (instrument)' })
			unless $channel =~ /\A\s*[01]\s*\z/;
		$channel += 0;
		@channel_list = ($channel);
	}

	my $gain_value = $studio_listen_gain_default;
	if (defined $gain && length $gain) {
		$gain_value = &studio_listen_number($gain);
		return (400, { ok => 0, error => 'gain must be a finite number' })
			unless defined $gain_value;
	}
	$gain_value = &studio_listen_clamp($gain_value, 0, $studio_listen_gain_max);

	my $pan_value = 0;
	if (defined $pan && length $pan) {
		$pan_value = &studio_listen_number($pan);
		return (400, { ok => 0, error => 'pan must be a finite number' })
			unless defined $pan_value;
		$pan_value = &studio_listen_clamp($pan_value, -$studio_listen_pan_max, $studio_listen_pan_max);
	}

	my @list;
	if (defined $inserts && length $inserts) {
		for my $part (split /,/, $inserts) {
			$part =~ s/\A\s+|\s+\z//g;
			next unless length $part;
			return (400, { ok => 0, error => "no such insert: $part" })
				unless $studio_take_inserts{$part};
			push @list, $part;
		}
	}

	# Studio's Monitor asks for its own capture only (system 0): folding the
	# machine's mix into that output makes the page's own monitor audible again,
	# which is a feedback loop on a single interface. An absent value keeps the
	# house mix for the standalone Listen.
	my $system_value = 1;
	if (defined $system && length $system) {
		return (400, { ok => 0, error => 'system must be 0 or 1' })
			unless $system =~ /\A\s*(?:0|1|true|false)\s*\z/i;
		$system_value = ($system =~ /\A\s*(?:0|false)\s*\z/i) ? 0 : 1;
	}

	# The rack after the strip's pan: the armed slots and their live values,
	# validated exactly as the transport's update validates them.
	my ($master_error, $master) = &studio_master_plan($master_json);
	return (400, { ok => 0, error => $master_error }) if defined $master_error;
	my $master_values;
	if (defined $master_values_json && length $master_values_json) {
		my ($values_error, $values) = &studio_master_values($master_values_json);
		return (400, { ok => 0, error => $values_error }) if defined $values_error;
		$master_values = $values;
	}

	require JawnOS::Audio::Engine;
	my $answer;
	if (@channel_list > 1) {
		# The engine's multi-input Listen builds one strip per input and refuses
		# a master rack with more than one, so a multi monitor carries no rack.
		$answer = &JawnOS::Audio::Engine::audio_engine_listen_channels(
			\@channel_list, $gain_value, $pan_value, \@list, $system_value,
		);
	}
	else {
		$answer = &JawnOS::Audio::Engine::audio_engine_listen(
			$channel, $gain_value, $pan_value, \@list, $system_value, $master, $master_values,
		);
	}
	$answer = { ok => 0, error => 'the audio engine did not answer' }
		unless ref $answer eq 'HASH';
	return (200, $answer);
}

# One listen knob: gain, pan or any `<insert>.<control>` the engine's armed
# listen strip can name. The shape is checked here; the engine refuses a control
# the effect does not have.
sub studio_listen_param {
	my ($name, $value) = @_;
	$name = '' unless defined $name;
	return ("no such parameter: $name") unless &studio_param_shape($name);
	my $number = &studio_listen_number($value);
	return ('value must be a finite number') unless defined $number;
	return (undef, $name, $number);
}

# One master-rack knob. The rack is not a track, so there is no track to check;
# the contract's master names are `master_comp`, `master_eq`, `master_reverb`,
# `master_maximizer` and `master_limiter`, and the engine refuses a prefix the
# rack does not hold. The shape check still keeps a typo off the socket.
sub studio_master_param {
	my ($name, $value) = @_;
	$name = '' unless defined $name;
	return ("no such parameter: $name")
		unless &studio_param_shape($name) && $name =~ /\Amaster_[a-z0-9_]+\./;
	my $number = &studio_listen_number($value);
	return ('value must be a finite number') unless defined $number;
	return (undef, $name, $number);
}

# One live-input knob. The monitor bus carries a single control, `gain`; the
# value is a finite decimal clamped to the engine's own range. Any other name
# is a refusal, not a silent no-op.
sub studio_input_param {
	my ($name, $value) = @_;
	$name = '' unless defined $name;
	return ('target "input" only carries "gain"') unless $name eq 'gain';
	my $number = &studio_listen_number($value);
	return ('value must be a finite number') unless defined $number;
	return (undef, 'gain', &studio_listen_clamp($number, 0, $studio_listen_gain_max));
}

# The page's per-track plan, as a JSON array of
# `{ input, channels, inserts }`, or `{ from, inserts }` for a track that takes
# another track's output. The engine accepts that shape directly, so this only
# refuses what it could not build: an input outside 0..31, an insert the engine
# does not have, a send that names itself, a missing track, a source feeding
# two destinations, a send loop, or more tracks than the engine takes. A
# repeated input is legal: one source may split into several chains through the
# same input, and the engine's per-track bound is the only device bound. When
# this field is present it wins: the scalar
# `tracks`/`inputs`/`inserts` fields describe the older page's one global chain
# and are ignored here.
sub studio_take_json_plan {
	my ($tracks_json) = @_;
	my $decoded = eval { decode_json($tracks_json) };
	return ('tracks_json must be a JSON array of tracks', undef)
		unless ref $decoded eq 'ARRAY';
	return ('tracks_json must name between 1 and 32 tracks', undef)
		unless @$decoded >= 1 && @$decoded <= $studio_take_tracks_max;

	my (@plan, %source_of, %feeds, %claimed);
	for my $index (0 .. $#$decoded) {
		my $entry = $decoded->[$index];
		my $label = 'tracks_json track ' . ($index + 1);
		return ("$label must be an object", undef) unless ref $entry eq 'HASH';

		my $inserts = $entry->{'inserts'};
		$inserts = [] unless defined $inserts;
		return ("$label inserts must be an array", undef)
			unless ref $inserts eq 'ARRAY';
		my @chain;
		for my $insert (@$inserts) {
			# The page may name an insert plainly, or wrap it in an object so a
			# bypassed insert keeps its slot in the chain. The string form is
			# passed through byte for byte; the object form is validated and
			# rebuilt with the contract's `name` and a 0/1 `bypass`.
			if (!ref $insert) {
				return ("$label inserts must hold insert names", undef)
					unless defined $insert;
				return ("no such insert: $insert", undef)
					unless $studio_take_inserts{$insert};
				push @chain, $insert;
				next;
			}
			return ("$label inserts must hold insert names or insert objects", undef)
				unless ref $insert eq 'HASH';
			my $name = $insert->{'name'};
			return ("$label insert object needs \"name\": the insert's name", undef)
				unless defined $name && !ref $name;
			return ("no such insert: $name", undef)
				unless $studio_take_inserts{$name};
			my %one = (name => $name);
			if (exists $insert->{'bypass'}) {
				my $bypass = $insert->{'bypass'};
				my $on;
				if (ref $bypass) {
					# A JSON boolean decodes to a blessed scalar, so truthiness
					# is the only test that stays right.
					$on = $bypass ? 1 : 0;
				}
				elsif (defined $bypass && $bypass =~ /\A\s*[01]\s*\z/) {
					$on = int($bypass);
				}
				return ("$label insert \"$name\" bypass must be true, false, 0 or 1", undef)
					unless defined $on;
				$one{'bypass'} = $on;
			}
			push @chain, \%one;
		}

		# A channel send replaces the track's device input: the source's
		# post-pedal block is this track's input. The two answers cannot
		# coexist, so a `from` with an `input` or `channels` is refused
		# rather than guessed.
		if (defined $entry->{'from'}) {
			my $from = $entry->{'from'};
			return ("$label from must be a whole track number", undef)
				unless !ref $from && $from =~ /\A\+?\d+\z/;
			$from += 0;
			return ("$label from $from is outside the take's " . scalar(@$decoded) . ' tracks', undef)
				if $from >= @$decoded;
			return ("$label cannot take its own output as its input", undef)
				if $from == $index;
			for my $other (qw(input channels)) {
				return ("$label takes its input from another track, so it cannot also name \"$other\"", undef)
					if defined $entry->{$other};
			}
			return ("$label is fed by track " . ($from + 1) . ' twice; a channel send has one destination', undef)
				if exists $feeds{$from};
			$feeds{$from} = $index;
			$source_of{$index} = $from;
			push @plan, { from => $from, inserts => \@chain };
			next;
		}

		my $input = $entry->{'input'};
		return ("$label needs an input between 0 and 31, or \"from\": another track", undef)
			unless defined $input && !ref $input && $input =~ /\A\+?\d+\z/
				&& $input <= $studio_take_input_max;
		$input += 0;

		# `channels` is whole 1 or 2 and defaults to mono. A pair claims
		# both device channels, so uniqueness is by claimed channel and the
		# last one cannot pass the input bound.
		my $channels = 1;
		if (defined $entry->{'channels'}) {
			my $raw = $entry->{'channels'};
			return ("$label channels must be 1 (mono) or 2 (stereo)", undef)
				unless !ref $raw && $raw =~ /\A\+?[12]\z/;
			$channels = $raw + 0;
		}
		my $last = $input + $channels - 1;
		return ("$label needs an input between 0 and 30 for a stereo pair", undef)
			if $last > $studio_take_input_max;
		# A repeated mono is legal: one source may split into several chains.
		# A stereo pair still claims both device channels, so a pair overlapping
		# any earlier track, or a mono on a channel a pair already claims, is a
		# mistake and keeps its named refusal.
		if ($channels == 1) {
			my $other = $claimed{$input};
			if ($other && $other->{'channels'} == 2) {
				my $pair = $other->{'input'} . '-' . ($other->{'input'} + 1);
				return ("$label input $input overlaps track " . ($other->{'track'} + 1) . "'s stereo pair $pair", undef);
			}
		}
		else {
			for my $channel ($input .. $last) {
				next unless exists $claimed{$channel};
				my $other = $claimed{$channel};
				my $what = $other->{'channels'} == 2
					? 'stereo pair ' . $other->{'input'} . '-' . ($other->{'input'} + 1)
					: 'input ' . $other->{'input'};
				return ("$label input $input overlaps track " . ($other->{'track'} + 1) . "'s $what", undef);
			}
		}
		$claimed{$_} = { track => $index, input => $input, channels => $channels }
			for $input .. $last;

		my %track = (input => $input, inserts => \@chain);
		$track{'channels'} = 2 if $channels == 2;
		push @plan, \%track;
	}

	# A send graph is a function: one source feeds at most one destination
	# (checked above), so a loop is a chain that never reaches a device-fed
	# track. Walk every chain once and refuse the first repeat.
	for my $start (0 .. $#$decoded) {
		my %seen;
		my $at = $start;
		while (defined $at) {
			return ('tracks_json forms a channel send loop', undef) if $seen{$at}++;
			$at = $source_of{$at};
		}
	}

	return (undef, \@plan);
}

# The take's master rack: a JSON array of the master effects the page switched
# on. The engine builds them in the contract's order. A name outside the five,
# a duplicate or a non-array is refused here; the engine refuses the same
# shapes, but this keeps the sentence a 400 rather than a socket line.
sub studio_master_plan {
	my ($master_json) = @_;
	return (undef, []) unless defined $master_json && length $master_json;
	my $decoded = eval { decode_json($master_json) };
	return ('master_json must be a JSON array of master insert names', undef)
		unless ref $decoded eq 'ARRAY';
	my (@names, %seen);
	for my $name (@$decoded) {
		return ('master_json must hold master insert names', undef)
			unless defined $name && !ref $name;
		return ("no such master insert: $name", undef)
			unless $studio_take_master_inserts{$name};
		return ("duplicate master insert: $name", undef) if $seen{$name}++;
		push @names, $name;
	}
	return (undef, \@names);
}

# The master rack's live knob positions: a JSON array of
# `{"name":"master_comp","control":"thresh","value":-18}`. The insert must be
# one the engine's master rack can build, the control must have the contract's
# name shape, and the value must be a finite number. The engine refuses the same
# shapes, but this keeps the sentence a 400 rather than a socket line. The
# result is the engine's `[{"name":"master_comp.thresh","value":-18},...]`.
sub studio_master_values {
	my ($raw) = @_;
	return ('master_values_json must be a JSON array of master controls', undef)
		unless defined $raw && length $raw;
	my $decoded = eval { decode_json($raw) };
	return ('master_values_json must be a JSON array of master controls', undef)
		unless ref $decoded eq 'ARRAY';
	return ('master_values_json may name at most 64 controls', undef) if @$decoded > 64;

	my @values;
	for my $entry (@$decoded) {
		return ('each master value must be an object', undef) unless ref $entry eq 'HASH';
		my $name = $entry->{'name'};
		return ('a master value needs "name": a master insert name', undef)
			unless defined $name && !ref $name;
		return ("no such master insert: $name", undef) unless $studio_take_master_inserts{$name};
		my $control = $entry->{'control'};
		return ('a master value needs "control": a lowercase control name', undef)
			unless defined $control && !ref $control && &studio_param_shape("master_x.$control");
		my $value = &studio_transport_decimal($entry->{'value'});
		return ("the master value for $name.$control must be a finite number", undef)
			unless defined $value;
		push @values, { name => "$name.$control", value => $value };
	}
	return (undef, \@values);
}

# Validate the request's optional plan fields and answer with the engine's
# per-track array, or with the sentence that refuses them. A `tracks_json`
# plan wins; otherwise the older scalar fields are used unchanged, so a page
# that has not learned the per-track shape still works. Nothing here names a
# path.
sub studio_take_plan {
	my ($tracks, $inputs, $inserts, $tracks_json) = @_;

	return &studio_take_json_plan($tracks_json)
		if defined $tracks_json && length $tracks_json;

	my $count;
	if (defined $tracks && length $tracks) {
		return ('tracks must be a whole number between 1 and 32', undef)
			unless $tracks =~ /\A\s*\+?(\d+)\s*\z/;
		$count = $1 + 0;
		return ('tracks must be a whole number between 1 and 32', undef)
			unless $count >= 1 && $count <= $studio_take_tracks_max;
	}

	my @inputs;
	if (defined $inputs && length $inputs) {
		for my $part (split /,/, $inputs, -1) {
			$part =~ s/\A\s+|\s+\z//g;
			return ('inputs must be channel numbers separated by commas', undef)
				unless $part =~ /\A\+?\d+\z/;
			return ('inputs must be whole channel numbers between 0 and 31', undef)
				unless $part <= $studio_take_input_max;
			push @inputs, $part + 0;
		}
		return ('inputs must name at least one channel', undef) unless @inputs;
		return ('tracks must be a whole number between 1 and 32', undef)
			if @inputs > $studio_take_tracks_max;
	}

	my @inserts;
	if (defined $inserts && length $inserts) {
		for my $part (split /,/, $inserts) {
			$part =~ s/\A\s+|\s+\z//g;
			next unless length $part;
			return ("no such insert: $part", undef) unless $studio_take_inserts{$part};
			push @inserts, $part;
		}
	}

	# Nothing to plan: the engine's own one-track wire is the take.
	return (undef, undef) unless defined $count || @inputs || @inserts;

	$count = @inputs if !defined $count && @inputs;
	$count = 1 unless defined $count;
	if (@inputs && @inputs != $count) {
		return ('inputs must name one channel per track', undef);
	}
	@inputs = (0 .. $count - 1) unless @inputs;

	my @plan = map { { input => $inputs[$_], inserts => [@inserts] } } 0 .. $count - 1;
	return (undef, \@plan);
}

# The live-monitor switch and its trim are validated before anything is
# created. Absent or a word of refusal is off, a word of assent is on, and
# anything else is refused rather than guessed. The gain is a finite decimal
# clamped to the engine's range and defaulting to unity.
our $studio_monitor_gain_default = 1.0;

sub studio_monitor_start {
	my ($monitor_input, $monitor_gain) = @_;

	my $on = 0;
	if (defined $monitor_input) {
		(my $word = lc $monitor_input) =~ s/\A\s+|\s+\z//g;
		$on = 1 if $word eq 'true' || $word eq '1' || $word eq 'yes';
		return ('monitor_input must be on or off', undef, undef)
			unless $on || $word eq '' || $word eq 'false' || $word eq 'no';
	}

	my $gain = $studio_monitor_gain_default;
	if (defined $monitor_gain && length $monitor_gain) {
		$gain = &studio_listen_number($monitor_gain);
		return ('monitor_gain must be a finite number', undef, undef)
			unless defined $gain;
	}
	$gain = &studio_listen_clamp($gain, 0, $studio_listen_gain_max);

	return (undef, $on, $gain);
}

# The engine's metronome click, sent as `click_json`:
# `{"bpm":120,"beats_per_bar":4,"gain":0.5}`. The numerator of the signature
# is `beats_per_bar`; the page splits "4/4" before sending it. The engine is
# still the authority, but validating here keeps a malformed click a refusal
# before the engine is dialled and no file exists. A missing gain is half.
our $studio_click_gain_default = 0.5;

sub studio_click_start {
	my ($click_json) = @_;
	return (undef, undef) unless defined $click_json && length $click_json;

	my $click = eval { decode_json($click_json) };
	return ('click must be one JSON object', undef) unless ref $click eq 'HASH';

	my $bpm = $click->{'bpm'};
	return ('click bpm must be a finite number greater than zero', undef)
		unless defined $bpm && !ref $bpm
			&& $bpm =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	$bpm += 0;
	return ('click bpm must be a finite number greater than zero', undef)
		unless $bpm > 0 && $bpm == $bpm && $bpm < 1e308;

	my $beats = $click->{'beats_per_bar'};
	$beats = '' unless defined $beats && !ref $beats;
	return ('click beats_per_bar must be a whole number from 1 to 32', undef)
		unless $beats =~ /\A\s*\+?(\d+)\s*\z/ && $1 >= 1 && $1 <= 32;
	$beats = int($1);

	my $gain = exists $click->{'gain'} && defined $click->{'gain'}
		? $click->{'gain'} : $studio_click_gain_default;
	return ('click gain must be a finite number from 0 to 1', undef)
		unless !ref $gain
			&& $gain =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	$gain += 0;
	return ('click gain must be a finite number from 0 to 1', undef)
		unless $gain >= 0 && $gain <= 1 && $gain == $gain;

	return (undef, { bpm => $bpm, beats_per_bar => $beats, gain => $gain });
}

# A bus take's bus id: one plan node name (Plan.pm's charset), or nothing.
# An absent or blank value is a normal take; a name is passed through and the
# engine checks it against the running plan, refusing an unknown bus by name.
sub studio_take_bus {
	my ($bus) = @_;
	return (undef, undef) unless defined $bus;
	return ('bus must be one plan node name, not a path or a sentence', undef)
		if ref $bus;
	(my $name = $bus) =~ s/\A\s+|\s+\z//g;
	return (undef, undef) unless length $name;
	require JawnOS::Audio::Plan;
	return ('bus must be one plan node name, not a path or a sentence', undef)
		unless JawnOS::Audio::Plan::audio_plan_node_valid($name);
	return (undef, $name);
}

# Resolve, arm and send one take. The folder is made server-side because the
# disk writer does not create parents; the engine is checked first so a machine
# without one does not leave an empty directory behind.
sub studio_take_start {
	my ($seconds, $start_at, $tracks, $inputs, $inserts, $tracks_json, $master_json,
		$monitor_input, $monitor_gain, $click_json, $bus, $monitor_track,
		$align_samples, $calibrate, $monitor_tracks) = @_;
	$seconds  = &studio_take_seconds($seconds);
	$start_at = &studio_take_start_at($start_at);

	# The capture offset and the one-shot calibration are the engine's own
	# fields: a malformed value is refused here, before the engine is dialled.
	my ($align_error, $align) = &studio_take_align_samples($align_samples);
	return (400, { ok => 0, error => $align_error }) if defined $align_error;
	my ($calibrate_error, $calibrate_on) =
		&studio_take_calibrate($calibrate);
	return (400, { ok => 0, error => $calibrate_error })
		if defined $calibrate_error;

	# A bus take records one bus of the running patch. It owns no tracks, no
	# monitor files and no mastering rack: those are a normal take's, and the
	# engine refuses them by name. The click is allowed: the engine puts it on
	# the patch's output, never in the bus WAV.
	my ($bus_error, $bus_name) = &studio_take_bus($bus);
	return (400, { ok => 0, error => $bus_error }) if defined $bus_error;
	if (defined $bus_name) {
		my $forbidden =
			(defined $tracks && length $tracks)
			|| (defined $inputs && length $inputs)
			|| (defined $inserts && length $inserts)
			|| (defined $tracks_json && length $tracks_json)
			|| (defined $master_json && length $master_json)
			|| defined $align || $calibrate_on;
		if (defined $monitor_input && !ref $monitor_input) {
			(my $word = lc $monitor_input) =~ s/\A\s+|\s+\z//g;
			$forbidden = 1
				if $word ne '' && $word ne 'false' && $word ne 'no' && $word ne '0';
		}
		return (400, { ok => 0, error => "a bus take records the running patch's bus; tracks, inserts, monitor files, the live input, the mastering rack and the capture offset belong to a normal take" })
			if $forbidden;
	}

	my ($plan_error, $plan) = &studio_take_plan($tracks, $inputs, $inserts, $tracks_json);
	return (400, { ok => 0, error => $plan_error }) if defined $plan_error;
	my ($master_error, $master) = &studio_master_plan($master_json);
	return (400, { ok => 0, error => $master_error }) if defined $master_error;
	my ($monitor_error, $monitor_on, $monitor_level) =
		&studio_monitor_start($monitor_input, $monitor_gain);
	return (400, { ok => 0, error => $monitor_error }) if defined $monitor_error;
	# The page may name the one track its live monitor should carry. The
	# engine's historical behaviour sums every device-fed track, which doubles
	# a guitar recorded on several tracks and can feed back with two open
	# mics; naming the track makes the monitor the channel the person chose.
	my $monitor_index;
	if (defined $monitor_track && !ref $monitor_track && length $monitor_track) {
		return (400, { ok => 0, error => 'monitor_track needs the live input to be on' })
			unless $monitor_on;
		return (400, { ok => 0, error => 'monitor_track must be a whole, non-negative track number' })
			unless $monitor_track =~ /\A\+?\d+\z/;
		$monitor_index = $monitor_track + 0;
		return (400, { ok => 0, error => "monitor_track $monitor_index is outside the take's " . scalar(@$plan) . ' tracks' })
			if $plan && $monitor_index >= @$plan;
	}
	# Several tracks at once: the page sends a JSON array of take-track
	# indices when more than one channel is monitored. Every index must belong
	# to this take, and the one-track spelling cannot be mixed with it.
	my @monitor_indices;
	if (defined $monitor_tracks && !ref $monitor_tracks && length $monitor_tracks) {
		return (400, { ok => 0, error => 'monitor_tracks needs the live input to be on' })
			unless $monitor_on;
		return (400, { ok => 0, error => 'give monitor_track or monitor_tracks, not both' })
			if defined $monitor_index;
		my $decoded = eval { decode_json($monitor_tracks) };
		return (400, { ok => 0, error => 'monitor_tracks must be a JSON array of track numbers' })
			unless ref $decoded eq 'ARRAY' && @$decoded;
		for my $index (@$decoded) {
			return (400, { ok => 0, error => 'monitor_tracks must hold whole, non-negative track numbers' })
				unless defined $index && !ref $index && $index =~ /\A\+?\d+\z/;
			$index += 0;
			return (400, { ok => 0, error => "monitor_tracks $index is outside the take's " . scalar(@$plan) . ' tracks' })
				if $plan && $index >= @$plan;
			push @monitor_indices, $index;
		}
	}
	my ($click_error, $click) = &studio_click_start($click_json);
	return (400, { ok => 0, error => $click_error }) if defined $click_error;

	my $folder = &studio_take_folder();
	return (503, { ok => 0, error => 'no recording folder is set on this machine' })
		unless length $folder;

	require JawnOS::Audio::Engine;
	return (503, { ok => 0, error => $JawnOS::Audio::Engine::audio_engine_not_running })
		unless &JawnOS::Audio::Engine::audio_engine_available();

	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	return (503, { ok => 0, error => 'the recording folder could not be created' })
		unless $ready && -d $folder;

	# The engine writes one file per track; the base is reserved to keep the
	# number unique and is dropped again for a multi-track take, which writes
	# only its `-chN` files.
	my $track_count = $plan ? scalar(@$plan) : 1;
	my ($path_error, $path, $reserved) = &studio_take_path($folder, undef, $track_count);
	return (503, { ok => 0, error => $path_error }) if defined $path_error;
	# A normal take needs the capture and the outputs, which the running house
	# patch owns. A bus take is the exception: it records that patch's own bus,
	# so it needs the patch left running. The marker this writes is durable, so
	# a refusal below (or a worker that dies) still leaves a restore owed.
	my $suspended = 0;
	if (!defined $bus_name) {
		my $suspend = eval { &subs::audio_take_patch_suspend() };
		$suspended = (ref $suspend eq 'HASH' && $suspend->{'suspended'}) ? 1 : 0;
		# One capture owner: a running Listen is the monitor, and the take's own
		# live input replaces it. The transport's Record releases its Listen, but
		# the panel's Start take (and a stale page flag) never did, so stop it
		# here rather than refuse the take with "listen is monitoring".
		eval { &JawnOS::Audio::Engine::audio_engine_listen_stop() };
	}

	my $extra;
	$extra->{'tracks'} = $plan if $plan;
	$extra->{'master'} = $master if @$master;
	if ($monitor_on) {
		$extra->{'monitor_input'} = 1;
		$extra->{'monitor_gain'} = $monitor_level;
		$extra->{'monitor_track'} = $monitor_index if defined $monitor_index;
		$extra->{'monitor_tracks'} = \@monitor_indices if @monitor_indices;
	}
	$extra->{'click'} = $click if $click;
	$extra->{'bus'} = $bus_name if defined $bus_name;
	$extra->{'align_samples'} = $align if defined $align;
	$extra->{'calibrate'} = 1 if $calibrate_on;
	my $answer = &JawnOS::Audio::Engine::audio_engine_record(
		$path, $seconds, $start_at, $extra,
	);
	$answer = { ok => 0, error => 'the audio engine did not answer' }
		unless ref $answer eq 'HASH';

	# A refused take is no take: give every reserved name back, so a retry in the
	# same second reuses the number instead of skipping it forever. A multi-
	# track take that did start wrote its `-chN` files and not the base, so the
	# base reservation is dropped now and the per-track files are kept.
	if (!$answer->{'ok'}) {
		unlink @$reserved if $reserved;
	} elsif ($track_count > 1) {
		unlink $path;
	}
	# A refused take never got the capture, so hand the house patch back before
	# the refusal reaches the page. A successful take keeps the marker until
	# Stop, or until the status poll sees that it ended on its own.
	eval { &subs::audio_take_patch_restore() } if $suspended && !$answer->{'ok'};

	# The probe above can race an engine that exits between the two connections.
	# The client says the same sentence when a connect fails, so the route still
	# answers "not running" rather than a 200 carrying a server fault.
	return (503, $answer)
		if !$answer->{'ok'} && ($answer->{'error'} // '') eq $JawnOS::Audio::Engine::audio_engine_not_running;

	$answer->{'path'} = $path if $answer->{'ok'} && !exists $answer->{'path'};
	return (200, $answer);
}

# Run the engine for one validated backend and return [status, payload]. Only
# the backend name reaches argv, and it is checked against the four-name list
# first; nothing else from the request is passed and no shell is involved.
sub studio_latency_engine {
	my ($backend) = @_;
	$backend = '' unless defined $backend;
	return (400, { ok => 0, error => 'choose a backend: alsa, pipewire or jack' })
		unless $studio_latency_backend{$backend};
	return (400, { ok => 0, error => 'javascript is measured in the browser' })
		if $backend eq 'javascript';

	my $engine = $ENV{JAWNOS_AUDIO_ENGINE} || 'perl/audio/jawn-audio';
	return (503, { ok => 0, error => 'the audio engine is not built on this machine' })
		unless -f $engine && -x $engine;

	my @argv = ($engine, '--loopback', '--backend', $backend, '--json');
	my ($in, $out, $pid);
	open(my $devnull, '>', '/dev/null') or
		return (502, { ok => 0, error => 'the audio engine did not start' });
	$pid = eval { open3($in, $out, $devnull, @argv) };
	close $devnull;
	return (502, { ok => 0, error => 'the audio engine did not start' }) unless $pid;
	close $in if defined $in;

	my $json = '';
	my $timed_out = 0;
	my $read = eval {
		local $SIG{ALRM} = sub { die "timeout\n" };
		alarm 10;
		local $/;
		$json = <$out>;
		alarm 0;
		1;
	};
	alarm 0;
	unless ($read) {
		$timed_out = 1 if $@ && $@ =~ /^timeout/;
		kill 'KILL', $pid;
		waitpid($pid, 0);
		close $out;
		return (504, { ok => 0, error => 'the audio engine took too long' }) if $timed_out;
		return (502, { ok => 0, error => 'the audio engine did not answer' });
	}
	close $out;
	waitpid($pid, 0);

	# One JSON object is the whole contract; anything else is a failure, never
	# a number the page could display as a measurement.
	my $data = eval { decode_json($json // '') };
	return (502, { ok => 0, error => 'the audio engine did not return a measurement' })
		unless ref $data eq 'HASH';

	return (200, $data);
}

# GET /manager/games/peer_library
# The catalogue a peer reads: this machine's own shelf, with the covers inline so
# a card on the asking machine is never blank. The peer signature is the proof;
# a browser cookie never satisfies it, and a machine that is not in the house
# gets nothing.
sub action_44026 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		$c->rendered(403);
		return;
	}
	$c->render(json => eval { &subs::game_peer_catalogue() } || { ok => 0, games => [] });
}

# GET /manager/games/serve
# One game, packed, for a peer that asked for it. The id is the only thing the
# request carries; the members come from this machine's scan. The pack is a file
# beside the response and is removed when the response finishes, so a pull does
# not leave a tar behind on the board.
sub action_44027 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		$c->rendered(403);
		return;
	}
	my $tmp = ($gb::tmp_dir || '/tmp') . '/game-serve-' . $$ . '-' . &subs::random_string_creator(8) . '.tgz';
	my $packed = eval { &subs::game_serve_tar($c->param('id') // '', $tmp) } || {};
	unless ($packed->{'ok'}) {
		unlink $tmp;
		$c->render(json => { ok => 0, error => ($packed->{'error'} // 'the game could not be packed') });
		return;
	}
	my $size = -s $tmp || 0;
	$c->on(finish => sub { unlink $tmp });
	$c->res->headers->content_type('application/x-gtar');
	$c->res->headers->content_length($size);
	$c->res->content->asset(Mojo::Asset::File->new(path => $tmp));
	$c->rendered(200);
}

# GET /manager/games/house
# The catalogue every reachable machine offers, server first, for the Games page.
# The peers are asked in parallel and each one has a short leash: a board whose
# Wi-Fi is down must still start a local game, and a page load that waits on a
# sleeping peer would hold a request worker while the launch waits behind it.
# The section fills in when the answers arrive, and a peer that never answers is
# simply absent.
sub action_44028 {
	my $c = shift;
	my $requests = eval { &subs::game_house_requests() } || [];
	my (@promises, @uas, %answer);
	for my $index (0 .. $#{ $requests }) {
		my $request = $requests->[$index];
		my $ua = $request->{'ua'};
		next unless $ua;
		push @uas, $ua;
		my $promise = eval { $ua->get_p($request->{'url'}) };
		next unless $promise;
		push @promises, $promise->then(sub {
			my ($tx) = @_;
			my $res = $tx->result;
			return unless $res && $res->is_success;
			my $parsed = eval { decode_json($res->body) };
			return unless ref $parsed eq 'HASH' && ref $parsed->{'games'} eq 'ARRAY';
			$answer{$index} = {
				row => $request->{'row'},
				hostname => $parsed->{'hostname'},
				games => $parsed->{'games'},
			};
		})->catch(sub { undef });
	}
	unless (@promises) {
		$c->render(json => { ok => 1, hosts => [], games => [] });
		return;
	}
	my $collect = sub {
		my @ordered = map { $answer{$_} } grep { defined $answer{$_} } 0 .. $#{ $requests };
		return &subs::game_house_merge(\@ordered);
	};
	Mojo::Promise->all(@promises)->then(sub {
		$c->render(json => $collect->());
	})->catch(sub {
		$c->render(json => $collect->());
	});
	$c->render_later;
	&subs::request_busy_release($c);
}

# POST /manager/games/pull
# Copy one game from one machine into this machine's own shelf. The peer answers
# the pack; nothing is asked of the record sync.
sub action_44029 {
	my $c = shift;
	my $said = eval { &subs::game_pull($c->param('signatorial') // '', $c->param('id') // '') }
		|| { ok => 0, error => &subs::ui('That did not work.') };
	$c->render(json => $said);
}

# POST /manager/studio/export
#
# Studio renders each track in the browser through its own output chain and
# sends the WAV here. This route names the file after the track, transcodes it
# with ffmpeg, and files it on the song's appointment the way a capture is
# filed: one record in the appointment's `file` JSON, typed `audio`. The song
# must already exist; an export joins a record, it never makes one.
#
# Nothing from the request becomes a path, an option or a shell word. The name
# is one filesystem component through subs::path_name(), the format is one of
# three words, and the bit rate is a clamped integer. The encoder command is a
# list for system(), never a shell string.
sub action_44032 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $name = $c->param('name');
	my $format = &studio_export_format($c->param('format'));
	my $bitrate = &studio_export_bitrate($c->param('bitrate'));
	# The mastering rack is the browser's: its state is already printed into the
	# upload. Reading the flag keeps the request's shape complete.
	my $master = $c->param('master');
	my $upload = $c->req->upload('audio');

	unless (defined $uuid && length $uuid) {
		$c->render(json => { ok => 0, error => 'save the song before exporting its tracks' }, status => 400);
		return;
	}
	unless (defined $format) {
		$c->render(json => { ok => 0, error => 'choose wav, mp3 or flac' }, status => 400);
		return;
	}
	unless ($upload) {
		$c->render(json => { ok => 0, error => 'no audio was sent' }, status => 400);
		return;
	}

	my $song = &subs::db_select('appointments', undef, { uuid => $uuid, type => 'studio' })->hashes->[0];
	unless ($song) {
		$c->render(json => { ok => 0, error => 'that song is not saved' }, status => 404);
		return;
	}

	my $encoder = &studio_export_ffmpeg();
	unless (length $encoder) {
		$c->render(json => { ok => 0, error => 'the audio encoder is not installed' }, status => 503);
		return;
	}

	my $location = eval {
		&subs::home(&subs::misc_machine_setting('rec_location'));
	};
	unless (defined $location && !ref $location && length $location) {
		$c->render(json => { ok => 0, error => 'no recording folder is set on this machine' }, status => 503);
		return;
	}
	my $folder = File::Spec->catdir($location, 'studio');
	require File::Path;
	my $ready = eval { File::Path::make_path($folder); 1 };
	unless ($ready && -d $folder) {
		$c->render(json => { ok => 0, error => 'the studio folder could not be created' }, status => 503);
		return;
	}

	my $track = (defined $name && length $name) ? $name : 'Track';
	my $path = &studio_export_path($folder, $track, $format);
	# path_name() already turns a separator into a percent escape. Keeping the
	# assertion makes the containment explicit, so a future change to the
	# encoder path cannot quietly write outside the studio folder.
	unless (index($path, $folder . '/') == 0) {
		$c->render(json => { ok => 0, error => 'that name cannot be a file' }, status => 400);
		return;
	}

	# The browser sends WAV; ffmpeg normalises it and writes the chosen format.
	# The temp file lives beside the destination so the move is on one volume.
	require File::Temp;
	my ($temp_fh, $temp) = File::Temp::tempfile(
		'studio-export-XXXXXX', DIR => $folder, SUFFIX => '.wav', UNLINK => 0,
	);
	unless ($temp_fh) {
		$c->render(json => { ok => 0, error => 'the upload could not be saved' }, status => 503);
		return;
	}
	close $temp_fh;
	unlink $temp;
	eval { $upload->move_to($temp) };
	unless (-e $temp && (-s $temp) > 0) {
		unlink $temp;
		$c->render(json => { ok => 0, error => 'the upload could not be saved' }, status => 400);
		return;
	}

	my @command = &studio_export_command($temp, $path, $format, $bitrate);
	# Run the binary the availability check found, not a fresh PATH lookup.
	$command[0] = $encoder if @command;
	my $ran = @command ? system(@command) : -1;
	unlink $temp;
	unless ($ran == 0 && -e $path && (-s $path) > 0) {
		unlink $path if -e $path && !-s $path;
		$c->render(json => { ok => 0, error => 'the audio encoder could not make that file' }, status => 500);
		return;
	}

	my $files = (defined $song->{'file'} && length $song->{'file'})
		? (eval { decode_json $song->{'file'} } || [])
		: [];
	$files = [] unless ref $files eq 'ARRAY';
	&studio_export_append($files, $path, &subs::random_string_creator(16));
	# The exported track is an appointment file like a capture, so it takes the
	# same sealing path: the fresh server_time puts the row inside the window
	# file_encrypter scans, and the call then seals what this route wrote. The
	# response keeps the plain destination because it only reports the file.
	&subs::db_update(
		'appointments',
		{ file => encode_json($files), server_time => &subs::rightNow() },
		{ uuid => $uuid, type => 'studio' },
	);
	&subs::file_encrypter({ app => 'studio' });

	$c->render(json => { ok => 1, file => $path, name => $track, format => $format });
}

# The three formats the exporter writes. A word outside the map is not a
# format, and the route refuses it rather than guessing.
our %studio_export_formats = map { $_ => 1 } qw(wav mp3 flac);
our $studio_export_bitrate_default = 192;

sub studio_export_format {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	(my $word = lc $value) =~ s/\A\s+|\s+\z//g;
	return undef unless $studio_export_formats{$word};
	return $word;
}

# A bit rate the encoder can take: a malformed value falls back to the default,
# and a number is clamped to 64..320 kbps.
sub studio_export_bitrate {
	my ($value) = @_;
	$value = $studio_export_bitrate_default
		unless defined $value && !ref $value
			&& $value =~ /\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)\s*\z/;
	$value += 0;
	return 64 if $value < 64;
	return 320 if $value > 320;
	return int($value + 0.5);
}

# The encoder command as a list for system(): the two paths are separate argv
# entries, so a space or a quote in one can neither split the command nor reach
# a shell. WAV is plain PCM and ignores the bit rate; MP3 and FLAC take it.
sub studio_export_command {
	my ($in, $out, $format, $kbps) = @_;
	return () unless defined $in && defined $out;
	$format = 'wav' unless defined $format && $studio_export_formats{$format};
	$kbps = $studio_export_bitrate_default unless defined $kbps && $kbps =~ /\A\d+\z/;
	my @command = ('ffmpeg', '-nostdin', '-loglevel', 'error', '-y', '-i', $in);
	if ($format eq 'mp3') {
		push @command, '-vn', '-codec:a', 'libmp3lame', '-b:a', $kbps . 'k', '-f', 'mp3', $out;
	}
	elsif ($format eq 'flac') {
		push @command, '-vn', '-codec:a', 'flac', '-b:a', $kbps . 'k', '-f', 'flac', $out;
	}
	else {
		push @command, '-vn', '-codec:a', 'pcm_s16le', '-f', 'wav', $out;
	}
	return @command;
}

# Is there an encoder to run? system() with a list still raises ENOENT through
# a warning and a non-zero status when nothing matches, but the route can say
# "ffmpeg is not installed" before it writes a temp file. JAWNOS_FFMPEG lets a
# staged build be named; otherwise PATH is searched.
sub studio_export_ffmpeg {
	my $staged = $ENV{'JAWNOS_FFMPEG'};
	return $staged if defined $staged && length $staged && -x $staged;
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		my $path = File::Spec->catfile($dir, 'ffmpeg');
		return $path if -x $path;
	}
	return '';
}

# The extract command as a list for system(): a video in, PCM WAV out. The
# paths are separate argv entries, so a path can neither split the command nor
# reach a shell. An optional start and duration narrow the input to a source
# range: `-ss` seeks before `-i` and `-t` bounds the output after it.
sub studio_video_extract_command {
	my ($in, $out, $start, $duration) = @_;
	return () unless defined $in && length $in && defined $out && length $out;
	my @command = ('ffmpeg', '-nostdin', '-v', 'error', '-y');
	push @command, '-ss', $start if defined $start && !ref $start && length $start;
	push @command, '-i', $in;
	push @command, '-t', $duration if defined $duration && !ref $duration && length $duration;
	push @command, '-vn', '-ac', '2', '-ar', '48000', '-c:a', 'pcm_s16le', '-f', 'wav', $out;
	return @command;
}

# The montage command as a list for system(): one `-i` per source in the order
# the plan names them (a gap takes no input), one filter chain per segment, and
# a concat of every labelled segment. `[v0][v1]...` is the whole picture; the
# audio is dropped because the browser renders the Out chain and muxes it back.
sub studio_video_montage_command {
	my ($plan, $out) = @_;
	return () unless ref $plan eq 'ARRAY' && @$plan
		&& defined $out && !ref $out && length $out;
	my @command = ('ffmpeg', '-nostdin', '-v', 'error', '-y');
	push @command, ('-i', $_->{'path'})
		for grep { defined $_->{'kind'} && $_->{'kind'} eq 'src' } @$plan;

	my (@filters, $input, $label);
	$input = 0;
	$label = 0;
	for my $segment (@$plan) {
		my $duration = $segment->{'duration'};
		if (defined $segment->{'kind'} && $segment->{'kind'} eq 'src') {
			my $start = $segment->{'start'};
			push @filters, "[$input:v]trim=start=$start:duration=$duration,setpts=PTS-STARTPTS,"
				. "scale=1280:720:force_original_aspect_ratio=decrease,"
				. "pad=1280:720:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=15[v$label]";
			$input++;
		}
		else {
			push @filters, "color=c=black:s=1280x720:r=15:d=$duration,setpts=PTS-STARTPTS,setsar=1[v$label]";
		}
		$label++;
	}
	my $concat = join('', map { "[v$_]" } 0 .. $label - 1) . "concat=n=$label:v=1:a=0[v]";
	push @filters, $concat;

	push @command, '-filter_complex', join(';', @filters),
		'-map', '[v]', '-an',
		'-c:v', 'libvpx-vp9', '-b:v', '0', '-crf', '32',
		'-deadline', 'realtime', '-cpu-used', '8', '-pix_fmt', 'yuv420p', $out;
	return @command;
}

# The concat command as a list for system(): the temporary list names the run
# videos in order, the concat demuxer reads it with the safe-path check off
# (every line was validated before it was written), and the picture is copied
# with no audio because each run is already 1280x720/15 VP9 from the montage.
sub studio_video_concat_command {
	my ($list, $out) = @_;
	return () unless defined $list && length $list && defined $out && length $out;
	return ('ffmpeg', '-nostdin', '-v', 'error', '-y',
		'-f', 'concat', '-safe', '0', '-i', $list, '-c:v', 'copy', '-an', $out);
}

# The mux command as a list for system(): the engine's silent video, the
# browser's rendered audio, the picture copied and the audio encoded for the
# container. WebM takes Opus; MP4 and MOV take AAC.
sub studio_video_bounce_command {
	my ($video, $audio, $out, $ext) = @_;
	return () unless defined $video && length $video
		&& defined $audio && length $audio && defined $out && length $out;
	my $codec = (defined $ext && $ext eq 'webm') ? 'libopus' : 'aac';
	return ('ffmpeg', '-nostdin', '-v', 'error', '-y',
		'-i', $video, '-i', $audio,
		'-map', '0:v:0', '-map', '1:a:0',
		'-c:v', 'copy', '-c:a', $codec, '-shortest', $out);
}

# Run one list as a child and collect its stderr, so "this video has no audio"
# can be told from a failed encode. No shell is involved.
sub studio_video_encode_run {
	my (@command) = @_;
	return (-1, 'no command') unless @command;
	my ($in, $out, $err);
	my $pid = eval { open3($in, $out, $err, @command) };
	return (-1, $@ || 'the encoder could not start') unless $pid;
	close $in if $in;
	my $stderr = '';
	if ($err) {
		local $/;
		$stderr = <$err> // '';
		close $err;
	}
	close $out if $out;
	waitpid($pid, 0);
	return ($?, $stderr);
}

# A staged ffprobe or PATH's, used only to read a duration. A machine without it
# answers 0, and the route falls back to its byte cap.
sub studio_video_ffprobe {
	my $staged = $ENV{'JAWNOS_FFPROBE'};
	return $staged if defined $staged && length $staged && -x $staged;
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		my $path = File::Spec->catfile($dir, 'ffprobe');
		return $path if -x $path;
	}
	return '';
}

# A media file's length in seconds. A missing ffprobe, a failed probe or an
# unreadable answer is 0, which callers treat as "unknown" rather than as a
# zero-length file.
sub studio_video_take_duration {
	my ($path) = @_;
	return 0 unless defined $path && length $path && -f $path;
	my $probe = &studio_video_ffprobe();
	return 0 unless length $probe;
	my ($in, $out, $err);
	my $pid = eval {
		open3($in, $out, $err, $probe,
			'-v', 'error', '-show_entries', 'format=duration',
			'-of', 'default=nw=1:nk=1', $path)
	};
	return 0 unless $pid;
	close $in if $in;
	my $text = '';
	if ($out) { local $/; $text = <$out> // ''; close $out; }
	close $err if $err;
	waitpid($pid, 0);
	return 0 unless $? == 0;
	return ($text =~ /^\s*(\d+(?:\.\d+)?)\s*$/) ? $1 + 0 : 0;
}

# <studio folder>/<track>.<format>, with a numeric suffix when that name is
# already on disk so a second export never overwrites the first. `name` is a
# track title, so it becomes one component through subs::path_name().
sub studio_export_path {
	my ($folder, $name, $format) = @_;
	$format = 'wav' unless defined $format && $studio_export_formats{$format};
	my $base = &subs::path_name((defined $name && length $name) ? $name : 'Track');
	$base = 'Track' unless defined $base && length $base;
	my $path = File::Spec->catfile($folder, $base . '.' . $format);
	my $n = 1;
	while (-e $path) {
		$n++;
		$path = File::Spec->catfile($folder, $base . '-' . $n . '.' . $format);
	}
	return $path;
}

# The house's appointment file: one record in the song's `file` JSON, named by
# the path the encoder wrote and typed `audio`, the way a capture is typed
# `recording`. Kept separate so its shape is asserted without a database.
sub studio_export_append {
	my ($files, $path, $uuid) = @_;
	$files = [] unless ref $files eq 'ARRAY';
	push @{$files}, { f => $path, uuid => $uuid, type => 'audio' };
	return $files;
}

# --- Remote Studio control ---------------------------------------------------
#
# A phone or tablet picks another machine and drives that machine's Studio.
# The target's browser owns the live state: it publishes a compact snapshot to
# remote_publish and is the only thing that executes a command. The server
# stores the snapshot and relays signed peer requests; it never invents state
# and never runs a Studio action itself.
#
# The snapshot the target's browser publishes is:
#   { ok, at,
#     song      => { name, id, bpm, signature, loop },
#     transport => { playing, position, metronome, bpm, loop },
#     tracks    => [ { index, name, armed, selected, gain, pan, mute, solo, input } ],
#     clips     => [ { id, track, start, length, name } ],
#     master    => [ { name, on, controls } ] }
#
# A command names one of the whitelisted areas below and carries a JSON object:
#   transport { action: play|stop|seek|bpm|metronome|loop, value }
#   record    { action: start|stop|arm, track }
#   track     { action: select|add, index }
#   mixer     { track, control: gain|pan|mute|solo, value }
#   master    { name, control, value|on }
#   song      { action: open|save|new, id|name }
#   select    { track }
#
# The command crosses as a named console instruction, exactly like a remote
# Music command: the target browser keeps the only table of instructions it
# will run, so a relayed string can never become source on the far side.

# The peers a person may control: every active machine but this one and the
# server, deduped by uuid. The same rule the Music picker uses; a server has no
# browser, so it has no Studio to drive.
sub studio_remote_machines {
	my $rows = &subs::remote_machine_lister({ self => 'no' }) || [];
	my $me = &subs::signatorial_designer();
	my (@out, %seen);
	foreach my $rm ( @{$rows} ) {
		next if (($rm->{'hostname'} || '') eq 'me' && ($rm->{'ip'} || '') eq '127.0.0.1');
		next if $me && (($rm->{'signatorial'} || '') eq $me);
		next if (($rm->{'device'} || '') eq 'server');
		next unless (($rm->{'connection'} || '') eq 'active');
		my $uuid = $rm->{'uuid'} || '';
		next unless length $uuid && !$seen{$uuid}++;
		push @out, {
			uuid => $uuid,
			label => &subs::device_hostname_better($rm->{'hostname'}, '', $rm->{'fqdn'}) || $rm->{'hostname'} || $uuid,
			hostname => ($rm->{'hostname'} || ''),
			device => ($rm->{'device'} || '')
		};
	}
	return \@out;
}

# One active peer the picker would show. A saved target that went offline is
# not a target any more: relaying to it would be a silent loss. The lister
# already drops this machine's own row, and the server has no browser to act.
sub studio_remote_peer($uuid) {
	return unless defined $uuid && length $uuid && $uuid ne 'local';
	my $rows = &subs::remote_machine_lister({ self => 'no', connection => 'active', uuid => $uuid }) || [];
	my ($peer) = grep {
		($_->{'uuid'} || '') eq $uuid
			&& ($_->{'connection'} || '') eq 'active'
			&& ($_->{'device'} || '') ne 'server'
	} @{$rows};
	return $peer;
}

our %studio_relay_refusal_seen;

# A relayed Studio request has no session on the target. The app gate proves a
# pinned peer key when it runs; when it passed on a stored session instead (or
# app access is off), the route proves the same signature here, against the
# caller the relay names. Never trust `remoted=yes` alone: a browser can type
# it, and the answer carries the target's Studio state.
sub studio_remote_peer_ok($c) {
	return 1 if $c->stash('peer_verified_key');
	my $name = $c->param('source_signatorial') || '';
	$name = '' if ref $name;
	my $why;
	my $row;
	if (!length $name) {
		$why = 'no caller name';
	}
	else {
		$row = &subs::peer_roster_row($name);
		if (!$row) { $why = 'no roster row for ' . substr($name, 0, 16); }
		elsif (!length($row->{'pubkey'} || '')) { $why = 'roster row has no pinned key'; }
		else {
			return 1 if &subs::peer_verify($c, $row);
			$why = 'signature did not verify';
		}
	}
	# A refused relay is otherwise silent: the controller only sees "that machine
	# did not answer". One line per caller and reason per worker explains it
	# without filling the log on the controller's two-second poll.
	my $key = $name . "\x1f" . $why;
	unless ($studio_relay_refusal_seen{$key}++) {
		eval { &subs::log_writer('studio relay: refused ' . ($c->req->method || '?') . ' '
			. ($c->req->url->path || '?') . ' from ' . ($name || '?') . ': ' . $why) };
	}
	return 0;
}

# A request value may arrive as a form/query parameter (the route the relay
# copies) or in a JSON body (what the Studio window sends). Read both without
# letting a repeated field become an array.
sub studio_remote_body {
	my ($c) = @_;
	my $body = eval { $c->req->json };
	return $body if ref $body eq 'HASH';
	my $raw = $c->req->body;
	return {} unless defined $raw && length $raw && length($raw) <= 65_536;
	$body = eval { decode_json($raw) };
	return ref $body eq 'HASH' ? $body : {};
}

sub studio_remote_value {
	my ($c, $body, $name) = @_;
	my $value = $c->param($name);
	return $value if defined $value && !ref $value;
	return $body->{$name} if ref $body eq 'HASH' && exists $body->{$name};
	return $value;
}

# A command payload is a JSON object and nothing else. A form parameter carries
# it as text; a JSON body may already have decoded it. Either is re-bound here
# so a controller cannot hand the target browser a bare scalar or a wall.
sub studio_remote_payload {
	my ($value) = @_;
	if (ref $value eq 'HASH') {
		my $encoded = eval { encode_json($value) };
		return (undef, 'the Studio command payload is too large')
			unless defined $encoded && length($encoded) <= 16_384;
		return ($value, undef);
	}
	return (undef, 'a Studio command needs a JSON "payload" object')
		unless defined $value && !ref $value && length $value;
	return (undef, 'the Studio command payload is too large') if length($value) > 16_384;
	my $payload = eval { decode_json($value) };
	return (undef, 'a Studio command payload must be a JSON object')
		unless ref $payload eq 'HASH';
	return ($payload, undef);
}

# The cached snapshot has one meaning on a machine whose Studio never opened:
# an empty song, a stopped transport, no tracks or clips. The target's browser
# overwrites it on its next publish.
sub studio_remote_state_read {
	my $data = &subs::cache_get({ app => 'studio', context => 'remote_state' }) || {};
	$data = {} unless ref $data eq 'HASH';
	my %state = (
		ok => 1,
		at => 0,
		song => {},
		transport => {},
		tracks => [],
		clips => [],
		master => []
	);
	foreach my $key ( keys %state ) {
		$state{$key} = $data->{$key} if exists $data->{$key};
	}
	$state{'ok'} = 1;
	return \%state;
}

# A command handed to a peer. remote_relay_request signs the request with this
# machine's key and returns the peer's body; a dead route is an answer of its
# own, never this machine's result.
sub studio_remote_relay {
	my ($c) = @_;
	my $result = &Manager::remote_relay_request($c);
	my $reply = eval { decode_json($result || '') };
	return ref $reply eq 'HASH' ? $reply : { ok => 0, error => 'that machine did not answer' };
}

# The command names the target browser's console table will accept. A name not
# on this list never reaches the peer and never reaches this machine.
my %studio_remote_command = map { $_ => 1 } qw(transport record track mixer master song pedal select);

# GET /manager/studio/remote_machines
# The machines a Studio window may control, and the one it last chose. The
# server is absent because it has no browser to drive.
sub action_44037 {
	my $c = shift;
	$c->render(json => {
		ok => 1,
		machines => &studio_remote_machines(),
		target => (&subs::setting_grabber({ app => 'studio', setting => 'remote_target' }) || '')
	});
}

# POST /manager/studio/remote_target
# Remember which machine a Studio window is controlling. An empty target or
# `local` clears it; any other value has to name a peer that is active now.
sub action_44038 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	$target = '' unless defined $target && !ref $target;
	$target =~ s/\A\s+|\s+\z//g;
	$target = '' if $target eq 'local';
	if (length $target && !&studio_remote_peer($target)) {
		$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
		return;
	}
	&subs::setting_setter({ app => 'studio', setting => 'remote_target', value => $target });
	$c->render(json => { ok => 1, target => $target });
}

# POST /manager/studio/remote_publish
# The target's browser writes its own compact snapshot. A relayed request may
# never publish: the state belongs to the machine whose browser owns it, not to
# a controller asking through the peer rail.
sub action_44039 {
	my $c = shift;
	if (($c->param('remoted') || '') eq 'yes') {
		$c->render(json => { ok => 0, error => 'a relayed request cannot publish Studio state' }, status => 403);
		return;
	}
	my $raw = $c->param('state');
	if (!defined $raw || ref $raw) {
		$raw = $c->req->body;
	}
	$raw = '' unless defined $raw;
	if (length($raw) > 65_536) {
		$c->render(json => { ok => 0, error => 'the Studio state is too large' }, status => 413);
		return;
	}
	my $state = eval { decode_json($raw) };
	unless (ref $state eq 'HASH') {
		$c->render(json => { ok => 0, error => 'the Studio state must be a JSON object' }, status => 400);
		return;
	}
	my $at = &subs::rightNow();
	$state->{'ok'} = 1;
	$state->{'at'} = $at;
	&subs::cache_set({ app => 'studio', context => 'remote_state' }, $state);
	$c->render(json => { ok => 1, at => $at });
}

# POST /manager/studio/remote_state
# A controller naming a peer is relayed; a local session (or the relayed target
# itself) reads this machine's cached snapshot.
sub action_44040 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	if ($remoted && !&studio_remote_peer_ok($c)) {
		$c->render(json => { ok => 0, error => 'a relayed request must come from a linked machine' }, status => 403);
		return;
	}
	if (!$remoted && defined $target && !ref $target && length $target && $target ne 'local') {
		my $peer = &studio_remote_peer($target);
		unless ($peer) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
			return;
		}
		$c->param('remote_uuid' => $peer->{'uuid'});
		$c->render(json => &studio_remote_relay($c));
		return;
	}
	$c->render(json => &studio_remote_state_read());
}

# POST /manager/studio/remote_command
# A controller request relays to the named peer; a target request that arrives
# with remoted=yes, or a local session, hands the command to this machine's
# Studio browser. Only a whitelisted name and a JSON-object payload cross.
sub action_44041 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	if ($remoted && !&studio_remote_peer_ok($c)) {
		$c->render(json => { ok => 0, error => 'a relayed request must come from a linked machine' }, status => 403);
		return;
	}

	my $command = &studio_remote_value($c, $body, 'command');
	$command = '' unless defined $command && !ref $command;
	$command = lc $command;
	unless ($studio_remote_command{$command}) {
		$c->render(json => { ok => 0, error => 'choose a Studio command: transport, record, track, mixer, master, song, pedal or select' }, status => 400);
		return;
	}

	my ($payload, $error) = &studio_remote_payload(&studio_remote_value($c, $body, 'payload'));
	if (defined $error) {
		$c->render(json => { ok => 0, error => $error }, status => 400);
		return;
	}

	if (!$remoted && defined $target && !ref $target && length $target && $target ne 'local') {
		my $peer = &studio_remote_peer($target);
		unless ($peer) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
			return;
		}
		# remote_relay_request copies body and query parameters, not the values
		# this route read out of a JSON body. Put those on the query when they
		# did not already arrive as a form/query field, so the peer sees the same
		# command and payload the controller sent.
		$c->req->query_params->append(command => $command) unless defined $c->param('command');
		$c->req->query_params->append(payload => encode_json($payload)) unless defined $c->param('payload');
		$c->param('remote_uuid' => $peer->{'uuid'});
		$c->render(json => &studio_remote_relay($c));
		return;
	}

	&Websocket::send('server', {
		console => &Websocket::console_command('studioRemoteCommand', $command, $payload)
	});
	$c->render(json => { ok => 1, command => $command });
}

# ---- the controlled machine's physical output ------------------------------
#
# A Studio monitor is not a browser stream: it is the speaker, headphone jack
# or Bluetooth sink the controlled machine's own Studio comes out of. The list
# and the write are that machine's, exactly as the Sound app sets its default
# output, so a controller never moves its own hardware.
sub studio_remote_devices_read {
	my $status = eval { &subs::sound_status() } || {};
	$status = {} unless ref $status eq 'HASH';
	my @outputs;
	foreach my $device ( @{ $status->{'outputs'} || [] } ) {
		next unless ref $device eq 'HASH' && defined $device->{'id'} && length $device->{'id'};
		push @outputs, {
			id => $device->{'id'},
			label => ($device->{'name'} || $device->{'id'}),
			default => ($device->{'default'} ? 1 : 0)
		};
	}
	# The person's choice is kept as a Studio setting on the machine that owns
	# the output, so re-entering remote mode shows it even if the sound backend
	# does not report a default between sessions.
	my $stored = &subs::setting_grabber({ app => 'studio', setting => 'remote_monitor' }) || '';
	my $current = '';
	if (defined $stored && !ref $stored && length $stored
		&& grep { $_->{'id'} eq $stored } @outputs) {
		$current = $stored;
	}
	elsif (ref $status->{'output'} eq 'HASH') {
		$current = ($status->{'output'}->{'id'} // '');
	}
	return { ok => 1, outputs => \@outputs, current => $current };
}

# Choosing an output is the same write the Sound app makes: the machine's
# default output. The setting is the memory of that choice, not a second path
# to the hardware.
sub studio_remote_device_set {
	my ($id) = @_;
	return 0 unless defined $id && !ref $id && length $id;
	my $result = eval { &subs::sound_default('output', $id) } || {};
	return 0 unless ref $result eq 'HASH' && $result->{'ok'};
	&subs::setting_setter({ app => 'studio', setting => 'remote_monitor', value => $id });
	return 1;
}

# GET /manager/studio/remote_devices
# The controlled machine's own outputs for the Monitor picker. A machine with
# no sound backend answers an empty list, not an error. A controller request is
# relayed once the target is known to be active; a relayed request answers here.
sub action_44042 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	if ($remoted && !&studio_remote_peer_ok($c)) {
		$c->render(json => { ok => 0, error => 'a relayed request must come from a linked machine' }, status => 403);
		return;
	}
	if (!$remoted && defined $target && !ref $target && length $target && $target ne 'local') {
		my $peer = &studio_remote_peer($target);
		unless ($peer) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
			return;
		}
		$c->req->query_params->append(target => $target) unless defined $c->param('target');
		$c->param('remote_uuid' => $peer->{'uuid'});
		$c->render(json => &studio_remote_relay($c));
		return;
	}
	$c->render(json => &studio_remote_devices_read());
}

# POST /manager/studio/remote_device
# Choose the output the controlled machine's Studio is monitored through. Only
# an id the target's own device list carries can reach its sound backend.
sub action_44043 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	if ($remoted && !&studio_remote_peer_ok($c)) {
		$c->render(json => { ok => 0, error => 'a relayed request must come from a linked machine' }, status => 403);
		return;
	}
	my $id = &studio_remote_value($c, $body, 'id');
	$id = '' unless defined $id && !ref $id;
	if (!$remoted && defined $target && !ref $target && length $target && $target ne 'local') {
		my $peer = &studio_remote_peer($target);
		unless ($peer) {
			$c->render(json => { ok => 0, error => 'that machine is not reachable' }, status => 409);
			return;
		}
		# The relay copies body and query parameters, not the values read out of
		# a JSON body; put any that arrived only there on the query.
		$c->req->query_params->append(target => $target) unless defined $c->param('target');
		$c->req->query_params->append(id => $id) unless defined $c->param('id');
		$c->param('remote_uuid' => $peer->{'uuid'});
		$c->render(json => &studio_remote_relay($c));
		return;
	}
	my $ok = &studio_remote_device_set($id);
	# The two monitor modes are exclusive: choosing the machine's own output
	# ends any stream this target was sending to a controller.
	&studio_monitor_stream_stop(undef, 1) if $ok;
	$c->render(json => { ok => $ok ? 1 : 0, id => $id, current => $id });
}

# ---- the controller's Studio monitor stream --------------------------------
#
# A controller that names a peer's Studio can hear that Studio on its own
# machine. The target's engine taps its final stereo output (after the master
# rack) onto a loopback TCP port, and this machine forwards those PCM blocks to
# the controller's existing Music receiver, which already plays them through
# `pacat`. That is the same transport the Music window uses: the tablet needs no
# decoder, and no browser is involved.
#
# The tap follows the engine's *output bus*, not one transport: it is fed by the
# Studio transport while that plays and by the house patch while the patchbay
# owns the outputs, and it outlives either one. A transport stopping is not a
# reason to drop the controller; only an explicit stop, the engine shutting
# down, or the controller leaving ends the stream.
#
# A physical output is the other, exclusive mode and keeps its own routes
# (`remote_devices` / `remote_device`). `output=stream` means this path. The
# controller's machine uuid is resolved from the verified peer row, so a peer
# that is no longer active is never handed a stream.

our $studio_monitor_stream;

# The active peer row the relayed request came from. The app gate or
# `peer_verify` leaves the caller's uuid (or signatorial) on the stash; a mirror
# row is matched by either half. Inactive rows are absent from the lister.
sub studio_monitor_controller($c) {
	my $key = eval { $c->stash('peer_verified_key') } || '';
	$key = $c->param('source_signatorial') unless defined $key && length $key;
	return unless defined $key && !ref $key && length $key;
	my $rows = &subs::remote_machine_lister({ self => 'no', connection => 'active' }) || [];
	my ($row) = grep {
		(($_->{'uuid'} || '') eq $key || ($_->{'signatorial'} || '') eq $key)
			&& ($_->{'connection'} || '') eq 'active'
			&& ($_->{'device'} || '') ne 'server'
	} @{$rows};
	return $row;
}

# The name `music_source_row` matches: fqdn, ip or hostname, in that order of
# preference for this one. The uuid is a last resort so a caller still gets a
# readable refusal rather than a silent no-op.
sub studio_monitor_music_key($row) {
	foreach my $field (qw(hostname ip fqdn uuid)) {
		my $value = $row->{$field};
		return $value if defined $value && !ref $value && length $value;
	}
	return '';
}

# The answer every branch speaks: one shape, so the page reads `ok`, then the
# state, and never has to guess which key carries the failure.
sub studio_monitor_reply($ok, $streaming, $output, $error) {
	return {
		ok => $ok ? 1 : 0,
		streaming => $streaming ? 1 : 0,
		output => (defined $output && length $output) ? $output : 'stream',
		error => defined $error ? $error : '',
		at => &subs::rightNow(),
	};
}

# Start the engine's tap. A port of 0 asks the engine for a free loopback port
# and the answer names the one it got; the manager dials that, never a port it
# chose itself.
sub studio_monitor_engine_start {
	require JawnOS::Audio::Engine;
	unless (&JawnOS::Audio::Engine::audio_engine_available()) {
		return (undef, $JawnOS::Audio::Engine::audio_engine_not_running);
	}
	my $answer = &JawnOS::Audio::Engine::audio_engine_monitor('start', 0);
	$answer = {} unless ref $answer eq 'HASH';
	unless ($answer->{'ok'}) {
		return (undef, $answer->{'error'} || 'the engine did not start its monitor stream');
	}
	my $port = $answer->{'port'};
	return (undef, 'the engine did not name its monitor port')
		unless defined $port && !ref $port && $port =~ /\A\d+\z/ && $port > 0;
	return ($port + 0, undef);
}

# Read the engine's PCM and hand each block to the Music source. The stream is
# non-blocking and the read event is the only loop work. The engine keeps its
# monitor port open across a transport stop — the stream follows the engine's
# output bus — so a closed socket here is a real end: an explicit `monitor
# stop`, engine shutdown, or the tap refusing to start. Only then is the Music
# source taken down with it.
sub studio_monitor_pump_start($port, $source) {
	require IO::Socket::INET;
	require Mojo::IOLoop::Stream;
	my $sock = eval {
		IO::Socket::INET->new(
			PeerAddr => '127.0.0.1',
			PeerPort => $port,
			Proto    => 'tcp',
			Timeout  => 2,
		)
	};
	return (undef, undef, 'the engine monitor port did not answer') unless $sock;
	$sock->blocking(0);
	my $stream = Mojo::IOLoop::Stream->new($sock)->timeout(0);
	$stream->on(read => sub {
		my ($stream, $bytes) = @_;
		return unless defined $bytes && length $bytes;
		# A Music receiver's write cap is a fraction of the kernel pipe; send
		# bounded messages so one burst never looks like a backlog it must drop.
		while (length $bytes) {
			my $chunk = substr($bytes, 0, 8192, '');
			&music_source_broadcast_binary($source, $chunk);
		}
	});
	$stream->on(close => sub {
		&studio_monitor_stream_stop('the engine stream ended', 1);
	});
	$stream->start;
	return ($stream, $sock, undef);
}

# Stop the local half: the reader, the Music source and (optionally) the engine
# tap. It is idempotent, so the reader's close event and an explicit Stop cannot
# fight over the same state.
sub studio_monitor_stream_stop($reason, $engine_stop) {
	my $st = $studio_monitor_stream;
	return 0 unless ref $st eq 'HASH';
	$studio_monitor_stream = undef;
	if ($st->{'watch'}) {
		eval { Mojo::IOLoop->remove($st->{'watch'}) };
	}
	if ($st->{'stream'}) {
		eval { $st->{'stream'}->close };
	}
	if ($st->{'sock'}) {
		eval { close $st->{'sock'} };
	}
	if ($st->{'source'}) {
		eval { &music_source_close($st->{'source'}) };
	}
	if ($engine_stop) {
		require JawnOS::Audio::Engine;
		eval { &JawnOS::Audio::Engine::audio_engine_monitor('stop') };
	}
	$st->{'error'} = $reason if defined $reason && length $reason;
	return 1;
}

# A controller that closes its receiver leaves no client behind. Give the
# first connection time to open, then stop the stream once a client that came
# up is gone. The engine's own end closes the reader first, so this is the
# fallback for a silent link.
sub studio_monitor_watch_start($st) {
	my $timer;
	$timer = Mojo::IOLoop->recurring(3 => sub {
		my $current = $studio_monitor_stream;
		unless ($current && $current == $st) {
			eval { Mojo::IOLoop->remove($timer) };
			return;
		}
		my $source = ref $current->{'source'} eq 'HASH' ? $current->{'source'} : {};
		my $clients = ref $source->{'clients'} eq 'HASH' ? $source->{'clients'} : {};
		my $up = grep { ref $_ eq 'HASH' && $_->{'up'} } values %{$clients};
		$current->{'ever_up'} = 1 if $up;
		my $age = &subs::rightNow() - ($current->{'started'} || 0);
		if (!$up && ($current->{'ever_up'} || $age > 10_000)) {
			eval { Mojo::IOLoop->remove($timer) };
			&studio_monitor_stream_stop('the controller stopped listening', 1);
		}
	});
	$st->{'watch'} = $timer;
}

# POST /manager/studio/monitor_stream
# `{ action: start|stop|status, target, output }`. A controller naming a peer is
# relayed through the signed rail; the target resolves the controller from the
# verified caller, opens its engine tap and a Music source to that machine. A
# physical output stays on `remote_device`; `output=stream` is this path, and
# the two are exclusive.
sub action_44044 {
	my $c = shift;
	my $body = &studio_remote_body($c);
	my $target = &studio_remote_value($c, $body, 'target');
	my $action = &studio_remote_value($c, $body, 'action');
	$action = 'status' unless defined $action && !ref $action && length $action;
	$action = lc $action;
	my $output = &studio_remote_value($c, $body, 'output');
	$output = '' unless defined $output && !ref $output;
	$output =~ s/\A\s+|\s+\z//g;
	$output = 'stream' unless length $output;
	my $remoted = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	if ($remoted && !&studio_remote_peer_ok($c)) {
		$c->render(json => &studio_monitor_reply(0, 0, $output, 'a relayed request must come from a linked machine'), status => 403);
		return;
	}

	unless ($action eq 'start' || $action eq 'stop' || $action eq 'status') {
		$c->render(json => &studio_monitor_reply(0, 0, $output,
			'choose a monitor action: start, stop or status'), status => 400);
		return;
	}
	if ($action eq 'start' && $output ne 'stream') {
		$c->render(json => &studio_monitor_reply(0, 0, $output,
			'a physical output is chosen with /manager/studio/remote_device; the monitor stream is "stream"'), status => 400);
		return;
	}

	# The controller: a named peer is relayed once, then the target answers.
	if (!$remoted && defined $target && !ref $target && length $target && $target ne 'local') {
		my $peer = &studio_remote_peer($target);
		unless ($peer) {
			$c->render(json => &studio_monitor_reply(0, 0, $output,
				'that machine is not reachable'), status => 409);
			return;
		}
		$c->req->query_params->append(action => $action) unless defined $c->param('action');
		$c->req->query_params->append(output => $output) unless defined $c->param('output');
		$c->param('remote_uuid' => $peer->{'uuid'});
		$c->render(json => &studio_remote_relay($c));
		return;
	}

	if ($action eq 'status') {
		my $streaming = 0;
		if ($studio_monitor_stream) {
			require JawnOS::Audio::Engine;
			my $status = eval { &JawnOS::Audio::Engine::audio_engine_status() } || {};
			my $stream = (ref $status eq 'HASH' && ref $status->{'stream'} eq 'HASH')
				? $status->{'stream'} : {};
			$streaming = $stream->{'streaming'} ? 1 : 0;
		}
		$c->render(json => &studio_monitor_reply(1, $streaming, $output, ''));
		return;
	}

	if ($action eq 'stop') {
		&studio_monitor_stream_stop(undef, 1);
		$c->render(json => &studio_monitor_reply(1, 0, 'stream', ''));
		return;
	}

	# start: only the target acts
	my $controller = &studio_monitor_controller($c);
	unless ($controller) {
		$c->render(json => &studio_monitor_reply(0, 0, 'stream',
			'the controller machine is not an active peer'), status => 409);
		return;
	}
	my $key = &studio_monitor_music_key($controller);
	unless (length $key) {
		$c->render(json => &studio_monitor_reply(0, 0, 'stream',
			'the controller machine has no address'), status => 409);
		return;
	}

	# A new request replaces what the previous one started. The engine tap and
	# its Music clients belong to the request that opened them.
	&studio_monitor_stream_stop(undef, 1) if $studio_monitor_stream;

	require './perl/Music/02_remote_audio_stream.pl';
	my ($port, $engine_error) = &studio_monitor_engine_start();
	if (defined $engine_error) {
		$c->render(json => &studio_monitor_reply(0, 0, 'stream', $engine_error), status => 503);
		return;
	}

	# The source state a browser-owned Music source would have built. The
	# receiver reads `rate`, `codec` and the `music_data` type from this hello.
	my $source = {
		role => 'source',
		started => 1,
		clients => {},
		hello => {
			type => 'hello',
			rate => 48000,
			codec => 'pcm',
			music_data => { type => 'audio', name => 'studio-monitor' },
		},
	};
	&music_source_client_open($c, $source, $key, 'stereo');
	unless (ref $source->{'clients'} eq 'HASH' && $source->{'clients'}->{$key}) {
		require JawnOS::Audio::Engine;
		eval { &JawnOS::Audio::Engine::audio_engine_monitor('stop') };
		$c->render(json => &studio_monitor_reply(0, 0, 'stream',
			'the controller could not accept the stream'), status => 503);
		return;
	}

	my ($stream, $sock, $pump_error) = &studio_monitor_pump_start($port, $source);
	if (defined $pump_error) {
		eval { &music_source_close($source) };
		require JawnOS::Audio::Engine;
		eval { &JawnOS::Audio::Engine::audio_engine_monitor('stop') };
		$c->render(json => &studio_monitor_reply(0, 0, 'stream', $pump_error), status => 503);
		return;
	}

	my $state = {
		controller_uuid => ($controller->{'uuid'} || ''),
		controller_key => $key,
		port => $port,
		source => $source,
		stream => $stream,
		sock => $sock,
		started => &subs::rightNow(),
		ever_up => 0,
		error => '',
	};
	$studio_monitor_stream = $state;
	&studio_monitor_watch_start($state);
	$c->render(json => &studio_monitor_reply(1, 1, 'stream', ''));
}

# POST /manager/studio/playback_capture
# Capture what the phone is playing into a file. The bridge method is fixed here
# so the executor only has to reach the path. The duration is clamped to a short
# span and the file name is the caller's own; neither is logged, and the answer
# carries only what the bridge reported.
sub action_99842 {
	my $c = shift;
	my %args;
	my $ms = $c->param('duration_ms') // '';
	$ms =~ s/^\s+|\s+$//g;
	$args{'duration_ms'} = int($ms) if $ms =~ /^\d{1,6}$/ && $ms >= 100 && $ms <= 60000;
	my $out = $c->param('out') // '';
	$out =~ s/^\s+|\s+$//g;
	$args{'out'} = $out if length $out && length($out) <= 500 && $out !~ /[\r\n]/;
	my $result = eval { &subs::device_call('audio.playback_capture', \%args, 20) };
	unless (ref $result eq 'HASH') {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, result => $result });
}

# --- vision worker routes ----------------------------------------------------
# The page's gesture and gaze loops ask the video engine's always-on vision
# worker for its status and frames; the browser camera path remains the
# fallback when the engine or its models are absent.

sub _vision_models_dir {
	my $env = $ENV{'JAWNOS_VISION_MODEL_DIR'};
	return $env if defined $env && length $env && -d $env;
	my $local = Cwd::abs_path('perl/video/vision-models');
	return $local if defined $local && length $local && -d $local;
	return '';
}

# GET /manager/vision/status
sub action_99979 {
	my $c = shift;
	require JawnOS::Video::Engine;
	my $reply = eval { &JawnOS::Video::Engine::video_engine_vision_status() };
	$reply = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
		unless ref $reply eq 'HASH';
	$c->render(json => $reply);
}

# POST /manager/vision/start
sub action_99980 {
	my $c = shift;
	require JawnOS::Video::Engine;
	my $status = eval { &JawnOS::Video::Engine::video_engine_vision_status() };
	if (ref $status eq 'HASH' && $status->{'ok'}
			&& ref $status->{'vision'} eq 'HASH' && $status->{'vision'}{'running'}) {
		$c->render(json => { %{$status}, owned => 0 });
		return;
	}
	my $models = _vision_models_dir();
	my @needed = qw(face_detector.tflite face_landmarks_detector.tflite
		hand_detector.tflite hand_landmarks_detector.tflite
		gesture_embedder.tflite canned_gesture_classifier.tflite);
	my @missing = grep { !-f File::Spec->catfile($models, $_) } @needed;
	if (!length $models || @missing) {
		$c->render(json => { ok => 0, error => 'the vision models are not installed on this machine' });
		return;
	}
	my $cameras = eval { &JawnOS::Video::Engine::video_engine_cameras() };
	my ($device, $width, $height, $fps) = ('', 640, 480, 10);
	if (ref $cameras eq 'HASH' && $cameras->{'ok'}) {
		my $active = ref $cameras->{'active'} eq 'ARRAY' ? $cameras->{'active'} : [];
		for my $capture (@$active) {
			next unless ref $capture eq 'HASH';
			my $path = $capture->{'device'} // '';
			next unless !ref $path && $path =~ m{^/dev/video\d+$};
			$device = $path;
			my $w = $capture->{'width'};
			$width = int($w) if defined $w && !ref $w && $w =~ /^\d+$/ && $w >= 64 && $w <= 7680;
			my $h = $capture->{'height'};
			$height = int($h) if defined $h && !ref $h && $h =~ /^\d+$/ && $h >= 64 && $h <= 4320;
			my $f = ref $capture->{'fps'} eq 'HASH' ? $capture->{'fps'}{'value'} : '';
			$fps = int($f) if defined $f && !ref $f && $f =~ /^\d+$/ && $f >= 1 && $f <= 60;
			last;
		}
		if (!length $device) {
			my $list = ref $cameras->{'cameras'} eq 'ARRAY' ? $cameras->{'cameras'} : [];
			for my $camera (@$list) {
				next unless ref $camera eq 'HASH';
				my $path = $camera->{'path'} // '';
				next unless !ref $path && $path =~ m{^/dev/video\d+$};
				$device = $path;
				last;
			}
		}
	}
	if (!length $device) {
		$c->render(json => { ok => 0, error => 'no camera is available for the vision worker' });
		return;
	}
	my $reply = eval {
		&JawnOS::Video::Engine::video_engine_vision_start({
			device => $device, width => $width, height => $height, fps => $fps,
		}, $models);
	};
	$reply = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
		unless ref $reply eq 'HASH';
	$reply->{'owned'} = $reply->{'ok'} ? 1 : 0;
	$c->render(json => $reply);
}

# POST /manager/vision/stop
sub action_99981 {
	my $c = shift;
	require JawnOS::Video::Engine;
	my $reply = eval { &JawnOS::Video::Engine::video_engine_vision_stop() };
	$reply = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
		unless ref $reply eq 'HASH';
	$c->render(json => $reply);
}

# GET /manager/vision/frame
sub action_99982 {
	my $c = shift;
	require JawnOS::Video::Engine;
	my $reply = eval { &JawnOS::Video::Engine::video_engine_vision_frame() };
	$reply = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
		unless ref $reply eq 'HASH';
	$c->render(json => $reply);
}

# POST /manager/vision/hold
# Keep the engine's motion-gated hand pass awake while a page trains a held
# gesture. `ms` is a bounded lease; 0 releases it at once.
sub action_99983 {
	my $c = shift;
	require JawnOS::Video::Engine;
	my $ms = $c->param('ms');
	$ms = 0 unless defined $ms && !ref $ms && $ms =~ /\A\d+\z/;
	if ($ms > 30_000) {
		$c->render(json => { ok => 0, error => 'the vision hold must be 0 to 30000 milliseconds' }, status => 400);
		return;
	}
	my $reply = eval { &JawnOS::Video::Engine::video_engine_vision_hold($ms) };
	$reply = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
		unless ref $reply eq 'HASH';
	$c->render(json => $reply);
}

1;
