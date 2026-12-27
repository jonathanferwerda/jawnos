package Manager;

# manager_configure4: route actions moved out of Manager.pl, one sub per route so a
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

# POST /manager/configure/packaging/save
sub action_17823 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $name = $c->param('name');
	my $value = $c->param('value');
	my $uuid = $c->param('uuid');
	my $packaging = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'packaging' }) } || {};
	$packaging->{$uuid}->{$name} = $value;
	my $jpack = encode_json $packaging;
	&subs::setting_setter({ app => $app, value => $jpack, setting => 'packaging' });

	my $html = $c->render_to_string(
		template => 'configure/packaging',
		settings => { app_packaging => $packaging }
	);
	$c->render(json => { packaging => $packaging, html => $html });

}

# The Guide fills the packaging in: given an item it names how the thing is sold
# (a six-pack, a case of 24), so nobody types every pack by hand. The set packs
# are merged, not replaced, so anything already entered stays.
# POST /manager/configure/packaging/suggest
sub action_17845 {
	my $c = shift;
	my $app = $c->param('app');
	my $packaging = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'packaging' }) } || {};
	my $settings = &subs::settings_grabber({ app => $app });
	my $unit = $settings->{'unit'} || '';
	my $ask = [
		{ role => 'system', content => 'You know how shop goods are packaged in Canada. Answer with strict JSON only.' },
		{ role => 'user', content => 'The item is "' . &subs::format_name($app) . '"' . ($unit ? ' sold in ' . $unit : '') . '.'
			. ' List the ways it is normally bought as packages, most common first, up to 3.'
			. ' Return ONLY JSON: {"packages":[{"name":"6-pack","quantity":6},{"name":"case of 24","quantity":24}]}.'
			. ' quantity is how many of the item one package holds; if it is sold only singly, return {"name":"single","quantity":1}.' },
	];
	&subs::render_in_subprocess($c, sub {
		my ($text) = &subs::ai_chat_role('chatbot_model', $ask);
		return { text => $text };
	}, sub {
		my ($c, $r) = @_;
		my ($json) = ((($r && $r->{'text'}) || '') =~ /(\{.*\})/s);
		my $out = eval { return decode_json $json } || {};
		my $added = 0;
		foreach my $p ( @{ $out->{'packages'} || [] } ) {
			next unless ref $p eq 'HASH' && ($p->{'name'} || '') ne '';
			my $uuid = &subs::random_string_creator(20);
			$packaging->{$uuid} = { uuid => $uuid, name => $p->{'name'}, quantity => ($p->{'quantity'} || 1) };
			$added++;
		}
		&subs::setting_setter({ app => $app, setting => 'packaging', value => encode_json($packaging) }) if $added;
		my $html = $c->render_to_string(
			template => 'configure/packaging',
			settings => { app_packaging => $packaging }
		);
		$c->render(json => { html => $html, added => $added });
	});
}

# POST /manager/configure/packaging/delete
sub action_17880 {
	my $c = shift;
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $packaging = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'packaging' }) } || {};
	delete $packaging->{$uuid};
	my $jpack = encode_json $packaging;
	&subs::setting_setter({ app => $app, value => $jpack, setting => 'packaging' });
	my $html = $c->render_to_string(
		template => 'configure/packaging',
		settings => { app_packaging => $packaging }
	);
	$c->render(json => { packaging => $packaging, html => $html });
}

# POST /manager/configure/colour_update
sub action_18883 {
	my $c = shift;
	# The theme stopped repainting appointments on its own, so this is the
	# deliberate version of it, per device: colours that are no longer part of the
	# theme get a stable theme colour for that app, the rest are left alone.
	my $device = $c->param('device') || &subs::device_setter();
	my $rows = &subs::db_query('select distinct app, value from settings where setting = ? and device = ?', 'colour', $device)->hashes;
	my $updated = 0;
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'};
		next unless $app;
		next if grep { lc($_) eq lc($app) } @gb::protected;
		my $colour = &subs::theme_colour_grabber({ app => $app, existing => $row->{'value'}, device => $device });
		$updated++ if defined $colour && lc($colour) ne lc($row->{'value'} || '');
	}
	# the desk top and the stored clothesline both paint from caches, so rebuild them
	# the same way a single colour change does before telling the browsers to redraw
	&subs::hang_to_dry() if $updated;
	&Websocket::send('server', { console => &Websocket::console_command('calculator')}) if $updated;
	$c->render(json => { updated => $updated, device => $device });
}

# GET /manager/configure/appointment_list
sub action_18904 {
	my $c = shift;
	my ($db,$database,$sql) = &subs::database_grabber();
	# Every app that has a visibility or kind row, not only the visible ones: an
	# app turned off must still be listed so the dropdown can turn it back on.
	my $results = &subs::db_query("select distinct app from settings where setting in ('visible','pos','mab') and app is not null and app != '' and substr(app,1,2) <> '__' order by app")->hashes;
	my $appointments = $results;
	foreach my $a (@{$appointments}) {
		$a->{'app'} = &subs::unformat_name($a->{'app'});
		$a->{'formatted_name'} = &subs::format_name($a->{'app'});
	}
	$c->render(
		template => 'configure/appointment_lister',
		appts => $appointments,
		timestamp => &subs::rightNow()
	);
}

# POST /manager/configure/appointment_activity
# Save one app's activity / Health Connect rules. The normalizer is the gate:
# unknown keys and controls are dropped, minutes are clamped, and only sleep
# may name Health Connect as its source.
sub action_18905 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	return $c->render(json => { ok => 0, error => 'app required' })
		unless defined $app && length $app;
	my $cfg = &subs::activity_appointment_normalize($c->param('activity'));
	&subs::setting_setter({ app => $app, setting => 'activity', value => encode_json($cfg) });
	# Asking for an activity is asking the phone to watch for it. The app's
	# start reports the missing permission instead of pretending it is running.
	my $activity_start;
	if (grep { $cfg->{$_} } qw(walking running cycling driving still)) {
		$activity_start = &subs::device_call('activity.start', {}, 4);
	}
	$c->render(json => { ok => 1, app => $app, activity => $cfg,
		activity_start => $activity_start });
}

# GET /manager/configure/appointment_display
sub action_18921 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $appts = &log_reader({ app => $app, view => 'appointment_display' });
	my $abilities = $gb::abilities;
	my $setting = eval { return decode_json $c->param('setting') } || [];
	if (scalar @{$setting} > 0) {
		$abilities = {};
		foreach my $s ( @{$setting} ) {
			$abilities->{$s} = $gb::abilities->{$s} if $gb::abilities->{$s};
		}
	}
	my $config_window = $c->param('config');
	my $preferred_appts = {};

	my $measures = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
	foreach my $m ( keys %{$measures} ) {

	}
	$appts->{$app}->{'setting'}->{'measures'} = join ',', keys %{$measures};
	$appts->{$app}->{'setting'}->{'app_measures'} = $measures;

	my $packaging = eval { return decode_json $appts->{$app}->{'setting'}->{'packaging'} } || {};
	$appts->{$app}->{'setting'}->{'app_packaging'} = $packaging;
	$appts->{$app}->{'setting'}->{'packaging'} = join ',', map { $_ = $packaging->{$_}->{'name'} } keys %{$packaging};

	my $home_plate = eval { return decode_json $appts->{$app}->{'setting'}->{'home_plate'} } || {};
	$appts->{$app}->{'setting'}->{'app_home_plate'} = $home_plate;
	$appts->{$app}->{'setting'}->{'home_plate'} = $home_plate->{'latitude'} . ' ' . $home_plate->{'longitude'};


	foreach my $k (keys %{$appts}) {
		if ($k =~ /^__/) {
			next;
		}
		else {
			$preferred_appts->{$k} = $appts->{$k}
		}
	}
	$c->render(
		template => 'configure/appointment_list',
		appts => $preferred_appts,
		'pos' => $gb::pos,
		'abilities' => $abilities,
		config_window => $config_window,
		app_themes => &subs::app_theme_map(),
		timestamp => &subs::rightNow()
	);
}

