package Manager;

# manager_watch: route actions moved out of Manager.pl, one sub per route so a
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

# POST /manager/watch/assign
sub action_43926 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $ip = $c->param('ip');
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	my $pre_value = $c->param('pre_value');
	my $numero = $c->param('numero');
	my $component = $c->param('component');
	my $chip_id = $c->param('chip_id');
	my $syl_count = 10;
	$syl_count = 1 unless $edt eq 'microcontroller';
	my $syl = &subs::shorthand_name($component, $syl_count);
	my $type = 'text';
	($app,$type) = &subs::typesetter($app);
	&subs::setting_setter({ app => $app, setting => 'pos', value => $type });
	my $init = &subs::setting_initializer($app,$timestamp);
	$app = $init->{'app'};
	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
	my $colour = &subs::setting_grabber({ app => $app, setting=> 'colour' });
	$colour =~ s/^#//gi;
	my @rgb = map $_ , unpack 'C*', pack 'H*', $colour;
	# A compiled prompt names what this app should do. It survives a re-assign of
	# the same app, but a different app clears it: the stored action was reviewed
	# for the old app and must not run under the new one.
	my $existing = $op_d->{$syl . $numero} || {};
	my $same_app = defined $app && defined $existing->{'app'} && $existing->{'app'} eq $app;
	$op_d->{$syl . $numero} = {
		'colour' => $colour,
		rgb => \@rgb,
		shorthand_name => &subs::shorthand_name(&subs::format_name($app)),
		app => $app,
		movement => $op_d->{$syl . $numero}->{'movement'} || 'command',
		inverted => $op_d->{$syl . $numero}->{'inverted'},
		numero => $numero,
		measure => $op_d->{$syl . $numero}->{'measure'},
		toggle => $op_d->{$syl . $numero }->{'toggle'} || 0,
		direction => $gb::embedded_components->{$component}->{'direction'},
		component => $component,
		uuid => &subs::random_string_creator(),
		name => $op_d->{$syl . $numero}->{'name'},
		media_kind => $op_d->{$syl . $numero}->{'media_kind'},
		media_machine => $op_d->{$syl . $numero}->{'media_machine'},
		( $same_app && defined $existing->{'prompt'} ? (prompt => $existing->{'prompt'}) : () ),
		( $same_app && defined $existing->{'action'} ? (action => $existing->{'action'}) : () )
	};
	if ($app eq '') {
		delete $op_d->{$syl . $numero};
	}
	my $json_od = encode_json $op_d;
	&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $json_od, subsetting => $chip_id });
	my $pia = eval { return decode_json &subs::setting_grabber({ app => $pre_value, setting => 'ia' }) } || {};
	delete $pia->{$chip_id}->{$numero};
	my $jpia = encode_json $pia;
	&subs::setting_setter({ app => $pre_value, setting => 'ia', value => $jpia });
	my $ia = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'ia'}) } || {};
	$ia->{$chip_id}->{$numero} = {
		movement =>	$op_d->{$syl . $numero}->{'movement'},
		ip => $ip,
		edt => $edt,
		pin => $numero,
		direction => $gb::embedded_components->{$component}->{'direction'},
		component => $component,
		media_kind => $op_d->{$syl . $numero}->{'media_kind'},
		media_machine => $op_d->{$syl . $numero}->{'media_machine'}
	};
	my $jia = encode_json $ia;
	&subs::setting_setter({ app => $app, setting => 'ia', value => $jia });
	my $returner = &embedded_pin_grabber({
		edt => $edt,
		numero => $numero,
		component => $component,
		chip_id => $chip_id,
		timestamp => $timestamp,
		component => $component
	});
	my $res = &now_me({ c => $c, timestamp => $timestamp, edt => $edt, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id'), keep_pairing => 1 });
	$c->render('json' => { app => $app, formatted_name => &subs::format_name($app ), html => $returner->{'html'} });
}

# POST /manager/watch/setting
sub action_43995 {
	my $c = shift;
	# A die in here used to be a 500 with an empty body: the panel paints its red
	# dot and says nothing about why. Name the fault in the reply as well as the
	# log, so the dot itself carries the reason.
	my $returner = eval {
		my $result;
		if (($c->param('setting') // '') eq 'prompt') {
			# A pin's natural-language prompt is compiled once here and stored as
			# a Guide action; the press then runs it (PinAction.pm). The panel
			# posts the sentence in `prompt`; a generic setting control posts its
			# value in `movement`, so accept either.
			my $edt = $c->param('edt');
			my $timestamp = $c->param('timestamp');
			my $numero = $c->param('numero');
			my $component = $c->param('component');
			my $chip_id = $c->param('chip_id');
			my $syl_count = 10;
			$syl_count = 1 unless $edt eq 'microcontroller';
			my $syl = &subs::shorthand_name($component, $syl_count);
			my $prompt = $c->param('prompt');
			$prompt = $c->param('movement') unless defined $prompt && length $prompt;
			$prompt = '' unless defined $prompt;

			my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
			my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
			my $entry = $op_d->{$syl . $numero} ||= {};
			my $compiled = &subs::pin_prompt_compile($prompt, app => $entry->{'app'});
			if ($compiled->{'ok'}) {
				$entry->{'prompt'} = $prompt;
				$entry->{'action'} = encode_json($compiled->{'action'});
			}
			else {
				# An empty or unclear prompt removes the compiled action so a
				# later press cannot run something the person did not review.
				delete $entry->{'prompt'};
				delete $entry->{'action'};
			}
			my $json_od = encode_json $op_d;
			&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $json_od, timestamp => $timestamp, subsetting => $chip_id });

			my $pins = &embedded_pin_grabber({
				edt => $edt,
				numero => $numero,
				component => $component,
				chip_id => $chip_id,
				timestamp => $timestamp
			});
			my $res = eval { &now_me({ c => $c, timestamp => $timestamp, edt => $edt, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id'), keep_pairing => 1 }) };
			$log->error('Now Me after prompt: ' . ($@ =~ s/\s+/ /gr)) if $@;

			$result = { html => $pins->{'html'}, prompt => $prompt };
			if ($compiled->{'ok'}) {
				$result->{'ok'} = 1;
				$result->{'action'} = $compiled->{'action'};
				$result->{'source'} = $compiled->{'source'};
			}
			else {
				$result->{'ok'} = 0;
				$result->{'error'} = $compiled->{'error'};
				$result->{'detail'} = $compiled->{'detail'}
					if defined $compiled->{'detail'};
			}
		}
		elsif (($c->param('setting') // '') eq 'calibration') {
			# A pot's calibration: one full turn mapped onto the value range the
			# app means. The pin's own blob wins over the app measure, read the same
			# way by Embedded2::pot_scale. The panel posts `calibration=<JSON>`; an
			# empty blob clears it.
			my $edt = $c->param('edt');
			my $timestamp = $c->param('timestamp');
			my $numero = $c->param('numero');
			my $component = $c->param('component');
			my $chip_id = $c->param('chip_id');
			my $syl_count = 10;
			$syl_count = 1 unless $edt eq 'microcontroller';
			my $syl = &subs::shorthand_name($component, $syl_count);

			my $blob = $c->param('calibration');
			$blob = '' unless defined $blob;
			my $cal = {};
			my $error;
			if (length $blob) {
				$cal = eval { decode_json $blob };
				if ($@ || ref $cal ne 'HASH') {
					$cal = {};
					$error = 'calibration must be a JSON object';
				}
			}

			# Every bound is a decimal number, the ranges must climb, and a step,
			# when given, must advance. Empty fields are treated as absent.
			my $number = qr/\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)\s*\z/;
			unless ($error) {
				for my $key (qw(raw_min raw_max value_min value_max step)) {
					next unless exists $cal->{$key};
					if (!defined $cal->{$key} || $cal->{$key} eq '') {
						delete $cal->{$key};
						next;
					}
					unless ("$cal->{$key}" =~ $number) {
						$error = "$key must be a number";
						last;
					}
					$cal->{$key} = 0 + $cal->{$key};
				}
			}
			if (!$error && exists $cal->{'raw_min'} && exists $cal->{'raw_max'}
				&& !($cal->{'raw_min'} < $cal->{'raw_max'})) {
				$error = 'raw_min must be less than raw_max';
			}
			if (!$error && exists $cal->{'value_min'} && exists $cal->{'value_max'}
				&& !($cal->{'value_min'} < $cal->{'value_max'})) {
				$error = 'value_min must be less than value_max';
			}
			if (!$error && exists $cal->{'step'} && !($cal->{'step'} > 0)) {
				$error = 'step must be greater than zero';
			}

			unless ($error) {
				my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
				my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
				my $entry = $op_d->{$syl . $numero} ||= {};
				if (%$cal) {
					$entry->{'calibration'} = $cal;
				}
				else {
					delete $entry->{'calibration'};
				}
				my $json_od = encode_json $op_d;
				&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $json_od, timestamp => $timestamp, subsetting => $chip_id });
			}

			my $pins = &embedded_pin_grabber({
				edt => $edt,
				numero => $numero,
				component => $component,
				chip_id => $chip_id,
				timestamp => $timestamp
			});
			my $res = eval { &now_me({ c => $c, timestamp => $timestamp, edt => $edt, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id'), keep_pairing => 1 }) };
			$log->error('Now Me after calibration: ' . ($@ =~ s/\s+/ /gr)) if $@;

			$result = { html => $pins->{'html'}, calibration => $cal };
			if ($error) {
				$result->{'ok'} = 0;
				$result->{'error'} = $error;
			}
			else {
				$result->{'ok'} = 1;
			}
		}
		else {
			$result = &watch_setting_save($c);
		}
		$result;
	};
	if ($@) {
		my $reason = $@;
		$reason =~ s/\s+/ /g;
		$log->error('watch setting ' . ($c->param('setting') || '?')
			. ' for ' . ($c->param('edt') || '?') . '/' . ($c->param('chip_id') || '?')
			. ' failed: ' . $reason);
		return $c->render(json => { ok => 0, error => $reason }, status => 500);
	}
	$c->render(json => $returner );
}

# GET /manager/watch/diagram
sub action_44078 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $diagrams = eval { return decode_json &subs::setting_grabber({ app => 'embedded', setting => 'diagrams' }) } || [];
	@{$diagrams} = grep { $_->{'uuid'} eq $uuid } @{$diagrams};
	my $diagram = $diagrams->[0];

	my $op_d = eval { return decode_json &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id }) } || {};
	my $returner = { uuid => $uuid, diagram => $diagram };
	$returner->{'html'} = $c->render_to_string(
		template => 'embedded/diagram',
		d => $diagram,
		op_d => $op_d
	);
	$c->render(json => $returner);
}

# POST /manager/watch/diagram
sub action_44096 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp');
	my $diagram = eval { return decode_json $c->param('diagram') } || {};
	my $op_d = eval { return decode_json &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id }) } || {};

	my $diagrams = eval { return decode_json &subs::setting_grabber({ app => 'embedded', setting => 'diagrams'}) } || [];
	my $returner = { diagram => $diagram };
	foreach my $d ( @{$diagrams} ) {
		if ($d->{'uuid'} eq $diagram->{'file'}->{'uuid'}) {
			$d->{'components'} = $diagram->{'components'};
		}
	}
	my $jdiagrams = encode_json $diagrams;
	&subs::setting_setter({ app => 'embedded', setting => 'diagrams', value => $jdiagrams });
	$returner->{'diagrams'} = $diagrams;
	$c->render(json => $returner);
}