# POST /manager/configure/permissions
sub action_18970 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my ($av_data);
	if ($c->param('avData')) {
		$av_data = decode_json($c->param('avData'));
	}
	my $constraints = $c->param('constraints');
	foreach my $av (@{$av_data}) {
		if ($av->{'kind'} eq 'audioinput') {
			$av->{'icon'} = 'microphone';
		}
		elsif ($av->{'kind'} eq 'videoinput') {
			$av->{'icon'} = 'monitor';
		}
		elsif ($av->{'kind'} eq 'audiooutput') {
			$av->{'icon'} = 'speaker';
		}
	}
	# On the phone the browser prompts are not the whole story: the device
	# utilities need Android runtime permissions too, so also open the app's own
	# grant-all screen, which requests them in the app's own name (M2: it used to
	# live in the API app). The screen is not exported; the app's wake receiver
	# opens it.
	if (&subs::device_setter() eq 'mobile') {
		# A broadcast, not `am start`: Android refuses an activity start from the
		# tree's own shell child (the tool reports the shell's package, not ours),
		# while the app's exported wake receiver opens the screen in-process. M4.
		my $component = &subs::app_component('JawnWakeReceiver');
		my $action = &subs::app_action('JAWN_PERMISSIONS');
		system('/system/bin/am', 'broadcast', '-a', $action, '-n', $component);
	}
	$c->render(json => { av_data => $av_data, constraints => $constraints });
}

# GET /manager/configure
sub action_19004 {
	my $c = shift;
	# Citizen-only. The hook already refuses a lower tier; this is the second
	# lock so a future change to the hook cannot reopen the settings desk.
	unless (($c->session('privilege') || '') eq 'citizen') {
		return $c->render(template => 'guest_layouts/denial', layout => undef,
			message => '... access denied.', status => 403);
	}
	my $timestamp = $c->param('timestamp');
	my ($db,$database,$sql) = &subs::database_grabber();

	my $browser_tab = $c->param('browser_tab');
	my $browser_tab_id = $c->param('browser_tab_id');

	my $web_query = &subs::db_query('select * from websockets where browser_tab_id = ?',$browser_tab_id);
	my $websockets = $web_query->hashes;
	my $pseudonyms = &pseudonym_maker('config','');

	my $content = $c->render_to_string(
		template => 'configure/configure',
		config => &subs::config_reader(),
		device => $device,
		websockets => $websockets,
		pseudonyms => $pseudonyms,
	);
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'configure', title => 'Configure', contents => $content },$timestamp);
	$c->render(text => $contents);
}

# POST /manager/configure
sub action_19033 {
	my $c = shift;
	# This writes any setting, so it carries its own citizen check: the route
	# must not depend on the hook alone.
	unless (($c->session('privilege') || '') eq 'citizen') {
		return $c->render(status => 403, json => { ok => 0, error => 'citizen only' });
	}
	my $app = $c->param('app');
#	&subs::cache_delete({ app => $app });
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $timestamp = $c->param('timestamp');
	my $source = $c->param('source');
	# A warranty is always ahead of the records it covers. The field accepts
	# either sign ("10y", "-10y") and a written date; store the canonical
	# negative offset so every reader of the setting agrees it is in the
	# future, and refuse a date that has already passed so it cannot expire the
	# app's history the moment it is saved.
	if ($setting eq 'warranty') {
		my $canonical = &subs::warranty_setting_normalize($value, &subs::rightNow());
		if (!defined $canonical) {
			$c->render(json => { ok => 0, error => 'warranty_not_ahead' });
			return;
		}
		$value = $canonical;
	}
	# a destructive rename plans its history drops before the rows are relabelled,
	# then tombstones them under the unified name once the rename has run
	my $history_plan;
	my $renamed_to;
	if ($setting eq 'measures') {
		$setting = 'app_measures';
		my $measures = eval { decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};
		my @potentials = split ',', $value;

		foreach my $p ( @potentials ) {
			unless ($measures->{$p}) {
				$measures->{$p} = 0;
			}
		}
		foreach my $m ( keys %{$measures} ) {
			unless ( grep { $_ eq $m } @potentials ) {
				delete $measures->{$m};
			}
		}

		$value = encode_json $measures;
	}
	if ((grep { $setting eq $_ } qw/ollama_key cloudflare_token openai_key anthropic_key xai_key google_key mistral_key cohere_key groq_key openrouter_key deepseek_key opencode_key alibaba_key alibaba_subscription_key/) || $setting =~ /^custom_[a-z0-9_]+_key$/) {
		# Never log the key: these two lines used to write the plaintext and then
		# its ciphertext into ~/manager.log on every save.
		$value = &subs::note_encrypter(&subs::suds_grabber(), $value);
	}
	# a rename into a name the house already knows is a merge: the two apps'
	# settings meet on one row each, so the panel picks which value wins per
	# setting (and which merge naturally) before the rename runs. A conflict is
	# only something to choose, though: two apps that share no setting simply join,
	# and reporting a conflict over an empty list left the panel's own button
	# re-asking forever - a rename that visibly did nothing at all.
	if ($setting eq 'name_change') {
		my $new_app = &subs::unformat_name($value);
		$renamed_to = $new_app;
		my $choices = eval { return decode_json $c->param('choices') } || {};
		my $appt_policy = $c->param('appt_policy') || '';
		my $target = &subs::db_query('select 1 from settings where app = ? limit 1', $new_app)->hashes->[0];
		my $target_appts = &subs::db_query('select 1 from appointments where app = ? limit 1', $new_app)->hashes->[0];
		my $pairs = &subs::name_change_pairs($app, $new_app);
		# the panel is also worth showing when only the history overlaps: it is
		# where the per-side summary and the history policy live
		if (($target || $target_appts) && !scalar keys %{$choices} && !$appt_policy && (scalar @{$pairs} || $target_appts)) {
			my $history = &subs::name_change_history($app, $new_app);
			$c->render(json => { conflict => 1, app => $app, new => $new_app, pairs => $pairs, appointments => $history });
			return;
		}
		if ($appt_policy && $appt_policy ne 'keep_all' && $appt_policy ne 'flag') {
			$history_plan = &subs::name_change_history_plan($app, $new_app, $appt_policy);
			if ($history_plan && $history_plan->{'count'}) {
				# a destructive history policy is the one write worth a fresh snapshot
				my $fresh = eval { &subs::records_backup_ensure_fresh(600000) };
				&subs::log_writer('name merge backup ' . (($fresh && $fresh->{'fresh'}) ? ($fresh->{'path'} || 'fresh') : 'FAILED')
					. ' before ' . $app . ' -> ' . $new_app . ' policy=' . $appt_policy);
			}
		}
		&subs::name_change_apply($app, $new_app, $choices) if scalar keys %{$choices};
	}
	my $setting_data = { app => $app, setting => $setting, value => $value, timestamp => $timestamp, source => 'panel' };
	if ($setting eq 'ai_custom_endpoints') {
		my $clean = &subs::ai_custom_endpoints_clean($value, 1);
		unless ($clean->{'ok'}) {
			$c->render(json => { ok => 0, error => $clean->{'error'} || 'the endpoint list is not valid' });
			return;
		}
		my @cfg = map {
			{ name => $_->{'name'}, label => $_->{'label'}, base_url => $_->{'base_url'}, models => $_->{'models'} }
		} @{ $clean->{'endpoints'} || [] };
		$value = encode_json(\@cfg);
		$setting_data->{'app'} = 'mail';
		$setting_data->{'value'} = $value;
		# The endpoint list and its keys are one answer for the house, so the
		# phone sees the endpoint added on the laptop.
		$setting_data->{'device'} = 'all';
		my $suds = &subs::suds_grabber();
		foreach my $key_setting ( sort keys %{ $clean->{'keys'} || {} } ) {
			my $raw = $clean->{'keys'}{$key_setting};
			next unless defined $raw && length $raw;
			my $enc = &subs::note_encrypter($suds, $raw);
			&subs::setting_setter({ app => 'mail', setting => $key_setting, value => $enc, source => 'panel', device => 'all' });
		}
		&subs::setting_setter($setting_data);
		$c->render(json => { ok => 1, endpoints => \@cfg });
		return;
	}
	# an appointment type's theme and its warranty are properties of the type, not
	# of the machine that happened to set them, and the Silence box is one answer
	# for the whole house: keep each on the house-wide row. The same list is what
	# log_reader reads back for the panel, so a save and its reload agree.
	$setting_data->{'device'} = 'all' if &subs::house_app_setting($setting);
	$setting_data->{'value'} = &subs::relationship_normalize($setting_data->{'value'}) if $setting eq 'relationship';
	&subs::setting_setter($setting_data);
	if (($source || '') eq 'people' || ($source || '') eq 'notifications') {
		$c->render(json => { ok => 1, app => $app, setting => $setting, value => $setting_data->{'value'} });
		return;
	}
	# the rename has relabelled the surviving rows, so a planned drop can now be
	# tombstoned under the name every peer will be using
	&subs::name_change_history_apply_plan($renamed_to, $history_plan) if $history_plan && $renamed_to;
	# The rename has moved every row to the new name. Re-rendering the old one
	# here would make setting_initializer re-create it with default settings - a
	# phantom app, which then made renaming back fail as "exists".
	$c->param('app' => $renamed_to) if $renamed_to && $renamed_to ne $c->param('app');
	# changing the theme of an app that is running re-paints the desktop now
	&subs::appointment_theme_push() if $setting eq 'theme';
	# A warranty answers as JSON with the canonical value the server stored, so
	# the panel can show "-10y" for "10y" in place (and keep the light-green
	# edge on the field) instead of redrawing the card around it. Answer before
	# the redraw below: the value is already written, and a failure building
	# the card must not turn a saved warranty into a silent no-op.
	if ($setting eq 'warranty') {
		&Websocket::send($app, { console => &Websocket::console_command('setAppointmentAttr', $app, $setting, $value)});
		$c->render(json => { ok => 1, app => $app, setting => $setting, value => $value });
		return;
	}
	undef @appointments;
	my $appts = &log_reader({ app => $c->param('app'), view => 'appointment_display' });
	my $measures = eval { decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
	$appts->{$app}->{'setting'}->{'measures'} = join ',', keys %{$measures};
	$appts->{$app}->{'setting'}->{'app_measures'} = $measures;

	my $packaging = eval { decode_json $appts->{$app}->{'setting'}->{'packaging'} } || {};
	$appts->{$app}->{'setting'}->{'app_packaging'} = $packaging;
	$appts->{$app}->{'setting'}->{'packaging'} = join ',', map { $_ = $packaging->{$_}->{'name'} } keys %{$packaging};

	my $home_plate = eval { return decode_json $appts->{$app}->{'setting'}->{'home_plate'} } || {};
	$appts->{$app}->{'setting'}->{'app_home_plate'} = $home_plate;
	$appts->{$app}->{'setting'}->{'home_plate'} = $home_plate->{'latitude'} . ' ' . $home_plate->{'longitude'};

	if ($setting eq 'enc' && $value eq 'on') {
		&subs::file_encrypter({ app => $app });
	}
	elsif ($setting eq 'enc' && $value eq 'off') {
		&subs::file_decrypter({ app => $app });
	}



	my $preferred_appts = {};
	foreach my $k (keys %{$appts}) {
		if ($k =~ /^__/) {
			next;
		}
		else {
			$preferred_appts->{$k} = $appts->{$k}
		}
	}
	if ($setting eq 'navigation') {
		$value = &subs::time_abbrev_translator($value, $timestamp);
	}

	&Websocket::send($app, { console => &Websocket::console_command('setAppointmentAttr', $app, $setting, $value)});
	if ($source eq 'panel') {

		my $window = &centre_view_grabber({ c => $c, app => $c->param('app'), timestamp => $timestamp, cached => 'no' });
		$c->render(text => $window);

	}
	else {
		$c->render(
			template => 'configure/appointment_list',
			appts => $preferred_appts,
			abilities => $gb::abilities,
			app_themes => &subs::app_theme_map(),
			timestamp => &subs::rightNow()
		);
	}
}

# The Sys panel is loaded with the whole browser localStorage in the request. As a
# GET that rode the query string, which the manager caps at MOJO_MAX_LINE_SIZE
# (64k) - once localStorage grew past it the request was answered by the Gate page
# and injected into the panel, so Sys "would not load". Accept POST too so the
# panel can send that payload in the body.
# ANY /manager/configure/system_list
sub action_19179 {
	my $c = shift;
	my $local_storage = eval { return decode_json $c->param('local_storage') } || {};
	my $settings = { };
	my ($db,$database,$sql) = &subs::database_grabber();
	foreach my $dt ( @gb::device_types ) {
		$settings->{$dt} = &subs::settings_grabber({ app => '__president', device => $dt });
	}
	# The tables come from the metadata table, not the sqlite3 binary, on every
	# load of the system settings page. A table the database cannot read is a row
	# marked unreadable, not a 500 for the whole panel.
	my $stats = &subs::database_table_stats();
	push @{$stats}, { formatted_table => 'Downloads', table => 'download', count => &subs::setting_grabber({ app => '__president', setting => 'download_count' }) || 0 };

	my $evaluation = &subs::cache_get({ app => '__president', context => 'evaluation' }) || {};

	my $last_restart = -e $duty_file ? read_file($duty_file) : &subs::rightNow();
	$last_restart =~ s/\s+$// if defined $last_restart;

	$settings->{$device}->{'stats'} = $stats;
	$c->render(
		template => '/configure/system_setting_list',
		stats => $stats,
		local_storage => $local_storage,
		evaluation => $evaluation,
		ai_house => &subs::ai_house_report(),
		where_stats => &subs::where_lookup_stats(substr(&subs::ai_spend_minute_key(), 0, 10)),
		where_audit => &subs::where_audit_report(),
		where_audit_enabled => &subs::where_audit_enabled(),
		where_audit_cadence => &subs::where_audit_cadence(),
		where_audit_next => &subs::where_audit_next(),
		jawncode_tick_enabled => &subs::jawncode_tick_enabled(),
		jawncode_tick_cadence => &subs::jawncode_tick_cadence(),
		jawncode_tick_next => &subs::jawncode_tick_next(),
		guide_audit => &subs::guide_audit_report(),
		guide_audit_enabled => &subs::guide_audit_enabled(),
		guide_audit_cadence => &subs::guide_audit_cadence(),
		guide_audit_next => &subs::guide_audit_next(),
		pen_answer_cache => &subs::pen_answer_cache_stats(),
		persona_audit => &subs::persona_audit_report(),
		persona_audit_enabled => &subs::persona_audit_enabled(),
		persona_audit_cadence => &subs::persona_audit_cadence(),
		persona_audit_next => &subs::persona_audit_next(),
		refresh_rate => &subs::refresh_rate_report(),
		refresh_rate_enabled => &subs::refresh_rate_enabled(),
		refresh_rate_cadence => &subs::refresh_rate_cadence(),
		refresh_rate_next => &subs::refresh_rate_next(),
		coding_tools_audit => &subs::coding_tools_audit_report(),
		coding_tools_audit_enabled => &subs::coding_tools_audit_enabled(),
		coding_tools_audit_cadence => &subs::coding_tools_audit_cadence(),
		coding_tools_audit_next => &subs::coding_tools_audit_next(),
		semantic_index => &subs::semantic_index_report(),
		semantic_index_running => &subs::semantic_index_running(),
		semantic_index_requested => &subs::semantic_index_requested_peek(),
		semantic_index_enabled => &subs::semantic_index_enabled(),
		semantic_index_cadence => &subs::semantic_index_cadence(),
		semantic_index_next => &subs::semantic_index_next(),
		semantic_index_batch => &subs::semantic_index_batch(),
		semantic_index_timeout => &subs::semantic_index_timeout(),
		engines => &subs::engine_status_report(),
		settings => $settings,
		last_restart => $last_restart,
		device => $device
	);
}

# POST /manager/configure/sys_setting
sub action_19216 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $setting = &subs::unformat_name($c->param('setting'));
	my $value = $c->param('value');
	$value = &subs::secret_seal($value) if $setting =~ /^map_key_/;
	my $device = &subs::unformat_name($c->param('device'));
	# A worker range is two settings that must stay ordered. Let the domain
	# helper clamp the count and move the other side when it has to, instead of
	# storing a minimum above a maximum nobody can see.
	if ($setting =~ /^worker_([a-z0-9_]+)_(min|max)$/) {
		my $saved = &subs::worker_pool_setting_save({
			pool => $1, kind => $2, value => $value, device => $device,
		});
		$c->render(json => $saved);
		return;
	}
	my $set = &subs::setting_setter({ app => '__president', setting => $setting, value => $value, device => $device });
	$c->render(json => $set);
}