# POST /manager/watch/measure
sub action_44117 {
	my $c = shift;
	my $edt = $c->param('edt');
	my $component = $c->param('component');
	my $numero = $c->param('numero');
	my $syl_count = 10;
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	$syl_count = 1 unless $edt eq 'microcontroller';
	my $syl = &subs::shorthand_name($component, $syl_count);
	my $measure = $c->param('measure');

	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $op_d = eval { return decode_json $od } || {};

	$op_d->{$syl . $numero}->{'measure'} = $measure;
	my $app = $op_d->{$syl . $numero}->{'app'};
	my $jopd = encode_json $op_d;
	&subs::setting_setter({ app => $edt, setting => 'operator_door', subsetting => $chip_id, value => $jopd });
	my $jia = &subs::setting_grabber({ app => $app, setting => 'ia' });
	if ($app) {
		my $ia = ($jia && (eval { return decode_json $jia })) ? decode_json $jia : {};
		my $entry = &ia_entry_ensure($ia, $chip_id, $numero, $edt, $op_d, $syl, $component);
		$entry->{'measure'} = $measure;
		$jia = encode_json $ia;
		&subs::setting_setter({ app => $app, setting => 'ia', value => $jia });
	}
	my $returner = &embedded_pin_grabber({
		edt => $edt,
		numero => $numero,
		component => $component,
		chip_id => $chip_id,
		timestamp => $timestamp
	});
	$c->render(json => $returner);
}


1;