# POST /manager/configure/system_monitor
sub action_19225 {
	my $c = shift;
	my $all_params = $c->req->query_params;
	my $data;
	for (my $n = 0; $n < scalar @{$all_params->{'pairs'}} - 1; $n++) {

		$data->{$all_params->{'pairs'}->[$n]} = $all_params->{'pairs'}->[$n + 1];
		$n++;
	}
	$c->render(json => {});
}

# GET /manager/configure/utility_controller
sub action_19236 {
	my $c = shift;
	my $html = $c->render_to_string(
		template => 'configure/utility_controller',
	);

	$c->render(json => { html => $html });

}

# POST /manager/configure/utility_controller/save
sub action_19245 {
	my $c = shift;
	my $device = $c->param('device'); $device =~ s/^\s+|\s+$//g;
	my $control = $c->param('control');
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $real_device = &subs::device_setter();
	my $signatorial = &subs::signatorial_designer();

	# Write the row that was edited and stamp its own last_change. The runtime reads
	# only the signatorial key, so a device-type post (a stale page, or the old
	# device tab) must not create or change a device row: fold it onto our
	# signatorial when it is this machine's own device type, and ignore it otherwise.
	# This is what stopped a device-type row from reading a job off while the
	# signatorial row - the one that runs - stayed untouched.
	my $target = $device;
	if (grep { $_ eq $device } @gb::device_types) {
		$target = ($device eq $real_device) ? $signatorial : '';
	}
	my $saved = (defined $target && length $target)
		? &subs::utility_control_apply({
			device      => $target,
			control     => $control,
			setting     => $setting,
			value       => $value,
			change_time => $c->param('change_time'),
		})
		: { ok => 0, error => 'unknown device' };

	# Name every utility save in the log, with the row key it came from - a job
	# being read off with nobody touching it has to be traceable to the page (or
	# machine) that posted the value.
	&subs::log_writer('utility save: sig=' . substr($signatorial, 0, 8) . ' device=' . ($device // '') . ' real=' . $real_device . ' ' . ($control // '') . '.' . ($setting // '') . '=' . (defined $value ? $value : 'undef'));

	# Hand it on now, as a pool change does. The blob is kept out of the settings
	# digest, so a switch or an interval set for another machine would otherwise
	# wait for whatever next pulls a snapshot and carries the merge. The origin
	# broadcasts once; a receiver keeps the relay_id and the peer door never
	# forwards it again.
	my $relay_id = $c->param('relay_id') || '';
	unless (!$saved->{'ok'} || length $relay_id || ($c->param('remoted') || '') eq 'yes') {
		my $self = $signatorial || '';
		$relay_id = &subs::random_string_creator(30);
		eval { &subs::relay_fresh($relay_id) };
		my %relay = (
			signatorial => $self,
			device => $target,
			control => $control,
			setting => $setting,
			value => $saved->{'value'},
			change_time => $saved->{'change_time'},
			dissemination => 'yes',
			source_signatorial => $self,
			relay_from => $self,
			relay_id => $relay_id,
		);
		eval { &subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&subs::remote_relay_request($c, {
				override => 'manual',
				url => '/manager/configure/utility_controller/peer',
				type => 'post',
				dissemination => 'yes',
				params => \%relay,
			});
		}, { name => 'utility control relay' }); };
	}

	my $html = $c->render_to_string(
		template => 'configure/utility_controller',
	);
	$c->render(json => { html => $html, saved => $saved });
}

# POST /manager/configure/utility_pools/save
sub action_19305 {
	my $c = shift;
	# The pool editor sends its whole state: the pools in the person's order and
	# the pool each job sits in (an empty id means the regular list), plus the
	# machine whose card is open. Saving the whole thing keeps drag-and-drop, add,
	# remove and rename to one route.
	my $device = $c->param('device') // ''; $device =~ s/^\s+|\s+$//g;
	# The bar names a machine by its signatorial; a request that names nothing (a
	# page from before the bar) keeps the old meaning and edits this machine's row.
	$device = &subs::signatorial_designer() unless $device =~ /^[0-9a-f]{32}$/i;
	my $pools = eval { decode_json($c->param('pools') // '[]') };
	$pools = [] unless ref $pools eq 'ARRAY';
	my $members = eval { decode_json($c->param('members') // '{}') };
	$members = {} unless ref $members eq 'HASH';

	my $saved = &subs::utility_pools_apply({
		device      => $device,
		pools       => $pools,
		members     => $members,
		change_time => $c->param('change_time'),
	});
	&subs::log_writer('utility pools: ' . scalar(@{ $saved->{'pools'} || [] }) . ' pool(s), ' . ($saved->{'moved'} || 0)
		. ' job(s) placed for ' . substr($device, 0, 8));

	# Hand it on now. A change made for another machine is useless in this
	# machine's copy alone, and the sync pass carries the blob only when something
	# else happens to pull the settings table - so the machine that owns the card
	# would not see it for minutes. The origin broadcasts once; a receiver keeps
	# the relay_id and the peer door below never forwards it again.
	my $relay_id = $c->param('relay_id') || '';
	unless (length $relay_id || ($c->param('remoted') || '') eq 'yes') {
		my $self = &subs::signatorial_designer() || '';
		$relay_id = &subs::random_string_creator(30);
		eval { &subs::relay_fresh($relay_id) };
		my $pools_json = encode_json($saved->{'pools'} || []);
		my $members_json = encode_json($members);
		my $change_time = $saved->{'change_time'};
		my $target = $device;
		eval { &subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&subs::remote_relay_request($c, {
				override => 'manual',
				url => '/manager/configure/utility_controller/peer',
				type => 'post',
				dissemination => 'yes',
				params => {
					signatorial => $self,
					device => $target,
					pools => $pools_json,
					members => $members_json,
					change_time => $change_time,
					dissemination => 'yes',
					source_signatorial => $self,
					relay_from => $self,
					relay_id => $relay_id,
				},
			});
		}, { name => 'utility pools relay' }); };
	}

	my $html = $c->render_to_string(template => 'configure/utility_controller');
	$c->render(json => { html => $html, pools => $saved->{'pools'} });
}

# POST /manager/configure/utility_controller/peer
#
# The peer door for a utility schedule another machine set. The house keeps every
# machine's jobs in one blob keyed by signatorial, and a change made for a peer
# used to wait for the next sync pass to reach it. The panel relays it here
# instead: the caller is a pinned house machine, the blob key travels with the
# change, and the sender's stamp is kept so a later edit still wins the per-key
# merge. Two shapes arrive - a whole pool set (pools/members) and one switch or
# interval (control/setting/value) - and both land through the same appliers the
# machine's own page uses.
sub action_19422 {
	my $c = shift;
	my $signatorial = $c->param('signatorial') || ''; $signatorial =~ s/^\s+|\s+$//g;
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		return $c->rendered(403);
	}
	my $device = $c->param('device') || '';
	my $control = $c->param('control') || '';
	my $setting = $c->param('setting') || '';
	my $saved;
	if (length $control || length $setting) {
		$saved = &subs::utility_control_apply({
			device      => $device,
			control     => $control,
			setting     => $setting,
			value       => $c->param('value'),
			change_time => $c->param('change_time'),
		});
	}
	else {
		my $pools = eval { decode_json($c->param('pools') // '[]') };
		$pools = [] unless ref $pools eq 'ARRAY';
		my $members = eval { decode_json($c->param('members') // '{}') };
		$members = {} unless ref $members eq 'HASH';
		$saved = &subs::utility_pools_apply({
			device      => $device,
			pools       => $pools,
			members     => $members,
			change_time => $c->param('change_time'),
		});
	}
	&subs::log_writer('utility from ' . substr($signatorial, 0, 8) . ': '
		. ($saved->{'ok'}
			? (length $control
				? $control . '.' . $setting . ' for ' . substr($device, 0, 8)
				: scalar(@{ $saved->{'pools'} || [] }) . ' pool(s) for ' . substr($device, 0, 8))
			: $saved->{'error'}));
	$c->render(json => $saved);
}

# GET /manager/configure/accessibility
#
# The Accessibility pill's panel: every machine in the house, this one first,
# each with its own accessibility settings. The phone's own card asks its
# Android service for status and snapshots through the device bridge and falls
# back to the stored blob when the bridge does not answer.
sub action_19441 {
	my $c = shift;
	my $machine_type = &subs::device_setter();
	my $self = &subs::signatorial_designer() || '';
	my $installed_apps = [];
	if ($machine_type eq 'mobile') {
		my $got = &subs::accessibility_bridge_call('accessibility.apps', {}, 5);
		if ($got->{'ok'} && ref $got->{'result'} eq 'HASH' && ref $got->{'result'}->{'apps'} eq 'ARRAY') {
			$installed_apps = $got->{'result'}->{'apps'};
		}
	}
	my $linux_supported = &subs::accessibility_linux_supported() ? 1 : 0;
	my $linux_status = ($linux_supported && $machine_type ne 'mobile')
		? &subs::accessibility_linux_status({ device => $self, timeout => 3 })
		: {};
	$c->render(
		template      => 'configure/accessibility_list',
		machine_type  => $machine_type,
		self_signatorial => $self,
		installed_apps => $installed_apps,
		linux_supported => $linux_supported,
		linux_status => $linux_status,
	);
}

# POST /manager/configure/accessibility/save
sub action_19442 {
	my $c = shift;
	my $self = &subs::signatorial_designer() || '';
	my $target = $c->param('device') || $self;
	my $raw = $c->param('config');
	my $decoded = ref $raw eq 'HASH' ? $raw : eval { decode_json($raw // '') };
	unless (ref $decoded eq 'HASH') {
		return $c->render(json => { ok => 0, error => &subs::ui('The accessibility settings were not valid JSON.') });
	}
	my $assist_raw = $c->param('assist');
	my $assist_input;
	if (defined $assist_raw && (ref $assist_raw || length $assist_raw)) {
		$assist_input = ref $assist_raw eq 'HASH' ? $assist_raw : eval { decode_json($assist_raw) };
		unless (ref $assist_input eq 'HASH') {
			return $c->render(json => { ok => 0, error => &subs::ui('The assistive display settings were not valid JSON.') });
		}
	}
	my $saved = &subs::accessibility_apply({
		device      => $target,
		config      => $decoded,
		change_time => $c->param('change_time'),
	});
	unless ($saved->{'ok'}) {
		return $c->render(json => { ok => 0, error => $saved->{'error'} });
	}
	my $assist_saved;
	if ($assist_input) {
		my $assist_result = &subs::accessibility_assist_apply({
			device      => $target,
			assist      => $assist_input,
			change_time => $c->param('change_time'),
		});
		unless ($assist_result->{'ok'}) {
			return $c->render(json => { ok => 0, error => $assist_result->{'error'} });
		}
		$assist_saved = $assist_result->{'assist'};
	}
	&subs::log_writer('accessibility save: sig=' . substr($self, 0, 8)
		. ' device=' . substr($target, 0, 8)
		. ' apps=' . scalar(@{ $saved->{'saved'}->{'apps'} || [] })
		. ' read_aloud=' . ($saved->{'saved'}->{'read_aloud'} ? 1 : 0));

	my $machine_type = &subs::device_setter();
	my %answer = (
		ok     => 1,
		device => $target,
		saved  => $saved->{'saved'},
	);
	$answer{'assist'} = $assist_saved if $assist_saved;
	if ($target eq $self && $machine_type eq 'mobile') {
		$answer{'bridge'} = &subs::accessibility_bridge_call(
			'accessibility.set',
			{ config => encode_json($saved->{'saved'}) },
		);
	}
	elsif ($target ne $self) {
		# Another machine owns this card: relay it now through the same peer door
		# utility schedules use. The origin broadcasts once; a receiver carries
		# the relay_id and never forwards it again.
		my $relay_id = $c->param('relay_id') || '';
		unless (length $relay_id || ($c->param('remoted') || '') eq 'yes') {
			$relay_id = &subs::random_string_creator(30);
			eval { &subs::relay_fresh($relay_id) };
			my %relay = (
				signatorial        => $self,
				source_signatorial => $self,
				device             => $target,
				config             => encode_json($saved->{'saved'}),
				change_time        => $saved->{'change_time'},
				dissemination      => 'yes',
				relay_from         => $self,
				relay_id           => $relay_id,
			);
			$relay{'assist'} = encode_json($assist_saved) if $assist_saved;
			eval { &subs::subprocessor(sub {
				Mojo::IOLoop->reset;
				&subs::remote_relay_request($c, {
					override      => 'manual',
					url           => '/manager/configure/accessibility/peer',
					type          => 'post',
					dissemination => 'yes',
					params        => \%relay,
				});
			}, { name => 'accessibility relay' }); };
		}
	}
	$c->render(json => \%answer);
}

# POST /manager/configure/accessibility/peer
#
# The peer door for accessibility settings another machine saved on this
# machine's card. Same pinned-key proof and trusted grant as the utility peer
# door; a phone that is the target also has the change pushed to its Android
# service.
sub action_19443 {
	my $c = shift;
	my $signatorial = $c->param('signatorial') || ''; $signatorial =~ s/^\s+|\s+$//g;
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		return $c->rendered(403);
	}
	my $self = &subs::signatorial_designer() || '';
	my $target = $c->param('device') || '';
	my $raw = $c->param('config');
	my $decoded = ref $raw eq 'HASH' ? $raw : eval { decode_json($raw // '') };
	unless (ref $decoded eq 'HASH') {
		return $c->render(json => { ok => 0, error => &subs::ui('The accessibility settings were not valid JSON.') });
	}
	my $assist_raw = $c->param('assist');
	my $assist_input;
	if (defined $assist_raw && (ref $assist_raw || length $assist_raw)) {
		$assist_input = ref $assist_raw eq 'HASH' ? $assist_raw : eval { decode_json($assist_raw) };
		unless (ref $assist_input eq 'HASH') {
			return $c->render(json => { ok => 0, error => &subs::ui('The assistive display settings were not valid JSON.') });
		}
	}
	my $saved = &subs::accessibility_apply({
		device      => $target,
		config      => $decoded,
		change_time => $c->param('change_time'),
	});
	&subs::log_writer('accessibility from ' . substr($signatorial, 0, 8) . ': '
		. ($saved->{'ok'}
			? 'settings for ' . substr($target, 0, 8)
			: $saved->{'error'}));
	unless ($saved->{'ok'}) {
		return $c->render(json => { ok => 0, error => $saved->{'error'} });
	}
	my $assist_saved;
	if ($assist_input) {
		my $assist_result = &subs::accessibility_assist_apply({
			device      => $target,
			assist      => $assist_input,
			change_time => $c->param('change_time'),
		});
		$assist_saved = $assist_result->{'assist'} if $assist_result->{'ok'};
	}
	my %answer = (
		ok     => 1,
		device => $target,
		saved  => $saved->{'saved'},
	);
	$answer{'assist'} = $assist_saved if $assist_saved;
	if ($target eq $self && &subs::device_setter() eq 'mobile') {
		$answer{'bridge'} = &subs::accessibility_bridge_call(
			'accessibility.set',
			{ config => encode_json($saved->{'saved'}) },
		);
	}
	$c->render(json => \%answer);
}

# POST /manager/configure/accessibility/probe
#
# Ask one machine's accessibility service what is on screen. The phone runs it
# through the device bridge; another machine is relayed the same route over the
# signed peer rail. A machine with no service yet says so instead of pretending.
sub action_19444 {
	my $c = shift;
	my $self = &subs::signatorial_designer() || '';
	my $target = $c->param('device') || $self;
	my $package = defined $c->param('package') ? $c->param('package') : '';
	$package =~ s/^\s+|\s+$//g;
	my $screenshot = $c->param('screenshot') ? 1 : 0;
	my $not_built = sub {
		return $c->render(json => {
			ok    => 0,
			error => &subs::ui('The accessibility service is not built for this machine yet.'),
		});
	};
	if ($target eq $self) {
		if (&subs::device_setter() eq 'mobile') {
			my %args = ();
			$args{'package'} = $package if length $package;
			$args{'screenshot'} = 1 if $screenshot;
			my $bridge = &subs::accessibility_bridge_call('accessibility.probe', \%args, 8);
			unless ($bridge->{'ok'}) {
				return $c->render(json => { ok => 0, error => $bridge->{'error'} });
			}
			return $c->render(json => { ok => 1, probe => $bridge->{'result'} || {} });
		}
		if (&subs::accessibility_linux_supported()) {
			my %args = ( device => $self, timeout => 8 );
			$args{'package'} = $package if length $package;
			my $probe = &subs::accessibility_linux_probe(\%args);
			unless ($probe->{'ok'}) {
				return $c->render(json => {
					ok    => 0,
					error => $probe->{'error'} || &subs::ui('The Linux accessibility service did not answer.'),
					probe => $probe,
				});
			}
			return $c->render(json => { ok => 1, probe => $probe });
		}
		return $not_built->();
	}
	if (($c->param('remoted') || '') eq 'yes') {
		return $c->render(json => { ok => 0, error => &subs::ui('That probe was already relayed.') });
	}
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $target })->hashes->[0] };
	unless ($rm && length($rm->{'uuid'} || '')) {
		return $c->render(json => { ok => 0, error => &subs::ui('That machine is not on the roster.') });
	}
	# A peer's own action answers "not built" when that machine has no
	# accessibility service, so a Linux computer or server can be probed too.
	my %params = (
		device             => $target,
		source_signatorial => $self,
	);
	$params{'package'} = $package if length $package;
	$params{'screenshot'} = 1 if $screenshot;
	my $body = eval {
		&subs::remote_relay_request($c, {
			override    => 'manual',
			url         => '/manager/configure/accessibility/probe',
			params      => \%params,
			type        => 'post',
			remote_uuid => $rm->{'uuid'},
		});
	};
	my $answer = eval { decode_json($body // '') };
	return $c->render(json => ref $answer eq 'HASH'
		? $answer
		: { ok => 0, error => &subs::ui('That machine did not answer.') });
}

# POST /manager/configure/accessibility/open_settings
#
# The phone's quick way to the Android Accessibility settings screen, where the
# service has to be switched on before the probe can see a tree.
sub action_19445 {
	my $c = shift;
	my $self = &subs::signatorial_designer() || '';
	my $target = $c->param('device') || $self;
	unless ($target eq $self && &subs::device_setter() eq 'mobile') {
		return $c->render(json => {
			ok    => 0,
			error => &subs::ui('The accessibility service is not built for this machine yet.'),
		});
	}
	my $bridge = &subs::accessibility_bridge_call('accessibility.open_settings', {});
	unless ($bridge->{'ok'}) {
		return $c->render(json => { ok => 0, error => $bridge->{'error'} });
	}
	$c->render(json => { ok => 1, result => $bridge->{'result'} || {} });
}

# POST /manager/configure/accessibility/read_aloud
#
# Read selected text or the phone's current screen aloud through the house
# voice. Explicit text is spoken directly; otherwise the phone's accessibility
# service is asked for a recent selection snapshot, then the active screen. No
# screen text is logged. Another machine is relayed the same route over the
# signed peer rail.
sub action_19446 {
	my $c = shift;
	my $self = &subs::signatorial_designer() || '';
	my $target = $c->param('device') || $self;
	my $text = $c->param('text') // '';
	$text =~ s/^\s+|\s+$//g;
	if ($target eq $self) {
		my $config = &subs::accessibility_for($target);
		unless ($config->{'read_aloud'}) {
			return $c->render(json => {
				ok    => 0,
				error => &subs::ui('Turn Read aloud on and Save this machine first.'),
			});
		}
		my $is_mobile = &subs::device_setter() eq 'mobile';
		my $res = &subs::accessibility_read_aloud({
			device => $target,
			text   => $text,
			bridge => $is_mobile ? 1 : 0,
		});
		if ($res->{'ok'}) {
			&subs::log_writer('accessibility read aloud: device=' . substr($target, 0, 8)
				. ' source=' . ($res->{'source'} || '')
				. ' chars=' . ($res->{'chars'} || 0));
		}
		return $c->render(json => $res);
	}
	if (($c->param('remoted') || '') eq 'yes') {
		return $c->render(json => { ok => 0, error => &subs::ui('That read aloud request was already relayed.') });
	}
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $target })->hashes->[0] };
	unless ($rm && length($rm->{'uuid'} || '')) {
		return $c->render(json => { ok => 0, error => &subs::ui('That machine is not on the roster.') });
	}
	my %params = (
		device             => $target,
		source_signatorial => $self,
	);
	$params{'text'} = $text if length $text;
	my $body = eval {
		&subs::remote_relay_request($c, {
			override    => 'manual',
			url         => '/manager/configure/accessibility/read_aloud',
			params      => \%params,
			type        => 'post',
			remote_uuid => $rm->{'uuid'},
		});
	};
	my $answer = eval { decode_json($body // '') };
	return $c->render(json => ref $answer eq 'HASH'
		? $answer
		: { ok => 0, error => &subs::ui('That machine did not answer.') });
}

# POST /manager/configure/accessibility/computer_sensors
#
# Read the real sensors on a Linux computer: this one locally, or a peer over
# ssh (the person's own key and ssh config). The phone keeps using the Android
# sensor bridge, so a mobile target says so instead of pretending. Readings are
# returned as the sensor script's JSON and are never logged.
sub action_19447 {
	my $c = shift;
	my $self = &subs::signatorial_designer() || '';
	my $target = $c->param('device') || $self;
	my $host = '';
	if ($target eq $self) {
		if (&subs::device_setter() eq 'mobile') {
			return $c->render(json => {
				ok    => 0,
				error => &subs::ui('The computer sensor reader is not used on this phone; its sensors come from the Android bridge.'),
			});
		}
	}
	else {
		my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $target })->hashes->[0] };
		unless ($rm && length($rm->{'uuid'} || '')) {
			return $c->render(json => { ok => 0, error => &subs::ui('That machine is not on the roster.') });
		}
		if (($rm->{'device'} || '') eq 'mobile') {
			return $c->render(json => {
				ok    => 0,
				error => &subs::ui('That machine is a phone; its sensors come from the Android bridge.'),
			});
		}
		my $name = $rm->{'hostname'} || '';
		$name =~ s/^\s+|\s+$//g;
		$name = lc $name;
		$name = $rm->{'ip'} || '' unless $name =~ /^[A-Za-z0-9._-]{1,255}$/;
		$name =~ s/^\s+|\s+$//g;
		$host = $name if $name =~ /^[A-Za-z0-9._-]{1,255}$/;
		unless (length $host) {
			return $c->render(json => { ok => 0, error => &subs::ui('That machine has no ssh address.') });
		}
	}
	my $snapshot = eval { &subs::accessibility_linux_sensors({ host => $host, timeout => 20 }) };
	unless (ref $snapshot eq 'HASH') {
		return $c->render(json => { ok => 0, error => &subs::ui('The sensor reader did not answer.') });
	}
	&subs::log_writer('accessibility sensors: device=' . substr($target, 0, 8)
		. ' host=' . (length($host) ? $host : 'local')
		. ' ok=' . ($snapshot->{'ok'} ? 1 : 0));
	my %answer = (
		device   => $target,
		host     => length($host) ? $host : 'local',
		snapshot => $snapshot,
	);
	if ($snapshot->{'ok'}) {
		$answer{'ok'} = 1;
	}
	else {
		$answer{'ok'} = 0;
		$answer{'error'} = $snapshot->{'error'} || &subs::ui('The sensor reader did not answer.');
	}
	$c->render(json => \%answer);
}

# POST /manager/configure/utility_batch_group/save
sub action_19355 {
	my $c = shift;
	# The old pace box: kept for a page that still carries one, and it now writes
	# the pool's pace rather than copying the interval onto every member.
	my $group = $c->param('group') || '';
	my $value = $c->param('interval');
	return $c->render(json => { error => 'unknown group' }) unless $gb::batch_groups->{$group};
	my $seconds = ($value =~ /^\s*-?\d+(\.\d+)?\s*$/)
		? ($value + 0)
		: &subs::time_abbrev_translator($value, &subs::rightNow()) / 1000;
	$seconds = int($seconds);
	return $c->render(json => { error => 'interval required' }) unless $seconds > 0;

	my $signatorial = &subs::signatorial_designer();
	my $controls = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'utility_controller' }) } || {};
	$controls->{$signatorial} = clone $gb::timeouts unless $controls->{$signatorial};
	my $pools = &subs::batch_pools($controls->{$signatorial});
	foreach my $pool ( @{$pools} ) {
		$pool->{'seconds'} = $seconds if $pool->{'id'} eq $group;
	}
	$controls->{$signatorial}->{'__batch_groups'} = $pools;
	$controls->{$signatorial}->{'__settings'}->{'last_change'} = &subs::rightNow();
	&subs::log_writer('utility batch: ' . $group . '=' . $seconds . 's');
	&subs::setting_setter({ app => '__president', setting => 'utility_controller', value => encode_json($controls) });
	my $html = $c->render_to_string(template => 'configure/utility_controller');
	$c->render(json => { html => $html, group => $group, interval => $seconds });
}

# GET /manager/configure/restore_list
sub action_19387 {
	my $c = shift;
	my @database = split '/', $c->session('database');
	pop @database;
	my $dir = join '/', @database;

	$dir = $dir . '/';
	$dir = &subs::home($c->param('president')) if $c->param('president');
	my $returner = &subs::restore_list($dir);
	@{$returner} = grep { $_->{'filename'} =~ /enc$/gi } @{$returner};
	my @tables = qw/appointments settings notifications websites continent backups/;

	$c->render(
		template => 'configure/restore_list',
		backups => $returner,
		tables => \@tables
	);
}

# POST /manager/configure/where_audit/run
sub action_19400 {
	my $c = shift;
	my $ok = &subs::where_audit_run({ reason => 'button' });
	my $report = &subs::where_audit_report();
	return $c->render(json => {
		ok       => $ok ? 1 : 0,
		at       => $report->{'at'} || 0,
		since    => $report->{'since'} || '',
		summary  => $report->{'summary'} || {},
		findings => $report->{'findings'} || 0,
		error    => $report->{'error'} || '',
	});
}

# POST /manager/configure/guide_audit/run
sub action_19401 {
	my $c = shift;
	my $ok = &subs::guide_audit_run({ reason => 'button' });
	my $report = &subs::guide_audit_report();
	my $speed = $report->{'speed'} || {};
	my $misses = $report->{'misses'} || {};
	my $pressure = $misses->{'semantic_pressure'} || {};
	my $completion = $report->{'completion'} || {};
	my $cfind = $completion->{'findings'} || [];
	return $c->render(json => {
		ok         => $ok ? 1 : 0,
		at         => $report->{'at'} || 0,
		turns      => $report->{'total'} || 0,
		fast_share => $speed->{'fast_share'} || 0,
		p50        => $speed->{'p50'},
		p95        => $speed->{'p95'},
		misses     => $misses->{'total'} || 0,
		semantic   => $pressure->{'text'} || '',
		error      => $report->{'error'} || '',
		completion_ok       => $completion->{'ok'} ? 1 : 0,
		completion_findings => scalar @{$cfind},
		completion_summary  => $completion->{'summary'} || {},
	});
}

# POST /manager/configure/persona_audit/run
sub action_19402 {
	my $c = shift;
	my $ok = &subs::persona_audit_run({ reason => 'button' });
	my $report = &subs::persona_audit_report();
	return $c->render(json => {
		ok     => $ok ? 1 : 0,
		at     => $report->{'at'} || 0,
		turns  => $report->{'turns'} || 0,
		rate   => $report->{'rate'} || 0,
		grants => scalar @{ $report->{'grants'} || [] },
		neediness => ($report->{'neediness'}{'hits'} || 0),
		handoffs => ($report->{'handoffs'} || 0),
		error  => $report->{'error'} || '',
	});
}

# POST /manager/configure/refresh_rate/run
sub action_19403 {
	my $c = shift;
	my $ok = &subs::refresh_rate_run({ reason => 'button' });
	my $report = &subs::refresh_rate_report();
	return $c->render(json => {
		ok           => $ok ? 1 : 0,
		at           => $report->{'at'} || 0,
		product      => $report->{'product'} || 0,
		no_server    => $report->{'no_server'} || 0,
		marginal     => $report->{'marginal'} || 0,
		rate_product => $report->{'rate_product'} || 0,
		error        => $report->{'error'} || '',
	});
}

# POST /manager/configure/coding_tools_audit/run
sub action_19407 {
	my $c = shift;
	my $ok = &subs::coding_tools_audit_run({ reason => 'button' });
	my $report = &subs::coding_tools_audit_report();
	return $c->render(json => {
		ok    => $ok ? 1 : 0,
		at    => $report->{'at'} || 0,
		error => $report->{'error'} || '',
	});
}

# POST /manager/configure/pen_cache/reset
# Clear this machine's Pen answer-cache count and only that one: the settings row
# is a map by machine, and the Guide's turn ledger is a different store that this
# action never reads or writes. The card re-reads the figures on the reload.
sub action_19408 {
	my $c = shift;
	my $stats = &subs::pen_answer_cache_reset();
	return $c->render(json => {
		ok     => ($stats->{'ok'} ? 1 : 0),
		hits   => $stats->{'hits'} || 0,
		misses => $stats->{'misses'} || 0,
		known  => $stats->{'known'} || 0,
		rate   => $stats->{'rate'} || 0,
		device => $stats->{'device'} || '',
		error  => ($stats->{'ok'} ? '' : 'the counter could not be written'),
	});
}

# POST /manager/configure/semantic_index/run
# Queue the rebuild for the slow loop and return at once. A first model build
# can take many minutes; holding the request open let a browser timeout or a
# restart lose it and left the card saying the last run was a day old.
sub action_19404 {
	my $c = shift;
	my $running = &subs::semantic_index_running();
	return $c->render(json => {
		ok => 0, running => 1,
		error => &subs::ui('A rebuild is already running.'),
	}) if %$running;
	&subs::semantic_index_requested_store('button');
	return $c->render(json => { ok => 1, queued => 1 });
}

# GET /manager/configure/semantic_index/status
# The card polls this while a request is queued or a build is running, so the
# spinner and the finished checkmark survive a page reload or a lost POST.
sub action_19405 {
	my $c = shift;
	my $report = &subs::semantic_index_report();
	my $running = &subs::semantic_index_running();
	my $requested = &subs::semantic_index_requested_peek();
	return $c->render(json => {
		ok        => ($report->{'ok'} ? 1 : 0),
		queued    => (%$requested ? 1 : 0),
		running   => (%$running ? 1 : 0),
		started   => ($running->{'at'} // 0),
		queued_at => ($requested->{'at'} // 0),
		at        => ($report->{'at'} // 0),
		attempt   => ($report->{'attempt'} // 0),
		count     => ($report->{'count'} // 0),
		learned   => ($report->{'learned'} // 0),
		seconds   => ($report->{'seconds'} // 0),
		backend   => ($report->{'backend'} // ''),
		model     => ($report->{'model'} // ''),
		stale     => ($report->{'stale'} // 0),
		error     => ($report->{'error'} // ''),
	});
}

# POST /manager/vacation/start
sub action_60001 {
	my $c = shift;
	my $period = &subs::vacation_start({
		from => $c->param('from'),
		to => $c->param('to'),
		note => $c->param('note'),
	});
	return $c->render(json => { ok => 0, error => &subs::ui('Could not save the away period.') }) unless $period;
	return $c->render(json => { ok => 1, period => $period });
}

# POST /manager/vacation/end
sub action_60002 {
	my $c = shift;
	my $period = &subs::vacation_end(undef, &subs::rightNow());
	return $c->render(json => { ok => 0, error => &subs::ui('There is no current away period.') }) unless $period;
	return $c->render(json => { ok => 1, period => $period });
}

# POST /manager/vacation/cancel
sub action_60003 {
	my $c = shift;
	my $uuid = $c->param('uuid') // '';
	my $done = &subs::vacation_cancel($uuid);
	return $c->render(json => { ok => 0, error => &subs::ui('That away period is gone.') }) unless $done;
	return $c->render(json => { ok => 1 });
}

# POST /manager/vacation/detect
sub action_60004 {
	my $c = shift;
	my $auto = &subs::vacation_auto_save({
		detect => $c->param('detect'),
		after_hours => $c->param('after_hours'),
	});
	return $c->render(json => { ok => 1, auto => $auto });
}

# POST /manager/vacation/proposal
sub action_60005 {
	my $c = shift;
	my $uuid = $c->param('uuid') // '';
	my $accept = $c->param('accept') ? 1 : 0;
	my $period = &subs::vacation_proposal_answer($uuid, $accept);
	return $c->render(json => { ok => 0, error => &subs::ui('That quiet period is gone.') }) unless $period;
	return $c->render(json => { ok => 1, period => $period });
}

# ---- Ollama cloud models (Configure -> Plat -> Provider access) -------------
# The Ollama card's two lists: the public cloud catalogue and the house's
# enabled list. A model in the payload is added or removed; either way the
# answer is the same state, so the panel repaints from one response.
# POST /manager/configure/ollama_cloud
sub action_19440 {
	my $c = shift;
	unless (($c->session('privilege') || '') eq 'citizen') {
		return $c->render(status => 403, json => { ok => 0, error => 'citizen only' });
	}
	# Add every cloud model this house already holds - the local daemon's list and
	# each peer's cached advert - to the shared list. This is how a phone with no
	# Ollama of its own gets the laptop's cloud models: the direct transport needs
	# only the key, so there is nothing to pull on the phone.
	if ($c->param('share')) {
		my $installed = &subs::ai_ollama_cloud_share_installed();
		return $c->render(json => {
			ok        => 1,
			ready     => (&subs::ai_provider_ready('ollama_cloud') ? 1 : 0),
			available => &subs::ai_ollama_cloud_catalogue(),
			installed => $installed,
		});
	}
	my $model = $c->param('model') // '';
	if (length $model) {
		my $names = &subs::ai_ollama_cloud_names([ $model ]);
		unless (ref $names eq 'ARRAY' && scalar @{$names} && $names->[0] eq $model) {
			return $c->render(status => 400, json => { ok => 0, error => 'not a model name' });
		}
		my @list = @{ &subs::ai_ollama_cloud_models() };
		if ($c->param('on') || $c->param('install')) {
			push @list, $model unless grep { $_ eq $model } @list;
		}
		else {
			@list = grep { $_ ne $model } @list;
		}
		&subs::ai_ollama_cloud_set(\@list);
	}
	my $how = $c->param('install') ? 'install' : $c->param('uninstall') ? 'uninstall' : '';
	if (length $model && length $how) {
		my $alias = &subs::ai_ollama_cloud_alias($model);
		unless (length $alias) {
			return $c->render(status => 400, json => { ok => 0, error => 'not a model name' });
		}
		# A pull or a remove waits on a daemon or a peer, so the answer comes from
		# a child and the request worker stays free. The alias is the local
		# daemon's name, not the direct catalogue id.
		my $kind = $how eq 'install' ? 'ollama.pull' : 'ollama.rm';
		&subs::render_in_subprocess($c, sub {
			return &crew::dispatch_each($kind, { model => $alias });
		}, sub {
			my ($c, $result) = @_;
			$result ||= { ok => 0, error => 'the ' . $how . ' did not finish' };
			$c->render(json => {
				ok        => ($result->{'ok'} ? 1 : 0),
				$how      => $result,
				ready     => (&subs::ai_provider_ready('ollama_cloud') ? 1 : 0),
				installed => &subs::ai_ollama_cloud_models(),
				available => &subs::ai_ollama_cloud_catalogue(),
			});
		});
		return;
	}
	my $installed = &subs::ai_ollama_cloud_models();
	my $available = &subs::ai_ollama_cloud_catalogue({ refresh => ($c->param('refresh') ? 1 : 0) });
	return $c->render(json => {
		ok        => 1,
		ready     => (&subs::ai_provider_ready('ollama_cloud') ? 1 : 0),
		available => $available,
		installed => $installed,
	});
}

# POST /manager/vacation/presence
# Presence simulation is part of the Away card, so it saves beside the period
# rather than through a second settings path of its own.
sub action_60006 {
	my $c = shift;
	my $presence = &subs::presence_save({
		enabled => $c->param('enabled'),
		chip_id => $c->param('chip_id'),
		remote  => $c->param('remote'),
		on      => $c->param('on'),
		off     => $c->param('off'),
		jitter  => $c->param('jitter'),
	});
	return $c->render(json => { ok => 1, presence => $presence });
}

1;
