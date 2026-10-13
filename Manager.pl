#!/usr/bin/env perl
package Manager;
use strict;
use warnings ;#'uninitialized';

use Mojolicious::Lite -signatures;
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use feature 'signatures';

use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;

use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
plugin 'RenderFile';

use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use Fcntl qw(:flock);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;
use Mojo::IOLoop::ReadWriteFork;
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
# The mail stack is loaded on demand (see subroutines.pl): heavy, and used by two
# routines only, so a worker that never handles mail should not pay for it.
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
my $encoder = Sereal::Encoder->new({ compress => SRL_ZSTD, compress_level => 3 });
my $decoder = Sereal::Decoder->new();
use Minion;
use IO::Socket::UNIX;
no warnings 'uninitialized';
no warnings 'once';
require "./Websocket.pl";
require "./subroutines.pl";
require "./Music.pl";
require "./hooks.pl";
require "./tunnel.pl";
require "./help.pl";
{ package gb; }

# Run the schema migrations once per worker when the app comes up: a git pull
# (which the watcher follows with a restart) then lands its new schema on boot
# instead of waiting for a login. update_database is idempotent
# (migration_already_applied), so a restart with no schema change is cheap.
app->hook(before_dispatch => sub {
	unless ($Manager::schema_checked) {
		$Manager::schema_checked = 1;
		eval { &update_database({}); };
	}
});

my $tuuid    = Data::UUID->new;
my $thread_uuid = $tuuid->create_str();
my $universal_splitter = $gb::universal_splitter;
our $database;
our $sql;
our $config_file = read_file('./config.json');
our $config = decode_json $config_file;
our $logfile = &subs::home($config->{'logfile'});
`touch $logfile` if not -e $logfile;
our $log = Mojo::Log->new(path => $logfile);
my $environment = $config->{'environment'};
our $random_caching_string = &subs::jawn_version();
my $duty_file = &subs::home('~/.president/on_duty');
write_file($duty_file, &subs::rightNow());
$gb::database_holder->{'last_restart'} = &subs::rightNow();

my $main_process = $$;
my $device = &subs::device_setter();
my $user_agent = $gb::user_agent;

if ($device eq 'mobile' && `ps -e | grep sshd` eq '') {
	`sshd`;
}

sub record_video($data) {
	return if $device eq 'mobile';
	my $app = $data->{'app'};
	my $uuid = $data->{'uuid'};
	my $timestamp = $data->{'timestamp'};
	my $folder = &subs::home(&subs::setting_grabber( { app => 'misc', setting => 'video_location', device => $device } ));

	my $filename = $folder . '/' . $app;
	`mkdir -p $filename` unless -e $filename;
	$filename = $filename . '/' . $app . '_' . $timestamp . '.webm';

	&subs::subprocessor(sub {
		`ffmpeg -i /dev/video0 $filename`;
	}, { name => "Video file converter" });

	return [];
}

sub record_audio($data) {
	my $app = $data->{'app'};
	my $uuid = $data->{'uuid'};
	my $timestamp = $data->{'timestamp'};
	my $folder = &subs::home(&subs::setting_grabber( { app => 'misc', setting => 'rec_location', device => $device } ));
	my $filename = $folder . '/' . $app;
	`mkdir -p $filename` unless -e $filename;
	if ($device eq 'mobile') {
		$filename = $filename . '/' . $app . '_' . $timestamp . '.mp3';
	}
	else {
		$filename = $filename . '/' . $app . '_' . $timestamp . '.wav';
	}

	if ($device eq 'mobile') {
		&subs::subprocessor(sub {
			`termux-microphone-record -l 0 -e mp3 -f $filename`;
		}, { name => "Audio file converter" });
	}
	elsif ($device eq 'computer') {
		&subs::subprocessor(sub {
			`rec $filename`;
		}, { name => "Audio file converter" });
	}
	return [];
};

sub record_video_stop($data) {
	return if $device eq 'mobile';
	my $app = $data->{'app'};
	my $uuid = $data->{'uuid'};
	my $timestamp = $data->{'timestamp'};


	my $folder = &subs::home(&subs::setting_grabber( { app => 'misc', setting => 'video_location', device => $device } ));

	my $filename = $folder . '/' . $app;
	`mkdir -p $filename` unless -e $filename;

	`pkill ffmpeg`;
	my $stopped = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
	if ($stopped->{'uuid'} && $stopped->{'type'} eq 'record') {

		my $files = eval { return decode_json $stopped->{'file'} } || [];
		$filename = $filename . '/' . $app . '_' . $timestamp . '.webm';
		my $duration = $timestamp - $stopped->{'timestamp'};
		my $data = { server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(16), type => 'video' };
		$data = &thumbnail_creator($data);
		push @{$files}, $data;
		my $jdata = encode_json $files;
		&subs::db_update('appointments', {
			server_time => &subs::rightNow(),
			duration => $duration,
			encryption_standard => undef,
			file => $jdata,
			type => 'video',
			stop_timestamp => &subs::rightNow(),
			stop_seen => 'yes',
			seen => 'yes'
		},
		{
			app => $app,
			uuid => $uuid
		});
		sleep 2;
		&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
		&subs::file_encrypter({ app => $app });
	}
	return $filename;
}

sub record_audio_stop($data) {
	my $c = $data->{'c'};
	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'};
	my $uuid = $data->{'uuid'};
	my $filename;

	if ($device eq 'mobile') {
		`termux-microphone-record -q`;
	}
	elsif ($device eq 'computer') {
		`pkill rec`;
	}
	my $folder = &subs::home(&subs::setting_grabber( { app => 'misc', setting => 'rec_location', device => $device } ));
	my ($db) = &subs::database_grabber();
	my $stopped = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
	if ($stopped->{'uuid'} && $stopped->{'type'} eq 'record') {
		$filename = $folder . '/' . $app;
		`mkdir -p $filename` unless -e $filename;
		if ($device eq 'mobile') {
			$filename = $filename . '/' . $app . '_' . $timestamp . '.mp3';
		}
		else {
			$filename = $filename . '/' . $app . '_' . $timestamp . '.wav';
		}
		my $duration = $timestamp - $stopped->{'timestamp'};

		my $files = eval { return decode_json $stopped->{'file'} } || [];

		my $data = { server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(16), type => 'audio' };
		push @{$files}, $data;
		my $jdata = encode_json $files;
		&subs::db_update('appointments', {
			server_time => &subs::rightNow(),
			duration => $duration,
			encryption_standard => undef,
			file => $jdata,
			type => 'audio',
			stop_timestamp => &subs::rightNow(),
			stop_seen => 'yes',
			seen => 'yes'
		},
		{
			app => $app,
			uuid => $uuid
		});
		&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
		&subs::file_encrypter({ app => $app });
	}
	return $filename;
}

sub timestamp_adjuster($c) {
	my $timestamp = $c->param('timestamp');
	my $time_machine = $c->param('time_machine');
	my $timeshift = $c->param('timeshift');
	my $ago = $c->param('ago');
	if ($time_machine) {
		$timestamp = &subs::ago_calc($time_machine,$timestamp);
	}
	if ($timeshift) {
		if ($timeshift =~ /[0-9]/gi) {
			$timestamp = &subs::ago_calc($timeshift,$timestamp);
		}
	}
	if ($ago) {
		$timestamp = &subs::ago_calc($ago,$timestamp);
	}
	return $timestamp;
}

post '/manager/take_picture' => sub($c) {
	my $timestamp = &timestamp_adjuster($c);
	my $camera = $c->param('camera');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my ($file,$ocr);
	my $data = {
		app => $app,
		timestamp => $timestamp,
		camera => $camera,
		uuid => $uuid,
		duty => 'image',
		duuid => &subs::random_string_creator()
	};
	if ($timestamp >= &subs::rightNow() + 1000) {
		my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0];
		my $duties = eval { return decode_json $appt->{'duties'} } || [];
		push @{$duties}, $data;
		@{$duties} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$duties};
		my $next_duty = $duties->[0]->{'timestamp'};
		my $jduties = encode_json $duties;
		&subs::db_update('appointments', { duties => $jduties, next_duty => $next_duty, server_time => &subs::rightNow() }, { app => $app, uuid => $uuid });
		&subs::appt_alarm_setter(&subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0]);
	}
	else {
		($file,$ocr) = &take_picture($c,$data);
	}
	&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	$c->render(json => { files => $file, ocr => $ocr });
};

sub take_picture($c,$data) {
	my $uuid = $data->{'uuid'} || undef;
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $server_time = &subs::rightNow();
	my $app = &subs::unformat_name($data->{'app'} || $c->param('app'));
	unless ($c->session('suds')) {
		$c->session('suds' => &subs::suds_grabber());
		$c->stash('app' => $app);
		$c->stash('uuid' => $uuid);
	}
	if (!grep { $_ eq $data->{'camera'} } @{$gb::capabilities->{&subs::device_setter()}->{'camera'}}) {
		&remote_relay_request($c);
		return ('denial','denial');
	}


	my $camera = $data->{'camera'} || 0;
	my $warranty = &subs::ago_calc(&subs::setting_grabber({ app => 'app', setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }), $server_time);
	my ($filename,$ocr);
	my ($db,$database,$sql) = &subs::database_grabber();
	my $folder = &subs::home(&subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } ));
	$filename = $folder . '/' . $app;


	my $resolution = &subs::setting_grabber({ app => 'misc', setting => 'photo_size' } ) || '1920x1080';
	`mkdir -p $filename` unless -e $filename;
	my $thumb = $filename . '/thumbs/';
	`mkdir -p $thumb` unless -e $thumb;
	$thumb = $thumb . $app . '_' . $timestamp . '.jpg';
	$filename = $filename . '/' . $app . '_' . $timestamp;

	my $text_file = $filename;
	$filename = $filename . '.jpg';


	if ($device eq 'mobile' && ($camera eq 0 || $camera == 1)) {
		`termux-camera-photo -c $camera $filename`;
	}
	elsif ($device eq 'computer' && $camera eq 'webcam') {
		eval { `ffmpeg -i /dev/video0 $filename` };
	}
	if (-e $filename) {
		$ocr = &ocr_reader($c,$filename);
		`magick $filename -resize $resolution $filename` unless lc $resolution eq 'raw';
	}
	my $duration = $server_time - &subs::rightNow();
	my $u_data = { thumb => $thumb, server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(9), type => 'image', ocr => $ocr };
	$u_data = &thumbnail_creator($u_data);

	my $files = [$u_data];
	if ($uuid) {
		my $appt = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
		my $pre_files = eval { return decode_json $appt->{'file'} } || [];
		push @{$files}, @{$pre_files};
		my $jfiles = encode_json $files;
		&subs::db_update('appointments', { encryption_standard => undef, duration => $duration, file => $jfiles, server_time => &subs::rightNow() }, { app => $app, uuid => $uuid });
	}
	else {
		$uuid = &subs::random_string_creator(20);
		my $jfiles = encode_json $files;
		&appointment_writer($c, {
			app => $app,
			type => 'image',
			file => $jfiles,
			timestamp => $timestamp,
			server_time => $server_time,
			uuid => $uuid,
			warranty => $warranty,
			duration => $duration
		});
	}
	my $jfiles = encode_json $files;
	&subs::file_encrypter({ app => $app });

	return ($jfiles,$ocr);
}

post '/manager/scan_document' => sub($c) {
	my $timestamp = &timestamp_adjuster($c);
	my $feed = $c->param('feed');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $scandata = {
		timestamp => $timestamp,
		feed => $feed,
		uuid => $uuid,
		app => $app,
		source => 'existing',
		duty => 'scan',
		duuid => &subs::random_string_creator()
	};
	my $file;
	if ($timestamp >= &subs::rightNow() + 1000) {
		my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0];
		my $duties = eval { return decode_json $appt->{'duties'} } || [];
		push @{$duties}, $scandata;
		@{$duties} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$duties};
		my $next_duty = $duties->[0]->{'timestamp'};
		my $jduties = encode_json $duties;
		&subs::db_update('appointments', { duties => $jduties, next_duty => $next_duty, server_time => &subs::rightNow() }, { app => $app, uuid => $uuid });
		&subs::appt_alarm_setter(&subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0]);
	}
	else {
		$file = &scan($c, $scandata);
	}


	&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	$c->render(json => { files => $file });
};


sub scan($c,$scandata) {
	my $timestamp = $scandata->{'timestamp'};
	my $feed = $scandata->{'feed'};
	my $uuid = $scandata->{'uuid'};
	my $suds = $c->session('suds') || &subs::suds_grabber();
	$c->session('suds' => $suds);
	my $source = $scandata->{'source'};
	my $app = $scandata->{'app'} || $c->param('app');
	if (!grep { $_ eq $scandata->{'feed'} } @{$gb::capabilities->{&subs::device_setter()}->{'scan'}}) {
		&remote_relay_request($c);
		return 'denial';
	}
	my ($db,$database,$sql) = &subs::database_grabber();

	my $start_time = &subs::rightNow();
	my $folder = &subs::home(&subs::setting_grabber( { app => 'misc', setting => 'scan_location', device => $device } ));
	my $filename = $folder . '/' . $app;
	$filename = &subs::home($filename);
	`mkdir -p $filename` unless -e $filename;
	my $thumb_folder = $filename . '/thumbs';
	`mkdir -p $thumb_folder` unless -e $thumb_folder;
	my $thumb = $thumb_folder . '/' . $app . '_' . $timestamp . '.jpg';
	my $file = $filename . '/' . $app . '_' . $timestamp;
	my $image_file = $file . '.jpg';
	my $printer = &subs::device_lister($timestamp,'printer');
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		my $command;
		($db,$database,$sql) = &subs::database_grabber();
		my $scanner = $config->{'scanners'}->[0];
		my $address = ("hpaio:/net/officejet_3830_series?ip=" . $printer->{'ip'}) || $scanner-{'address'};
		my $resolution = $scanner->{'resolution'};
		if ($feed eq 'flatbed' && grep { lc $_ eq 'flatbed' } @{$scanner->{'feeds'}}) {
			$command = "scanimage --format tiff --source Flatbed --batch=$file.tiff --mode Color -d $address --resolution=$resolution;";
		}
		elsif ($feed eq 'adf' && grep { lc $_ eq 'adf' } @{$scanner->{'feeds'}}) {
			$command = "scanimage --format tiff --source ADF --batch=$file\_\%d.tiff --mode Color -d $address --resolution=$resolution;";
		}
		my $caseworker = `$command`;
		my $scans = `ls -tr $file*.tiff`;
		sleep 1;
		my @scans = split "\n",$scans;
		my @filenames;
		my $count = 1;
		my $photo_size = &subs::setting_grabber({ app => 'misc', setting => 'scan_size', device => $device } ) || '1920x1080';
		foreach my $scan (@scans) {
			$file = $scan;
			$file =~ s/\.[^.]+$//;
			$image_file = $file . '.jpg';

			my @image_file = split /\//, $image_file;
			my $thumb_file = pop @image_file;
			$thumb = $thumb_folder . '/' . $thumb_file;


			my $ocr = &ocr_reader($c,$scan);
			if ($photo_size ne "Raw") {
				my $convert = `magick convert $scan -resize $photo_size $image_file`;

			}
			else {
				my $convert = `magick convert $scan $image_file`;
			}
			`shred -u $scan`;
			push @filenames, { f => $image_file , thumb => $thumb, ocr => $ocr};

			$count++;

		}
		my $fnames = [];
		foreach my $f ( @filenames ) {
			my $file_data = { server_time => &subs::rightNow(), ocr => $f->{'ocr'}, f => $f->{'f'}, thumb => $f->{'thumb'}, uuid => &subs::random_string_creator(10), type => 'document', 'of' => $f->{'f'} };
			$file_data = &thumbnail_creator($file_data);
			push @{$fnames}, $file_data;
		}

		if ($uuid) {
			my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes->[0];
			my $pre_files = eval { return decode_json $appt->{'file'} } || [];
			if (scalar @{$pre_files} > 0) {
				push @{$fnames}, @{$pre_files};
			}
		}


		my $filenames = encode_json $fnames;
		my $server_time = &subs::rightNow();
		my $duration = ($start_time - $server_time );
		if (@{$fnames} > 0) {
#			&subs::db_query('update appointments set server_time = ?, duration = ?, file = ?, encryption_standard = ? where app = ? and uuid = ?',
#				&subs::rightNow(),$duration, $filenames, undef, $app, $uuid );

			&subs::db_update('appointments' , { server_time => &subs::rightNow(), duration => $duration, file => $filenames, encryption_standard => undef }, { app => $app, uuid => $uuid });

			&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
		}
		elsif ( scalar @filenames == 0 && $source ne 'existing' ) {
			&subs::db_delete('appointments', { uuid => $uuid });
			&Websocket::send('server', { console => '$(\'appointment_detail[app="' . $app . '"][uuid="' . $uuid . '"]\').remove();'});
		}
		&subs::file_encrypter({ app => $app });
	}, { name => 'document scanner' });
	&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	return encode_json [{ f => $image_file }];
}

sub ocr_reader($c,$filename) {
	my $text_file = $filename;
	`tesseract $filename $text_file`;
	$text_file = $text_file . '.txt';
	my $ocr = read_file($text_file);
	$ocr =~ s/[^\x00-\x7F]+//gi;
	$ocr = &subs::note_encrypter($c->session('suds'),$ocr);
	`shred -u $text_file`;

	return $ocr;
}

sub play_audio($file) {
	&subs::subprocessor(sub {
		$file = &subs::terminal_name($file);
		if ( `ps -e | grep play` ) {
			`pkill play`;
		}
		else {
			&subs::subprocessor(sub {
		    Mojo::IOLoop->reset;
				`play "$file"`;
			}, { name => 'audio player' });
		}
	}, { name => "Audio file player" });
	return $file;
}

sub play_audio_stop($file) {
	`pkill play`;
	return $file;
}



get '/file_open' => sub($c) {
	my $data = &rock_and_roll($c);
#	$c->render(text => 'no') if $data eq 'no';
};


sub rock_and_roll($c) {
	my $man = 'rejected';
	my $file = $c->param('file');
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		$c->param('subprocess' => 'yes');
		my $result = &remote_relay_request($c);

		$result ? $c->render(data => $result) : $c->render(text => 'none');

		return;
	}
	# A thumbnail is a fixed frame of a file, so it can be cached; letting the
	# browser hold it keeps a repeat visit to the music library (which asks for a
	# thumbnail per song) from re-requesting every one. Kept short so a failed
	# ('none') render heals quickly instead of sticking.
	$c->res->headers->cache_control('private, max-age=3600') if $c->param('thumb');
	my ($db,$database,$sql) = &subs::database_grabber();

	my $mag;
	unless ( $c->session('authentication') eq 'approved' ) {
		my $uuid = $c->param('uuid');
		my $fq = &subs::db_query('select * from magazine where uuid = ?',$uuid );
		$mag = $fq->hashes->[0];
		if ($mag->{'status'} eq 'publish') {
			my $public = &subs::setting_grabber({ app => &subs::unformat_name($mag->{'title'}), setting => 'public' });

			if ($public eq 'on' && $mag->{'content'} =~ /$file/) {
				$man = 'approved';
			}
		}
	}
	else {
		$man = &authentication_passer($c);
	}
	if ($man eq 'approved') {
		my $tdir = $gb::tmp_dir;

		# Mojo has already decoded the query string, so use the parameter as-is. A
		# second uri_decode corrupts any name containing a literal %xx sequence
		# (100%20.mp3 -> 100 .mp3), which is exactly how a track failed to open.
		$file = $c->param('track') unless $file;
		if (!$file) {
			if ($c->param('appt_uuid') && $c->param('file_uuid') && $c->param('app')) {
				my $appt = &subs::db_select('appointments', undef, { uuid => $c->param('appt_uuid'), app => $c->param('app') })->hashes->[0];
				my $files = eval { return decode_json $appt->{'file'} } || [];
				foreach my $f ( @{$files} ) {
					if ($f->{'uuid'} eq $c->param('file_uuid')) {
						$file = $f->{'f'};
					}
				}
			}
		}
		my @ext = split /\./, $file;
		my $ext = $ext[-1];
		my $timestamp = $c->param('timestamp') || &subs::rightNow();
		my $filename = $file;
	#	return 'no' unless -e &subs::terminal_name($file);

		if ($c->param('as_is') && -e $file) {
			my $data = read_file($file);
			$data = encode_base64 $data;
			$data ? $c->render(data => $data) : $c->render(text => 'none');
			return;
		}
		elsif ($c->param('as_is')) {
			$c->render(text => 'not found');
			return;
		}
		my $app = &subs::unformat_name($c->param('app'));
		my $writer = {
			timestamp => $timestamp,
			app => &subs::unformat_name($mag->{'title'}) || $app,
			file => encode_json [ $file ],
			uuid => $mag->{'uuid'},
			type => 'file'
		};
		my @file_split = split /\//, $file;
		my $file_match = $file_split[-1];
		my $appt_q;
		if ($c->param('app_uuid')) {
			$appt_q = &subs::db_query('select * from appointments where uuid=? and app=? LIMIT 1',$c->param('app_uuid'), $app);
		}
		else {
			$appt_q = &subs::db_query('select * from appointments where file like ? and app=? and (server_time=? or timestamp=?) LIMIT 1','%' . $file_match . '%', $app,$timestamp,$timestamp);
		}
		my $appter = $appt_q->hashes;
		my $appt_server_time = $appter->[0]->{'server_time'};
		my $atf = eval { return decode_json $appter->[0]->{'file'} } || [];
		my $file_data = {};
		my $thumbnail_size = &subs::setting_grabber({ app => 'misc', setting => 'thumbnail_size' }) || 'none';
		foreach my $af ( @{$atf} ) {
			if ($file eq $af->{'f'}) {
				$appt_server_time = $af->{'server_time'};
				$file_data = $af;

				if ($af->{'thumb'} && $c->param('thumb') && $thumbnail_size ne 'none') {
					if (-e $af->{'thumb'} && (-s $af->{'thumb'}) > 100) {
						$file = $af->{'thumb'};
						$c->param('thumb' => undef);
					}
				}
			}
		}
		if ($file =~ /\.enc$/gi) {
			my $encryption_standard = $appter->[0]->{'encryption_standard'} || &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || "aes-256-ctr";
			my @encryption_standards = ( $encryption_standard );
			if (!$appter->[0]->{'uuid'}) {
				my @file_splitter = split /\//, $file;

				$appt_q = &subs::db_query('select * from appointments where app = ? and file is not null and file like ?',$app,'%' . $file_splitter[-1] . '%' );
				my $apptser = $appt_q->hashes;
				my $appt_server_time = $apptser->[0]->{'server_time'};
				foreach my $at ( @{$apptser} ) {
					if ( $at->{'encryption_standard'} ne $encryption_standard ) {
						push @encryption_standards, $at->{'encryption_standard'};
					}
					my $atf = eval { return decode_json $at->{'file'} } || [];
					foreach my $af ( @{$atf} ) {
						if ($file eq $af->{'file'}) {
							$appt_server_time = $af->{'server_time'};
							$file_data = $af;
							if ($af->{'thumb'} && $c->param('thumb') && $thumbnail_size ne 'none') {
								if (-e $af->{'thumb'} && (-s $af->{'thumb'}) > 100) {
									$file = $af->{'thumb'};
									$c->param('thumb' => undef);
								}
							}
						}
					}
				}
			}

			unless ($appt_server_time) {
				if (-e $file) {
					my @stat = stat($file);
					$appt_server_time = $stat[10] * 1000;
				}
			}
			my $suds = &subs::suds_grabber();
			my $passwords = &subs::db_query('select * from security where level != ? and timestamp <= ? order by timestamp DESC','padlock',$appt_server_time);
			my $pwords = $passwords->hashes;
			foreach my $p ( @{$pwords} ) {
				my $secret = &subs::decrypter($suds, $p->{'credential'}, $appt_server_time);
				my $filename = $file;
				$filename =~ s/\.enc$//gi;
				foreach my $es ( @encryption_standards ) {
					my $data =	`openssl enc -d -k "$secret" -$encryption_standard -pbkdf2 -in $file -nopad`;
					my $ft = File::Type->new();
					my $fd = $ft->checktype_contents($data);

					if ($fd ne 'application/octet-stream' || ($file =~ /webm/)) {
						my @ext = split /\./, $file;
						my $ext = $ext[-2];
						if ($c->param('duty')) {
							return {
								data => $data,
								image => 'data:' . $fd . ';base64,' . encode_base64($data,''),
								fd => $fd,
								timestamp => $appt_server_time,
								ext => $ext
							};
						}
						elsif ($fd =~ /pdf/) {
							$data ? $c->render(format => 'pdf', data => $data) : $c->render(text => 'none');
							return;
						}
						else {
							my $full_data = $data;
							if ($c->param('thumb') eq 'ya') {

								my @filename = split /\./, $file;
								my $ext = $filename[-2];
								unless (-e $file_data->{'thumb'} && (-s $file_data->{'thumb'}) > 100) {
									my $filename = $tdir . '/' .&subs::random_string_creator(20) . '.' . $ext;
									if ($file =~ /webm/) { $fd = 'video/webm'; }
									my $command = 'openssl enc -d -k "' . $secret . '" -' . $encryption_standard . ' -pbkdf2 -in ' . $file .' -out ' . $filename . ' -nopad';
									`$command`;

									if ($file_data->{'type'} eq 'video' || grep { $_ eq $ext } qw/mp4 webm/ ) {
										my $command2 = 'ffmpeg -ss 00:00:00.010 -f ' . $ext . ' -i ' . $filename . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize ' . $thumbnail_size . ' - ';
										$file_data->{'type'} = 'video';
										$data = `$command2`;
									}
									elsif ($file_data->{'type'} eq 'image' || grep { $_ eq $ext } qw/bmp tiff jpg png/) {
										my $command2 = 'magick ' . $filename . ' -resize ' . $thumbnail_size . ' -';
										$file_data->{'type'} = 'image';
										$data = `$command2`;
									}
									if ($file_data->{'uuid'} && $data && $thumbnail_size ne 'none') {
										pop @file_split;
										my $folder = join '/', @file_split;
										$folder = $folder . '/thumbs';
										`mkdir -p $folder`;
										my $worker_id = &subs::random_string_creator(10);
										my $priority = $folder . '/priority.txt';
										my $pr = eval { return decode_json read_file($priority) } || {};
										until ($pr->{$appter->[0]->{'uuid'}}->{'state'} ne 'working' || $pr->{$appter->[0]->{'uuid'}}->{'time'} < &subs::rightNow() - 6000) {
											sleep .5;
											$pr = eval { return decode_json read_file($priority) } || {};
										}
										$pr->{$appter->[0]->{'uuid'}}->{'state'} = 'working';
										$pr->{$appter->[0]->{'uuid'}}->{'time'} = &subs::rightNow();
										$pr->{$appter->[0]->{'uuid'}}->{'worker'} = $worker_id;
										my $jpr = encode_json $pr;
										write_file($priority, $jpr);
										my $path = $folder . '/' . &subs::random_string_creator(23) . '.png.enc';

										$file_data->{'thumb'} = $path;
										$file_data->{'server_time'} = &subs::rightNow();
										$file_data = &subs::file_media_information($file_data,$filename);
										write_file($filename, $data);
										my $encrypt =	`openssl enc -e -k "$secret" -$encryption_standard -pbkdf2 -in $filename -out $path`;
										my $appt = &subs::db_select('appointments', undef, { uuid => $appter->[0]->{'uuid'}, app => $appter->[0]->{'app'} })->hashes->[0];
										$atf = eval { return decode_json $appt->{'file'} } || [];
										my @natf = grep { $_->{'uuid'} eq $file_data->{'uuid'} } @{$atf};
										if (-e $natf[0]->{'thumb'}) { my $natfthumb = $natf[0]->{'thumb'}; `shred -u $natfthumb`; }
										@{$atf} = grep { $_->{'uuid'} ne $file_data->{'uuid'} } @{$atf};

										push @{$atf}, $file_data;
										my $jdata = encode_json $atf;
										&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $jdata }, { uuid => $appter->[0]->{'uuid'}, app => $appter->[0]->{'app'} });
										$pr = eval { return decode_json read_file($priority) } || {};
										delete $pr->{$appter->[0]->{'uuid'}};
										if (scalar keys %{$pr} == 0) {`shred -u $priority`; }
										else {
											$jpr = encode_json $pr;
											write_file($priority, $jpr);
										}
									}
									&subs::subprocessor(sub {
								    Mojo::IOLoop->reset;

										`shred -u $filename`;
									}, { name => 'thumb shredder' });
								}
							}
							$data = $full_data unless (defined $data && length $data);
							$data ? $c->render_file(data => $data) : $c->render(text => 'none');
							return;
						}
					}
					last;
				}
			}
		}
		elsif ($c->param('duty')) {
			my $data = read_file($file);
			my $ft = File::Type->new();
			my $fd = $ft->checktype_contents($data);
			my @ext = split /\./, $file;
			my $ext = $ext[-1];
			my $server_time;
			if (-e $file) {
				my @stat = stat($file);
				$server_time = $stat[10] * 1000;
			}
			return {
				data => $data,
				image => 'data:' . $fd . ';base64,' . encode_base64($data,''),
				fd => $fd,
				timestamp => $server_time,
				ext => $ext
			};
		}
		elsif ($device eq 'mobile') {
			if (-e $file) {
				if ($c->param('subtitle')) {
					my $sub_file = $file . '.vtt';
					if (-e $sub_file) {
						my $data = read_file($sub_file);
						$sub_file ? $c->render_file(filepath => $sub_file) : $c->render(text => 'WEBVTT');
						return;
					}
					else {
						my $command = 'ffmpeg -i ' . &subs::terminal_name($file) . ' -map 0:s:0 ' . &subs::terminal_name($sub_file);
						`$command`;
						if (-e $sub_file) {
							my $data = read_file($sub_file);
							$data ? $c->render_file(data => $data, type => 'text/vtt') : $c->render(text => 'WEBVTT');
							return;
						}
						else {
							return $c->reply->not_found;
						}
					}
				}
				if ($c->param('thumb')) {
					my $data;
					if ($file_data->{'uuid'} && ! -e $file_data->{'thumb'} && $thumbnail_size ne 'none') {
						my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $file, app => $appter->[0]->{'app'}, type => $file_data->{'type'}, is_thumb => 1 });
						$file_data->{'type'} = $type;
						$file_data->{'thumb'} = $destination . $asset;

						$file_data = &thumbnail_creator($file_data);
						$data = read_file($file_data->{'thumb'});
						$data ? $c->render(data => $data) : $c->render(text => 'none');
						return;
					}
					else {
						my $filename = $tdir . '/' . &subs::random_string_creator(20) . '.png';
						my $command = 'ffmpeg -ss 00:01:30.010 -i ' . &subs::terminal_name($file) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';
						my $data = `$command`;
						$data ? $c->render_file(data => $data) : $c->render(text => 'none');
						return;
					}
				}
				elsif (grep { $ext eq $_ } qw/xcf tiff/) {
					my $t_file = &subs::terminal_name($file);
					my $c_command = 'magick "' . $file . '[0]" -alpha on -background none -flatten -resize 256x256 png:-';
					my $converted = `$c_command`;
					my $data =  $converted;
					$c->render_file(data => $data);
				}
				else {
					my $sdata = read_file($file);
					$sdata ? $c->render_file('data' => $sdata) : $c->render(text => 'none');
					return;
				}
			}
		}
		else {
			if (-e $file) {
				if ($c->param('subtitle')) {
					my $sub_file = $file . '.vtt';
					if (-e $sub_file) {
						my $data = read_file($sub_file);
						$sub_file ? $c->render_file(filepath => $sub_file) : $c->render(text => 'WEBVTT');
						return;
					}
					else {
						my $command = 'ffmpeg -i ' . &subs::terminal_name($file) . ' -map 0:s:0 ' . &subs::terminal_name($sub_file);
						`$command`;
						if (-e $sub_file) {
							my $data = read_file($sub_file);
							$data ? $c->render_file(data => $data, type => 'text/vtt') : $c->render(text => 'WEBVTT');
							return;
						}
						else {
							return $c->reply->not_found;
						}
					}
				}
				if ($c->param('thumb')) {
					my $data;
					if ($file_data->{'uuid'} && ! -e $file_data->{'thumb'} && $thumbnail_size ne 'none') {
						my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $file, app => $appter->[0]->{'app'}, type => $file_data->{'type'}, is_thumb => 1 });
						$file_data->{'type'} = $type;
						$file_data->{'thumb'} = $destination . $asset;

						$file_data = &thumbnail_creator($file_data);
						$data = read_file($file_data->{'thumb'});
						$data ? $c->render(data => $data) : $c->render(text => 'none');
						return;
					}
					else {
						my $filename = $tdir . '/' . &subs::random_string_creator(20) . '.png';
						my $duration = $c->param('duration');
						my @folder = split /\//, $file;
						my $tfile = pop @folder;
						my $folder = join '/', @folder;
						my $thumb_folder = $folder . '/thumbs';
						my $tfd = &subs::terminal_name($thumb_folder);
						`mkdir -p $tfd` unless -e $thumb_folder;
						my @tfile = split /\./, $tfile;
						pop @tfile;
						if ($c->param('chapter') eq 'ya') {
							$tfile = (join '.', @tfile) . ' ' . $c->param('id') . '.png';
							if ($c->param('end_time')) {
								$duration = (($c->param('end_time') - $c->param('start_time')) / 2 + $c->param('start_time'));
							}
							else {
								$duration = $c->param('start_time') + 5;
							}
						}
						else {
							$tfile = (join '.', @tfile) . '.png';
						}
						$tfile = $thumb_folder . '/' . $tfile;
						if ( -e $tfile && !$c->param('position')) {
							$data = read_file($tfile);
						}
						else {
							my $save = 1;
							if ($c->param('position')) {
								$duration = $c->param('position');
								$save = 0;
							}
							elsif ($c->param('chapter') ne 'ya') {
								if ($duration < 10) {
									$duration = '00:00:01.000';
								}
								elsif ($duration < 60) {
									$duration = '00:00:12.000';
								}
								elsif ($duration < 120) {
									$duration = '00:01:01.000';
								}
								else {
									$duration = '00:02:00.020';
								}
							}
							my $command = 'ffmpeg -ss ' . $duration . ' -i ' . &subs::terminal_name($file) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';
							$data = `$command`;

							write_file($tfile, $data) if $save == 1;
						}
					}
					$data ? $c->render_file(data => $data) : $c->render(text => 'none');
					return;
				}
				elsif (grep { $ext eq $_ } qw/xcf tiff/) {
					my $t_file = &subs::terminal_name($file);
					my $c_command = 'magick "' . $file . '[0]" -alpha on -background none -flatten -resize 256x256 png:-';
					my $converted = `$c_command`;
					my $data =  $converted;
					$c->render_file(data => $data);
				}
				else {
					$file ? $c->render_file('filepath' => $file) : $c->render(text => 'none');
					return;
				}
			}

			else {
				$c->render('text' => '');
				return;
			}
		}
	}
	else {
		$c->render('text' => 'no');
		return;
	}
}


sub appointment_writer($c,$app) {
	my ($appt_header,$db_written);
	$c = &subs::controller_builder() unless $c;
#	&subs::cache_delete({ app => $app->{'app'}, context => 'template' });
	$app->{'server_time'} = $app->{'server_time'} || $c->param('server_time') || &subs::rightNow();
	$app->{'timestamp'} = $app->{'server_time'} unless $app->{'timestamp'};
	$app->{'browser_tab_id'} = $c->param('browser_tab_id') if $c->param('browser_tab_id') && !$app->{'browser_tab_id'};
	my $remote_address = $app->{'remote_address'};
	delete $app->{'remote_address'};
	my $timestamp = $app->{'timestamp'};
	my $server_time = $app->{'server_time'};
	$app->{'device'} = $device;
	$app->{'uuid'} = $app->{'uuid'} || &subs::random_string_creator(90);
	if ($app->{'timestamp'} <= $app->{'server_time'} + 1000) {
		$app->{'seen'} = 'yes';
	}
	my ($db,$database,$sql) = &subs::database_grabber();
	my $init = &subs::setting_initializer($app->{'app'},$app->{'timestamp'});
	$app->{'app'} = $init->{'app'};
	($app->{'app'},undef) = &subs::typesetter($app->{'app'});
	my $settings = &subs::settings_grabber({ app => $app->{'app'} });
	if ($app->{'type'} eq 'usual' || $app->{'type'} eq 'start' || $app->{'type'} eq 'record') {
		&subs::db_insert('appointments', $app);
		$appt_header = &subs::appt_header_printer({ app => $app->{'app'}, timestamp => $app->{'timestamp'} });
		$db_written = 1;
		my ($model,$options);
		($model,$options,$app->{'model'},$app->{'options'}) = &subs::usual_appointment_maker($app,$settings);
		if ($model->{'unit'} && !$app->{'unit'}) {
			$app->{'unit'} = $model->{'unit'};
		}
		if ($model->{'quantity'} && !$app->{'quantity'}) {
			$app->{'quantity'} = $model->{'quantity'};
		}
	}

	my $warranty_holder = $app->{'timestamp'} > $app->{'server_time'} ? $app->{'timestamp'} : $app->{'server_time'};
	$app->{'warranty'} = $app->{'warranty'} || &subs::ago_calc(($init->{'warranty'} || '-10y'), $warranty_holder);
	$app->{'project'} = $settings->{'t_project'} unless $app->{'project'};
	$app->{'pos'} = $settings->{'pos'} unless $app->{'pos'};


	if ($app->{'type'} eq 'record') {
		my $recording_type = &subs::setting_grabber({ app => $app->{'app'}, setting => 'record' });
		my $dat = { recorder => $recording_type };

		if ($recording_type eq 'video') {
			$app->{'seen'} = undef;
		#	$dat->{'camera'} = $camera;

		}
		elsif ($recording_type eq 'audio') {
			$app->{'seen'} = undef;
		}
		elsif ($recording_type eq 'screen') {
			$app->{'seen'} = undef;
		}
		elsif ($recording_type eq 'security') {
			&record_video({ app => $app->{'app'}, uuid => $app->{'uuid'}, timestamp => $app->{'timestamp'} }) if $app->{'seen'} eq 'yes';
		}
		else {
			&record_audio({ app => $app->{'app'}, uuid => $app->{'uuid'}, timestamp => $app->{'timestamp'} }) if $app->{'seen'} eq 'yes';
		}
		$app->{'data'} = encode_json $dat;
	}



	if ($app->{'uuid'} && 0) {
		my $pa = &subs::db_query('select * from appointments where uuid=?', $app->{'uuid'});
		my $prev = $pa->hashes->[0];
		if ($prev->{'app'}) {
			my $duration = ($prev->{'duration'} + (&subs::rightNow() - $prev->{'timestamp'}));
#			&subs::db_query('update appointments set duration=?, timestamp=? where uuid=?', $duration, $app->{'timestamp'}, $app->{'uuid'});
			&subs::db_update('appointments', { duration => $duration, timestamp => $app->{'timestamp'} }, { uuid => $app->{'uuid'}, app => $app->{'app'} });
		}
		else {
			&subs::db_insert('appointments', $app);
			$db_written = 1;
		}
	}
	if ($app->{'type'} eq 'stop') {

		my $appts = &subs::db_query('select * from appointments where app=? and (type=? or type = ? ) and timestamp < ? order by timestamp asc', $app->{'app'},'start','record',$app->{'timestamp'})->hashes;
		return {} unless scalar @{$appts} > 0;
		foreach my $appt ( @{$appts} ) {
			$app->{'type'} = 'stop';
			$app->{'duration'} = $appt->{'timestamp'} - $app->{'timestamp'};
			$app->{'uuid'} = $appt->{'uuid'};
			&subs::db_update('appointments', { stop_timestamp => $app->{'timestamp'}, stop_seen => 'yes', duration => $app->{'duration'}, type => $app->{'type'}, server_time => &subs::rightNow() }, { uuid => $appt->{'uuid'}, app => $app->{'app'} });
			$db_written = 1;
			$appt_header = &subs::appt_header_printer({ app => $app->{'app'}, timestamp => $app->{'timestamp'} });
			my $recording_type = &subs::setting_grabber({ app => $app->{'app'}, setting => 'record' }) || 'system';
			if ($appt->{'type'} eq 'record') {
				my $dat = eval { return decode_json $appt->{'data'} } || {};

				if ($dat->{'recorder'} eq 'security') {
					if ($app->{'seen'} eq 'yes') {
						&record_video_stop({ app => $app->{'app'}, timestamp => $appt->{'timestamp'}, uuid => $appt->{'uuid'} }) if $appt->{'uuid'};
						next;
					}
					else { $app->{'type'} = 'record'; };
				}
				elsif ($dat->{'recorder'} eq 'system') {
					if ($app->{'seen'} eq 'yes') {
						&record_audio_stop({ app => $appt->{'app'}, timestamp => $appt->{'timestamp'}, uuid => $appt->{'uuid'} }) if $appt->{'uuid'};
						next;
					}
					else { $a->{'type'} = 'record'; };
				}
				else {
					&Websocket::send('music', { console => 'jpStop(\'' . $appt->{'app'} . '\',\'' . $dat->{'recorder'} . '\',\'' . $appt->{'uuid'} . '\');' });
				}
			}



			&subs::intelligent_automation_toggle({ appt_uuid => $app->{'uuid'}, app => $app->{'app'}, 'state' => 'off', timestamp => $app->{'timestamp'}, remote_address => $remote_address });
			my $sources = &subs::db_select('appointments', undef, { source_uuid => $app->{'uuid'} })->hashes;
			my $options = eval { return decode_json $appt->{'options'} } || [];
			my $model = eval { return decode_json $appt->{'model'} } || {};
			push @{$options}, $model if $model->{'uuid'};

			my %so_seen;
			foreach my $so ( @{$sources} ) {
				next if $so_seen{ $so->{'uuid'} }++;
				push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
				if ( $so->{'type'} eq 'start' ) {
					my $dur = $so->{'timestamp'} - $timestamp;


					my @current_option = grep { $_->{'name'} eq $so->{'app'} } @{$options};
					my $co = $current_option[0];
					my $so_data = {
						duration => $dur,
						server_time => $server_time,
					};
					my $ts = $timestamp;
					if ($co->{'delay_stop'}) {
						my $t = &subs::time_abbrev_translator($co->{'delay_stop'});
						$ts = $ts + $t;
						$dur = $dur + $t;
						$so_data->{'duration'} = $dur;
						$so_data->{'stop_timestamp'} = $ts;
					}
					$so_data = { stop_timestamp => $ts, duration => $dur, server_time => $server_time };
					if ($ts <= &subs::rightNow()) {
						$so_data->{'type'} = $app->{'type'};
						$so_data->{'stop_seen'} = 'yes';
						$so_data->{'stop_timestamp'} = $app->{'timestamp'}
					}

					&subs::db_update('appointments', $so_data, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
					&budget_runner($so->{'app'});
					&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'off', timestamp => $ts, remote_address => $remote_address });
					&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
				}
			}
			&subs::db_update('appointments', { stop_timestamp => $app->{'timestamp'}, stop_seen => 'yes', duration => $app->{'duration'}, type => $app->{'type'}, server_time => &subs::rightNow() }, { uuid => $appt->{'uuid'}, app => $app->{'app'} });
		}
	}
	elsif ($app->{'type'} eq 'image' || $app->{'type'} eq 'video') {
		my $appt = &subs::db_query('select type,file,timestamp,uuid from appointments where app = ? and timestamp <= ? and (type=? or type=?)', $app->{'app'}, $app->{'timestamp'}, 'start', 'record')->hashes->[0];
		my $uuid = $appt->{'uuid'};
		if ($uuid) {
			$app->{'type'} = $appt->{'type'};
			$app->{'timestamp'} = $appt->{'timestamp'};
			$app->{'uuid'} = $uuid;
			my $file = eval { return decode_json $appt->{'file'} } || [];
			my $new_file = eval { return decode_json $app->{'file'} } || [];
			push @{$file}, @{$new_file};
			$app->{'file'} = encode_json $file;
			&subs::db_update('appointments', $app,
			{
				uuid => $uuid,
				app => $app->{'app'}
			});
		} else {
			&subs::db_insert('appointments', $app);
		}
	}
	else {
		if ($app->{'type'} eq 'start' || $app->{'type'} eq 'record') {
			&subs::intelligent_automation_toggle({ appt_uuid => $app->{'uuid'}, app => $app->{'app'}, 'state' => 'on', timestamp => $app->{'timestamp'}, remote_address => $remote_address });
			if ($app->{'stop_timestamp'}) {
				&subs::intelligent_automation_toggle({ appt_uuid => $app->{'uuid'}, app => $app->{'app'}, 'state' => 'off', timestamp => $app->{'stop_timestamp'}, remote_address => $remote_address });
			}

			if ($app->{'type'} eq 'record') {
				my $jdata;

				my $recording_type = &subs::setting_grabber({ app => $app->{'app'}, setting => 'record' }) || 'system';
				my $dat = { recorder => $recording_type };
				if ($recording_type eq 'video') {
					$app->{'seen'} = undef;
					#$dat->{'camera'} = $camera;
				}
				elsif ($recording_type eq 'audio') {
					$app->{'seen'} = undef;
				}
				elsif ($recording_type eq 'screen') {
					$app->{'seen'} = undef;
				}
				elsif ($recording_type eq 'video_front') {
				#	$dat->{'camera'} = $camera;
				}
				elsif ($recording_type eq 'security') {
					&record_video({ app => $app->{'app'}, uuid => $app->{'uuid'}, timestamp => $app->{'timestamp'} }) if $app->{'seen'} eq 'yes';
				}
				else {
					&record_audio({ app => $app->{'app'}, uuid => $app->{'uuid'}, timestamp => $app->{'timestamp'} }) if $app->{'seen'} eq 'yes';
				}
				$app->{'data'} = encode_json $dat;

			}
		}
		if ($db_written == 1) {
			&subs::db_update('appointments', $app, { app => $app->{'app'}, uuid => $app->{'uuid'} });
		} else {
			&subs::db_insert('appointments', $app);
		}
	}
	# a transaction with an account is a money move, so it is written to the
	# warehouse ledger too; the budget and the warehouse then read one store
	&warehouse_money_mirror($app);
	&Websocket::send('tab', { console => 'calculator();' });
	&Websocket::send('tab', { console => 'appointmentDetailGrabber("' . $app->{'app'} . '","' . $app->{'uuid'} .'");' });
	&Websocket::send('tab', { console => 'continent_record({\'uuid\':\'' . $app->{'uuid'} . '\', \'app\':\'' . $app->{'app'} .'\',\'purpose\':\'app\',\'timestamp\':\'' . $app->{'timestamp'} . '\',\'navigation\':"once" });' });
	my $cv = &centre_view_grabber({ c => $c, app => &subs::unformat_name($app->{'app'}), timestamp => &subs::rightNow(), cached => 'no' });
	&budget_runner($app->{'app'});
	# every run: a scope on the each_run cadence queues an evaluation as soon as it
	# has run, throttled by a Minion lock so a burst is one run, not many
	&subs::evaluation_run_trigger($app->{'app'}, $app);

	if (1 == 1 && $app->{'app'}) {
		my $params = Mojo::Parameters->new(%{$app});
		$params = $params->to_string;
		my $url = '/manager/appointment/writer';# . $params;
		#&subs::subprocessor(sub {
		#	&remote_relay_request($c, { dissemination => 'yes', url => $url, params => $app, type => 'post', override => 'manual' });
		#});
	}

	return $app;
}

post '/manager/appointment/writer' => sub ($c) {
	my $parameters = $c->req->body_params->to_hash;
	&appointment_writer($c,$parameters);
	$c->render(json => $parameters);
};




my (@appointments,@results);
get '/' => sub ($c) {
	my $homepage;
	my $user_agent = $c->req->headers->user_agent;
	my $remote_signatorial = $c->param('signatorial');
	my $signatorial = &subs::signatorial_designer();
	if ($c->param('signatorial')) {
		my $rs = &subs::decrypter(&subs::shorthand_name(&subs::rightNow(), 5) . &subs::shorthand_name($signatorial, 5), $remote_signatorial);

		if ($rs eq $signatorial) {
			$homepage = $signatorial;
		} else {
			$homepage = 'dunno';
		}
	} else {
		$homepage = &homepage_maker($c);
	}
	$c->render('text' => $homepage);
};

get '/manager/home' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $homepage = &homepage_maker($c);
	$homepage = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'home', contents => $homepage }, $timestamp);
	$c->render('text' => $homepage);
};

sub homepage_maker($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	unless ($database) {
		$c->render(template => 'guest_layouts/denial');
	}
	my $articulation;
	my $port = $c->req->url->base->port;
	my $server_time = &subs::rightNow();
	my $name = &subs::setting_grabber({ app => 'me', setting => 'my_name' }) || 'Home';
	$articulation = &subs::db_query('select * from magazine where status=? and timestamp <= ? and warranty >= ? order by timestamp DESC','publish', $server_time, $server_time);
	my $magazine_categories = [];# = $mag_cat->hashes;
	my $articles = $articulation->hashes;
	foreach my $mc ( @{$articles} ) {
		unless ( grep { $_->{'app'} eq $mc->{'category'} } @{$magazine_categories}) {
			push @{$magazine_categories}, { app => $mc->{'category'} };
		}
	}
	if ($c->param('category')) {
		$articulation = &subs::db_query('select * from magazine where status=? and category=? and timestamp <= ? and warranty >= ? order by timestamp DESC','publish',$c->param('category'), $server_time, $server_time);
	}
	else {
		$articulation = &subs::db_query('select * from magazine where status=? and timestamp <= ? and warranty >= ? order by timestamp DESC','publish', $server_time, $server_time);
	}
	$articles = $articulation->hashes;
	foreach my $mc ( @{$articles} ) {
		$mc->{'public'} = &subs::setting_grabber({ app => &subs::unformat_name($mc->{'title'}), setting => 'public' });

	}
	my $ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/manager/ws';
	my $mail_ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/mail/ws';
	my $paperboy_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/observer/ws';
	my ($website,$header) = &website_preloader($c);
	my $my_name = $c->param('name') || &subs::setting_grabber({ app => 'me', setting => 'my_name' });
	my %data = (
		template => 'homepage',
		title => $name,
		articles => $articles,
		mail_ws_url => $mail_ws_url,
		paperboy_url => $paperboy_url,
		website => $website,
		header => $header,
		my_name => $my_name,
		magazine_categories => $magazine_categories,
		config => &subs::config_reader(),
		device => &subs::device_setter(),
		string => $random_caching_string,
		pseudonyms => &pseudonym_maker('manager',''),
		ws_url => $ws_url,
		advertise_watching => &subs::setting_grabber({ app => 'me', setting => 'advertise_watching' })
	);
	unless ($c->param('window_maker')) {
		$data{'layout'} = 'homepage';
	}
	my $homepage = $c->render_to_string(
		%data
	);
	return $homepage;
}

get '/manager/register_grabber' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $returner = &register_grabber($app);
	$c->render(json => $returner);
};

sub register_grabber($app) {
	my $timestamp = &subs::rightNow();
	my $returner = { timestamp => $timestamp };
	my $c = &subs::controller_builder();
	foreach my $att ( qw/model option option_category subcategory/ ) {
		$returner->{'html'} .= $c->render_to_string(
			template => 'pos/attributes',
			att => $att,
			a => $app
		);
	}
	return $returner
}

get '/manager/measures' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $settings = &subs::settings_grabber({ app => 'measures' });
	my $measures = eval { return decode_json $settings->{'measures'} } || $gb::measures;
	if ( scalar keys %{$measures} == 0 ) { $measures = $gb::measures; }
	my $written = 0;
	foreach my $m ( keys %{$measures} ) {
		unless ($measures->{$m}->{'uuid'}) {
			$measures->{$m}->{'uuid'} = &subs::random_string_creator(25);
			delete $measures->{$m}->{'symbol'};
			$written = 1;
		}
	}
	if ($written == 1) {
		my $jmeasures = encode_json $measures;
		&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
	}
	my $contents = $c->render_to_string(
		template => '/measures/measures',
		timestamp => $timestamp,
		settings => $settings,
		measures => $measures
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'measures', contents => $contents }, $timestamp);

	$c->render(json => { window => $window });
};

post '/manager/measures/assign' => sub($c) {
	my $mc_measure = $c->param('mc_measure');
	my $mc_app = $c->param('mc_app');
	my $ms_measure = $c->param('ms_measure');
	my $ms_uuid = $c->param('ms_uuid');
	my $ms_name = $c->param('ms_name');

	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) };
	foreach my $m ( grep { $_ eq $ms_measure } keys %{$measures} ) {
		if ($measures->{$m}->{'uuid'} eq $ms_uuid) {

			my $ameasure = eval { return decode_json &subs::setting_grabber({ app => $mc_app, setting => 'app_measures' }) };

			if ($ameasure->{$mc_measure}) {
				$measures->{$m}->{'app'} = &subs::unformat_name($mc_app);
				$measures->{$m}->{'app_measure'} = &subs::unformat_name($mc_measure);
				$measures->{$m}->{'pv'} = $ameasure->{$measures->{$m}->{'app_measure'}}->{'value'} if $ameasure->{$measures->{$m}->{'app_measure'}}->{'value'};
			}
		}
	}
	my $jmeasures = encode_json $measures;
	&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });

	$c->render(json => $measures);
};

post '/manager/measures/edit' => sub($c) {
	my $measure = eval { return decode_json $c->param('measure') } || {};
	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) };
	foreach my $t ( qw/formulas types/ ) {
 		my @t = $measure->{$t} ? split ',', $measure->{$t} : ();

		$measure->{$t} = \@t;
	}
	if ($measure->{'m'}) {
		if ($measure->{'uuid'} eq 'new') {
			$measure->{'uuid'} = &subs::random_string_creator(26);
			until ( !$measures->{$measure->{'m'}} ) {
				$measure->{'m'} = '_' . $measure->{'m'};
			}
			$measures->{$measure->{'m'}} = $measure;
		} else {

		}

		my $jmeasures = encode_json $measures;
		&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
	}

	$c->render(json => $measure);
};

post '/manager/measures/delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) } || {};
	foreach my $m ( keys %{$measures} ) {
		if ($measures->{$m}->{'uuid'} eq $uuid) {
			delete $measures->{$m};
		}
	}

	my $jmeasures = encode_json $measures;
	&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
	$c->render(json => { measures => $measures });

};

get '/manager/market' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $settings = &subs::settings_grabber({ app => 'market' });
	my $contents = $c->render_to_string(
		template => 'market/market',
		timestamp => $timestamp,
		settings => $settings
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'market', contents => $contents }, $timestamp);

	$c->render(json => { window => $window });
};

# A process viewer for the machine (the Monitor app): CPU/memory graphs plus the
# process list, read straight from /proc. The old start-menu htop figure came
# from `times` inside a prefork master that spent its life blocked in run(), so
# its numbers were nonsense; cumulative jiffies per pid plus a difference taken
# in the browser are correct no matter which prefork worker answers. On Termux
# the same reads work for JawnOS's own processes (shared UID); other apps'
# states are hidden and are simply skipped.
get '/manager/process_monitor' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $contents = $c->render_to_string(
		template => 'monitor/monitor',
		timestamp => $timestamp
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'process_monitor', contents => $contents }, $timestamp);
	$c->render(json => { window => $window });
};

get '/manager/process_monitor/data' => sub($c) {
	my $clk = 100;   # CLK_TCK

	# memory (KB)
	my ($mem_total, $mem_avail) = (0, 0);
	if (open(my $mf, '<', '/proc/meminfo')) {
		while (my $l = <$mf>) {
			$mem_total = $1 if $l =~ /^MemTotal:\s+(\d+)/;
			$mem_avail = $1 if $l =~ /^MemAvailable:\s+(\d+)/;
			last if $mem_total && $mem_avail;
		}
		close $mf;
	}

	# uptime, to turn each pid's starttime into an age. Android denies
	# /proc/uptime to apps, so the age is simply unknown there (-1).
	my $uptime;
	if (open(my $uf, '<', '/proc/uptime')) {
		my $ul = <$uf>;
		close $uf;
		$uptime = $1 if $ul && $ul =~ /^([\d.]+)/;
	}

	# per-core CPU: cumulative total and idle jiffies
	my @cpus;
	if (open(my $st, '<', '/proc/stat')) {
		while (my $l = <$st>) {
			next if $l =~ /^cpu\s/;               # the aggregate line
			last unless $l =~ /^cpu(\d+)\s+(.*)$/;
			my @v = split ' ', $2;
			my $idle = ($v[3] // 0) + ($v[4] // 0);   # idle + iowait
			my $total = 0;
			$total += ($_ // 0) for @v;
			push @cpus, { t => $total, i => $idle };
		}
		close $st;
	}

	my @procs;
	for my $d (glob('/proc/[0-9]*')) {
		(my $pid = $d) =~ s{.*/}{};
		open(my $sf, '<', "$d/stat") or next;
		my $line = <$sf>;
		close $sf;
		next unless defined $line;
		my $open = index($line, '(');
		my $close = rindex($line, ')');
		next if $open < 0 || $close < 0;
		my $comm = substr($line, $open + 1, $close - $open - 1);
		my @f = split ' ', substr($line, $close + 2);
		my $cmd = '';
		if (open(my $cf, '<', "$d/cmdline")) {
			local $/;
			$cmd = <$cf>;
			close $cf;
			$cmd =~ s/\0/ /g;
			$cmd =~ s/\s+$//;
		}
		$cmd = $comm if !defined $cmd || $cmd eq '';
		$cmd = substr($cmd, 0, 90);
		my $age = -1;
		if (defined $uptime && defined $f[19]) {
			$age = int($uptime - $f[19] / $clk);
			$age = 0 if $age < 0;
		}
		push @procs, { p => $pid, pp => $f[1], t => ($f[11] + $f[12]), r => $f[21], a => $age, n => $cmd };
	}
	$c->render(json => { at => &subs::rightNow(), clk => $clk, mem_total => $mem_total, mem_avail => $mem_avail, cpus => \@cpus, procs => \@procs });
};


# Group warehouse rows for the warehouse app. The warehouse holds both money
# and stock: a money row is one that names an account (or is denominated in a
# currency measure), everything else is stock grouped by place, then item,
# then unit. Used for the place view and for item search.
sub warehouse_grabber($opts) {
	my $search = $opts->{'search'};
	my $places = $opts->{'places'} || [];
	my $rows;
	if (defined $search && $search ne '') {
		$rows = &subs::db_query('select * from warehouse where item like ? order by timestamp asc', '%' . $search . '%')->hashes;
	}
	elsif (scalar grep { $_ ne 'all' } @{$places}) {
		my @ps = grep { $_ ne 'all' } @{$places};
		my $in = join ',', map { '?' } @ps;
		# money rows carry no place, so keep them in view alongside the picked places
		$rows = &subs::db_query("select * from warehouse where place in ($in) or place is null or place = '' order by timestamp asc", @ps)->hashes;
	}
	else {
		$rows = &subs::db_select('warehouse')->hashes;
	}
	my $warehouse = { places => {}, accounts => {}, items => {}, expires => {}, latest => {} };
	my %expires_cache;
	foreach my $r ( @{$rows} ) {
		my $unit = $r->{'unit'} || 'each';
		my $qty = &subs::numeric_formatter($r->{'quantity'}) + 0;
		# the three faces: stock on a place, a money move, and the balance anchors
		# (inventory). The anchors and stock belong to the Levels view; the money
		# moves are the Moves view's, so they are left out here to keep a
		# snapshot from being counted twice.
		my $kind = $r->{'kind'};
		$kind = ($r->{'type'} eq 'inventory' ? 'inventory' : (($r->{'account'} && $r->{'account'} ne '') ? 'money' : 'stock')) if !defined $kind || $kind eq '';
		if ($kind eq 'money') { next; }
		if ($kind eq 'inventory') {
			my $acct = $r->{'account'} || $r->{'item'} || 'cash';
			my $cur = $r->{'currency'} || $unit;
			$warehouse->{'accounts'}->{$acct}->{$cur} = ($warehouse->{'accounts'}->{$acct}->{$cur} || 0) + $qty;
		}
		elsif ($r->{'item'}) {
			my $item = $r->{'item'};
			my $place = ($r->{'place'} && $r->{'place'} ne '') ? $r->{'place'} : 'unplaced';
			$warehouse->{'places'}->{$place}->{$item}->{$unit} = ($warehouse->{'places'}->{$place}->{$item}->{$unit} || 0) + $qty;
			$warehouse->{'items'}->{$item}->{$place}->{$unit} = ($warehouse->{'items'}->{$item}->{$place}->{$unit} || 0) + $qty;
			unless (defined $expires_cache{$item}) {
				$expires_cache{$item} = &subs::warehouse_item_expires($item);
			}
			if ($expires_cache{$item}) {
				$warehouse->{'expires'}->{$item} = $expires_cache{$item};
				my $ts = &subs::numeric_formatter($r->{'timestamp'}) + 0;
				$warehouse->{'latest'}->{$item} = $ts if $ts > ($warehouse->{'latest'}->{$item} || 0);
			}
		}
	}
	return $warehouse;
}

# The warehouse as one ledger of moves, stock and money together. A stock row is
# already signed - a pull is negative, an addition positive - and a money move is
# the ledger row mirrored from the transaction that produced it (an expense is
# stored negative, an income positive, a transfer as both), so a single list says
# what left and what came in. The balance snapshots (kind inventory) are anchors,
# not moves, and are left out. Filters: places (stock only - money carries none),
# search, limit.
sub warehouse_moves($opts) {
	my $limit = $opts->{'limit'} || 300;
	my $search = $opts->{'search'};
	my @places = grep { defined $_ && $_ ne '' } @{ $opts->{'places'} || [] };
	my @moves;
	# stock moves: a stock row on a place, already signed
	my $wfilter = "where kind = 'stock'";
	my @wargs;
	if (scalar @places) {
		$wfilter .= ' and place in (' . join(',', map { '?' } @places) . ')';
		push @wargs, @places;
	}
	if (defined $search && $search ne '') { $wfilter .= ' and item like ?'; push @wargs, '%' . $search . '%'; }
	push @wargs, $limit;
	foreach my $r ( @{ &subs::db_query('select * from warehouse ' . $wfilter . ' order by timestamp desc limit ?', @wargs)->hashes } ) {
		my $j = eval { return decode_json($r->{'data'}) } || {};
		push @moves, {
			timestamp => &subs::numeric_formatter($r->{'timestamp'}) + 0,
			kind => 'stock',
			item => $r->{'item'},
			place => $r->{'place'},
			quantity => &subs::numeric_formatter($r->{'quantity'}) + 0,
			unit => $r->{'unit'} || 'each',
			reason => $j->{'reason'} || $r->{'type'} || 'stock',
			source => $j->{'source'},
			source_uuid => $j->{'source_uuid'} || $r->{'app_uuid'},
		};
	}
	# money moves: the ledger's own rows, mirrored from the transactions that
	# carried them, so both this view and the budget read one store
	my $mfilter = "where kind = 'money'";
	my @margs;
	if (defined $search && $search ne '') { $mfilter .= ' and (account like ? or app like ?)'; push @margs, ('%' . $search . '%') x 2; }
	push @margs, $limit;
	foreach my $r ( @{ &subs::db_query('select * from warehouse ' . $mfilter . ' order by timestamp desc limit ?', @margs)->hashes } ) {
		my $amt = $r->{'total'};
		$amt = $r->{'amount'} unless defined $amt && $amt =~ /[0-9]/;
		$amt = &subs::numeric_formatter($amt) + 0;
		next unless $amt;
		push @moves, {
			timestamp => &subs::numeric_formatter($r->{'timestamp'}) + 0,
			kind => 'money',
			item => $r->{'account'},
			place => '',
			quantity => $amt,
			unit => $r->{'currency'} || 'CAD',
			reason => $r->{'movement'},
			source => $r->{'app'},
			source_uuid => $r->{'uuid'},
			money => 1,
		};
	}
	@moves = sort { $b->{'timestamp'} <=> $a->{'timestamp'} } @moves;
	# each source is capped at $limit before the merge; the list is not capped
	# again, or a busy money stream would crowd out the stock moves behind it
	return \@moves;
}

# A money move is a warehouse row. Every transaction with an account is written
# to the warehouse as it is recorded - the same fields under the same names, so
# the budget can read the ledger without knowing it moved - and the row is keyed
# by the source transaction's uuid, so a re-write or a backfill cannot double it.
# kind='money' marks it; type and movement keep what the transaction was.
sub warehouse_money_mirror($row) {
	return &subs::warehouse_money_mirror($row);
}

get '/manager/warehouse' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $settings = &subs::settings_grabber({ app => 'warehouse' });
	my $chosen = eval { return decode_json $settings->{'place'} } || ['all'];
	my $places = [ @{$chosen} ];
	# default the levels view to wherever we currently are; the moves ledger
	# reads the places the user actually picked, so it does not hide older stock
	unless (grep { $_ ne 'all' } @{$places}) {
		my $current = &subs::current_place();
		$places = [ $current ] if $current;
	}
	$settings->{'place'} = $places;
	my $warehouse = &warehouse_grabber({ places => $places });
	# the ledger's other face: Moves lists every move (stock and money), Levels
	# the current sums; the window opens on whichever the setting names
	my $moves = (($settings->{'display'} || 'levels') eq 'moves') ? &warehouse_moves({ places => [ grep { $_ ne 'all' } @{$chosen} ], limit => 300 }) : undef;
	my $contents = $c->render_to_string(
		template => 'warehouse/warehouse',
		timestamp => $timestamp,
		settings => $settings,
		warehouse => $warehouse,
		moves => $moves,
		search => ''
	);
	my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'warehouse', contents => $contents }, $timestamp);
	$c->render(json => { window => $window });
};

get '/manager/warehouse/listing' => sub($c) {
	my $search = &subs::unformat_name($c->param('search'));
	my $settings = &subs::settings_grabber({ app => 'warehouse' });
	my $places = eval { return decode_json $settings->{'place'} } || ['all'];
	# the ledger's other face: Levels is what is on hand now, Moves is every move
	# (stock and money) as it happened, signed
	if (($settings->{'display'} || 'levels') eq 'moves') {
		my @picked = grep { $_ ne 'all' } @{$places};
		my $moves = &warehouse_moves({ places => \@picked, search => $search, limit => 300 });
		my $html = $c->render_to_string(
			template => 'warehouse/moves',
			moves => $moves,
			search => $search || ''
		);
		$c->render(json => { html => $html, search => $search });
		return;
	}
	my $warehouse;
	if (defined $search && $search ne '') {
		$warehouse = &warehouse_grabber({ search => $search });
	}
	else {
		$warehouse = &warehouse_grabber({ places => $places });
	}
	my $html = $c->render_to_string(
		template => 'warehouse/listing',
		warehouse => $warehouse,
		places => $places,
		search => $search || ''
	);
	$c->render(json => { html => $html, search => $search });
};

get '/manager/warehouse/journal' => sub($c) {
	my $item = &subs::unformat_name($c->param('item'));
	my $source_uuid = $c->param('source_uuid');
	my ($q,$rows);
	if ($source_uuid) {
		# movements caused by a particular document (transaction/invoice)
		$item = '';
		$q = &subs::db_query('select * from warehouse where app_uuid=? order by timestamp desc limit 200', $source_uuid);
	}
	else {
		$q = &subs::db_query('select * from warehouse where item=? order by timestamp desc limit 200', $item);
	}
	$rows = $q ? $q->hashes : [];
	foreach my $r ( @{$rows} ) {
		$r->{'journal'} = eval { return decode_json $r->{'data'} } || {};
	}
	my $html = $c->render_to_string(
		template => 'warehouse/journal',
		item => $item,
		rows => $rows
	);
	$c->render(json => { html => $html, item => $item, count => scalar @{$rows} });
};

get '/store' => sub ($c) {
	&store_maker($c);
};

get '/manager/store' => sub($c) {

	my $timestamp = $c->param('timestamp');

	my $contents = &store_maker($c);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'store', contents => $contents }, $timestamp);
	$c->render(text => $website);
};


sub store_maker($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $cat = &subs::db_query('select * from settings where (setting=? or setting =?) and value=? and device=?','pos', 'mab','category',$device);
	my $categories = $cat->hashes;
	my $timestamp = &subs::rightNow();
	my $settings = &subs::settings_grabber({ app => 'store' });
	foreach my $s ( @{$categories} ) {
		my $app = $s->{'app'};
		$s->{'settings'} = &subs::settings_grabber({ app => $app });
	}
	my $mail_ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/mail/ws';
	my $paperboy_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/observer/ws';
	my $ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/manager/ws';
	my $advertise_watching = &subs::setting_grabber({ app => 'me', setting => 'advertise_watching' });
	if ($c->param('window_maker') eq 'yes') {
		return $c->render_to_string(
			template => 'store/store',
			string => $random_caching_string,
			categories => $categories,
			ws_url => $ws_url,
			mail_ws_url => $mail_ws_url,
			paperboy_url => $paperboy_url,
			config => &subs::config_reader(),
			advertise_watching => $advertise_watching,
			my_name => $c->session('name'),
			pseudonyms => &pseudonym_maker('manager',''),
			window_maker => $c->param('window_maker'),
			settings => $settings
		);
	}
	else {
		$c->render(
			template => 'store/store',
			layout => 'store',
			string => $random_caching_string,
			categories => $categories,
			ws_url => $ws_url,
			mail_ws_url => $mail_ws_url,
			paperboy_url => $paperboy_url,
			config => &subs::config_reader(),
			advertise_watching => $advertise_watching,
			my_name => $c->session('name'),
			pseudonyms => &pseudonym_maker('manager',''),
			window_maker => $c->param('window_maker')
		);
	}

}

get '/store/category_grabber' => sub ($c) {
	my $category = &subs::unformat_name($c->param('category'));
	my $subcategory = &subs::unformat_name($c->param('subcategory'));
	my $types = eval { return decode_json $c->param('types') } || [];
	my $count = &subs::numeric_formatter($c->param('count') || '');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $itemq = &subs::db_query('select * from settings where setting=? and value=? and device=?','category',$category,$device);

	my $items = $itemq->hashes;
	$items = &store_item_merchandiser($items,$types);
	@{$items} = grep { $_->{'settings'}->{'public'} eq 'on' } @{$items} unless $c->session('privilege') eq 'citizen';
	if ($subcategory) {
		@{$items} = grep { $_->{'settings'}->{'subcategory' . $count} eq $subcategory } @{$items};
	}
	if (scalar @{$types} > 0) {
		my @temp_items;
		foreach my $type ( @{$types} ) {
			push @temp_items, grep { $_->{'settings'}->{'pos'} eq $type || $_->{'settings'}->{'mab'} eq $type } @{$items};
		}
		@{$items} = @temp_items;
	}


	my $subcategories;
	if ($subcategory) {
		$subcategories = &subs::db_query('select * from subcategory where app=?', $subcategory)->hashes;
		$count++;
	}
	else {
		$subcategories = &subs::db_query('select * from subcategory where app=?', $category)->hashes;
	}
	my $subcategories_text;
	foreach my $sub ( @{$subcategories} ) {
		$sub->{'settings'} = &subs::settings_grabber({ app => $sub->{'name'} });
		$subcategories_text  .= '
			<style>
				.store_subcategory[category=' . $category . '][subcategory=' . $sub->{'name'} . '][status=closed] {
					background-color:' .  $sub->{'settings'}->{'colour'} . ';border:solid 2px black;
				}
			</style>
			<div class="store_subcategory hover" count="' . $count . '" status="closed" category="' . $category . '" subcategory="' . $sub->{'name'} . '" style="">' . &subs::format_name($sub->{'name'}) .
			'</div><div style="display:none;padding-left:'. 20 * (1 + $count) . 'px;" class="store_subcategories" category="' . $category . '" subcategory="' . $sub->{'name'} . '"></div>';
	}
	my $rendered = $c->render_to_string(
		template => 'store/category',
		items => $items,
		category => $category
	);
	my $returner = {
		content => $rendered,
		category => $category,
		subcategories => $subcategories_text
	};
	$c->render(json => $returner);
};

post '/store/search' => sub($c) {
	my $search = &subs::unformat_name($c->param('search'));
	my $timestamp = $c->param('timestamp');
	my $types = eval { return decode_json $c->param('types') } || [];
	my $items = &subs::db_query('select distinct(app) as app,* from settings where (setting= ? or setting = ?) and app like ? and device=?', 'pos', 'mab', '%' . $search . '%',$device)->hashes;
	my @temp_items;
	foreach my $st ( @gb::store_types ) {
		push @temp_items, grep { $_->{'value'} eq $st } @{$items};
	}
	@{$items} = sort { $a->{'app'} cmp $b->{'app'} } @temp_items;
	$items = &store_item_merchandiser($items,$types);

	my $rendered = $c->render_to_string(
		template => 'store/category',
		items => $items,
	);
	my $returner = {
		content => $rendered
	};
	$c->render(json => $returner);
};

sub markup_adjuster($markup) {
	if ($markup =~ /%$/gi) {
		$markup =~ s/[^0-9.]//gi;
		$markup = abs(($markup / 100)) + 1;
	}
	return $markup;
}

sub store_item_merchandiser($items,$types) {
	my $universal_markup = &subs::setting_grabber({ app => 'me', setting => 'markup' }) || '5%';
	my $markup = $universal_markup;
	if ($markup =~ /%$/gi) {
		$markup =~ s/[^0-9.]//gi;
		$markup = abs(($markup / 100));
	}

	foreach my $i ( @{$items} ) {
		$i->{'settings'} = &subs::settings_grabber({ app => $i->{'app'} });
		$markup = $i->{'settings'}->{'markup'} || $universal_markup;
		if ($markup =~ /%$/gi) {
			$markup =~ s/[^0-9.]//gi;
			$markup = abs(($markup / 100));
		}
		my $models = &subs::db_query('select * from model where app = ?', $i->{'app'})->hashes;
		my $options = &subs::db_query('select * from option where app = ?', $i->{'app'})->hashes;
		my $seen = 0;
		$i->{'price'} = &subs::numeric_formatter($i->{'price'});
		foreach my $mo ( @{$models}, @{$options} ) {
			# a blank quantity is no quantity at all; left as words it only earned a
			# warning and multiplied as zero anyway
			my $quantity = &subs::numeric_formatter($mo->{'quantity'});
			if ($mo->{'def'} eq 'on') {
				if ($mo->{'price'}) {
					$i->{'price'} += $mo->{'price'} * $quantity;
					$seen += 1;
				}
				elsif ($mo->{'cost'}) {
					$i->{'price'} += $mo->{'cost'} * $quantity * $markup;
					$seen += 1;
				}
			}
		}

		if ($seen == 0) {
			@{$i->{'models'}} = sort { $a->{'price'} cmp $b->{'price'} } @{$models};
			if (scalar @{$i->{'models'}} > 0) {
				if ($i->{'models'}[0]->{'price'}) {
					$i->{'price'} = &subs::numeric_formatter($i->{'models'}[0]->{'price'});
				}
				elsif ($i->{'models'}[0]->{'cost'}) {
					$i->{'price'} = $i->{'models'}[0]->{'cost'} * $markup;
				}
			}
		}
	}
	if (scalar @{$types} > 0) {
		my @temp_items;
		foreach my $type ( @{$types} ) {
			push @temp_items, grep { $_->{'settings'}->{'pos'} eq $type || $_->{'settings'}->{'mab'} eq $type } @{$items};
		}
		@{$items} = @temp_items;
	}
	return $items;

}

get '/store/item' => sub ($c) {
	my $item = {};
	my $manufacturer = &subs::unformat_name($c->param('manufacturer'));
	$item->{'app'} = &subs::unformat_name($c->param('item'));
	$item->{'settings'} = &subs::settings_grabber({ app => $item->{'app'} });
	my @manufacturers;
	$item->{'models'} = &subs::db_query('select * from model where app = ? order by price', $item->{'app'})->hashes;
	$item->{'options'} = &subs::db_query('select * from option where app = ?', $item->{'app'})->hashes;
	my $markup = &markup_adjuster($item->{'settings'}->{'markup'} || &subs::setting_grabber({ app => 'me', setting => 'markup' }) || '5%');

	if ($c->param('quote')) {
		my $q = eval { return decode_json $c->param('quote') } || {};
		foreach my $t ( keys %{$q->{'custom'}} ) {
			foreach my $mo ( @{$q->{'custom'}->{$t}} ) {
				unless ( grep { $mo->{'uuid'} eq $_->{'uuid'} } @{$item->{$t . 's'}}) {
				#	$mo->{'characteristics'} = eval { return encode_json $mo->{'characteristics'} } || undef;
					push @{$item->{$t . 's'}}, $mo
				}
			}
		}


		$item->{'quote'} = $q;
	}


	if (scalar @{$item->{'models'}} > 0) {
		if ($item->{'models'}[0]->{'markup'}) {
			$markup = &markup_adjuster($item->{'models'}[0]->{'markup'});
		}
		if ($item->{'models'}[0]->{'price'}) {
			$item->{'price'} = $item->{'models'}[0]->{'price'};
		}
		elsif ($item->{'models'}[0]->{'cost'}) {
			$item->{'price'} = $item->{'models'}[0]->{'cost'} * $markup;
			$item->{'cost'} = $item->{'models'}[0]->{'cost'};
		}
		else {
			$item->{'price'} = $item->{'settings'}->{'worth'} * $markup;
		}
		$item->{'models'}[0]->{'select'} = 'on';
		foreach my $m (@{$item->{'models'}}) {
			$m->{'table'} = 'model';
		}
	}
	else {
		$item->{'price'} = $item->{'settings'}->{'worth'} * $markup;
	}
	if (scalar @{$item->{'options'}} > 0) {
		foreach my $o (@{$item->{'options'}}) {
			$o->{'table'} = 'option';
		}
	}
	my $option_categories = {};
	foreach my $att ( @{$item->{'models'}}, @{$item->{'options'}} ) {
		if ($att->{'manufacturer'}) {
			push @manufacturers, $att->{'manufacturer'} unless grep { $_ eq $att->{'manufacturer'} } @manufacturers;
		}
		if ($att->{'markup'}) {
			$markup = &markup_adjuster($att->{'markup'});
		}
		if ($att->{'file'}) {
			$att->{'file'} = eval { return decode_json $att->{'file'} } || [];
		}
		if ($att->{'price'}) {

		}
		else {
			$att->{'price'} = &subs::numeric_formatter($att->{'cost'}) * $markup;
		}
		if ($att->{'discount'}) {
			if ($att->{'discount'} =~ /%$/gi) {
				$att->{'discount'} =~ s/[^0-9.]//gi;
				$att->{'discount'} = abs($att->{'price'} * ($att->{'discount'} / 100));
			}
			$att->{'discount'} = abs($att->{'discount'}) * -1;
		}
		$att->{'characteristics'} = eval { return decode_json $att->{'characteristics' } } || [];
		if (my @oc = grep { $_->{'name'} eq 'option_category' } @{$att->{'characteristics'}} ) {
			foreach my $o ( @oc ) {
				my $option_category = &subs::db_select('option_category', undef, { uuid => $o->{'value'} })->hashes;
				if ($option_category->[0]->{'file'}) {
					$option_category->[0]->{'file'} = eval { return decode_json $option_category->[0]->{'file'} } || [];
				}
				$option_category->[0]->{'characteristics'} = eval { return decode_json $option_category->[0]->{'characteristics'} } || [];
				$item->{'option_categories'}->{$option_category->[0]->{'name'}} = $option_category->[0];
				foreach my $occ ( @{$option_category->[0]->{'characteristics'}} ) {
					$item->{'option_categories'}->{$option_category->[0]->{'name'}}->{$occ->{'name'}} = $occ->{'value'};
				}
				push @{$option_categories->{$option_category->[0]->{'name'}}}, $att;
			}
			@{$att->{'characteristics'}} = grep { $_->{'name'} ne 'option_category' } @{$att->{'characteristics'}};
		}
		elsif ((!$att->{'option_category'} || $att->{'option_category'} eq '') && $att->{'table'} eq 'option') {
			push @{$option_categories->{'misc'}}, $att;
		}
	}
	if ($manufacturer) {
		@{$item->{'options'}} = grep { $_->{'manufacturer'} eq $manufacturer } @{$item->{'options'}};
		@{$item->{'models'}} = grep { $_->{'manufacturer'} eq $manufacturer } @{$item->{'models'}};
	}
	if ($item->{'settings'}->{'public'} eq 'on' || $c->session('privilege') eq 'citizen') {
		my $fapptsq = &subs::db_query('select file from appointments where app = ? and file is not null', $item->{'app'})->hashes;
		$item->{'files'} = [];
		foreach my $t ( qw/ specs description / ) {
			$item->{'settings'}->{$t} =~ s/\n/<br>/gi;
		}
		foreach my $f ( @{$fapptsq} ) {
			$f->{'files'} = eval { return decode_json $f->{'file'} } || [];
			foreach my $fi ( grep { $_->{'function'} ne 'receipt' } @{$f->{'files'}} ) {
				push @{$item->{'files'}}, $fi if -e $fi->{'f'} && $fi->{'visible'} ne 'unchecked';
			}
		}
		if (!$item->{'settings'}->{'main_image'} && scalar @{$item->{'files'}} > 0) {
			$item->{'settings'}->{'main_image'} = $item->{'files'}->[0]->{'f'};
		}
		$item->{'template'} = $c->render_to_string(
			template => 'store/item',
			item => $item,
			markup => $markup,
			option_categories => $option_categories,
			manufacturers => \@manufacturers,
			settings => &subs::settings_grabber({ app => 'store' }),
			c => $c
		);
	}
	else {
		$item = { template => $c->render_to_string(template => 'guest_layouts/denial') };
	}
	$c->render(json => $item);
};

get '/manager/store/custom_item/toggle' => sub($c) {
	my $type = $c->param('type');
	my $item = &subs::unformat_name($c->param('item'));
	my $item_categories = &subs::db_select('option_category', undef, { app => $item })->hashes;
	my $template = $c->render_to_string(
		template => 'store/custom_item_selection_input',
		item => $item,
		type => $type,
		item_categories => $item_categories
	);

	$c->render(json => { item => $item, type => $type, template => $template });
};

post '/manager/store/custom_item/add' => sub($c) {
	my $item = &subs::unformat_name($c->param('item'));
	my $type = $c->param('type');
	my $name = &subs::unformat_name($c->param('name'));
	my $cost = $c->param('cost');
	$cost =~ s/[^0-9.]//gi;
	my $price = $c->param('price');
	$price =~ s/[^0-9.]//gi;
	my $tax = $c->param('tax');
	my $has_tax = $c->param('has_tax');
	my $description = $c->param('description');
	my $save_to_item = $c->param('save_to_item');
	my $uuid = &subs::random_string_creator(55);
	my $characteristics;
	if ($type eq 'option') {
		my $oc = &subs::db_select('option_category', undef, { uuid => $c->param('category'), app => $item })->hashes->[0];

		$characteristics = encode_json [{
			name => 'option_category',
			timestamp => &subs::rightNow(),
			uuid => &subs::random_string_creator(27),
			value => $oc->{'uuid'}
		}];
	}
	my $custom = {};
	if ($name) {
		$custom = {
			app => $item,
			name => $name,
			cost => $cost,
			price => $price,
			description => $description,
			uuid => $uuid,
			characteristics => $characteristics
		};
		if ($save_to_item eq 'on') {
			&subs::db_insert($type, $custom);
		}
	}

	&Websocket::send('tab', { console => 'registerGrabber(\'' . $item . '\')' });
	$c->render(json => $custom);
};

get '/manager/store/customer_search' => sub($c) {
	my $search = $c->param('search');
	my $movement = $c->param('movement');
	if ($search) {
		my @search = split ' ', $search;
		my $s = join '%', @search;
		$search = '%' . $s . '%';

		my ($db) = &subs::database_grabber();
		my $results;
		if ($movement eq 'expense') {
			$results = &subs::db_query('select DISTINCT(app) from settings where app like ? and (setting=? or setting=?) and (value=? or value =? or value=? or value=? or value=? or value=?) LIMIT 20', $search,'pos','mab','vendor','vendor','person','government','institution','corporation')->hashes;
		}
		elsif ($movement eq 'income') {
			$results = &subs::db_query('select DISTINCT(app) from settings where app like ? and (setting=? or setting=?) and (value=? or value =? or value=? or value=? or value=? or value=?) LIMIT 20', $search,'pos','mab','vendor','customer','person','government','institution','corporation')->hashes;
		}
		foreach my $r ( @{$results} ) {
			$r->{'uuid'} = &subs::setting_grabber({ app => $r->{'app'}, setting => 'uuid' });
		}
		my $resulted = $c->render_to_string(template => 'search/customer', results => $results);
		$c->render(json => { results => $resulted, count => scalar @{$results} });
	}
	else {
		$c->render(json => { count => 0 });
	}
};


get '/manager/store/customer_load' => sub($c) {
	my ($db) = &subs::database_grabber();
	my $cx = $c->param('cx');
	my $customer = &subs::db_select('settings', undef, { setting => 'uuid', value => $cx })->hashes->[0];
	my $settings = &subs::settings_grabber({ app => $customer->{'app'} });
	my $content = $c->render_to_string(
		template => 'store/customer',
		cx => $cx,
		customer => $customer,
		settings => $settings,
	);
	$c->render(json => { content => $content, cx => $cx, formatted_name => &subs::format_name($customer->{'app'}), settings => $settings });
};

post '/store/quote/save' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $item = $c->param('item');
	my $quote_uuid = $c->param('uuid');
	my $cx = $c->param('cx');
	my $movement = $c->param('movement');
	if ($cx) {
		my $quote = eval { return decode_json $c->param('quote') } || { info => {}, options => [], model => {}, numbers => {}};

		my $customer_s = &subs::db_select('settings', undef, { setting => 'uuid', value => $cx })->hashes->[0];
		my $s = &subs::settings_grabber({ app => $customer_s->{'app'} });
		$quote->{'id'} = &quote_id_maker($quote);# unless $quote->{'id'};
		my $jquote = encode_json $quote;
		&appointment_writer($c, { data => $jquote, movement => $movement, app => $customer_s->{'app'}, duration => &subs::time_abbrev_translator('10s'), timestamp => $timestamp, type => 'quote' });

		$c->render(json => { quote => $quote });
	}
	else {
		$c->render(json => { error => 'no customer' });
	}
};

sub quote_id_maker($quote) {
	my $server_time = &subs::rightNow();
	my $time = localtime($server_time / 1000);

	my $id = ($time->[4] + 1) . ($time->[3]) . ($time->[5] + 1900);
	my $today_quotes = &subs::db_query('select type,data,uuid from appointments where ( type=? or type=? or type=? or type=? ) and timestamp > ? and timestamp < ? order by server_time',
		'order','invoice','quote','purchase', &subs::ago_calc('1d',$server_time), &subs::ago_calc('-1d',$server_time))->hashes;
	my $quote_number = 1;

	foreach my $q ( @{$today_quotes} ) {
		my $qd = eval { return decode_json $q->{'data'} } || {};
		my @qid = split '-', $qd->{'id'};
		$quote_number = $qid[1] + 1 unless $quote_number > $qid[1] + 1;
	}

	$id .= '-' . $quote_number . &subs::shorthand_name(&subs::signatorial_designer(),3);
	return $id;
}

# Move the stock a quote/invoice/sale represents through the warehouse. $sign
# is +1 to apply the movement and -1 to reverse it (when the document is
# deleted or moved back to a quote). Only fires when the item has a place.
sub store_quote_stock($appt,$sign) {
	return unless $appt && $appt->{'data'};
	my $q = eval { return decode_json $appt->{'data'} } || {};
	return unless $q->{'item'};
	return unless ($q->{'movement'} eq 'income' || $q->{'movement'} eq 'expense');
	my $place = &subs::warehouse_place_for($appt->{'app'}, $q->{'item'});
	return unless $place;
	my $quantity = &subs::numeric_formatter($q->{'model'}->{'quantity'} || 1) + 0;
	my $signed = ($q->{'movement'} eq 'income') ? -1 : 1;
	foreach my $i ( split ',', $q->{'item'} ) {
		next unless $i;
		&subs::warehouse_movement({
			item => $i,
			quantity => $quantity * $signed * $sign,
			unit => $q->{'model'}->{'unit'},
			place => $place,
			model => $q->{'model'}->{'uuid'},
			timestamp => $appt->{'timestamp'},
			app_uuid => $appt->{'uuid'},
			type => 'stock',
			reason => ($sign > 0 ? $q->{'movement'} : $q->{'movement'} . '_reversed'),
			source => $appt->{'app'},
			source_uuid => $appt->{'uuid'}
		});
	}
}

post '/store/quote/delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $cx_uuid = $c->param('cx_uuid');
	my $timestamp = $c->param('timestamp');
	my $type = $c->param('type');
	my $server_time = $c->param('server_time');
	my $customer_s = &subs::db_select('settings', undef, { setting => 'uuid', value => $cx_uuid })->hashes->[0];
	my $data = { type => $type, app => $customer_s->{'app'}, uuid => $uuid };
	# deleting a sale/invoice puts the stock back (or takes it back out)
	if ($type eq 'invoice' || $type eq 'sale') {
		my $appt = &subs::db_select('appointments', undef, $data)->hashes->[0];
		&store_quote_stock($appt, -1);
	}
	&delete_app($customer_s->{'app'},$uuid,$server_time,'quote_delete');
	$c->render(text => $data);
};

post '/store/quote/move' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $cx_uuid = $c->param('cx_uuid');
	my $uuid = $c->param('uuid');
	my $action = $c->param('action');
	my $type = $c->param('type');
	my $customer_s = &subs::db_select('settings', undef, { setting => 'uuid', value => $cx_uuid })->hashes->[0];



	my $data = { type => $type, app => $customer_s->{'app'}, uuid => $uuid };
	my $appt = &subs::db_select('appointments', undef, $data)->hashes->[0];
	return $c->render(text => 'no document') unless $appt;
	my $was = $appt->{'type'};
	my $source_server_time = $appt->{'server_time'};
	if ($action eq 'invoice' && $appt->{'type'} eq 'quote') {
		my $d = eval { return decode_json $appt->{'data'} };
		$d->{'numbers'}->{'balance'} = $d->{'numbers'}->{'total'};
		$appt->{'data'} = encode_json $d;
	}
	$appt->{'type'} = $action;
	$appt->{'status'} = 'open';
	$appt->{'server_time'} = &subs::rightNow();
	$appt->{'uuid'} = &subs::random_string_creator(25);
	&subs::db_insert('appointments', $appt, $data);

	# a quote becoming an invoice/sale moves stock; moving it back reverses
	if ($was eq 'quote' && ($action eq 'invoice' || $action eq 'sale')) {
		&store_quote_stock($appt, 1);
	}
	elsif (($was eq 'invoice' || $was eq 'sale') && $action eq 'quote') {
		&store_quote_stock($appt, -1);
	}

	# a move is a move: the document the new one was made from is gone, not
	# standing beside it. Its files go with it, and the new document's stock
	# movement stays put - delete_app does not reverse stock.
	&delete_app($data->{'app'}, $data->{'uuid'}, $source_server_time, 'quote_move');

	$c->render(text => 'ok');
};

get '/store/quote/load' => sub($c) {
	my $uuid = $c->param('uuid');
	my ($db) = &subs::database_grabber();
	my $quote = &subs::db_select('appointments', undef, { uuid => $uuid })->hashes->[0];
	if ($quote->{'data'}) {
		my $data = decode_json $quote->{'data'};
		$c->render(json => $data);
	}
	else {
		$c->render(json => {});
	}
};

get '/store/print' => sub($c) {
	my $type = $c->param('type');
	my $cx_uuid = $c->param('cx_uuid');
	my $uuid = $c->param('uuid');

	my $printer = &store_printer({
		type => $type,
		cx_uuid => $cx_uuid,
		uuid => $uuid
	});
	my $header = $c->render_to_string(
		%{$printer}
	);
	$c->render(text => $header);
};

get '/public_view/:type/:uuid/:cx_uuid' => sub ($c) {
	my $uuid = $c->stash('uuid');
	my $type = $c->stash('type');
	my $cx_uuid = $c->stash('cx_uuid');

	my $printer = &store_printer({
		uuid => $uuid,
		type => $type,
		cx_uuid => $cx_uuid
	});
	$printer->{'layout'} = 'public_view';
	$c->render(
		%{$printer}
	);
};

sub store_printer($data) {
	my $type = $data->{'type'};
	my $cx_uuid = $data->{'cx_uuid'};
	my $uuid = $data->{'uuid'};
	my $visibility = $data->{'visibility'};
	my $c = &subs::controller_builder();
	my $customer_s = &subs::db_select('settings', undef, { setting => 'uuid', value => $cx_uuid })->hashes->[0];
	my $cx_settings = &subs::settings_grabber({ app => $customer_s->{'app'} });
	my $print_date = 0;
	my $due = &subs::setting_grabber({ app => 'me', setting => 'payment_due_date' });
	my $due_date;
	my $cx = $cx_settings;
	$cx->{'app'} = $customer_s->{'app'};

	my $registers;
	if ( $uuid eq 'all' ) {
		$registers = &subs::db_select('appointments', undef, { type => $type, app => $cx->{'app'} })->hashes;
	}
	else {
		$registers = &subs::db_select('appointments', undef, { type => $type, app => $cx->{'app'}, uuid => $uuid })->hashes;
	}
	my (@i);
	my $totals = { price => 0, tax => 0, discount => 0, total => 0 };
	my $payments = [];
	foreach my $reg ( @{$registers} ) {
		$reg->{'data'} = eval { return decode_json $reg->{'data'} } || {};

		push @i, $reg->{'data'}->{'id'};
		foreach my $t ( qw/subtotal discount tax aux total balance/ ) {
			$totals->{$t} += $reg->{'data'}->{'numbers'}->{$t};
		}
		if ($reg->{'timestamp'} > $print_date) {
			$print_date = $reg->{'timestamp'};
			if ($due) {
				$due_date = &subs::ago_calc($due, $print_date);
			}
			else {
				$due_date = $print_date;
			}
		}
		if ($reg->{'data'}->{'payments'}) {
			push @{$payments}, @{$reg->{'data'}->{'payments'}};
		}
	}
	my $id = join '<br>', @i;

	my $address = $c->tx->local_address;
	my $device_domain = &subs::db_query('select domain from devices where domain is not null')->hashes->[0]->{'domain'};


	if ($device_domain) {
		$address = $device_domain;
	}
	elsif ($config->{'domain'}) {
		my @d = split '\.', $config->{'domain'};
		if (scalar @d > 2) {
			shift @d;
			$address = join '.', @d;
			my $ping = `timeout .5 ping -c 1 $address`;
			unless ($ping =~ /ttl/gi) {
				$address = $config->{'domain'};
			}
		}
		else {
			$address = $config->{'domain'};
		}
	}

	my $qr = 'https://' . $address . ':3000/public_view/' . $type . '/' . $uuid . '/' . $cx_uuid ;
	# the paper a letter carries is rendered by this house's own instance when
	# the config gives it a name here: the QR keeps the public address, which is
	# for other people's phones, while the pdf is drawn where the code and the
	# theme are current
	my $pdf_url = $config->{'domain'} ? 'https://' . $config->{'domain'} . ':3000/public_view/' . $type . '/' . $uuid . '/' . $cx_uuid : $qr;

	my $qr_img = `qrencode -o - $qr`;
	$qr_img = 'data:image/png;base64,' . encode_base64($qr_img);

	my $returner = {
		template => '/store/printer/header',
		registers => $registers,
		type => $type,
		visibility => $visibility,
		uuid => $uuid,
		cx => $cx_settings,
		qr_code => $qr,
		pdf_url => $pdf_url,
		qr_img => $qr_img,
		id => $id,
		totals => $totals,
		payments => $payments,
		print_date =>	localtime( $print_date / 1000 )->strftime('%b %d %Y'),
		due_date => localtime( &subs::ago_calc($due, $print_date) / 1000 )->strftime('%b %d %Y')
	};


	return $returner;

}
get '/manager/store/customer_list' => sub($c) {
	my $cx = $c->param('cx');
	my $list_type = $c->param('list');
	my $type = $list_type;
	$type =~ s/s$//;
	my ($db) = &subs::database_grabber();
	my $customer = &subs::db_select('settings', undef, { setting => 'uuid', value => $cx })->hashes->[0];
	if ($customer->{'app'}) {
		my $totals = {};
		my $settings = &subs::settings_grabber({ app => $customer->{'app'}});
		my $list = &subs::db_select('appointments', undef, { type => $type, app => $customer->{'app'} })->hashes;
		foreach my $l ( @{$list} ) {
			$l->{$type} = eval { return decode_json $l->{'data'} } || {};
			foreach my $number ( keys %{$l->{$type}->{'numbers'}} ) {
				$totals->{$number} += $l->{$type}->{'numbers'}->{$number};
			}
		}
		my $content = $c->render_to_string(
			template => 'store/list',
			list => $list,
			type => $type,
			settings => $settings,
			customer => $customer,
			totals => $totals
		);
		$c->render(json => { content => $content, cx => $cx, list => $list, settings => $settings });
	}
	else {
		$c->render(json => { content => 'no' });
	}
};

post '/manager/configure/attribute_copy' => sub($c) {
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
	$returner->{'template'} = $c->render_to_string(template => 'pos/attributes', att => $att, a => $app);

	$returner->{'attribute'} = $attribute;

	$c->render(json => $returner);

};

post '/manager/store/:att/save' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $name = &subs::unformat_name($c->param('name'));
	my $att = $c->stash('att');
	my $cost = $c->param('cost');
	my $price = $c->param('price');
	my $uuid = $c->param('uuid');
	my $timestamp = $c->param('timestamp');
	my $discount = $c->param('discount');
	my $unit = $c->param('unit') || $name;
	my $markup = $c->param('markup');
	my $category = $c->param('category');
	my $description = $c->param('description');
	my $manufacturer = $c->param('manufacturer');
	my $def = $c->param('def');
	my $def_month = $c->param('def_month');
	my $def_day = $c->param('def_day');
	my $def_hour = $c->param('def_hour');
	my $def_wday = $c->param('def_wday');
	my $save_app = $c->param('save_app');
	my $quantity = $c->param('quantity');
	my $delay_start = $c->param('delay_start');
	my $delay_stop = $c->param('delay_stop');

	if ($quantity =~ /[a-zA-Z]/) {
		my $gunit = $quantity;
		$gunit =~ s/[^a-zA-Z]//gi;
		$unit = $gunit if grep { $_ eq $gunit } keys %{$gb::measures};
		$quantity =~ s/[^0-9.]//gi;
	}

	if ($uuid ne 'new') {
		if ($def eq 'on' && $att eq 'model') {
#			&subs::db_update($att, { def => 'off' }, { app => $app })->hashes;
		}
	}

	my $server_time = &subs::rightNow();
	my $returner = {
		app => $app,
		name => $name,
		cost => $cost,
		price => $price,
		discount => $discount,
		markup => $markup,
		description => $description,
		uuid => &subs::random_string_creator(50),
		timestamp => $timestamp,
		server_time => $server_time,
		manufacturer => $manufacturer,
		def => $def,
		def_month => $def_month,
		def_day => $def_day,
		def_hour => $def_hour,
		def_wday => $def_wday,
		save_app => $save_app,
		quantity => $quantity,
		unit => $unit,
		delay_start => $delay_start,
		delay_stop => $delay_stop
	};


	$returner->{'category'} = $category if $att eq 'option_category' || $att eq	'subcategory';
	if ($uuid eq 'new') {
		&subs::db_insert($att, $returner);
	}
	else {
		$returner->{'uuid'} = $uuid;
		&subs::db_update($att, $returner, { uuid => $uuid });
	}

	my $attd = $att;
	$attd = s/_//gi;

	$returner->{'template'} = $c->render_to_string(template => 'pos/attributes', att => $att, a => $app);
	$c->render(json => $returner);
};

post '/manager/configure/attribute_upload' => sub($c) {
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
		push @uploaded_files, $upload;
		my ($folder,$location);

		if ($upload->{'type'} =~ /audio/gi) {
			$upload_type = 'audio';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'rec_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		elsif ($upload->{'type'} =~ /video/gi) {
			$upload_type = 'video';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'video_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		elsif ($upload->{'type'} =~ /pdf/gi) {
			$upload_type = 'scan';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'document_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		elsif ($upload->{'type'} =~ /application/gi) {
			$upload_type = 'software';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'download_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		elsif ($upload->{'type'} =~ /image/gi) {
			$upload_type = 'image';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		else {
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'download_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		`mkdir -p $location` unless -e $location;
		my $filename = $location . '/' . $upload->{'filename'};
		$u->move_to($filename);
		$linux_file .= `file $filename`;

		if ($upload->{'filename'} =~ /avi$/gi) {
			my $old_filename = $filename;
			$filename =~ s/avi$|mkv$/mp4/;
			my $tn_o = &subs::terminal_name($old_filename);
			my $tn_f = &subs::terminal_name($filename);
			&subs::subprocessor(sub {
				`ffmpeg -i $tn_o $tn_f & exit /b`;
				`shred -u $tn_o`;
				&subs::file_encrypter({ app => $app });
			}, { name => "Video file converter" });
		}
		my $filing = { f => $filename, att => $attribute, att_uuid => $uuid, uuid => &subs::random_string_creator(18), type => $upload_type, server_time => &subs::rightNow() };
		push @{$returner}, $filing;
		push @{$atf}, $filing;


	}

	my $jfile = encode_json $returner;
	my $jafile = encode_json $atf;
	&subs::db_update($attribute, { file => $jafile, server_time => &subs::rightNow() }, { uuid => $uuid, app => $app });
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		notes => &subs::note_encrypter($c->session('suds'),$linux_file),
		type => $upload_type,
		file => $jfile,
		uuid => &subs::random_string_creator(20),
		duration => '1000'
	};
	&appointment_writer($c,$write);
	&subs::file_encrypter({ app => $app });
	$c->render(json => $returner);
};


post '/manager/store/attribute_characteristic_setter' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $att = &subs::unformat_name($c->param('att'));
	my $app = $c->param('app');
	my $att_uuid = $c->param('att_uuid');
	my $uuid = $c->param('uuid');
	my $input = $c->param('input');
	my $value = $c->param('value');
	my $unit;
	if ($value =~ /[a-zA-Z0-9]/) {
		my $gunit = $value;
		$gunit =~ s/[^a-zA-Z]//gi;
		if (grep { $_ eq $gunit } keys %{$gb::measures}) {
			$unit = $gunit;
			$value =~ s/[^0-9.]//gi;
		}
	}



	my $type = $c->param('type');
	my ($db,$database) = &subs::database_grabber();
	my $attributes = &subs::db_select($att, ['uuid','characteristics',], { uuid => $att_uuid })->hashes;
	my $attr = $attributes->[0];
	my $chars = eval { return decode_json $attr->{'characteristics'} } || [];

	my $data = {
		uuid => &subs::random_string_creator(25),
		$input => $value,
		timestamp => $timestamp
	};



	if ($type eq 'select') {
		$data = {
			name => $input,
			value => $value,
			timestamp => $timestamp,
			uuid => $uuid
		};
		if ($uuid eq 'new') {
			my $measurement = $value;
			$measurement =~ s/[0-9.,-]//gi;
			$data->{'uuid'} = &subs::random_string_creator(25);

		}
		else {
			@{$chars} = grep { $_->{'uuid'} ne $uuid } @{$chars};

		}
	}
	elsif ($uuid eq 'new') {
	}
	else {
		my @cdata = grep { $_->{'uuid'} eq $uuid } @{$chars};
		@{$chars} = grep { $_->{'uuid'} ne $uuid } @{$chars};
		$cdata[0]->{$input} = $value;
		$cdata[0]->{'timestamp'} = $timestamp;
		$data = $cdata[0];
		$data->{'unit'} = $unit if $unit;
	}
	unshift @{$chars}, $data;
	my $json_chars = encode_json $chars;
	&subs::db_update($att, { characteristics => $json_chars }, { uuid => $att_uuid });
	$c->render(json => { template => $c->render_to_string(template => 'pos/attributes', att => $att, a => $app), attribute => $data });

};

post '/manager/store/characteristic_delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $att_uuid = $c->param('att_uuid');
	my $att = $c->param('att');

	my ($db) = &subs::database_grabber();
	my $attribute = &subs::db_select($att, undef, { uuid => $att_uuid })->hashes->[0];
	my $chars = eval { return decode_json $attribute->{'characteristics'} } || [];
	@{$chars} = grep { $_->{'uuid'} ne $uuid } @{$chars};
	my $json_chars = encode_json $chars;
	&subs::db_update($att, { characteristics => $json_chars }, { uuid => $att_uuid });
	$c->render(json => { uuid => $uuid });

};

post '/manager/store/attribute_delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $att = $c->param('att');
	my ($db,$database) = &subs::database_grabber();
	&subs::db_delete($att, { uuid => $uuid });
	$c->render('text' => 'ok');
};

post '/manager/store/appointment_model_migration' => sub($c) {
	my $att = $c->param('att');
	my $matt = $c->param('matt');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');

	my $original = &subs::db_select($att, undef, { app => $app, uuid => $uuid })->hashes->[0];

	&subs::db_delete($att, { app => $app, uuid => $uuid });
	&deletion_registration({ table => $att, uuid => $uuid, server_time => $original->{'server_time'} });

	$original->{'server_time'} = &subs::rightNow();
	&subs::db_insert($matt, $original);
	my $returner = &register_grabber($app);

	$c->render(json => $returner);
};

post '/manager/store/appointment_model_selector' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $appt_uuid = $c->param('appt_uuid');
	my $server_time = &subs::rightNow();
	my $quantity = $c->param('quantity');
	my $manufacturer = $c->param('manufacturer');
	my $unit = $c->param('unit');
	my $source = $c->param('source');
	if ($quantity =~ /[a-zA-Z]/) {
		my $gunit = $quantity;
		$gunit =~ s/[^a-zA-Z]//gi;
		$unit = $gunit if grep { $_ eq $gunit } keys %{$gb::measures};
		$quantity =~ s/[^0-9.]//gi;
	}

	my $app = $c->param('app');

	my $appt = &subs::db_query('select * from appointments where uuid=? and app =?', $appt_uuid, $app)->hashes->[0];

	my $cause = $c->param('cause');
	my $existing_model = eval { return decode_json $appt->{'model'} } || {};

	my $m = &subs::db_select('model', undef, { uuid => $uuid })->hashes->[0];
	if ($cause eq 'model') {
		$quantity = $m->{'quantity'};
		$unit = $m->{'unit'};
	}
	my $model = encode_json { uuid => $m->{'uuid'}, timestamp => $timestamp, quantity => ( $quantity), name => $m->{'name'}, unit => ( $unit) };
	if ($source ne 'transaction') {
		if ($existing_model->{'uuid'}) {

			my $del = &subs::db_select('appointments', undef, { source_uuid => $appt->{'uuid'}, app => $existing_model->{'name'} })->hashes;
			foreach my $d ( @{$del} ) {
				&delete_app($d->{'app'},$d->{'uuid'},$d->{'server_time'},'appointment_model_selector');
			}
		}
		if ( $m->{'save_app'} eq 'on') {
			&subs::source_appt_writer($m, {
				app => $appt->{'app'},
				uuid => $appt->{'uuid'},
				type => $appt->{'type'},
				duration => $appt->{'duration'},
				timestamp => $appt->{'timestamp'},
				unit => $unit,
				quantity => $quantity,
				project => $appt->{'project'},
				manufacturer => $manufacturer
			}, 'model');
		}
		$manufacturer = $m->{'manufacturer'} unless $manufacturer;

#		&subs::db_query('update appointments set server_time = ?, model=?, manufacturer=?, quantity=?, unit=? where uuid=?',$server_time,$model,$manufacturer,$quantity,$unit,$appt_uuid);
		&subs::db_update('appointments', { server_time => &subs::rightNow(), model => $model, manufacturer => $manufacturer, quantity => $quantity, unit => $unit }, { uuid => $appt_uuid, app => $appt->{'app'} });
		&Websocket::send($app, { console => 'appointmentDetailGrabber(\'' . $appt->{'app'} . '\',\'' . $appt->{'uuid'} .'\');' });
	}
	$c->render(json => $model);
};

post '/manager/store/appointment_option_selector' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');

	my $appt_uuid = $c->param('appt_uuid');
	my $server_time = &subs::rightNow();
	my $app = $c->param('app');
	my $option = &subs::db_select('option', undef, { uuid => $uuid, app => $app })->hashes->[0];
	my $manufacturer = $c->param('manufacturer');
	my $quantity = $c->param('quantity');
	my $unit = $c->param('unit');
	if ($quantity =~ /[a-zA-Z]/) {
		my $gunit = $quantity;
		$gunit =~ s/[^a-zA-Z]//gi;
		$unit = $gunit if grep { $_ eq $gunit } keys %{$gb::measures};
		$quantity =~ s/[^0-9.]//gi;
	}


	my $select = $c->param('select');
	my $all_options = eval { return decode_json $c->param('all_options') } || [];
	@{$all_options} = grep { $_->{'uuid'} ne $uuid } @{$all_options};
	my $appt = &subs::db_query('select * from appointments where uuid=? and app = ?', $appt_uuid, $app)->hashes->[0];

	my $options = eval { return decode_json $appt->{'options'} } || [];

	if (scalar @{$options} == 0 ) {
		foreach my $o ( @{$all_options} ) {
			push @{$options}, { uuid => $o->{'uuid'}, quantity => $o->{'quantity'}, timestamp => &subs::rightNow(), unit => $o->{'unit'}, name => $o->{'name'} };
		}
	}

	my @deletions = grep { $_->{'uuid'} eq $uuid } @{$options};
	foreach my $deleters ( @deletions ) {
		my $op = &subs::db_select('option', undef, { uuid => $deleters->{'uuid'}, app => $app })->hashes->[0];
		my $del = &subs::db_select('appointments', undef, { source_uuid => $appt->{'uuid'}, app => $op->{'name'} })->hashes->[0];
		&delete_app($del->{'app'},$del->{'uuid'},$del->{'server_time'},'appointment_option_Selector');
	}
	@{$options} = grep { $_->{'uuid'} ne $uuid } @{$options};

	if ($select eq 'on') {
		if ($quantity == 1 && $unit eq $app) {
			$quantity = $option->{'quantity'};
			$unit = $option->{'unit'};
			my $settings = &subs::settings_grabber({ app => $option->{'name'} });
			if (!$unit) {
				$unit = $settings->{'unit'};
			}
			if (!$quantity) {
				$quantity = $settings->{'quantity'};
			}
			if (!$unit) {
				$unit = $app;
			}
		}
		my $o = { uuid => $uuid, quantity => $quantity, timestamp => $timestamp, unit => $unit, name => $option->{'name'} };

		push @{$options}, $o;
		if ( $option->{'save_app'} eq 'on') {
			&subs::source_appt_writer($o, {
				app => $appt->{'app'},
				uuid => $appt->{'uuid'},
				type => $appt->{'type'},
				quantity => $quantity,
				unit => $unit,
				duration => $appt->{'duration'},
				timestamp => $appt->{'timestamp'},
				manufacturer => $manufacturer,
				project => $appt->{'project'}
			}, 'option');
		}
	}


	#if ( scalar @{$options} > 0 ) {
		my $joptions = encode_json $options;
		&subs::db_update('appointments', { options => $joptions, server_time => $server_time }, { app => $app, uuid => $appt_uuid });
	#}
	&Websocket::send($app, { console => 'appointmentDetailGrabber(\'' . $appt->{'app'} . '\',\'' . $appt->{'uuid'} .'\');' });
	$c->render(json => $options);

};

get '/manager/configure/store_list' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $store = &store_setting_list();
	$c->render(
		template => 'configure/store_setting_list',
		store => $store,
		pos_list => $gb::pos
	);
};

get '/manager/editor' => sub ($c) {
	my $editor = &editor_maker($c);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'editor', contents => $editor }, $c->param('timestamp'));
	$c->render(text => $website);
};

get '/manager/magazine/neighbour_publish' => sub($c) {
	my $ip = $c->param('ip');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $remote_machine = &subs::db_select('remote_machines', undef, { uuid => $uuid, ip => $ip })->hashes->[0];
	$remote_machine = &remote_useragent_maker({ signatorial => $remote_machine->{'signatorial'}, rm => $remote_machine });
	if ($remote_machine->{'ua'}) {
		my ($db,$database,$sql) = &subs::database_grabber();
		my $q = &subs::db_query('select * from magazine where status = ?', 'publish');
		my $articles = $q->hashes;
		my $json = encode_json $articles;

		my $npq = &subs::db_query('select title,uuid from magazine where status != ?', 'publish');
		my $nparticles = $npq->hashes;
		my $npjson = encode_json $nparticles;

		my $port_quest = &subs::db_query('select * from remote_machines where ip=?', $ip);
		my $ports = $port_quest->hashes;
		my $remote = $ports->[-1];
		my $port = $remote->{'port'};
		my $string = '/manager/magazine/publishing_receive';
		my $remote_params = { articles => $json, nonpublished => $npjson };
		my $res = eval { return $remote_machine->{'ua'}->insecure(1)->post('https://' . $ip . ':' . $port . $string => form => $remote_params)->result };
		if ($res) {
			$c->render('text' => $res->body);
		}
		else { $c->render('text' => 'no good'); }

	}
	else {
		$c->render('text' => 'no idea');
	}
};

post '/manager/magazine/publishing_receive' => sub($c) {
	my $articles = eval { return decode_json $c->param('articles') } || {};
	my $nonpublished = eval { return decode_json $c->param('nonpublished') };
	my $timestamp = &subs::rightNow();
	my ($db,$database,$sql) = &subs::database_grabber();
	foreach my $a ( @{$articles} ) {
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
};


sub editor_maker($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $uuid = $c->param('article_uuid') || '';
	my $scope = $c->param('scope');
	my $timestamp = $c->param('timestamp');
	my $t = &subs::time_span($scope, $timestamp); #timestamp at beginning
	my $t1 = ($timestamp - $t);
	my $t2 = ($t1 + $timestamp + $t1);
	my $articulation = &subs::db_query('select * from magazine order by timestamp DESC');# where timestamp >= ? and timestamp <= ?', $t, $t2);
	# fetched before the next database call: the kept handle finishes an unfetched
	# statement, and $articles would come back empty
	my $articles = $articulation->hashes;
	my $mag_cat = &subs::db_query('select distinct(app) from settings where (setting=? or setting=?) and value=?','pos','mab','category');
	my $magazine_categories = $mag_cat->hashes;

	my $contents = $c->render_to_string(
		template => 'editor',
		articles => $articles,
		uuid => $uuid,
		magazine_categories => $magazine_categories,
		window_maker => $c->param('window_maker')
	);
	return $contents;
}

post '/manager/editor/save' => sub ($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $scope = $c->param('scope');
	my $server_time = &subs::rightNow();
	my $title = $c->param('title');
	my $content = $c->param('content');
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
};

post '/manager/editor/delete' => sub ($c) {
	my $uuid = $c->param('article_uuid');
	my ($db,$database,$sql) = &subs::database_grabber();
	&subs::db_query('delete from magazine where uuid = ?', $uuid);
	$c->render('text' => 'ok');
};


hook before_dispatch => sub {
	my ($c) = @_;
	$c->session(expiration => 604800);
};




hook before_render => sub {
	$database = '';
};

# Static files (icons, css, js) get an ETag/Last-Modified but no Cache-Control,
# so browsers cached them heuristically and kept showing stale icons. Force a
# revalidation on every request: an unchanged file answers 304, a changed one a
# fresh 200, so a refresh always sees the latest. A STABLE ?string= is what lets
# the 304 happen - a random buster made every load a fresh URL and a full
# re-download.
hook after_static => sub {
	my ($c) = @_;
	$c->res->headers->cache_control('no-cache, max-age=0, must-revalidate');
};

# The manager view used to open ~44 separate <script> tags, a request each over
# HTTP/1.1. They are concatenated here in the order the layout wants and the
# result is memoised until a file changes (an mtime+size signature recomputed
# per request; the concat is redone only on a change). The individual files stay
# the source of truth - nothing is generated on disk. With a stable ?string= and
# the ETag below a repeat load revalidates to a 304, while a changed file (or a
# version bump) is served at once.
my @manager_bundle_files = qw(
	/js/manager/stored.js
	/js/manager/keyboard.js
	/js/manager/text_editor_variables.js
	/js/manager/clothesline.js
	/js/manager/manager.js
	/js/manager/mapengine.js
	/js/manager/mapmarkers.js
	/js/music.js
	/js/images.js
	/js/manager/configure.js
	/js/manager/windows.js
	/js/manager/editor.js
	/js/manager/ide.js
	/js/manager/ide_code.js
	/js/mailbox.js
	/js/manager/clockfaceprinter.js
	/js/manager/leaderboardprinter.js
	/js/manager/calendarprinter.js
	/js/manager/continentprinter.js
	/js/manager/timelineprinter.js
	/js/manager/backgroundprinter.js
	/js/manager/taskbar.js
	/js/manager/taskbar_edit.js
	/js/manager/narratorprinter.js
	/js/manager/marker.js
	/js/pm.js
	/js/manager/terminal.js
	/js/manager/budget.js
	/js/manager/embedded.js
	/js/manager/travel.js
	/js/manager/studio.js
	/js/manager/synth.js
	/js/manager/attributes.js
	/js/manager/inventory.js
	/js/manager/security.js
	/js/manager/tasks.js
	/js/store.js
	/js/manager/twirl.js
	/js/manager/transaction.js
	/js/manager/relational.js
	/js/manager/warehouse.js
	/js/manager/market.js
	/js/manager/measures.js
	/js/manager/monitor.js
	/js/manager/folders.js
	/js/manager/notes.js
	/js/manager/help.js
	/js/manager/coding.js
);
my $manager_bundle_cache;

# Minify the concatenation on the way out, so the readable files under public/js
# stay the source of truth for a person (or an agent) while the browser gets one
# small script. terser -c only: it strips whitespace and comments and folds
# constants, but never renames - the manager leans on names (HTML attributes call
# globals directly, and a few places hand eval() a string). If no minifier is
# found the plain concatenation is served, so this degrades to correct-but-bigger
# rather than broken. Point JAWN_JS_MINIFIER at another terser to override.
my $js_minifier;
sub js_minifier_command {
	return $js_minifier if defined $js_minifier;
	my @cands;
	unshift @cands, $ENV{'JAWN_JS_MINIFIER'} if $ENV{'JAWN_JS_MINIFIER'};
	push @cands, 'terser';
	push @cands, glob(&subs::home('~/.local/share/zed/languages/eslint/*/vscode-eslint/node_modules/.bin/terser'));
	foreach my $c (@cands) {
		next unless defined $c && length $c;
		if ($c =~ m{/}) {
			next unless -x $c;
		}
		else {
			my $found = `command -v $c 2>/dev/null`;
			chomp $found;
			next unless length $found;
			$c = $found;
		}
		return $js_minifier = $c if `$c --version 2>/dev/null` =~ /terser/i;
	}
	return $js_minifier = '';
}

sub js_minify {
	my ($text) = @_;
	my $cmd = js_minifier_command();
	return $text unless $cmd;
	my $tmp = '/tmp/jawn_bundle_' . $$ . '.js';
	my $out;
	eval {
		write_file($tmp, $text);
		if (open(my $fh, '-|', $cmd, $tmp, '-c')) {
			local $/;
			$out = <$fh>;
			close $fh;
			$out = undef unless $? == 0;
		}
		unlink $tmp;
	};
	unlink $tmp;
	return (defined $out && length $out > 1024) ? $out : $text;
}

get '/js/manager/bundle.js' => sub ($c) {
	my $dir = 'public';
	my $sig = '';
	foreach my $rel (@manager_bundle_files) {
		my @st = stat($dir . $rel);
		$sig .= $rel . ':' . ($st[9] // 0) . ':' . ($st[7] // 0) . ';';
	}
	my $etag = '"' . &subs::md5_sum($sig) . '"';
	$c->res->headers->etag($etag);
	$c->res->headers->cache_control('no-cache, max-age=0, must-revalidate');
	$c->res->headers->content_type('application/javascript');
	if (($c->req->headers->if_none_match // '') =~ /\Q$etag\E/) {
		$c->res->code(304);
		$c->res->body('');
		return $c->rendered(304);
	}
	unless ($manager_bundle_cache && $manager_bundle_cache->[0] eq $sig) {
		my $raw = '';
		foreach my $rel (@manager_bundle_files) {
			my $src = eval { read_file($dir . $rel) } // '';
			$raw .= "\n;/* $rel */\n" . $src . "\n;\n";
		}
		$manager_bundle_cache = [$sig, js_minify($raw)];
	}
	$c->res->body($manager_bundle_cache->[1]);
	return $c->rendered(200);
};

sub password_maker($c) {
	my $sacred = $c->param('numerics');
	my @uploads = @{$c->req->uploads};
	my @numerics = split '', $sacred;
	my ($secret,$ass);
	my $count = scalar @numerics;
	if (scalar @uploads > 0) {
		foreach my $u ( @uploads ) {
			my $size = $u->size;
			if ($size > 10000000) {
				&subs::say_it('way too big of a file!');
				$c->rendered;
				return 'noway';
			}
		  $ass = $u->asset->slurp;
			$ass = encode_base64($ass, "");
			$ass =~ s/\\\n//gi;
			my @asset = split '', $ass;
			my $mid = scalar @asset / 2;
			my $low_mid = (scalar @asset * .3333);
			my $up_mid = (scalar @asset * .6666);
			my $keys = [];
			for (my $i = 1; $i <= $count; $i++) {
				my $d = ($i / scalar @numerics);
				if ($d =~ /\./) {
					my @s = split /\./, $d;
					$d = $s[0];
				}
				foreach my $nm ( ( $low_mid, $mid, $up_mid ) ) {
					my $n = ($nm / $i);
					if ($n =~ /\./) {
						my @s = split /\./, $n;
						$n = $s[0];
					}
					push @{$keys}, $n + $i;
					$secret = $secret . $asset[$n + $i] . $asset[$n + $i - 5];
				}
				$secret = $secret . $numerics[$i - 1];
			}
		}
	}
	if ($ass eq '') {
		$secret = $sacred;
	}
	return $secret;
}

post '/sesh_check' => sub ($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $secret = &password_maker($c);
	my $reject_count = $c->session('reject_count');
	my $start_time = &subs::rightNow();
	my $backup = $c->param('president') || $c->param('backup') || $c->param('bullshit');
	my $server_time = &subs::rightNow();
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $remote_timestamp = $c->param('remote_timestamp');
	my $me_warranty = &subs::ago_calc(&subs::setting_grabber({ app => 'customs', setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }) || '-10d');
	my $t = localtime;
	my $db_exists = 0;
	$backup = &subs::home($backup);
	my $computer = $c->param('computer');
	my $local_address = $c->tx->local_address;
	my $remote_address = $c->tx->remote_address;
	my $encryption_standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' } ) || "aes-256-ctr";
	if ($backup =~ /enc$/gi) {
		my $backup_file = $backup;
		$backup_file =~ s/.enc$//gi;
		$database = $backup_file . '.db';
		unless (-e $database && -s $database > 5000) {
			my $data = `tail $backup`;
			my @split_data = split $universal_splitter, $data;
			$encryption_standard = &subs::decrypter($secret, $split_data[1]);
			`openssl enc -d -k "$secret" -$encryption_standard -pbkdf2 -in $backup -out $database`;

		}
		if (-e $database && -s $database > 5000) {
			$sql = Mojo::SQLite->new('sqlite:' . $database);
			if (eval { $sql->db }) {
				$db_exists = 1;
			}
			else {
				`shred -u $database`;
				$db_exists = 0;
			}
		}

	}
	elsif ($backup =~ /db$/) {
		$database = $backup;
		$sql = Mojo::SQLite->new('sqlite:' . $database);
		$db_exists = 1;
	}
	if ($db_exists == 1) {
		my ($db,$database) = &subs::database_grabber();

		&update_database($c);

	#	&subs::db_insert('appointments',{ warranty => $me_warranty, uuid => &subs::random_string_creator(40), app => "customs", type => "id", timestamp => $timestamp, server_time => $server_time }) if $db_exists == 1;
		my $credential = eval { return &subs::db_select('security', ['credential'], { level => 1 })->hash->{credential} };
		$credential = &subs::decrypter($secret,$credential);

		if (secure_compare $secret, $credential) {
			app->sessions->samesite(undef);
			$c->session('authentication' => 'approved');
			my $app_warranty = &subs::setting_grabber({ app => $c->param('app'), setting => 'warranty' });
			my $warranty = &subs::ago_calc($app_warranty || &subs::setting_grabber({ 'app' => 'me', 'setting' => 'login_warranty' } ) || '-3h',$server_time);
			$c->session('database' => $database);
			$c->session('suds' => $secret);
			$c->session('warranty' => $warranty);
			$c->session('string' => &subs::random_string_creator());
			$c->session('name') => &subs::setting_grabber({ app => 'me', setting => 'name' });
			$c->session('privilege' => 'citizen');
			$c->session('app' => $c->param('app'));


			my $debbie = eval { return &subs::db_select('settings', ['value'], { app => '__DEBRIEFING__', device => $device })->hash->{value} };
			my $deb = $debbie || encode_json [];
			my $duration = $start_time - &subs::rightNow();
		#	&subs::db_insert('appointments',{ warranty => $me_warranty, uuid => &subs::random_string_creator(40), app => "customs", type => "entry", timestamp => $timestamp, server_time => $server_time });
			my $d = { title => 'Your Majesty', app => 'customs', role => 'citizen', message => $remote_address, image => "/images/make believe/crown.png" };

			unless ($c->param('silence')) {
				&subs::say_it('your majesty');
				&notification_sender($d,$database);
			}
			my $hs = &subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' }) || `hostname`;
			chomp $hs;

			my $who = `whoami`;
			chomp $who;
		#	my $me = &me_setting_list();
			my $colour = '#' . &subs::random_colour_grabber();
			my $device_count = &subs::db_query('select count(*) from devices');
			my $bti = $c->stash('browser_tab_id');
			my $pwd = `pwd`;
			chomp $pwd;
			my $signatorial = &subs::signatorial_designer();
			my $js = {
				'authentication' => 'approved',
				hostname => $hs,
				username => $who,
				debriefer => $deb,
				port => $ENV{PORT_AHOY},
				ws_port => $ENV{PORT_MSG},
				alarm_port => $ENV{PORT_BELL},
				dock_port => $ENV{PORT_DOCK},
	#			me => $me,
				device => $device,
				database => $database,
				browser_tab_id => $bti,
				manager_file => &manager_file_maker($c->session('name')),
				signatorial => $signatorial,
				version => &subs::jawn_version(),
				pwd => $pwd,
				fqdn => $config->{'domain'},
				ssh_port => $config->{'ssh_port'},
				manager_colour => &subs::setting_grabber({ app => 'misc', setting => 'manager_background_colour', device => $signatorial }) || &subs::setting_grabber({ app => 'misc', setting => 'manager_background_colour' })
			};
			if (&subs::device_setter() eq 'server') {
				my $mirrors = &subs::db_select('remote_machines')->hashes;
				$js->{'mirrors'} = $mirrors;
			}
			my $archive;
			if ($config->{'archive_dir'}) {
				my $formatted_folder = &subs::home($config->{'archive_dir'});
				$js->{'archive_dir'} = $formatted_folder;
				my $df = `df -h $formatted_folder`;
				my @df = split /\n/, $df;
				my @first_line = split(/\s+/, $df[0]);
				my @data_line = split(/\s+/, $df[1]);
				my $disk = {};
				for ( my $n = 0; $n <= scalar @first_line; $n++) {
					$disk->{$first_line[$n]} = $data_line[$n];
				}
				$js->{'archive'} = {
					dir => $config->{'archive_dir'},
					disk => $disk
				};
				$log->info(Dumper $js->{'archive'});
			}


			$c->render(json => $js);
		}
		elsif ($reject_count > 2) {
			my $denial = $c->render_to_string(template => 'guest_layouts/denial', message => '... and fuck you too!');
			$c->render(json => { 'authentication' => 'denial', denial => $denial });
		}
		else {
			$reject_count = $reject_count + 1;
			$c->session('reject_count' => $reject_count);
			my $visitor = $local_address eq $remote_address ? 'Me' : $computer || 'door';
			&subs::say_it('Who the fuck are you? ' . $visitor . ' ' . $c->session('reject_count'));
			&subs::db_insert('appointments',{ warranty => $me_warranty, uuid => &subs::random_string_creator(40), app => "customs", type => "reject", timestamp => $timestamp, server_time => $server_time }) if $db_exists == 1;
			$c->render(json => { 'authentication' => 'rejected'});
			$c->session('authentication' => 'rejected');
			&subs::say_it('I reject: ' . $remote_address);
			$c->stash('browser_tab_id' => undef);
			$c->session('suds' => 'go fuck yourself');
			&notification_sender({ app => 'customs', role => 'citizen', title => 'WTFAU', message => 'DB open', image => "/images/make believe/explosion.png" },$database);

		}
	}
	else {
			my $reject_count = $c->session('reject_count') + 1;
			$c->session('reject_count' => $reject_count);
			my $visitor = $local_address eq $remote_address ? 'Me' : 'door';
			&subs::say_it($c->session('reject_count') . ' Who the fuck are you? ' . $visitor);
			$c->render(json => { 'authentication' => 'rejected'});
			$c->session('authentication' => 'rejected');
			$c->session('suds' => 'fuck you too!');
			$c->stash('browser_tab_id' => undef);
			&notification_sender({ app => 'customs', role => 'citizen', title => 'WTFAU', message => 'DB Closed: ' . $c->tx->remote_address . '<br>' . $c->req->url->path, image => "/images/make believe/explosion.png" },$database);
	}
};

get '/manager/debrief_grabber' => sub($c) {
	my $ticket_uuid = $c->session('ticket_uuid');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $q = &subs::db_query('select debriefer from tickets where uuid = ?', $ticket_uuid);
	my $debrief = $q->hashes->[0]->{'debriefer'};
	my $debriefer = decode_json $debrief || {};
	$c->render(json => $debriefer);
};

post '/manager/fuck_you' => sub($c) {
	my $timestamp = $c->param('timestamp');
	&Websocket::send('server',{ not_me => 1, browser_tab_id => $c->param('browser_tab_id'), 'console' => 'fuck_you();', timestamp => $timestamp });
	$c->render('text' => 'fuck yeah!');
};

get '/manager/configure/device_lister' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $load_type = $c->param('load_type');
	my $ip = $c->param('host');
	my $ping_scan = $c->param('ping_scan');
	my $devices = &subs::device_lister($timestamp,$load_type,$ip);
	my $ping = &subs::setting_grabber({ app => 'misc', setting => 'ping' });

	$c->render(
		template => 'configure/device_lister',
		devices => $devices,
		ping => $ping,
		ping_scan => $ping_scan,
		ip => $ip,
		load_type => $load_type
	);
};

post '/manager/configure/device_purpose' => sub($c) {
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
};

get '/manager/time_jump' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	my $filter = $c->param('filter');
	my $type = $c->param('type');
	my $app = $c->param('app');
	my $scope = $c->param('scope');
	my $t = &subs::time_span($scope, $timestamp); #timestamp at beginning
	my $t1 = ($timestamp - $t);
	my $t2 = ($t1 + $timestamp + $t1);
	my $query;
	my $date = localtime( time() )->strftime('%a %B %d %Y %I:%M%P');
	if ($type eq 'prev') {
		if ($filter ne 'all') {
			$query = &subs::db_query('select timestamp from appointments where app=? and type=? and timestamp < ? order by timestamp DESC LIMIT 1',
				$app,$filter,$t);
		}
		else {
			$query = &subs::db_query('select timestamp from appointments where app=? and timestamp < ? order by timestamp DESC LIMIT 1',
				$app,$t);
		}
	}
	elsif ($type eq 'next') {
		if ($filter ne 'all') {
			$query = &subs::db_query('select timestamp from appointments where app=? and type=? and timestamp > ? order by timestamp ASC LIMIT 1',
				$app,$filter,$t2);
		}
		else {
			$query = &subs::db_query('select timestamp from appointments where app=? and timestamp > ? order by timestamp ASC LIMIT 1',
				$app,$t2);
		}
	}

	my $res = $query->hashes;

	if ($res->[0]->{'timestamp'} == undef) {
		$query = &subs::db_query('select timestamp from appointments where app=? and timestamp = ? order by timestamp ASC LIMIT 1',
			$app,$timestamp);
		$res = $query->hashes;
	}

	$date = localtime($res->[0]->{'timestamp'} / 1000 )->strftime('%a %B %d %Y %I:%M:%S%P') unless $timestamp == 0 || $timestamp == undef;

	$c->render(json => { date => $date, sent_timestamp => $timestamp, new_timestamp => $res->[0]->{'timestamp'} });

};

get '/manager/configure/me_settings' => sub($c) {
	my $pos = &subs::setting_grabber({ app => 'me', setting => 'pos' });
	my $me = &me_setting_list();
	$c->render(
		template => 'configure/me_setting_list',
		me => $me,
		pos_list => $gb::pos
	);
};

# The Platform panel: every AI model choice and provider credential in one place.
get '/manager/configure/plat_setting_list' => sub($c) {
	$c->render(template => 'configure/plat_setting_list');
};

post '/manager/configure/me_setting' => sub($c) {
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
};


sub me_setting_list() {
	my ($db,$database,$sql) = &subs::database_grabber();

	my @settings = qw/mugshot log_me my_name home_plate currency tax information budget_alarm computer_name unit activity_timeout login_warranty warranty room_count duration worth pos advertise_watching gallery_appts/;
	my $settings = {};

	foreach my $dt ( @gb::device_types ) {
		foreach my $s (@settings) {
			my $res = eval {return &subs::db_select('settings', ['value'], { app => 'me', setting => $s, device => $dt })->hash->{value} };
			$settings->{$dt}->{$s} = $res;
		}
	}
	return $settings;
}

sub store_setting_list() {
	my ($db,$database,$sql) = &subs::database_grabber();

	my @settings = qw/store_name slogan logo markup sales_tax address email phone tax_number doc_notes payment_due_date/;
	my $settings = {};

	foreach my $dt ( @gb::device_types ) {
		foreach my $s (@settings) {
			my $res = eval {return &subs::db_select('settings', ['value'], { app => 'me', setting => $s, device => $dt })->hash->{value} };
			$settings->{$dt}->{$s} = $res;
		}
	}
	return $settings;
}

post '/manager/configure/mugshot_upload' => sub($c) {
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
		`mkdir -p "$location"` unless -e $location;
		foreach my $u ( @uploads ) {
			my $ass = $u->asset->slurp;
			my $raw = $location . '/mugshot.png';
			write_file($raw, $ass);
			my $secret = &subs::suds_grabber();
			my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
			my $sealed = "mugshot.$dev.png.enc";
			`openssl enc -e -k "$secret" -$standard -pbkdf2 -in "$raw" -out "$location/$sealed"`;
			`shred -u "$raw"`;
			&subs::setting_setter({ app => 'me', setting => 'mugshot', device => $dev, value => $sealed });
			$image = &Manager::mugshot_source($dev);
		}
	}
	$c->render(text =>  $image );
};

# Where a mugshot is rendered from. Older installs still hold a data URI in
# me.mugshot; those are returned as-is. A name is served by the public /mugshot
# route, which is where the image file actually lives (sealed, under
# photo_location/me). Returns undef when nothing is set.
sub mugshot_source($dev) {
	$dev = &subs::device_setter() unless defined $dev && length $dev;
	my $name = &subs::setting_grabber({ app => 'me', setting => 'mugshot', device => $dev });
	return undef unless defined $name && length $name;
	return $name if $name =~ /^data:/;
	return '/mugshot?device=' . Mojo::Util::url_escape($dev) . '&timestamp=' . &subs::rightNow();
}

get '/mugshot' => sub($c) {
	# public: the homepage shows the face to visitors, so it must not need a login
	my $dev = $c->param('device') || &subs::device_setter();
	my $name = &subs::setting_grabber({ app => 'me', setting => 'mugshot', device => $dev });
	unless (defined $name && $name =~ /^[\w.\-]+$/ && $name =~ /image|\.png|\.jpg|\.jpeg|\.webp|\.enc$/) { $c->rendered(404); return; }
	my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $dev });
	my $file = &subs::home($folder) . '/me/' . $name;
	unless (-e $file) { $c->rendered(404); return; }
	my $data;
	if ($file =~ /\.enc$/) {
		my $secret = &subs::suds_grabber();
		my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
		$data = `openssl enc -d -k "$secret" -$standard -pbkdf2 -in "$file" 2>/dev/null`;
	} else {
		$data = eval { read_file($file) };
	}
	if (defined $data && length $data) {
		# the sealed file keeps no extension of its own, so read the image type
		# back off the bytes (a PNG name may hold a JPEG)
		my $type = $data =~ /^\x89PNG/ ? 'image/png'
			: $data =~ /^\xFF\xD8\xFF/ ? 'image/jpeg'
			: $data =~ /^GIF8/ ? 'image/gif'
			: $data =~ /^RIFF....WEBP/s ? 'image/webp'
			: 'application/octet-stream';
		$c->res->headers->content_type($type);
		$c->res->headers->cache_control('private, max-age=60');
		$c->render(data => $data);
	} else { $c->rendered(404); }
};

post '/manager/configure/logo_upload' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my @uploads = @{$c->req->uploads};
	my $image;
	my $ass;
	if (scalar @uploads > 0) {
		foreach my $u ( @uploads ) {
		  $ass = $u->asset->slurp;
			$image = 'data:image/png;base64,' . encode_base64($ass);
			&subs::setting_setter({ app => 'me', setting => 'logo', value => $image });
		}
	}
	$c->render(text =>  $image );
};

sub misc_setting_list() {
    my ($db, $database, $sql) = &subs::database_grabber();
		my @locations = &subs::location_types();
    my @settings = qw/max_files thumbnail_size photo_size max_backups scan_size encryption_standard archive_dir say_voice/;
		foreach my $l ( @locations ) {
			push @settings, $l . '_location';
			push @settings, $l . '_archive';
		}
    my $settings = {};
    my $signatorial = &subs::signatorial_designer();
    my $device = &subs::device_setter();

    # 1. Collect all target devices into a single list
    my @devices = ( @gb::device_types, $signatorial );

    # 2. Fetch ALL matching records in a single database call
    # This assumes db_select supports array references for IN clauses
    my $results = eval {
        &subs::db_select('settings', ['device', 'setting', 'value'], {
            app    => 'misc',
            setting => \@settings,
            device  => \@devices
        })->hashes || [];
    };
    if ($@) {
        $log->error("Database error in misc_setting_list: $@");
    }

    # 3. Map the flat database rows into your nested $settings hash
    foreach my $row (@{$results}) {
        # Check for lowercase 'null' or undef from your previous database quirk
        my $val = (defined $row->{value} && lc($row->{value}) ne 'null') ? $row->{value} : undef;
        $settings->{$row->{device}}->{$row->{setting}} = $val;
    }

    # 4. Apply fallback defaults for missing settings, ensuring structure exists
    foreach my $dt (@devices) {
        foreach my $s (@settings) {
            my $res = $settings->{$dt}->{$s};

            if ($dt eq $signatorial && !$res) {
                $settings->{$dt}->{$s} = $settings->{$device}->{$s};
            }
        }
    }

    return $settings;
}


get '/manager/configure/misc_setting_list' => sub($c) {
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
	my $encryption_standards = `openssl enc -ciphers`;
	my @encryption_standards = split ' ', $encryption_standards;
	@encryption_standards = map { $_ =~ s/^-//; $_ } @encryption_standards;
	shift @encryption_standards;
	shift @encryption_standards;
	$c->render(
		template => 'configure/misc_setting_list',
		settings => $settings,
		encryption_standards => \@encryption_standards,
		photo_sizes => $gb::photo_sizes,
		thumbnail_sizes => $gb::thumbnail_sizes,
		folders => $config->{'folders'},
		config => &subs::config_reader()
	);
};

post '/manager/configure/misc_setting' => sub($c) {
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
};

get '/manager/configure/ping' => sub($c) {
	my $ip = $c->param('host');
	my $timestamp = $c->param('timestamp');

	my ($db,$database) = &subs::database_grabber();
	my $timeout = .2;
	my $returner = {};
	&subs::setting_setter({ app => 'misc', setting => 'ping', value => $ip });
	if ($ip) {

		my @ip = split '\.', $ip;
		if (scalar @ip == 4) {

			$returner->{$ip}->{'ip'} = $ip;
			$returner->{$ip}->{'result'} = `timeout $timeout ping -c 1 $ip`;
		}
		else {
			my @ifconfig = split "\n\n", `ifconfig`;
			foreach my $if (@ifconfig) {
				my @ifconfig_list = split "\n", $if;

				my @routes = grep { $_ =~ /inet/ } @ifconfig_list;
				foreach my $route (@routes) {
					my @inet = split " ", $route;
					if ($route =~ /inet /) {


						my @items = split " ", $route;
						my $sip = $ip;
						$sip =~ s/[0-9]//gi;

						my $gw = $items[1];
						my @gw = split /\./, $gw;

						my @csv = split ',', $ip;
						if (scalar @csv > 1) {
							foreach my $csv (@csv) {
								pop @gw;
								push @gw, $csv;
								my $ip_address = join '.', @gw;
								$returner->{$ip_address}->{ip} = $ip_address;
								$returner->{$ip_address}->{'result'} = `timeout $timeout ping -c 1 $ip_address`;
							}
						}
						elsif ($sip eq '..' ) {
							my @sips = split '\.\.', $ip;

							foreach my $csv ( $sips[0] .. $sips[1] ) {

								pop @gw;
								push @gw, $csv;
								my $ip_address = join '.', @gw;

								$returner->{$ip_address}->{ip} = $ip_address;
								$returner->{$ip_address}->{'result'} = `timeout $timeout ping -c 1 $ip_address`;
							}
						}
						else {
							pop @gw;
							push @gw, $ip;
							my $ip_address = join '.', @gw;
							$returner->{$ip_address}->{ip} = $ip_address;
							$returner->{$ip_address}->{'result'} = `timeout $timeout ping -c 1 $ip_address`;
						}
					}
				}
			}
		}
	}
	my $html = $c->render_to_string(
		template => 'configure/ping',
		ping => $returner
	);


	$c->render(text => $html);
};

# HTTP rail for the sync buttons: a peer serves its tree and receives one, so
# remote_rsync never needs ssh or a stored system password. The caller
# authorizes as a known remote_machine (signatorial) and rides the session
# cookie remote_useragent_maker already holds for it.
get '/manager/rsync_pack' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $folder = $c->param('folder') || 'jawnos';
	$folder =~ s{.*/}{};
	my $home = &subs::home('~/');
	my $tar = `tar czf - -C "$home" --exclude="$folder/.git" --exclude="$folder/config.json" --exclude="$folder/public/images/jonathans" "$folder" 2>/dev/null`;
	$c->res->headers->content_type('application/x-gtar');
	$c->render(data => $tar);
};

post '/manager/rsync_unpack' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $folder = $c->param('folder') || 'jawnos';
	$folder =~ s{.*/}{};
	my $body = $c->req->body;
	$body = $body->slurp if ref $body;
	my $home = &subs::home('~/');
	my $tmp = &subs::home('~/.president/rsync_recv_' . &subs::random_string_creator(8) . '.tgz');
	write_file($tmp, $body);
	`tar xzf "$tmp" -C "$home" 2>/dev/null`;
	unlink $tmp;
	$c->render(text => 'unpacked ' . length($body));
};

# The peer half of the DB backup: serve an encrypted archive by path, so the
# backup can ride http instead of sshpass+rsync. Authorized by the caller's
# signatorial; only *.enc files are ever served.
get '/manager/backup_serve' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $path = &subs::home($c->param('file') || '');
	unless ($path =~ /\.enc$/ && -f $path) { $c->rendered(404); return; }
	# A remote backup's archive is a one-shot temp under ~/.president, made for
	# this pull; delete it once the body is on the wire rather than leave it for
	# the next boot's ~/.president wipe. Durable backups live beside the database
	# and are never touched here.
	if ($path =~ m{/\.president/}) {
		$c->on(finish => sub { unlink $path; });
	}
	$c->res->headers->content_type('application/octet-stream');
	$c->res->content->asset(Mojo::Asset::File->new(path => $path));
	$c->rendered(200);
};

post '/manager/configure/remote_rsync' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $direction = $c->param('direction');
	my $signatorial = $c->param('signatorial');
	my $uuid = $c->param('uuid');
	my $hostname = `hostname`;
	chomp $hostname;
	my $folder = $c->param('home') || 'jawnos';
	$folder =~ s{.*/}{};
	my $home = &subs::home('~/');
	my $me = &subs::signatorial_designer();
	my $rm = &subs::db_select('remote_machines', undef, { uuid => $uuid, signatorial => $signatorial })->hashes->[0];
	my @result;
	my $summary;
	if ($rm->{'signatorial'}) {
		$rm = &Manager::remote_useragent_maker({ signatorial => $signatorial, rm => $rm });
		$rm->{'ua'}->inactivity_timeout(300);
		if ($direction eq 'from') {
			# pull the peer's tree down over http, unpack it into ~, restart
			my $url = $rm->{'manager'} . '/manager/rsync_pack?signatorial=' . $me . '&folder=' . $folder;
			my $res = eval { $rm->{'ua'}->get($url)->result };
			if ($res && $res->is_success && length $res->body) {
				my $tmp = &subs::home('~/.president/rsync_pull_' . &subs::random_string_creator(8) . '.tgz');
				write_file($tmp, $res->body);
				`tar xzf "$tmp" -C "$home" 2>/dev/null`;
				unlink $tmp;
				$summary = 'Pulled ' . &subs::data_size(length $res->body);
				write_file(&subs::home('~/.president/status'), 'restart');
				push @result, 'Triggered Local Restart';
			}
			else { $summary = 'Pull failed'; }
		}
		elsif ($direction eq 'to') {
			# pack our tree and push it to the peer, then ask it to restart
			my $tar = `tar czf - -C "$home" --exclude="$folder/.git" --exclude="$folder/config.json" --exclude="$folder/public/images/jonathans" "$folder" 2>/dev/null`;
			my $url = $rm->{'manager'} . '/manager/rsync_unpack?signatorial=' . $me . '&folder=' . $folder;
			my $res = eval { $rm->{'ua'}->post($url => { 'Content-Type' => 'application/x-gtar' } => $tar)->result };
			if ($res && $res->is_success) {
				$summary = 'Pushed ' . &subs::data_size(length $tar);
				my $rurl = $rm->{'manager'} . '/manager/president';
				eval { $rm->{'ua'}->inactivity_timeout(23)->post($rurl => form => { signatorial => $me, command => 'restart' })->result };
				push @result, 'Triggered Remote Restart';
			}
			else { $summary = 'Push failed'; }
		}
	}
	else { $summary = 'No such remote machine'; }

	my $result = ($summary ? $summary . '<br>' : '') . join('<br>', @result) . "\n";
	my $whoami = `whoami`;
	chomp $whoami;
	my $json = { type => 'command', whoami => $whoami, hostname => $hostname, uuid => &subs::random_string_creator(), command => 'remote_rsync ' . ($direction || ''), 'return' => $result, timestamp => $timestamp };

	&Websocket::send('server', $json);
	&subs::db_update('remote_machines', { server_time => &subs::rightNow(), connection => 'inactive' }, { uuid => $uuid, signatorial => $signatorial });
	$c->render('text' => $result);
};

post '/manager/configure/remote_upgrade' => sub($c) {
	if ( &subs::setting_grabber({ app => '__president', setting => 'remote_upgrade' }) eq 'running' ) {
		$c->render('text' => 'already running');
		$c->rendered;
		return;
	}
	my $timestamp = $c->param('timestamp');
	my $ip = $c->param('ip');
	my $ssh_port = $c->param('ssh_port');
	my $hostname = $c->param('hostname');
	my $database = $c->param('database');
	my $direction = $c->param('direction');
	my $gimme = $c->param('gimme');
	my $remote_signatorial = $c->param('signatorial');
	my $remote_device = $c->param('device');
	my $params = {
		timestamp => $timestamp,
		ip => $ip,
		ssh_port => $ssh_port,
		hostname => $hostname,
		database => $database,
		gimme => $gimme,
		remote_signatorial => $remote_signatorial,
		remote_device => $remote_device
	};
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		&remote_upgrade($c,$params);
	}, { name => 'remote upgrade' });
	$c->render('text' => 'ok');
};


# The peer half of remote_deploy: pull, reinstall the desktop app and restart,
# authorized by the caller's signatorial - deploys over http now, no ssh.
post '/manager/self_deploy' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $repo = &subs::home('~/jawnos');
	# force reconciles a tree git cannot fast-forward (origin's history was
	# rewritten, or local commits exist) by resetting hard to origin/main; off by
	# default so a plain pull never clobbers real work.
	my ($status, $out) = &subs::git_repo_update({ repo => $repo, force => ($c->param('force') ? 1 : 0) });
	if (-d &subs::home('~/.local/share/jawnos/desktop') && -x "$repo/desktop/install.sh") {
		`cd "$repo" && ./desktop/install.sh >/dev/null 2>&1`;
	}
	&subs::install_extras();
	write_file(&subs::home('~/.president/status'), 'restart');
	$c->render(text => "deployed $status\n" . ($out || ''));
};

post '/manager/configure/deploy_neighbours' => sub($c) {
	# Ask every neighbour to pull + restart (the http deploy route). Each device
	# also pulls on its own (git_watcher_check); this is the force-it-now lever.
	my $rms = &subs::db_select('remote_machines')->hashes;
	my @results;
	foreach my $rm ( @{$rms} ) {
		my $res = &subs::remote_deploy($rm);
		push @results, ($rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'ip'}) . ': ' . $res->{'message'};
	}
	$c->render(json => { results => \@results });
};


# ---------------------------------------------------------------------------
# App releases (the APK). scripts/app_release.pl stages a built APK into
# <repo>/releases (gitignored); every machine replicates it as a blob, not
# through git history. A peer asks what a machine holds, then fetches one - the
# app half of "whoever has the newest is the authority".
# ---------------------------------------------------------------------------
our %app_release_sha;
sub app_release_sha {
	my $path = shift;
	my @st = stat $path;
	return '' unless @st;
	my $key = "$path:$st[7]:$st[9]";
	require Digest::SHA;
	unless (exists $app_release_sha{$key}) {
		my $data = eval { read_file($path) };
		$app_release_sha{$key} = defined $data ? Digest::SHA::sha256_hex($data) : '';
	}
	return $app_release_sha{$key};
}

sub app_release_lister {
	my $dir = &subs::home('~/jawnos/releases');
	my @out;
	opendir(my $dh, $dir) or return \@out;
	foreach my $f ( sort readdir($dh) ) {
		next unless my ($product, $vc, $vn) = $f =~ /^jawnos-(app|api)-(\d+)-(.+)\.apk$/;
		my $path = "$dir/$f";
		push @out, {
			product     => $product,
			versionCode => $vc + 0,
			versionName => $vn,
			filename    => $f,
			size        => (-s $path) + 0,
			sha256      => &app_release_sha($path),
		};
	}
	closedir $dh;
	return \@out;
}

# A peer's code as a git bundle: the other half of "whoever has the newest is
# it". The caller sends the commit it holds, and the bundle carries only what is
# new since then when this tree knows it (a fast delta), else the whole history.
# Gated by the signatorial the way the app_release routes are.
get '/manager/code_bundle' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $repo = &subs::home('~/jawnos');
	my $git = &subs::git_binary();
	my $base = $c->param('base') || '';
	require File::Temp;
	my ($fh, $path) = File::Temp::tempfile(SUFFIX => '.bundle', UNLINK => 1);
	close $fh;
	my $delta = '';
	if ($base =~ /^[0-9a-f]{7,40}$/ && system("cd \"$repo\" && \"$git\" cat-file -e $base 2>/dev/null") == 0) {
		$delta = " ^$base";
	}
	`cd "$repo" && "$git" bundle create "$path" HEAD$delta 2>&1`;
	my $data = '';
	if (open(my $bf, '<', $path)) { binmode $bf; local $/; $data = <$bf>; close $bf; }
	unlink $path;
	unless (length $data) { $c->rendered(500); return; }
	$c->res->headers->content_type('application/octet-stream');
	$c->render(data => $data);
};

get '/manager/app_release' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $hostname = `hostname`; chomp $hostname;
	$c->render(json => { hostname => $hostname, signatorial => &subs::signatorial_designer(), releases => &app_release_lister() });
};

get '/manager/app_download' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $product = $c->param('product') || 'app';
	my $want = $c->param('versionCode');
	my $pick;
	foreach my $r ( @{ &app_release_lister() } ) {
		next unless $r->{'product'} eq $product;
		next if defined $want && $want ne '' && $r->{'versionCode'} != $want;
		$pick = $r if !$pick || $r->{'versionCode'} > $pick->{'versionCode'};
	}
	unless ($pick) { $c->rendered(404); return; }
	$c->res->headers->content_type('application/vnd.android.package-archive');
	$c->res->headers->content_disposition('attachment; filename="' . $pick->{'filename'} . '"');
	$c->res->content->asset(Mojo::Asset::File->new(path => &subs::home('~/jawnos/releases') . '/' . $pick->{'filename'}));
	$c->rendered(200);
};

# The voice models this machine can serve - the *.onnx files and their json under
# voices/. Only the models are shared: the piper binary is per-arch and stays
# local (say_piper_binary), so it is not listed here.
sub voice_lister {
	my $dir = &subs::home('~/jawnos/voices');
	my @out;
	opendir(my $dh, $dir) or return \@out;
	foreach my $f ( sort readdir($dh) ) {
		next unless $f =~ /^[A-Za-z0-9_.-]+\.onnx(\.json)?$/;
		my $path = "$dir/$f";
		next unless -f $path;
		push @out, {
			filename => $f,
			size     => (-s $path) + 0,
			sha256   => &app_release_sha($path),
		};
	}
	closedir $dh;
	return \@out;
}

get '/manager/voice_release' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $hostname = `hostname`; chomp $hostname;
	$c->render(json => { hostname => $hostname, signatorial => &subs::signatorial_designer(), voices => &voice_lister() });
};

get '/manager/voice_download' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $file = $c->param('file') || '';
	# a plain model filename inside voices/, never a path
	unless ($file =~ /^[A-Za-z0-9_.-]+\.onnx(\.json)?$/) { $c->rendered(404); return; }
	my $path = &subs::home('~/jawnos/voices') . '/' . $file;
	unless (-f $path) { $c->rendered(404); return; }
	$c->res->headers->content_type('application/octet-stream');
	$c->res->headers->content_disposition('attachment; filename="' . $file . '"');
	$c->res->content->asset(Mojo::Asset::File->new(path => $path));
	$c->rendered(200);
};


sub remote_upgrade($c,$params) {
	if ( &subs::setting_grabber({ app => '__president', setting => 'remote_upgrade' }) eq 'running' ) {
		return;
	}
	&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => 'running' });
	my $timestamp = $params->{'timestamp'};
	my $ip = $params->{'ip'};
	my $vip = $ip;
	my $port = $params->{'ssh_port'};
	my $hostname = $params->{'hostname'};
	my $database = $params->{'database'};
	my $gimme = $params->{'gimme'};
	my $remote_signatorial = $params->{'remote_signatorial'};
	my $remote_device = $params->{'remote_device'};
	my $remote_machine = $params->{'remote_machine'};
	my @database = split '/', $database;
	my @extender = split /\./, $database[-1];
	$extender[-1] = 'enc';
	$database[-1] = join '.', @extender;
	$database = join '/', @database;

	my $folder = '~/';
	my $connector;
	my $signatorial = &subs::signatorial_designer();
	my $download_location = &subs::home('~/.president');
	my $temp_folder = &subs::home($download_location . '/' . &subs::random_string_creator(10));

	$remote_machine = &remote_useragent_maker({ signatorial => $remote_signatorial });
	my $auuid = &subs::random_string_creator(10);
	if ($remote_machine->{'signatorial'}) {
		my $html = '<h2>Running Remote Backup</h2>';
		&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $remote_machine->{'data'}->{'manager_colour'} });


		my $url = $remote_machine->{'manager'} . '/manager/configure/backup_now?reason=remote_update&timestamp=' . $timestamp . '&signatorial=' . $signatorial;
		if ($gimme =~ /[A-Za-z0-9]/gi) {
			$gimme = &subs::ago_calc($gimme, &subs::rightNow());
			$url .= '&gimme=' . $gimme;
		}
		else {
			$gimme = undef;
		}
		my $ua = $remote_machine->{'ua'};

		my $res = eval { return $ua->insecure(1)->get($url)->result };

		if ($res) {

			my $body = eval { return decode_json $res->body } || {};


			if ($body->{'path'} && $body->{'signatorial'}) {

				if (1) {
					if ($body->{'remote_update'}) {
						my $html = '<h2>Updating Database</h2>';
						&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $remote_machine->{'data'}->{'manager_colour'}  });
						&update_database({ commands => $body->{'update_commands'} });
					}
					`mkdir -p $temp_folder` unless -e "$temp_folder";
					my $temporary_file = $temp_folder . '/tmpman_' . &subs::random_string_creator(4) . '.enc';
					if ($remote_machine->{'tunnel'} eq 'yes') {
						my $tun = &subs::tunnel_port_mapper({ signatorial => $remote_signatorial });
						$vip = '127.0.0.1';
						$port = $tun->{'PORT_SSH'};
						$remote_machine->{'manager'} = 'https://127.0.0.1:' . $tun->{'PORT_AHOY'};
					}
					if ($body->{'raw_data'} && $body->{'size'} < 2000000) {
						write_file($temporary_file, $body->{'raw_data'});
					}
					else {
						my $html = '<h2>Syncing Remote Backup ' . &subs::data_size($body->{'size'}) . '</h2>';
						&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $remote_machine->{'data'}->{'manager_colour'}  });

						# pull the encrypted archive over http - no ssh, no stored
						# password. The peer serves it through the same tunnel and
						# session as every other manager-to-manager request.
						my $turl = $remote_machine->{'manager'} . '/manager/backup_serve?signatorial=' . $signatorial . '&file=' . Mojo::Util::url_escape($body->{'archive_path'});
						my $tres = eval { $remote_machine->{'ua'}->inactivity_timeout(300)->get($turl)->result };
						if ($tres && $tres->is_success && length $tres->body) {
							write_file($temporary_file, $tres->body);
						}
					}
					if (-e $temporary_file) {
						my $disposition = &merge_database($c,{
							file => $temporary_file,
							signatorial => $body->{'signatorial'},
							misc_settings => $body->{'misc_settings'},
							remote => $remote_machine,
							gimme => $gimme,
							colour => $remote_machine->{'data'}->{'manager_colour'}
						});
						`shred -u $temporary_file`;
						`rm -R $temp_folder`;
					} else {

						&Websocket::send('tab', { yellow => 'Complete', 'close' => 'yes', colour => $remote_machine->{'data'}->{'manager_colour'}  });
						&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
						&subs::say_it('ssh fail');
						`rm -R $temp_folder`;
						return;
					}
					&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
			#		&subs::db_update('remote_machines', { connection => 'inactive' }, { ip => $ip, signatorial => $remote_machine->{'signatorial'}, uuid => $remote_machine->{'uuid'} });


					my $defunct_backups = &subs::db_query('select * from backups where ost < ? and recipient = ? and signatorial = ? and reason=?', $body->{'server_time'}, $signatorial, $remote_machine->{'signatorial'}, 'remote_upgraded' )->hashes;
					foreach my $defb ( @{$defunct_backups} ) {
						if ($defb->{'enc_file'} && -e $defb->{'enc_file'}) {
							my $delb = $defb->{'enc_file'};
							`shred -u $delb`;
						}
					}
					my $url = $remote_machine->{'manager'} . '/manager/backup/confirm';
					my $form_data = {
						signatorial => &subs::signatorial_designer(),
						backup_confirm => encode_json $body
					};
					#	&subs::tunnel_stopper({ signatorial => $signatorial });
					my $res = $remote_machine->{'ua'}->post($url => form => $form_data)->result;
					if ($res->is_success) {
						&subs::db_query('delete from backups where ost < ? and recipient = ? and signatorial = ? and reason=?', $body->{'server_time'}, $signatorial, $remote_machine->{'signatorial'}, 'remote_upgraded' );
						&subs::db_update('backups', { server_time => $body->{'server_time'}, reason => 'remote_upgraded' }, {
							recipient => $signatorial,
							signatorial => $remote_machine->{'signatorial'},
						});
					}
				}
			}
		}
		else {
			&Websocket::send('tab', { yellow => 'Complete', 'close' => 'yes', colour => $remote_machine->{'data'}->{'manager_colour'}  });
		}


		&Websocket::send('tab', { yellow => 'Complete', 'close' => 'yes', colour => $remote_machine->{'data'}->{'manager_colour'}  });
	}
	&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
};

post '/manager/backup/confirm' => sub($c) {
	my $backup_confirm = eval { return decode_json $c->param('backup_confirm') };
	my $backup_data = $backup_confirm->{'backup_data'};
	my $returner = $backup_data;
	if ($backup_data->{'server_time'}) {
		my $signatorial = &subs::signatorial_designer();
		my $defunct_backups = &subs::db_query('select * from backups where recipient = ? and signatorial = ? and ost < ?', $backup_data->{'recipient'}, $signatorial, $backup_confirm->{'ld_server_time'})->hashes;
		foreach my $defb ( @{$defunct_backups} ) {
			if ($defb->{'enc_file'} && -e $defb->{'enc_file'}) {
				my $delb = $defb->{'enc_file'};
				`shred -u $delb`;
			}
			&deletion_registration({ table => 'backups', uuid => $defb->{'uuid'}, scope => 'single', server_time => $defb->{'server_time'} });
			&subs::db_delete('backups', { uuid => $defb->{'uuid'} });
		}
		my $last_updated = &subs::db_query('delete from backups where recipient = ? and signatorial = ? and ost <= ?', $backup_data->{'recipient'}, $signatorial, $backup_data->{'ld_server_time'});
		&subs::db_insert('backups', $backup_data);
	}
	if (-e $backup_data->{'enc_file'}) {
		my $f = $backup_data->{'enc_file'};
		`shred -u $f`;
	}

	$c->render(json => $returner);
};


post '/manager/configure/remote_device_disconnect' => sub ($c) {
	my $ip = $c->param('ip');
	my $signatorial = $c->param('signatorial');
	my ($db,$database,$sql) = &subs::database_grabber();
#	&subs::db_delete('remote_machines', { ip => $ip });
	&subs::db_delete('remote_machines', { signatorial => $signatorial });
	$c->render('text' => 'ok');
};



get '/manager/configure/remote_device_connect' => sub ($c) {
	my $manager = $c->param('manager');
	my $filename = $c->param('filename');
	my $timestamp = $c->param('timestamp');
	my $ip = $c->param('ip');
	my $port = $c->param('port');
	my $password = $c->session('suds');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $browser_tab = $c->param('browser_tab');
	my $name = $c->session('name');
	my $signatorial = $c->param('signatorial');
	my $tunnel = $c->param('tunnel');
	my $uuid = $c->param('uuid');
	my $nic = $c->param('nic');
	my $returner = &remote_device_connect({
		manager => $manager,
		filename => $filename,
		timestamp => $timestamp,
		ip => $ip,
		password => $password,
		name => $name,
		browser_tab_id => $browser_tab_id,
		browser_tab => $browser_tab,
		signatorial => $signatorial,
		nic => $nic,
		tunnel => $tunnel
	});
	my $device = &subs::db_select('devices', undef, { uuid => $uuid })->hash;
	my $address = decode_json $device->{'address'};
	my $neighbour = [];
	@{$neighbour} = grep { $ip eq $_->{'ip'} || $_->{'signatorial'} eq $returner->{'body'}->{'signatorial'} } @{$address->{$nic}->{'neigh'}};
	$neighbour->[0]->{'signatorial'} = $returner->{'body'}->{'signatorial'};
	$neighbour->[0]->{'fqdn'} = $returner->{'body'}->{'fqdn'};
	$neighbour->[0]->{'purpose'} = $returner->{'body'}->{'device'};
	$address = encode_json $address;
	&subs::db_update('devices', { address => $address }, { uuid => $uuid });
	$c->render(json => $returner);
};

sub remote_device_connect($rdata) {
	my $manager = $rdata->{'manager'};
	my $filename = $rdata->{'filename'};
	my $timestamp = $rdata->{'timestamp'};
	my $server_time = &subs::rightNow();
	my $ip = $rdata->{'ip'};
	my $vip = $ip;
	my $name = $rdata->{'name'};
	my $browser_tab_id = $rdata->{'browser_tab_id'};
	my $browser_tab = $rdata->{'browser_tab'};
	my $password = $rdata->{'password'};
	my $tunnel = $rdata->{'tunnel'};
	my $nic = $rdata->{'nic'};
	my $port = $rdata->{'port'} || $ENV{PORT_DOCK};
	my $signatorial = &subs::signatorial_designer();
	my $dock_port = $rdata->{'port_dock'} || 3000;
	my $tuns = {};
	if ($tunnel eq 'yes') {
		$tuns = &subs::tunnel_port_mapper({ signatorial => $rdata->{'signatorial'} });
		$dock_port = $tuns->{'PORT_DOCK'};
		$port = $tuns->{'PORT_AHOY'};
		$manager = 'https://127.0.0.1:' . $port . '/manager';
		$vip = '127.0.0.1';
	}


	my $returner = {};
	$manager =~ s/\/manager$//gi;

	$manager =~ s/:$port/:$dock_port/gi;
	my $bti;
	my $ua = Mojo::UserAgent->new();
	my $manager_file = &manager_file_maker($name);
	my $url = $manager . '/sesh_check?silence=yes&neighbour=' . $browser_tab_id . '&numerics=' . $password . '&president=' . $filename . '&remote_timestamp=' . $timestamp . '&manager_file=' . $manager_file;
	my $res = eval { return $ua->insecure(1)->post($url)->result };

	$returner->{'body'} = eval { return decode_json $res->body };
	$port = $tuns->{'PORT_AHOY'} || $returner->{'body'}->{'port'};
	$manager =~ s/:$dock_port/:$port/gi;
	$manager =~ s/:6100/:$port/gi;
	if ($returner->{'body'}->{'fqdn'} && $ip !~ /[a-zA-Z]/ && $returner->{'body'}->{'signatorial'} ne $signatorial) {

		$returner->{'body'}->{'ip_address'} = $ip;
		my $fqdn = $returner->{'body'}->{'fqdn'};
		my $ping = `timeout .5 ping -c 1 $fqdn`;
		if ($ping =~ /ttl/gi) {
			my @ping = split /\n/, $ping;
			if ($ping[1] =~ /$ip/) {
				$manager =~ s/$ip/$fqdn/gi;

				my $devices = &subs::db_select('devices')->hashes;
				foreach my $d ( @{$devices} ) {
					my $address = eval { return decode_json $d->{'address'} };

					my @neigh = grep { $_->{'ip'} eq $ip } @{$address->{$nic}->{'neigh'}};
					#$neigh[0]->{'ip'} = $fqdn;
					$neigh[0]->{'fqdn'} = $fqdn;
					$neigh[0]->{'purpose'} = $returner->{'body'}->{'device'};
					$neigh[0]->{'ip_address'} = $ip;
					$neigh[0]->{'signatorial'} = $returner->{'body'}->{'signatorial'};
					my $jaddress = encode_json $address;
					&subs::db_update('devices', { address => $jaddress }, { uuid => $d->{'uuid'}} );
				}

				$ip = $fqdn;
			}
		}
	}

	if ($returner->{'body'}->{'authentication'} eq 'approved') {
		$ua = Mojo::UserAgent->new();
		$url = $manager . '/sesh_check?silence=yes&neighbour=' . $browser_tab_id . '&numerics=' . $password . '&president=' . $filename . '&remote_timestamp=' . $timestamp . '&manager_file=' . $manager_file;
		my $double_check = eval { return $ua->insecure(1)->post($url)->result };
		$returner->{'body'} = eval { return decode_json $double_check->body } ;

		my $signatorial = &subs::signatorial_designer();
		if ($returner->{'body'}->{'authentication'} eq 'approved') {# && $returner->{'body'}->{'signatorial'} eq &subs::signatorial_designer()) {
			# A peer that answers with our own signatorial is this machine. Filing a
			# remote machine for ourselves is what let the hub try to sync with itself
			# (and its own mirrors then doubled the stored blob every pass), so never
			# record a self row.
			return $returner if ($returner->{'body'}->{'signatorial'} || '') eq $signatorial;
			my $nd = &subs::db_select('remote_machines', undef, { signatorial => $returner->{'body'}->{'signatorial'} })->hashes;
			my $uuid = $nd->[0]->{'uuid'} ? $nd->[0]->{'uuid'} : &subs::random_string_creator(15);

			$bti = $returner->{'body'}->{'browser_tab_id'};
			my $ssh_port = $returner->{'body'}->{'ssh_port'} || $config->{'ssh_port'};
			my $remote_device = $returner->{'body'}->{'device'};

			my $buttons = [
				{ name => 'RD', class => 'neighbour_disconnect', direction => 'disconnect' },
				{ name => 'Upgrade', class => 'remote_upgrade' },
				{ name => 'cxl_up', class => 'remote_upgrade_clear' },
				{ name => '-> Me', class => 'remote_rsync', direction => 'from' },
				{ name => 'Me ->', class => 'remote_rsync', direction => 'to' }
			];
			$returner->{'button'} .= '<a target="_blank" href="' . $manager . '/manager"><button>Go</button></a> ';
			# the peer's self-reported version, so a neighbour that is behind is
			# obvious in the panel instead of a guess.
			$returner->{'button'} .= '<span class="neighbour_version" hint="their version" style="opacity:0.6;">v' . ($returner->{'body'}->{'version'} || '?') . '</span><br>';
			foreach my $b ( @{$buttons} ) {
				$returner->{'button'} .= '<button direction="' . $b->{'direction'} . '" device="' . $remote_device .'"
					home="' . $returner->{'body'}->{'pwd'} . '" signatorial="' . $returner->{'body'}->{'signatorial'} . '"
					hostname="' . $returner->{'body'}->{'hostname'} . '" uuid="' . $uuid . '" ssh_port="' . $ssh_port .'" ip="' . $ip . '"
					database="' . $returner->{'body'}->{'database'} .  '" nic="' . $nic . '"
					class="' . $b->{'class'} . '">' . $b->{'name'} . '</button>';
			}
			$returner->{'button'} .= '<span class="remote_machine_specials"><br>' .
				'G: <input type="text" name="gimme" class="gimme_input" uuid="' . $uuid . '" signatorial="' . $returner->{'body'}->{'signatorial'} . '"></span>';
			$returner->{'status'} = 'Connected';

			my $secret = &subs::db_select('security', ['credential'], { level => 1 })->hash->{credential};
			my $double = &subs::decrypter($password,$secret);
			if ((secure_compare $password, $double)) {
				$returner->{'password'} = $secret;
				my $hs = `hostname`;
				chomp $hs;
				$returner->{'hostname'} = $hs;
				my $who = `whoami`;
				chomp $who;
				$returner->{'username'} = $who;
				$returner->{'colour'} = '#' . &subs::random_colour_grabber();
				#$ua->insecure(1)->get($manager . '/manager/say_it?words=' . &subs::setting_grabber({ app => 'me', setting => 'my_name' }) || $hs)->result;

				my $json_buttons = encode_json $buttons;
				my $remote_data = encode_json $returner->{'body'};
				my $cookie_jar = $ua->cookie_jar;
				my @cookies;
				for my $cookie (@{$cookie_jar->find(Mojo::URL->new($manager))}) {
					push @cookies, {
						name => $cookie->name,
						value => $cookie->value,
						domain => $vip,
						path => '/'
					};
				}

				my $cookies = encode_json \@cookies;

				my $remote_machine = {
					ip => $ip,
					fqdn => $returner->{'body'}->{'fqdn'},
					port => $tuns->{'PORT_AHOY'} || $port,
					ws_port => $tuns->{'PORT_MSG'} || $returner->{'body'}->{'ws_port'},
					dock_port => $tuns->{'PORT_DOCK'} || $returner->{'body'}->{'dock_port'},
					status => 'connected',
					manager => $manager,
					timestamp => $timestamp,
					server_time => $server_time,
					buttons => $returner->{'button'},
					data => $remote_data,
					signatorial => $returner->{'body'}->{'signatorial'},
					cookie => $cookies,
					connection => 'active',
					uuid => $uuid,
					nic => $nic,
					manager_file => $returner->{'body'}->{'manager_file'},
					device => $returner->{'body'}->{'device'},
					hostname => $returner->{'body'}->{'hostname'},
					version => $returner->{'body'}->{'version'},
					tunnel => $tunnel,
					mirrors => eval { return encode_json $returner->{'body'}->{'mirrors'} } || undef,
					archive => eval { return encode_json $returner->{'body'}->{'archive'} } || undef,
					archive_dir => $returner->{'body'}->{'archive_dir'}
				};

				if (scalar @{$nd} > 0 && $nd->[0]->{'uuid'}) {
					&subs::db_update('remote_machines', $remote_machine, { signatorial => $returner->{'body'}->{'signatorial'} });
				}
				else {
					&subs::db_insert('remote_machines', $remote_machine);
				}
			}
		}
	}
	return $returner;
}




post '/manager/configure/remote_machine_input' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $uuid = $c->param('uuid');
	my $value = $c->param('value');
	my $name = $c->param('name');
	# ssh credentials are gone - only benign fields ride this route now
	if ($name && $name ne 'username' && $name ne 'password') {
		&subs::db_update('remote_machines', { $name => $value }, { signatorial => $signatorial, uuid => $uuid });
	}

	$c->render(text => 'ok');
};

post '/manager/configure/remote_machine/tunnel/toggle' => sub($c) {
	my $ssh_port = $c->param('ssh_port');
	my $ip = $c->param('ip');
	my $signatorial = $c->param('signatorial');
	my $uuid = $c->param('uuid');
	my $status = $c->param('status');
	my $nic = $c->param('nic');
	my $domain = $config->{'domain'} || $c->req->url->to_abs->host;
	my $device = &subs::db_select('devices', undef, { uuid => $uuid })->hashes->[0];
	my $address = eval { return decode_json $device->{'address'} };
	my @remote_device = grep { $_->{'ip'} eq $ip } @{$address->{$nic}->{'neigh'}};
	my $rd = $remote_device[0];
	if ($status eq 'active') {
		$status = 'off';
	} else {
		$status = 'active';
	}
	$rd->{'tunnel'} = $status;

	@{$address->{$nic}->{'neigh'}} = grep { $_->{'ip'} ne $ip } @{$address->{$nic}->{'neigh'}};
	push @{$address->{$nic}->{'neigh'}}, $rd;
	@{$address->{$nic}->{'neigh'}} = sort { $a->{'ip'} cmp $b->{'ip'} } @{$address->{$nic}->{'neigh'}};
	my $jaddress = encode_json $address;
	&subs::db_update('devices', { address => $jaddress }, { uuid => $uuid });

	my $tun = { ip => $ip, signatorial => $signatorial, domain => $domain };
	if ($status eq 'active') {
		&subs::tunnel_starter($tun);
	} else {
		&subs::tunnel_stopper($tun);
	}
	$c->render(json => $rd);
};

get '/manager/configure/tunnel/list' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $returner = {
		html => $c->render_to_string(
			template => 'configure/tunnels',
		)
	};

	$c->render(json => $returner);

};


post '/manager/configure/remote_machine/tunnel/request' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $status = $c->param('status');
	my $ports = eval { return decode_json $c->param('ports') } || {};
	my $batch_uuid = $c->param('batch_uuid');
	my $returner = { status => $status, batch_uuid => $batch_uuid, signatorial => $signatorial };
	my @netstats = split /\n/, `netstat -avnpt 2>/dev/null`;
	&subs::db_query('delete from tunnels where signatorial = ? and batch_uuid != ?', $signatorial, $batch_uuid);
	&subs::db_query('delete from tunnels where status=? and server_time < ?', 'reserved', &subs::rightNow() - 60000);
	foreach my $p ( @gb::ports ) {
		my $reservation_uuid = &subs::random_string_creator(29);
		my $new_port = &port_scan();
		$returner->{$p} = { dest => $ports->{$p}, source => $new_port, reservation_uuid => $reservation_uuid };
		&subs::db_insert('tunnels', { in_port => $new_port, uuid => $reservation_uuid, status => 'reserved' });

	}
	sub port_scan() {
		my $port;
		my @random_numbers = map { 50000 + int(rand(65000 - 50000 + 1)) } 1 .. 300;
		foreach my $n ( @random_numbers ) {
			$port = $n;
			my $next = 0;
			foreach my $p ( @gb::ports ) {
				$next = 1 if $ENV{$p} == $n;
			}
			if ($next == 0) {
				my $full_address = '127.0.0.1:' . $n;
				my $ss = `ss -t | grep $port`;
				if ($ss =~ /\Q$port/gi) {
					$next = 1;
					next;
				}
			}


			next if $next == 1;
			my $tun = &subs::db_query('select * from tunnels where in_port = ? and (status = ? or status = ?) order by in_port desc limit 1', $port, 'reserved', 'active')->hashes->[0];
			next if $tun->{'uuid'};
			last;
		}
		return $port;
	}


	$c->render(json => $returner);
};


post '/manager/configure/remote_machine/tunnel/confirm' => sub($c) {
	my $remote_address = $c->tx->remote_address;
	my $tunnel = eval { return decode_json $c->param('tunnel') } || {};
	my $signatorial = $c->param('signatorial');
	my $uuid = $c->param('uuid');
	my $returner = { tunnel => $tunnel };
	my $tun = &subs::db_select('tunnels', undef, { uuid => $uuid })->hashes->[0];
	my $tunnel_duties = eval { return decode_json &subs::setting_grabber({ app => '__president', setting => 'tunnel_duties' }) } || [];
	my $tunnel_duty_count = scalar @{$tunnel_duties};
	if ($tun->{'uuid'}) {
		$tunnel->{'status'} = 'active';
		$tunnel->{'signatorial'} = $signatorial;
		$tunnel->{'direction'} = 'out';
		$tunnel->{'ip'} = $remote_address;
		&subs::db_update('tunnels', $tunnel, { uuid => $uuid, status => 'reserved' });
		push @{$tunnel_duties}, $tunnel unless grep { $_->{'batch_uuid'} eq $tunnel->{'batch_uuid'} } @{$tunnel_duties};
	}
	if (scalar @{$tunnel_duties} != $tunnel_duty_count) {
		my $jtd = encode_json $tunnel_duties;

		&subs::setting_setter({ app => '__president', setting => 'tunnel_duties', value => $jtd });
	}
	&Websocket::send('server', { console => 'tunnelLister()' });
	$c->render(json => $returner);
};

post '/manager/configure/remote_machine/tunnel/close' => sub($c) {
	my $tunnel = eval { return decode_json $c->param('tunnel') } || {};
	my $signatorial = $c->param('signatorial');
	my $status = $c->param('status');
	&subs::db_update('tunnels', { server_time => &subs::rightNow(), status => 'closed' }, { uuid => $tunnel->{'uuid'}, signatorial => $tunnel->{'signatorial'} });

	$c->render(json => { tunnel => $tunnel, signatorial => $signatorial, status => $status });

};

websocket '/manager/tunnel/ws' => sub ($c) {
	# A peer behind NAT dials out here and names itself with the same
	# signatorial the sibling tunnel routes (request/confirm/close) use. The
	# hub only serves a signatorial it already knows as a remote machine.
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) {
		$c->rendered(403);
		return;
	}
	$c->rendered(101);
	# The peer's reserved ports live in its tunnels rows: in_port is the port
	# reserved on this hub, out_port the service on the peer. The hub listens on
	# in_port and forwards to the peer's out_port (tunnel.pl hub_session).
	my $tuns = &subs::db_select('tunnels', undef, { signatorial => $signatorial, status => 'active' })->hashes || [];
	my %listen;
	foreach my $t ( @{$tuns} ) {
		next unless $t->{'name'} && $t->{'in_port'};
		$listen{$t->{'name'}} = { source => $t->{'in_port'}, dest => $t->{'out_port'} };
	}
	&Tunnel::hub_session($c->tx, { signatorial => $signatorial, listen => \%listen });
};

post '/manager/tunnel/alive' => sub($c) {
	my $chip_chyea = $c->param('chip_chyea');
	my $signatorial = $c->param('signatorial');
	my $network = $c->param('network');
	my $interval = $c->param('interval');
	my $remote_address = $c->tx->remote_address;
	my $remote_machines = &subs::remote_machine_lister();
	foreach my $rm ( @{$remote_machines} ) {
		my $data = { signatorial => $rm->{'signatorial'}, rm => $rm };
		if ($signatorial eq $rm->{'signatorial'}) {
			$data->{'chip_chyea'} = $chip_chyea;
			if ($network) {

				my $net = eval { return decode_json $network } || {};
				$net->{'public_address'} = $remote_address;

				$network = encode_json $net;
				$rm->{'network'} = $network;
				$data->{'rm'}->{'network'} = $network;
				&subs::db_update('remote_machines', { server_time => &subs::rightNow(), network => $network }, { signatorial => $rm->{'signatorial'} });
			}
		}
		$rm = &remote_useragent_maker($data);
	}

	$c->render(json => { chip_chyea => $chip_chyea, signatorial => $signatorial, mirrors => $remote_machines });
};

post '/manager/configure/remote_device_locker' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $ip = $c->param('ip');
	my $status = $c->param('status');
	my $nic = $c->param('nic');
	my $device = &subs::db_select('devices', undef, { uuid => $uuid })->hashes->[0];
	my $address = eval { return decode_json $device->{'address'} };

	my @remote_device = grep { $_->{'ip'} eq $ip } @{$address->{$nic}->{'neigh'}};

	my $rd = $remote_device[0];
	if ($status eq 'yes') {
		$rd->{'locked'} = 'no';
	}
	else {
		$rd->{'locked'} = 'yes';
	}
	@{$address->{$nic}->{'neigh'}} = grep { $_->{'ip'} ne $ip } @{$address->{$nic}->{'neigh'}};
	push @{$address->{$nic}->{'neigh'}}, $rd;
	@{$address->{$nic}->{'neigh'}} = sort { $a->{'ip'} cmp $b->{'ip'} } @{$address->{$nic}->{'neigh'}};
	my $jaddress = encode_json $address;
	&subs::db_update('devices', { address => $jaddress }, { uuid => $uuid });

	$c->render(json => $rd);
};

sub remote_useragent_maker($data) {
	my $ip = $data->{'ip'};
	my $signatorial = $data->{'signatorial'};
	my $rm = $data->{'rm'};
	my $uuid = $data->{'uuid'};
	my $auth_test = $data->{'auth_test'};
	my $ua = Mojo::UserAgent->new();
	$ua = $ua->max_response_size(0);
	unless ($rm) {
		if ($uuid) {
			$rm = &subs::remote_machine_lister({ uuid => $uuid, limit => 1 });
		} elsif ( $ip && $signatorial ) {
			$rm = &subs::remote_machine_lister({ signatorial => $signatorial, limit => 1 });
		} else {
			$rm = &subs::remote_machine_lister({ signatorial => $signatorial, limit => 1 });
		}
	}
	else {
		$rm = &subs::remote_machine_tunnel_processor($rm);
	}
	my $remote_address = $rm->{'ip'};
	my $port_dock = $rm->{'port_dock'} || 3000;
	my $port = $rm->{'port'};

	my $manager = $rm->{'manager'};
	if ($rm->{'cookie'}) {
		my $cookie_jar = decode_json $rm->{'cookie'};
		# The cookie was stored with the address the peer was reached on (often a
		# LAN ip), but the manager url is usually its fqdn: a cookie scoped to the
		# ip is never sent to the fqdn host. Scope it to whatever host we are about
		# to call, so the stored session actually rides along.
		my $host = eval { Mojo::URL->new($manager)->host };
		foreach my $cookie ( @{$cookie_jar} ) {
			$ua->cookie_jar->add(
				Mojo::Cookie::Response->new(
					name => $cookie->{'name'},
					value => $cookie->{'value'},
					domain => ($host || $cookie->{'domain'}),
					path => $cookie->{'path'}
				)
			);
		}
		$rm->{'ua'} = $ua;
		$rm->{'ua'}->inactivity_timeout(3000);
		$rm->{'ua'}->insecure(1);
		my $domain = $config->{'domain'} || $ip;
		if ($auth_test eq 'yes' || $data->{'chip_chyea'}) {
			my $url = $rm->{'manager'} . '/manager/remote_auth_test?signatorial=' . &subs::signatorial_designer() . '&auth_test=' . $auth_test;
			if ($data->{'chip_chyea'}) {
				$rm->{'ua'}->inactivity_timeout(2);
				$url .= '&chip_chyea=' . $data->{'chip_chyea'};
			}
			$url .= '&domain=' . $config->{'domain'};
			if ($auth_test eq 'yes' && defined $data->{'since'}) {
				$url .= '&since=' . int($data->{'since'});
			}
			$url .= '&tombstone_cursor=' . int($data->{'tombstone_cursor'} || 0) if $auth_test eq 'yes';
			my $res = eval { return $rm->{'ua'}->insecure(1)->get($url => {Accept => '*/*'} => 'Content!')->result };
			if (eval { $res->is_success }) {
				$rm->{'res'} = $res;
			} else {
				$rm->{'ua'} = undef;
			}
		}
	}
	else {
	}
	$rm->{'data'} = eval { return decode_json $rm->{'data'} };

	return $rm;
}

post '/manager/neighbour_status' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $ip = $c->param('ip');
	my $status = $c->param('status');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $remote_machines = &subs::db_query('select * from remote_machines where ip=?', $ip);
	my $re_ma = $remote_machines->hashes;
	my $rm = $re_ma->[-1];

	if ($rm->{'status'} eq 'mirror') {
		$rm->{'status'} = 'off';
	}
	else {
		$rm->{'status'} = 'mirror';
	}
	&subs::db_update('remote_machines', { status => $rm->{'status'} }, { ip => $ip });
	$c->render(json => $rm);
	my $remote_address = $c->tx->remote_address;
	`timeout .5 ping -c 1 $remote_address`;
};

post '/manager/configure/device_domain_updater' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	my $domain = $c->param('domain');
	my $uuid = $c->param('uuid');
	&subs::db_update('devices', { 'domain' => $domain }, { timestamp => $timestamp, uuid => $uuid });
	$c->render(text => 'ok');
};

post '/manager/configure/device/neighbour_delete' => sub($c) {
	my $rm_uuid = $c->param('rm_uuid');
	my $uuid = $c->param('uuid');
	my $device_uuid = $c->param('device_uuid');

	my $device = &subs::db_select('devices', undef, { uuid => $device_uuid })->hashes->[0];
	my $address = eval { return decode_json $device->{'address'} };
	foreach my $nic ( keys %{$address} ) {
		@{$address->{$nic}->{'neigh'}} = grep { $_->{'uuid'} ne $uuid } @{$address->{$nic}->{'neigh'}};
	}

	my $jaddress = encode_json $address;
	&subs::db_update('devices', { address => $jaddress }, { uuid => $device_uuid });
	if ($rm_uuid) {
		&subs::db_delete('remote_machines', { uuid => $rm_uuid });
	}

	$c->render(text => 'ok');

};

post '/manager/configure/device_deleter' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	&subs::db_delete('devices', { timestamp => $timestamp, uuid => $uuid });
	$c->render(text => 'deleted');
};

post '/manager/configure/nfc/setting' => sub($c) {
	my $app = $c->param('app');
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $uuid = $c->param('uuid');

	my $nfc = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'nfc' }) } || [];
	my ($n) = grep { $_->{'uuid'} eq $uuid } @{$nfc};

	unless ($n) {
		push @{$nfc}, {
			uuid => $uuid,
			$setting => $value
		};
	}
	else {
		$n->{$setting} = $value;
	}

	my $jnfc = encode_json $nfc;
	&subs::setting_setter({ app => $app, setting => 'nfc', value => $jnfc });

	$c->render(json => $nfc);
};

post '/manager/configure/nfc/delete' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $nfc = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'nfc' }) } || [];

	@{$nfc} = grep { $_->{'uuid'} ne $uuid } @{$nfc};

	my $jnfc = encode_json $nfc;
	&subs::setting_setter({ app => $app, setting => 'nfc', value => $jnfc });

	$c->render(json => { app => $app, uuid => $uuid });
};

post '/manager/nfc/read' => sub($c) {
	my $jmessage = $c->param('message');
	my $serial = $c->param('serial');
	my $last_write = $c->param('last_write');
	my $timestamp = $c->param('timestamp');
	my $benign = $c->param('benign');
	my $response = { status => 'unknown' };
	my $uuid = $c->param('uuid') || &subs::random_string_creator(25);
	$c->param('uuid' => $uuid );
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		&remote_relay_request($c, { dissemination => 'yes' });
	}, { name => 'nfc remote relay' });
	my $msg = eval { return decode_json $jmessage } || [];

	foreach my $message ( @{$msg} ) {
		my $nfcs = &subs::db_query('select * from settings where setting=? and value like ? and device=?', 'nfc', '%' . $message->{'uuid'} . '%', &subs::device_setter())->hashes->[0];
		my $app = $nfcs->{'app'};
		my $settings = &subs::settings_grabber({ app => $app });

		my $nfc = eval { return decode_json $nfcs->{'value'} } || [];
		my ($n) = grep { $_->{'uuid'} eq $message->{'uuid'} } @{$nfc};
		$n->{'serials'} = [] unless $n->{'serials'};
		if ($n->{'uuid'}) {
			if ($timestamp - $last_write < 1000) {
				$response->{'status'} = 'writing serial';


				push @{$n->{'serials'}}, $serial unless grep { $_ eq $serial } @{$n->{'serials'}};
				$response->{'serials'} = $n->{'serials'};
			} else {
				if (1 == 1 || grep { $_ eq $serial } @{$n->{'serials'}}) {
					my $type = $n->{'control'};

					my $tog = &subs::appt_toggle_checker($app);
					if ($type eq 'start' || $type eq 'record' || $type eq 'command') {
						if ($type eq 'command' && $tog eq 'on') {
							if ($settings->{'kill'}) {
								$type = 'kill';
								$tog = 'off';
							}
						}	elsif ($tog eq 'on') {
							$tog = 'off';
							$type = 'stop';
						}
						else {
							$tog = 'on';
						}
					}


					$response->{'status'} = $nfcs->{'app'} . ' ' . $type;
					if ($benign ne 'on') {
						$n->{'taps'} += 1;
						&appointment_writer($c, {
							app => $nfcs->{'app'},
							type => $type,
							timestamp => $timestamp,
							uuid => $uuid
						});
					}
				}
			}
			my $jn = encode_json $nfc;
			&subs::setting_setter({ app => $nfcs->{'app'}, setting => 'nfc', value => $jn });
		}
	}
	$c->render(json => $response);
};

post '/manager/nfc/write' => sub($c) {
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $type = $c->param('type');
	my $signatorial = $c->param('signatorial');
	my $nfc = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'nfc' }) } || [];

	my ($n) = grep { $_->{'uuid'} eq $uuid } @{$nfc};
	push @{$n->{'serials'}}, { timestamp => &subs::rightNow(), signatorial => $signatorial };


	$c->render(json => { nfc => $n });
};


post '/manager/leave' => sub($c) {
	&leave($c);
	my ($db,$database,$sql) = &subs::database_grabber();
	my $start_dir = $config->{'start_dir'};
	my $restore_list;
	unless (-e $database && -s $database > 5000) {
		$restore_list = &subs::restore_list();
	}
	$database = '';
	unless (-e $database) {
		if ($c->param('restore_list')) {
			my $list = $c->param('restore_list');
			$restore_list = &subs::restore_list($list);
			@{$restore_list} = grep { $_->{'filename'} =~ /enc$/gi } @{$restore_list};
		}
	}

	$c->render(
		template => 'gate',
		layout => 'gate',
		restore_list => $restore_list,
		start_dir => $start_dir,
		config => { 'gate' => {'background_colour' => 'grey' } },
	);
};

sub leave($c) {
	if (!$c) {
		$c = &subs::controller_builder();
		$c->session('authentication', &subs::suds_grabber());
		$c->req->url->path('/manager/leave');
	}
	my ($db,$database,$sql) = &subs::database_grabber();
	&subs::say_it('leave');
	&remote_relay_request($c, { mode => 'emergency' });
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	$c->param('reason' => 'leave');
	my $server_time = &subs::rightNow();

	&subs::db_delete('settings',{app => '__DEBRIEFING__', device => $device});
	&subs::db_delete('settings',{app => 'keyboard'});
	&subs::db_delete('settings',{app => 'watch', setting => 'patience' });
#	&subs::db_delete('remote_machines');
	my $hostname = `hostname`;
	chomp($hostname);
	if ($c->param('debriefer')) {
		my $d = $c->param('debriefer');
		my $settings = decode_json $d;
		&subs::db_insert('settings', {
			app => '__DEBRIEFING__',
			timestamp => $timestamp,
			setting => $hostname,
			value => $d,
			device => $device,
			uuid => &subs::random_string_creator(20)
		});
	}
	my $warranty = &subs::ago_calc(&subs::setting_grabber({ app => 'customs', setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }) || '-10d', $timestamp);
	&subs::db_insert('appointments', { warranty => $warranty, uuid => &subs::random_string_creator(40), app => "customs", type => "depart", timestamp => $timestamp, server_time => $server_time });
	&subs::backup_now($c);
	`shred -u $database`;
	`shred -u $database-shm`;
	`shred -u $database-wal`;
	`shred -u $logfile`;
	delete $c->session->{'authentication'};
	delete $c->session->{'database'};
	delete $c->session->{'suds'};
	delete $c->session->{'reject_count'};
	delete $c->session->{'browser_tab_id'};
	delete $c->session->{'browser_tab'};
	$gb::suds = undef;

	$gb::database_holder = undef;
	&subs::say_it('Goodbye');
	$sql = undef;
}

post '/manager/lock_session' => sub($c) {
	&lock_session($c);
	&remote_relay_request($c);
	$c->render('text' => 'locked');
};
sub lock_session($c) {
	my $now = &subs::rightNow();
	my ($db) = &subs::database_grabber();

	&subs::setting_setter({ app => '__president', setting => 'pl_time', value => &subs::encrypter($c->session('suds'), $now ) });
	if (&subs::setting_grabber({ app => 'gallery', setting => 'combo_unlock' })) {
		&subs::setting_deleter({ app => 'gallery', setting => 'combo_unlock' });
		&subs::window_closer('gallery');
		&subs::setting_deleter({ app => 'music', setting => 'combo_unlock' });
	}
	if (&subs::setting_grabber({ app => 'folders', setting => 'combo_unlock' })) {
		&subs::setting_deleter({ app => 'folders', setting => 'combo_unlock' });
		&subs::window_closer('folders');
	}

	my $player = &subs::cache_get({ app => 'music', context => 'player' });
	if ($player->{'unlocked'} == 1) {
		&subs::cache_delete({ app => 'music', context => 'player' });
		&subs::cache_delete({ app => 'music', context => 'content' });
		&subs::window_closer('music');
	}
	my $websockets = &subs::db_query('select * from websockets','stayingAlive')->hashes;
	my $port = $c->req->url->base->port;

	foreach my $ws ( @{$websockets} ) {
		if ($ws->{'href'} =~ /\Q$port/gi) {
			my $settings = &subs::settings_grabber({ app => $ws->{'app'}, settings => [ 'visibility' ] });
			if ($settings->{'visible'} ne 'checked') {
				&subs::window_closer($ws->{'app'});
			}
		}
		elsif (!$ws->{'room'}) {
			&subs::db_delete('websockets', { uuid => $ws->{'uuid'} });
		}
	}

	my $padlock = &subs::db_query('select * from security where level = ?', 'padlock')->hashes;


	if (scalar @{$padlock} > 0 && $now > $c->session('last_padlock') + 5000) {
		my $attempts = &subs::note_decrypter($c->session('suds'), &subs::setting_grabber({ app => '__president', setting => 'padlock_pulls' }));
		my $pl = $c->render_to_string(template => 'padlock', mode => 'locker');
		my $colour = &subs::random_colour_grabber();
		my $taunt_size = scalar @gb::taunts;
		my $taunts = $gb::taunts[rand($taunt_size)];
		&Websocket::send('server', { padlock => $pl, taunts => $taunts, attempts => $attempts, colour => $colour  });
	#	$c->render(template => 'padlock', mode => 'locker');
	#	my $path = $c->req->url->path;
	#	unless $path eq '/manager/security/padlock_pull'
		$c->session('last_padlock' => $now );
	}

}



get '/manifest.json' => sub ($c) {
	my $config = &subs::config_reader();
	my $me_settings = &subs::settings_grabber({ app => 'me', settings => ['logo', 'name'] });

	my $name = $config->{'name'} || $me_settings->{'name'};
	my $manifest = {
		"name" => $name,
		"short_name" => &subs::shorthand_name($name,8),
		"start_url" => "/manager",
		"display" => "standalone",
		"background_color" => $config->{&subs::signatorial_designer()}->{'manager'}->{'background_colour'},
		"theme_color" => "#000000",
		"icons" => [
		  {
		    "src" => $me_settings->{'logo'},
		    "sizes" => "192x192",
		    "type" => "image/png"
		  },
		  {
		    "src" => $me_settings->{'logo'},
		    "sizes" => "512x512",
		    "type" => "image/png"
		  }
		]
	};
	$c->render(json => $manifest);
};

get '/manager' => sub ($c) {

	my ($db,$database,$sql) = &subs::database_grabber();
	my $hostname = `hostname`;
	chomp $hostname;
	sub jonathan_to_jawn() {
		my $jonathans = `ls images/jonathans`;

		my @jonathans = split "\n";
		my @jawns = [];

		foreach my $jonathan ( @jonathans ) {
			push @jawns, {
				file => $jonathan
			};
		}
	}
	my $advertise_watching = &subs::setting_grabber({ app => 'me', setting => 'advertise_watching' });
	my $pseudonyms = &pseudonym_maker('manager','');


	my $phtml = $c->render_to_string(
		template => 'pseudonyms',
		config => &subs::config_reader(),
		pseudonyms => $pseudonyms,
		device => $device
	);
	my ($website,$header) = &website_preloader($c);

	my $my_name = &subs::setting_grabber({ app => 'me', setting => 'my_name' });
	my $ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/manager/ws';
	my $mail_ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/mail/ws';
	my $paperboy_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/observer/ws';
	my $padlock = &subs::db_select('security', ['level'], { level => 'padlock' })->hashes;
	my $parking_lot = &parking_lot_grabber($c);

	$c->render(
		pseudonyms => $pseudonyms,
		bar => $phtml,
		layout => 'manager',
		title => &subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' }) || $hostname,
		template => 'manager',
		manager_file => &manager_file_maker($c->session('name')),
		config => &subs::config_reader(),
		website => $website,
		my_name => $my_name,
		'device' => $device,
		signatorial => &subs::signatorial_designer(),
		'ws_url' => $ws_url,
		mail_ws_url => $mail_ws_url,
		paperboy_url => $paperboy_url,
		advertise_watching => $advertise_watching,
		padlock => $padlock,
		header => $header,
		menu => 'running'
	);
};

get '/manager/window_retriever' => sub($c) {
	my $ticket_uuid = $c->session('ticket_uuid');
	my $user_agent = $c->param('user_agent');
	my $wsq = &subs::db_query('select distinct(app) as app,* from websockets where ticket_uuid = ? and user_agent = ? order by server_time desc LIMIT 20', $ticket_uuid, $user_agent)->hashes;
	my @actuals = grep { $_->{'browser_tab_id'} eq $c->param('browser_tab_id') } @{$wsq};
	if (scalar @actuals > 0) {
		@{$wsq} = @actuals;
	}
	my $returner = { 'tab' => {}, 'server' => {}, 'music' => {} };
	foreach my $ws ( @{$wsq} ) {
		if ( $ws->{'app'} eq 'tab' && $ws->{'windows'}) {
			$returner->{$ws->{'app'}} = $ws;
		}
	}


	$c->render(json => $returner);
};

get '/manager/start_menu' => sub($c) {
	my $start_menu = &start_menu_maker($c);
	$c->render(json => $start_menu);
};

# A press in the app menu says what it opened, and the recent list - the app
# menu's front page - is written from it, so the next open leads with it.
post '/manager/start_menu/used' => sub($c) {
	my $recent = &start_menu_used($c->param('used'));
	$c->render(json => { recent => $recent });
};

# The X on a recent item takes the app back off the list, which is only ever
# the cache rewritten without it.
post '/manager/start_menu/forget' => sub($c) {
	my $recent = &start_menu_forget($c->param('forget'));
	$c->render(json => { recent => $recent });
};

# The apps the start menu was last used to open, freshest first. The app menu
# is a recent list and the shelf rail is how everything else is reached, so
# it lives in the president's cache like the System view's snapshot; cache entries are
# per device, so each screen keeps its own list. The warranty is asked for
# outright: __president has no warranty setting, and the fallback resolves to
# "now", which the alarm's cache purge then deletes a minute later.
sub start_menu_recent() {
	my $recent = &subs::cache_get({ app => '__president', context => 'start_menu', subcontext => 'recent' });
	return [ ref $recent eq 'ARRAY' ? @{$recent} : () ];
}

# A press's key is the button's id, or its hint when it has none. It is a
# cache value that the list renders back into the page, so the press and the
# forget both cut it down to plain words first.
sub start_menu_key_clean($key) {
	$key =~ s/[^A-Za-z0-9 _\-]//g;
	$key =~ s/^\s+//; $key =~ s/\s+$//;
	return substr($key, 0, 60);
}

# The freshest ten are kept.
sub start_menu_used($key) {
	$key = &start_menu_key_clean($key);
	return &start_menu_recent() unless length $key;
	my $recent = &start_menu_recent();
	@{$recent} = grep { $_ ne $key } @{$recent};
	unshift @{$recent}, $key;
	pop @{$recent} while scalar @{$recent} > 10;
	&subs::cache_set({ app => '__president', context => 'start_menu', subcontext => 'recent', warranty => '-1y' }, $recent);
	return $recent;
}

# What the X on an item asks for: the app leaves the list, whatever its place.
sub start_menu_forget($key) {
	$key = &start_menu_key_clean($key);
	return &start_menu_recent() unless length $key;
	my $recent = [ grep { $_ ne $key } @{ &start_menu_recent() } ];
	&subs::cache_set({ app => '__president', context => 'start_menu', subcontext => 'recent', warranty => '-1y' }, $recent);
	return $recent;
}

sub start_menu_maker($c) {
	my $fingerprint = 0;
	my $returner = {};
	my $menu = $c->param('menu');

	if (1 == 0) {
		&Websocket::send('server', { console => '$(\'#alert\').html(\'<h1>Fingerprint NOW!</h1><img src="/images/jbuttons/ne pas.png"><button id="alert_cancel">Hide</button>\').show()' });
		if ($device eq 'mobile') {
			my $tf = `termux-fingerprint`;
			my $f = eval { return decode_json $tf } || {};
			if ($f->{'auth_result'} eq 'AUTH_RESULT_SUCCESS') {
				$fingerprint = 1;
			}
		}
		elsif ($device eq 'computer' ) {
			my $f = `fprintd-verify`;
			my @f = split /\n/, $f;
			if ($f[-1] eq 'Verify result: verify-match (done)') {
				$fingerprint = 1;
			}
		}
		else {
			$fingerprint = 1;
		}
		&Websocket::send('server', { console => '$(\'#alert\').hide()' });
	}
	$fingerprint = 1;
	if ($fingerprint == 1) {
		my $html = $c->render_to_string(
			template => 'start_menu/start_menu',
			parking_lot => &parking_lot_grabber($c),
			config => &subs::config_reader(),
			padlock => &subs::db_select('security', ['level'], { level => 'padlock' })->hashes,
			menu => $menu,
			recent => &start_menu_recent()
		);
		# Static files carry no Cache-Control, so browsers cached the icons
		# heuristically and kept showing stale ones. Version the local images
		# so the start menu always pulls the current set.
		my $v = &subs::rightNow();
		my $set = &subs::icon_set();
		if ($set) {
			$html =~ s{src="(/[^"]*\.(?:png|jpe?g|gif))"}{'src="' . &subs::icon_for($1, $set) . '"'}ge;
		}
		$html =~ s/"([^"]*\.(?:png|jpe?g|gif|svg))"/"$1?v=$v"/g;
		$returner = { html => $html };

	}
	else {
		&lock_session($c);
	}

	return $returner;
}

sub parking_lot_grabber($c) {
	my $parking_lot = {};
	my $spaces = &subs::db_query('select * from websockets where room is not null')->hashes;

	foreach my $pl ( @{$spaces} ) {
		my $others = &subs::db_select('websockets', undef, { browser_tab_id => $pl->{'browser_tab_id'} })->hashes;
		foreach my $ot ( @{$others} ) {
			if ($ot->{'music_data'}) {
				$pl->{'music_data'} = $ot->{'music_data'};
			}
			elsif ($ot->{'jp_data'}) {
				$pl->{'jp_data'} = $ot->{'jp_data'};
			}
		}
		$parking_lot->{$pl->{'room'}} = $pl;
	}
	return $parking_lot;
}

get '/manager/start_menu/htop_viewer' => sub($c) {
	my $cache = &subs::cache_get({ app => '__president', context => 'htop', subcontext => 'current' });
	my $html = $c->render_to_string(
		template => 'start_menu/htop',
		cache => $cache
	);
	$c->render(json => { html => $html });
};


sub website_preloader($c) {
	my ($website,$header);

	if ($c->param('app')) {
		my $advertise_watching = &subs::setting_grabber({ app => 'me', setting => 'advertise_watching' });
		my $app = $c->param('app');
		$header = &subs::appt_header_printer({ app => $app });
		my $timestamp = $c->param('timestamp') || &subs::rightNow();
		my $appts = &log_reader({ app => $app, view => 'centre_view', timestamp => $timestamp  });
		$website = $c->render_to_string(
			template => 'appointment_wrapper',
			appts => $appts,
			appointments => [ $app ],
			timestamp => $timestamp,
			device => $device,
			from => 'centre_view',
			config => &subs::config_reader(),
			measures => $gb::measures,
			advertise_watching => $advertise_watching,
			header => $header
		);
		$website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => $app, contents => $website }, $timestamp);
		$c->stash('website' => $website);
	}
	return ($website,$header);
}


sub pseudonym_maker($context,$app) {
	my $icon_set = &subs::icon_set();
	my $set_key = $context . '.' . $icon_set;
	if (my $ps = &subs::cache_get({ app => 'me', context => 'pseudonyms', subcontext => $set_key })) {
		# the console panel is now called sessions - migrate older cached lists
		my $renamed = 0;
		# names this build no longer ships (the beacon went away), dropped from
		# any list cached before the change
		my %retired = map { $_ => 1 } qw/beacon/;
		my @kept = grep { !$_->{'name'} || !$retired{$_->{'name'}} } @{$ps};
		if (scalar @kept != scalar @{$ps}) { $ps = \@kept; $renamed = 1; }
		foreach my $p ( @{$ps} ) {
			if ($p->{'name'} && $p->{'name'} eq 'console') {
				$p->{'name'} = 'sessions';
				$renamed = 1;
			}
		}
		if ($renamed) { &subs::cache_set({ app => 'me', context => 'pseudonyms', subcontext => $set_key }, $ps); }
		return $ps;
	}
	my $pseudonyms = [
		{ status => 'on', name => "remote_control", icon => "Froggoli", speech => 'Ribbit' },
		{ status => 'on', name => "delorean", icon => "Mr. Sun", speech => 'Run for it Marty!' },
		{ status => 'on', name => "walkboy", icon => "headphones", speech => 'av room' },
		{ status => 'on', name => "keyboard", icon => "keyboard", speech => 'typewriter' },
		{ status => 'on', name => "calculator", icon => "calculator", speech => 'calculator' },
		{ status => 'on', name => "notifications", icon => "bell", speech => 'where are your friends now?' },
		{ status => 'on', name => "sessions", icon => "windows", speech => 'i watch the baytch' },
		{ status => 'on', name => "controller", icon => "heart", speech => 'Run for it Marty!' },
		# the ledger's own types wear the set's glyphs of the same name: a quote,
		# an invoice, the encrypt stamp and the rest of the appointment types
		# that had no pseudonym (they showed no icon in the details and the
		# timeline until now)
		{ status => 'on', name => "invoice", icon => "invoice" },
		{ status => 'on', name => "quote", icon => "quote" },
		{ status => 'on', name => "encrypt", icon => "encrypt" },
		{ status => 'on', name => "assign", icon => "assign" },
		{ status => 'on', name => "reset", icon => "reset" },
		{ status => 'on', name => "software", icon => "software" },
		{ status => 'button', name => 'record', icon => 'record', classmates => "medium_thumb save_appointment", colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'text', icon => 'love letter', colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'start', icon => 'play', classmates => "medium_thumb save_appointment", colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'prev', icon => 'prev', classmates => "medium_thumb time_jump", colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'next', icon => 'next', classmates => "medium_thumb time_jump", colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'stop', icon => 'stop', classmates => "medium_thumb save_appointment", click => "", colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'note', icon => 'Mr. President', classmates => "br medium_thumb save_appointment", colour => '#ffec1f', place => 'top' },
		{ status => 'button', name => 'msg', icon => 'mailbox', colour => '#ffec1f', place => 'top' },
		# the appointment's own buttons live behind three group buttons now: the
		# media clapper, the extra ellipsis and the linked pair. The group key says
		# which door a button sits behind, and the wrapper renders each row from it
		{ status => 'button', name => 'video', icon => 'camera', classmates => "little_thumb multimedia save_appointment", click => "", colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'audio', icon => 'microphone', classmates => "little_thumb save_appointment", click => "", colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'screen', icon => 'monitor', classmates => "little_thumb multimedia save_appointment", click => "", colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'usual', icon => 'usual_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'cancel', icon => 'cancel_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'resume', icon => 'detour', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'renew', icon => 'renew', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'pause', icon => 'pause', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'complete', icon => 'cake', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'delay', icon => 'delay_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'telephone', icon => 'telephone line', classmates => 'little_thumb save_appointment', colour => '#ffec1f', place => 'mid', group => 'connect' },
		# the rest wait on their names being configured into classmates, and on a
		# group to sit behind
		{ status => 'button', name => 'camera', icon => 'eye', colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'marker', icon => 'marker', colour => '#ff0000', place => 'mid', group => 'media' },
		{ status => 'button', name => 'transaction', icon => 'register', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'inventory', icon => 'inventory', classmates => "little_thumb", colour => '#bdd6c5' },
		{ status => 'button', name => 'upload', icon => 'upload', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'entry', icon => 'eye', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'dingaling', icon => 'badge', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'id', icon => 'key', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'backup', icon => 'diskette', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'image', icon => 'gallery', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'leave', icon => 'exit', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'snapshot', icon => 'gallery', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'studio', icon => 'mixer', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'purchase', icon => 'cash', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'command', icon => 'code', classmates => "little_thumb save_appointment", colour => '#ff007b', place => 'bottom' },
		{ status => 'button', name => 'sms', icon => 'phone_sms', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'button', name => 'email', icon => 'envelope', classmates => "", colour => '#bdd6c5',  },
		{ status => 'button', name => 'scan', icon => 'flatbed', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'button', name => 'feeder', icon => 'feeder', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'button', name => 'scraper', icon => 'scraper', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'none' },
		{ status => 'button', name => 'config', icon => 'wrench', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'none' },
		{ status => 'button', name => 'web', icon => 'web_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'cursor', name => 'pointer', icon => 'pointer', classmates => "little_thumb", colour => '#ffec1f', place => 'bottom' },
		{	status => 'cursor', name => 'eyepointer', icon => 'eyepointer', classmates => "little_thumb", colour => "#ffec1f", place => 'bottom' },
		{	status => 'cursor', name => 'measure', icon => 'measures', classmates => "little_thumb", colour => "#ffec1f", place => 'bottom' },
	];

	my $custom_pseudonyms = eval { return decode_json &subs::setting_grabber({ 'app' => 'config', setting => 'pseudonyms' }) } || {};


	if ($context eq 'manager') {
		@{$pseudonyms} = grep { $_->{'status'} eq 'on' } @{$pseudonyms};
	}
	elsif ($context eq 'config') {
		@{$pseudonyms} = grep { $_->{'status'} eq 'on' || $_->{'status'} eq 'off' } @{$pseudonyms};
	}
	elsif ($context eq 'viewer') {
		#@{$pseudonyms} = grep { $_->{'status'} eq 'button' } @{$pseudonyms};
	}
	elsif ($context eq 'store') {
		@{$pseudonyms} = grep { $_->{'classmates'} !~ /save_appointment/ } @{$pseudonyms};
	}
	elsif ($context eq 'teletype') {
		@{$pseudonyms} = grep { $_->{'status'} eq 'cursor' } @{$pseudonyms};
	}
	foreach my $p ( @{$pseudonyms} ) {
		foreach my $k ( keys %{$custom_pseudonyms->{$p->{'name'}}} ) {

			$p->{$k} = $custom_pseudonyms->{$p->{'name'}}->{$k} if $custom_pseudonyms->{$p->{'name'}}->{$k};
		}
		unless ( $custom_pseudonyms->{$p->{'name'}}->{'icon'} ) {
			my $i = $p->{'icon'};
			my @candidates = (
				($icon_set ? "/icons/sets/" . $icon_set . "/" . $i . ".svg" : ()),
				"/images/decipherable/" . $i . ".png",
				"/images/studio/" . $i . ".png",
				"/images/make believe/" . $i . ".png",
				"/icons/" . $i . ".png",
				"/icons/" . $i . ".jpg",
				"/images/icons/" . $i . ".png",
				"/images/jonathans/" . $i . ".png",
			);
			$p->{'icon'} = $candidates[-1];
			foreach my $candidate ( @candidates ) {
				if (-e "public" . $candidate) {
					$p->{'icon'} = $candidate;
					last;
				}
			}
			$p->{'icon'} = &subs::icon_original($p->{'icon'});
		}
	}

	&subs::cache_set({ app => 'me', context => 'pseudonyms', subcontext => $set_key }, $pseudonyms);
	return $pseudonyms;
};

get '/manager/configure/pseudonym_list' => sub($c) {
	my $timestamp = $c->param('timestamp');

	my ($db,$database,$sql) = &subs::database_grabber();

	my $pseudonyms = &pseudonym_maker('','');
	$c->render(
		template => '/configure/pseudonym_list',
		pseudonyms => $pseudonyms
	);
};

post '/manager/configure/pseudonym_setter' => sub($c) {
	my $timestamp = $c->param('timestamp');
	&subs::cache_delete({ app => 'me', context => 'pseudonyms' });
	my $custom_pseudonyms = eval { return decode_json &subs::setting_grabber({ app => 'config', setting => 'pseudonyms' }) } || {};

	my $setting = $c->param('setting');
	my $name = $c->param('name');
	my $value = $c->param('value');

	$custom_pseudonyms->{$name}->{$setting} = $value;


	my $cs = encode_json $custom_pseudonyms;
	&subs::setting_setter({ app => 'config', setting => 'pseudonyms', value => $cs });
	my $pseudonyms = &pseudonym_maker('','');
	$c->render(
		template => '/configure/pseudonym_list',
		pseudonyms => $pseudonyms
	);
};

get '/manager/configure/pseudonym_defaulter' => sub($c) {
	my $name = $c->param('name');
	my $custom_pseudonyms = eval { return decode_json &subs::setting_grabber({ app => 'config', setting => 'pseudonyms' }) } || {};
	$custom_pseudonyms->{$name} = undef;
	my $cs = encode_json $custom_pseudonyms;
	&subs::setting_setter({ app => 'config', setting => 'pseudonyms', value => $cs });
	my $pseudonyms = &pseudonym_maker('','');
	$c->render(
		template => '/configure/pseudonym_list',
		pseudonyms => $pseudonyms
	);
};

post '/manager/configure/pseudonym_icon_changer' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $custom_pseudonyms = eval { return decode_json &subs::setting_grabber({ app => 'config', setting => 'pseudonyms' }) } || {};
	my $name = $c->param('name');
	my $image = $c->param('image');
	$custom_pseudonyms->{$name}->{'icon'} = $image;

	my $cs = encode_json $custom_pseudonyms;
	&subs::setting_setter({ app => 'config', setting => 'pseudonyms', value => $cs });
	my $pseudonyms = &pseudonym_maker('','');
	my $returner;
	$returner->{'list'} = $c->render_to_string(
		template => '/configure/pseudonym_list',
		pseudonyms => $pseudonyms
	);
	$c->render(json => $returner);
};

# Ticket management is the citizen's desk: minting, deleting, suspending,
# renewing and reinstating are the owner's acts, and the hooks' path
# allowances do not enforce that on their own.
sub ticket_desk_allowed($c) {
	return $c->session('privilege') eq 'citizen' ? 1 : 0;
}

# The request desk's policy and its blacklist are rows read by the newest
# write, not device-scoped settings: the public page is served by the server
# while the owner may sit at a phone, so a choice made anywhere has to be seen
# everywhere the mesh carries the settings table.
sub ticket_policy() {
	my $row = &subs::db_query('select value from settings where app=? and setting=? order by server_time desc limit 1', 'box_office', 'request_policy')->hashes->[0];
	my $policy = eval { return decode_json $row->{'value'} } || {};
	$policy->{'guest_warranty'} = '-1d' unless defined $policy->{'guest_warranty'} && length $policy->{'guest_warranty'};
	$policy->{'issue_guest_on_request'} = 0 unless defined $policy->{'issue_guest_on_request'};
	return $policy;
}

sub ticket_policy_set($policy) {
	&subs::setting_setter({ app => 'box_office', setting => 'request_policy', value => encode_json $policy });
}

sub ticket_blacklist() {
	my $row = &subs::db_query('select value from settings where app=? and setting=? order by server_time desc limit 1', 'box_office', 'blacklist')->hashes->[0];
	return eval { return decode_json $row->{'value'} } || [];
}

sub ticket_blacklist_save($list) {
	&subs::setting_setter({ app => 'box_office', setting => 'blacklist', value => encode_json $list });
}

sub ticket_contact_clean($kind,$value) {
	return '' unless defined $value && length $value;
	if ($kind eq 'email') {
		$value = lc $value;
	}
	elsif ($kind eq 'phone') {
		$value =~ s/\D+//g;
		$value =~ s/^1//;
	}
	else {
		$value = &subs::unformat_name($value);
	}
	return $value;
}

# A request matches the blacklist when any one of its identifiers does.
sub ticket_blacklist_match($info) {
	my $name = &ticket_contact_clean('name', $info->{'name'});
	my $email = &ticket_contact_clean('email', $info->{'email'});
	my $phone = &ticket_contact_clean('phone', $info->{'phone'});
	foreach my $b ( @{&ticket_blacklist()} ) {
		next unless ref $b eq 'HASH';
		return 1 if $name && $name eq &ticket_contact_clean('name', $b->{'name'});
		return 1 if $email && $email eq &ticket_contact_clean('email', $b->{'email'});
		return 1 if $phone && $phone eq &ticket_contact_clean('phone', $b->{'phone'});
	}
	return 0;
}

# Is this requester already known to the house? The same rows the mailbox uses
# to name a thread: an email or a phone number kept on an app.
sub ticket_request_known($info) {
	my @known;
	my $email = &ticket_contact_clean('email', $info->{'email'});
	if ($email) {
		my $rows = &subs::db_query('select app from settings where setting=? and lower(value)=?', 'email', $email)->hashes;
		push @known, map { $_->{'app'} } @{$rows};
	}
	my $phone = &ticket_contact_clean('phone', $info->{'phone'});
	if ($phone) {
		my $rows = &subs::db_query('select app from settings where setting=? and value=?', 'phone', $phone)->hashes;
		push @known, map { $_->{'app'} } @{$rows};
	}
	@known = grep { defined $_ && length $_ } @known;
	my %seen;
	@known = grep { !$seen{$_}++ } @known;
	return \@known;
}

# The door's throttle: one request per browser tab at a time, and one per
# address per ten minutes. Over the line the form answers exactly as it does
# to a queued request, so the door never says who is on the list.
sub ticket_request_allowed($c) {
	my $browser_tab_id = $c->param('browser_tab_id') || '';
	if ($browser_tab_id) {
		my $open = &subs::db_query('select uuid from tickets where browser_tab_id=? and status=? and server_time > ? order by server_time desc limit 1', $browser_tab_id, 'request', &subs::rightNow() - 3600000)->hashes->[0];
		return 0 if $open && $open->{'uuid'};
	}
	my ($db) = &subs::database_grabber();
	return 1 unless $db;
	my $ip = $c->tx->remote_address;
	my $now = &subs::rightNow();
	my $seen = &subs::db_query('select server_time from cache where context=? and uuid=? order by server_time desc limit 1', 'ticket_request', $ip)->hashes->[0];
	return 0 if $seen->{'server_time'} && $seen->{'server_time'} > $now - 600000;
	&subs::db_query('delete from cache where context=? and uuid=?', 'ticket_request', $ip);
	&subs::db_query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)', $ip, 'ticket_request', 'box_office', $now, $now);
	return 1;
}

sub ticket_request_pending_html() {
	return '<h3>Request received</h3><p>Your request is with the house. If it is approved, this page will let itself in.</p>';
}

# What an approval mints: the box office's own mint, with the house's suds
# when a citizen is not the one pressing the button, and the requesting tab
# carried over so the waiting page can be let in.
sub ticket_request_mint($c, $request, $privilege, $warranty) {
	my $info = eval { return decode_json $request->{'information'} } || {};
	my $host = $c->req->url->base->host;
	my $addresses = eval { &subs::device_lister(&subs::rightNow(), '')->[0]->{'address'} } || {};
	my $nic;
	foreach my $key ( sort keys %{$addresses} ) {
		next unless $addresses->{$key}->{'ip'};
		if ($addresses->{$key}->{'ip'} eq $host || $key eq $host) { $nic = $key; last; }
	}
	my $domain = &subs::config_reader()->{'domain'};
	$nic = $domain if !$nic && $domain && $addresses->{$domain};
	$nic = ( grep { $addresses->{$_}->{'ip'} } sort keys %{$addresses} )[0] unless $nic;
	my $suds = $c->session('suds') || &subs::suds_grabber();
	return undef unless $nic && $suds;
	my $data = &qrcode_generator({
		timestamp => &subs::rightNow(),
		app => 'box_office',
		name => $request->{'name'},
		privilege => $privilege,
		project => $info->{'project'},
		nic => $nic,
		suds => $suds,
		warranty => $warranty,
		keep_warranty => 1
	});
	$data->{'browser_tab_id'} = $request->{'browser_tab_id'};
	$data->{'information'} = $request->{'information'};
	return $data;
}

sub ticket_request_notify($c, $request, $info) {
	my $who = $info->{'name'} || $info->{'email'} || 'Someone';
	my $awaiting = scalar @{ &subs::db_query('select uuid from tickets where status=?', 'request')->hashes };
	my (undef,$database) = &subs::database_grabber();
	&Websocket::send('tab', { type => 'ticket_request_arrival', count => $awaiting, message => $who . ' asks for a ticket' });
	# an open box office refreshes itself; the visible test keeps a hidden window
	# from rebuilding under the user
	&Websocket::send('server', { console => '$("#box_office").is(":visible") && typeof boxOffice == "function" ? boxOffice() : 0;' });
	&notification_sender({ app => 'box_office', role => 'citizen', title => 'Ticket Request', message => $who . ' asks for a ticket', image => $gb::known_appts->{'box_office'}->{'icon'} }, $database);
}

get '/manager/qrcode_generator' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	my $name = &subs::unformat_name($c->param('name') || 'visitor');
	my $privilege = $c->param('privilege') || 'visitor';
	my $project = $c->param('project');
	my $debriefer = $c->param('debriefer');
	my $nic = $c->param('nic');
	my $suds = $c->session('suds');
	my $warranty = $c->param('warranty');

	my $data = &qrcode_generator({
		timestamp => $timestamp,
		app => $app,
		name => $name,
		privilege => $privilege,
		project => $project,
		debriefer => $debriefer,
		nic => $nic,
		suds => $suds,
		warranty => $warranty
	});
	&subs::db_insert('tickets', $data);
	&subs::setting_setter({ app => 'box_office', setting => 'last_privilege', value => $privilege });
	&subs::setting_setter({ app => 'box_office', setting => 'last_nic', value => $nic });
	&subs::setting_setter({ app => 'box_office', setting => 'last_name', value => $name });
	$c->render(json => $data);
};

sub qrcode_generator($params) {
	my $timestamp = $params->{'timestamp'} || &subs::rightNow();
	my $app = $params->{'app'};
	my $name = $params->{'name'};
	my $project = $params->{'project'};
	my $debriefer = $params->{'debriefer'};
	my $nic = $params->{'nic'};
	my $suds = $params->{'suds'};
	my $warranty = $params->{'warranty'};
	my $privilege = $params->{'privilege'};
	my $db = $params->{'db'};
	my $database = $params->{'database'};
	my $sql = $params->{'sql'};


	my $server_time = &subs::rightNow();
	unless ($db) {
		($db,$database,$sql) = &subs::database_grabber('new');
	}
	my $random_password = &subs::random_string_creator(40);
	my $sj = { ts => $timestamp, p => &subs::random_string_creator(25), uuid => &subs::random_string_creator(10) };

	my $secret_json = encode_json $sj;
	$suds = &subs::note_encrypter($sj->{'p'}, $suds);
	my $secret = &subs::note_encrypter($random_password, $secret_json);
	$secret = url_escape `echo "$secret" | base64 -w 0`;

	my $uuid = $sj->{'uuid'};

	my $domain;
	unless ($params->{'db'}) {
		if ($nic eq &subs::config_reader()->{'domain'}) {
			$domain = $nic;
		}
		else {
			my $x = &subs::device_lister($timestamp, '')->[0]->{'address'};
			$domain = $x->{$nic}->{'ip'};
		}
	}
	else {
		$domain = '127.0.0.1';
	}
	my $port = $ENV{PORT_AHOY};
	if ($device eq 'server') {
		$port = 443;
	}
	my $url = 'https://' . $domain . ':' . $ENV{'PORT_DOCK'} . '/box_office/' . $sj->{'uuid'} . '?s=' . $secret;
	$warranty = $warranty || &subs::setting_grabber({ app => 'box_office', setting => 'warranty' });
	# the issue form's warranty box is a choice about this ticket, not a new
	# house default; a request minted in the background must not move it
	unless ($params->{'db'} || $params->{'keep_warranty'}) {
		&subs::setting_setter({ app => 'box_office', setting => 'warranty', value => $warranty });
	}
	$warranty = &subs::ago_calc($warranty,$timestamp);
	my $duration = $warranty - $timestamp;

	my $qr = `qrencode -o - $url`;
	my $image = 'data:image/png;base64,' . encode_base64($qr);
	my $data = {
		timestamp => $timestamp,
		uuid => $sj->{'uuid'},
		warranty => $warranty,
		url => $url,
		server_time => $server_time,
		name => $name,
		image => $image,
		privilege => $privilege,
		verification => $secret,
		status => 'active',
		duration => $duration,
		app => $app,
		password => $random_password,
		port => $ENV{PORT_AHOY},
		ip => $domain,
		secret => $secret,
		nic => $nic,
		project => $project,
		suds => $suds,
		debriefer => $debriefer
	};
	return $data;
}

sub qrcode_updater($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	my $q = &subs::db_query('select * from tickets');
	my $tickets = $q->hashes;
	my $level_one_q = &subs::db_query('select timestamp from security where level=1 order by timestamp DESC limit 1');
	my $level_one = $level_one_q->hashes;

	foreach my $t ( @{$tickets} ) {
		# a request (or anything else that was never minted) has no secret to
		# re-encrypt; decoding its empty one used to die and take the whole
		# box office down with it
		next unless $t->{'secret'} && $t->{'password'};
		my $secretive = $t->{'secret'};
		my $ver = url_unescape `echo "$secretive" | base64 --decode`;
		my $ts = &subs::note_decrypter($t->{'password'},$ver);

		my $sj = decode_json $ts;
		if ( $t->{'port'} ne $ENV{PORT_AHOY} || $level_one->[0]->{'timestamp'} >= $t->{'server_time'}) {
		#	$sj->{'ts'} = &subs::rightNow();
			my $suds = &subs::note_encrypter($sj->{'p'}, $c->session('suds'));
			my $secret_json = encode_json $sj;
			my $secret = &subs::note_encrypter($t->{'password'}, $secret_json);
			$secret = url_escape `echo "$secret" | base64 -w 0`;
			my $x = &subs::device_lister($timestamp, '')->[0]->{'address'};
			my $url = 'https://' . $x->{$t->{'nic'}}->{'ip'} . ':' . $ENV{'PORT_DOCK'} . '/box_office/' . $t->{'uuid'} . '?s=' . $secret;
			my $qr = `qrencode -o - $url`;
			my $image = 'data:image/png;base64,' . encode_base64($qr);
			&subs::db_update('tickets', {
				ip => $x->{$t->{'nic'}}->{'ip'},
			#	url => $url,
			#	image => $image,
				port => $ENV{PORT_AHOY},
				server_time => &subs::rightNow(),
			#	secret => $secret,
				suds => $suds
			},
			{ uuid => $t->{'uuid'} });
		}
	}
}

get '/manager/box_office' => sub($c) {
	# the desk lists every ticket's link and secret: only the citizen reads it
	unless (&ticket_desk_allowed($c)) {
		$c->render(text => '');
		return;
	}
	my $app = &subs::unformat_name('box_office');
	my $view = $c->param('view') || &subs::setting_grabber({ app => 'misc', setting => 'box_office_view' });
	my $timestamp = $c->param('timestamp');
	my ($db,$database,$sql) = &subs::database_grabber();
	&qrcode_updater($c);
	my $ticks = &subs::db_query('select * from tickets');
	my $tickets = $ticks->hashes;
	my $devices = &subs::device_lister($timestamp, '');
	my $addresses = $devices->[0]->{'address'};
	my $warranty = $c->param('warranty') || &subs::setting_grabber({ app => $app, setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' });
	my $projs = &subs::db_query('select * from settings where (setting=? or setting=?) and value=?', 'pos','mab', 'project');
	my $projects = $projs->hashes;
	my $persons = &subs::db_query('select * from settings where (setting=? or setting=?) and value=? or value = ?', 'pos','mab','person', 'customer');
	my $requests = [ grep { ($_->{'status'} || '') eq 'request' } @{$tickets} ];
	foreach my $r ( @{$requests} ) {
		$r->{'access_log'} = [];
		$r->{'info'} = eval { return decode_json $r->{'information'} } || {};
		$r->{'known'} = &ticket_request_known($r->{'info'});
	}
	foreach my $t ( @{$tickets} ) {
		my $al = eval { return decode_json $t->{'access_log'} } || [];
		$t->{'access_log'} = $al;
	}
	my $people = $persons->hashes;
	my $content = $c->render_to_string(
		template => 'box_office',
		timestamp => $timestamp,
		config => &subs::config_reader(),
		addresses => $addresses,
		tickets => $tickets,
		requests => $requests,
		blacklist => &ticket_blacklist(),
		policy => &ticket_policy(),
		nic => &subs::setting_grabber({ app => $app, setting => 'last_nic' }),
		name => &subs::setting_grabber({ app => $app, setting => 'last_name' }) || &subs::setting_grabber({ app => 'me', setting => 'my_name' }),
		privilege => &subs::setting_grabber({ app => $app, setting => 'last_privilege' }) || 'visitor',
		warranty => $warranty,
		projects => $projects,
		people => $people,
		config => &subs::config_reader(),
		view => $view
	);

	if ($c->param('source') ne 'list') {
		$content = &window_maker({ user_agent => $c->param('user_agent'), app => $app, contents => $content }, $timestamp);
	}
	$c->render('text' => $content);
};


any '/box_office/ticket_request' => sub($c) {
	my $call = $c->param('call');
	my $privilege = $c->param('privilege');
	my $team = $c->param('team');
	my $club = $c->param('club');
	my $community = $c->param('community');
	my $timestamp = $c->param('timestamp');
	if ($call eq 'form') {
		my $content = $c->render_to_string(
			template => 'store/ticket_request',
		);
		$c->render(json => { content => $content });
	}
	elsif ($call eq 'privilege') {
		my $content = $c->render_to_string(
			template => 'store/ticket_request_privilege',
			privilege => $privilege,
			team => $team,
			club => $club,
			community => $community
		);
		$c->render(json => { content => $content });
	}
	elsif ($call eq 'submit') {
		my $data = eval { return decode_json $c->param('data') } || {};
		my $info = {
			name => &subs::unformat_name($data->{'name'} || ''),
			email => &ticket_contact_clean('email', $data->{'email'}),
			phone => &ticket_contact_clean('phone', $data->{'phone'}),
			description => substr($data->{'description'} || '', 0, 1000),
			privilege => 'guest',
			team => $data->{'team'},
			club => $data->{'club'},
			community => $data->{'community'}
		};
		my $browser_tab_id = $c->param('browser_tab_id') || '';
		my $policy = &ticket_policy();
		# the door's rules: a blacklisted identifier and a flood both get the
		# queued answer, so the form never says who is on the list
		if (&ticket_blacklist_match($info) || !&ticket_request_allowed($c)) {
			$log->info('ticket request dropped: ' . $info->{'name'} . ' (' . $c->tx->remote_address . ')');
			$c->render(json => { status => 'pending', html => &ticket_request_pending_html() });
			return;
		}
		my $request = {
			uuid => &subs::random_string_creator(35),
			name => $info->{'name'},
			timestamp => $timestamp || &subs::rightNow(),
			server_time => &subs::rightNow(),
			status => 'request',
			privilege => 'guest',
			browser_tab_id => $browser_tab_id,
			ip => $c->tx->remote_address,
			information => encode_json $info
		};
		if ($policy->{'issue_guest_on_request'}) {
			# the house keeps the door open: a guest ticket is minted on the spot
			my $minted = &ticket_request_mint($c, $request, 'guest', $policy->{'guest_warranty'});
			if ($minted) {
				&subs::db_insert('tickets', $minted);
				$c->render(json => { status => 'approved', url => $minted->{'url'} });
				return;
			}
		}
		&subs::db_insert('tickets', $request);
		&ticket_request_notify($c, $request, $info);
		$c->render(json => { status => 'pending', html => &ticket_request_pending_html() });
	}
	elsif ($call eq 'check') {
		# the waiting page asks whether its ticket has been granted: the tab's
		# own id is the claim, and only a fresh ticket answers it
		my $browser_tab_id = $c->param('browser_tab_id') || '';
		my $ticket = $browser_tab_id ? &subs::db_query('select url from tickets where browser_tab_id=? and status=? and server_time > ? order by server_time desc limit 1', $browser_tab_id, 'active', &subs::rightNow() - 1800000)->hashes->[0] : undef;
		if ($ticket->{'url'}) {
			$c->render(json => { status => 'approved', url => $ticket->{'url'} });
		}
		else {
			$c->render(json => { status => 'pending' });
		}
	}
	else {
		$c->render(template => 'guest_layouts/denial');
	}
};

# The desk's decisions, all citizen acts: approve mints the ticket the request
# asked for (and keeps its information and requesting tab), decline forgets
# the request, blacklist remembers the identifiers so the door refuses them
# before a request is ever queued.
post '/manager/box_office/approve' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $uuid = $c->param('ticket');
	my $privilege = $c->param('privilege') || 'guest';
	$privilege = 'guest' unless $gb::chairs->{$privilege};
	my $warranty = $c->param('warranty') || &ticket_policy()->{'guest_warranty'};
	my $request = &subs::db_query('select * from tickets where uuid=? and status=?', $uuid, 'request')->hashes->[0];
	unless ($request->{'uuid'}) {
		$c->render(json => { error => 'no request' });
		return;
	}
	my $minted = &ticket_request_mint($c, $request, $privilege, $warranty);
	unless ($minted) {
		$c->render(json => { error => 'no key' });
		return;
	}
	&subs::db_delete('tickets', { uuid => $uuid });
	&subs::db_insert('tickets', $minted);
	&Websocket::send('server', { console => 'typeof ticket_list == "function" && ticket_list();' });
	$c->render(json => { ticket => $minted->{'uuid'}, url => $minted->{'url'} });
};

post '/manager/box_office/decline' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $uuid = $c->param('ticket');
	my $request = &subs::db_query('select * from tickets where uuid=? and status=?', $uuid, 'request')->hashes->[0];
	unless ($request->{'uuid'}) {
		$c->render(json => { error => 'no request' });
		return;
	}
	$log->info('ticket request declined: ' . $request->{'name'});
	&subs::db_delete('tickets', { uuid => $uuid });
	$c->render(json => { declined => $uuid });
};

post '/manager/box_office/blacklist' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $uuid = $c->param('ticket');
	my $request = &subs::db_query('select * from tickets where uuid=? and status=?', $uuid, 'request')->hashes->[0];
	unless ($request->{'uuid'}) {
		$c->render(json => { error => 'no request' });
		return;
	}
	my $info = eval { return decode_json $request->{'information'} } || {};
	my $list = &ticket_blacklist();
	push @{$list}, {
		name => $info->{'name'},
		email => $info->{'email'},
		phone => $info->{'phone'},
		note => $info->{'description'},
		timestamp => &subs::rightNow()
	};
	&ticket_blacklist_save($list);
	&subs::db_delete('tickets', { uuid => $uuid });
	$c->render(json => { blacklisted => $info->{'name'} });
};

post '/manager/box_office/blacklist/remove' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $stamp = $c->param('stamp');
	my $list = &ticket_blacklist();
	@{$list} = grep { ($_->{'timestamp'} || '') ne $stamp } @{$list};
	&ticket_blacklist_save($list);
	$c->render(json => { count => scalar @{$list} });
};

post '/manager/box_office/policy' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $policy = &ticket_policy();
	$policy->{'issue_guest_on_request'} = $c->param('issue_guest_on_request') && $c->param('issue_guest_on_request') eq 'on' ? 1 : 0;
	$policy->{'guest_warranty'} = $c->param('guest_warranty') || '-1d';
	&ticket_policy_set($policy);
	$c->render(json => $policy);
};

# Upgrading a holder is the box office's act too: the chair is the ticket's,
# and the next time the link is opened the session wears the new privilege.
post '/manager/ticket_privilege' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $uuid = $c->param('uuid');
	my $privilege = $c->param('privilege');
	unless ($uuid && $gb::chairs->{$privilege}) {
		$c->render(json => { error => 'bad request' });
		return;
	}
	&subs::db_update('tickets', { privilege => $privilege, server_time => &subs::rightNow() }, { uuid => $uuid });
	$c->render(json => { uuid => $uuid, privilege => $privilege });
};

get '/box_office/:uuid' => sub($c) {
	my $uuid = $c->stash('uuid');
	my $secret = $c->param('s');
	my $ip = $c->tx->remote_address;
	my $server_time = &subs::rightNow();
	my $timestamp = $c->param('timestamp') || $server_time;
	my ($db,$database) = &subs::database_grabber();

	my $base_host = $c->req->url->base->host;

	if ($base_host ne $config->{'domain'} && $ip ne $c->tx->local_address) {
		$c->render(template => 'guest_layouts/denial');
		return;
	}

	my $base_url = 'https://' . $base_host . ':' . $ENV{PORT_AHOY};
	unless ($db) {
		$c->redirect_to($base_url . '/manager');
		return;
	}
	my $tick = &subs::db_query('select * from tickets where uuid=?', $uuid);
	my $ticke = $tick->hashes;
	unless (scalar @{$ticke} > 0) {
		$c->redirect_to($base_url . '/manager');
		return;
	}

	my $ticket = $ticke->[0];
	my $access_log = eval { return decode_json $ticket->{'access_log'} } || [];
	my $access = { server_time => $server_time, status => 'denial', ip => $ip };

	my $v = $ticket->{'verification'};
	my $ver = url_unescape `echo "$secret" | base64 --decode`;
	my $verification = &subs::note_decrypter($ticket->{'password'}, $ver) ;
	my $vrai = eval { return decode_json $verification } || {};
	unless ($vrai->{'p'}) {
		$c->redirect_to($base_url . '/manager');
		return;
	}
	$secret = &subs::decrypter($vrai->{'p'},&subs::db_select('security', ['credential'], { level => 1 })->hash->{credential});
	my $suds = &subs::note_decrypter($vrai->{'p'}, $ticket->{'suds'});
	chomp $suds;

	if ((secure_compare $secret, $suds) && $ticket->{'privilege'} && $ticket->{'status'} eq 'active') {
		&update_database($c);
		my $d = { app => 'customs', role => 'citizen', title => 'Your Majesty', message => &subs::format_name($ticket->{'privilege'}) . ': ' . &subs::format_name($ticket->{'name'}), image => "/images/make believe/crown.png" };
		unless ($c->req->url->base->port eq 3000) {
			&subs::say_it($ticket->{'name'});
			&notification_sender($d,$database);
		}
		if ($ticket->{'privilege'} eq 'blacklisted') {
			# blacklisted is the deny: the denial page is the whole answer (no
			# redirect after it), and the session itself is marked denial, so these
			# cookies meet that page on every later request - public pages and
			# static assets included - and carry no usable credential
			$c->session('authentication' => 'denial');
			$c->session('privilege' => 'blacklisted');
			$c->session('suds' => undef);
			$c->session('database' => undef);
			$c->render(template => 'guest_layouts/denial');
		}
		else {
			$c->session('role' => $ticket->{'privilege'});
			my $warranty = &subs::ago_calc(&subs::setting_grabber({ 'app' => $ticket->{'name'}, setting => 'warranty' }), $timestamp);
			#&subs::db_insert('appointments',{ uuid => &subs::random_string_creator(40), app => $ticket->{'name'}, warranty => $warranty, type => "entry", timestamp => $timestamp, server_time => $server_time });
			$c->session('database' => $database);
			$c->session('authentication' => 'approved');
			$c->session('suds' => $suds);
			$c->session('server_time' => $server_time);
			$c->session('warranty' => $ticket->{'warranty'});
			$c->session('source' => 'ticket');
			$c->session('ticket_uuid' => $ticket->{'uuid'});
			$c->session('name' => $ticket->{'name'});
			$c->session('privilege' => $ticket->{'privilege'});
			$c->session('project' => $ticket->{'project'});
			$c->session('app' => $ticket->{'app'} );
			$c->session('padlock' => $server_time) if (scalar @{&subs::db_select('security', [ 'level' ], { level => 'padlock' })->hashes} > 0);
			$access->{'status'} = 'approved';


			my $mail_ws_url = 'wss://' . $c->req->url->base->host . ':' . $ENV{PORT_MSG} . '/mail/ws';
			# the splash always wears the drawing (the hand the denial page shows too)
			my $image = &subs::icon_drawn($gb::known_appts->{$ticket->{'privilege'}}->{'icon'});
			my %js = (
				title => 'Box Office',
				layout => 'gate',
				template => 'guest_layouts/box_office',
				'authentication' => 'approved',
				port => $ENV{PORT_AHOY},
				ws_port => $ENV{PORT_MSG},
				alarm_port => $ENV{PORT_BELL},
				device => $device,
				manager_file => &manager_file_maker($c->session('name')),
				ticket => $ticket,
				image => $image
			);
			my $msg = encode_json { app => 'server', ticket => $ticket, timestamp => $timestamp };
			if ($ticket->{'privilege'} eq 'citizen') {
				$js{'redirector'} = $base_url . '/manager';
				$js{'debriefer'} = $ticket->{'debriefer'};
				$js{'js'} = encode_json \%js;
				$c->render(%js);
			}
			elsif ($ticket->{'privilege'} eq 'resident') {
				$js{'debriefer'} = $ticket->{'debriefer'};
				$js{'redirector'} = $base_url . '/store?app=' . $ticket->{'app'};
				$js{'js'} = encode_json \%js;
				$c->render(%js);
			}
			elsif ($ticket->{'privilege'} eq 'guest') {
				$js{'redirector'} = $base_url . '/';
			#	$js{'debriefer'} = $deb;
				$js{'js'} = encode_json \%js;
				$c->render(%js);
			}
		}
	}
	else {
		# a blacklisted ticket marks the session even when it is expired or
		# suspended: the secret proves whose browser it is, and a blacklisted one
		# is allowed no public pages afterwards (an expired ticket still is)
		if ($ticket->{'privilege'} && $ticket->{'privilege'} eq 'blacklisted' && secure_compare $secret, $suds) {
			$c->session('authentication' => 'denial');
			$c->session('privilege' => 'blacklisted');
			$c->session('suds' => undef);
			$c->session('database' => undef);
		}
		$c->render(template => 'guest_layouts/denial');
	}
	unless ( grep { $_->{'server_time'} >= $server_time - 5000 } @{$access_log} ) {
		unshift @{$access_log}, $access;
		splice @{$access_log}, 20;
		$ticket->{'access_log'} = encode_json $access_log;
		$ticket->{'server_time'} = &subs::rightNow();
		&subs::db_update('tickets', $ticket, { uuid => $ticket->{'uuid'} });
	}
};

get '/manager/delete_ticket' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');

	my ($db,$database,$sql) = &subs::database_grabber();
	&subs::db_delete('tickets', { uuid => $uuid });
	$c->render('json' => { uuid => $uuid });
};

get '/manager/suspend_ticket' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my ($db,$database,$sql) = &subs::database_grabber();
	&subs::db_query('update tickets set status=? where uuid=?','suspended',$uuid);
	$c->render('json' => { uuid => $uuid });
};

get '/manager/renew_ticket' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $warranty = $c->param('warranty');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $tick = &subs::db_query('select * from tickets where uuid=?', $uuid);
	my $ticke = $tick->hashes;
	my $ticket = $ticke->[0];
	$warranty = &subs::ago_calc($warranty,$timestamp);
	my $total_duration = ($warranty - $ticket->{'timestamp'});
	my $new_warranty = ($ticket->{'duration'} + $timestamp);
	&subs::db_update('tickets', { status => 'active', duration => $total_duration, warranty => $warranty }, { uuid => $uuid });

	$c->render('json' => $ticket);
};

get '/manager/reinstate_ticket' => sub($c) {
	unless (&ticket_desk_allowed($c)) {
		$c->render(json => { error => 'denied' });
		return;
	}
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $data = { status => 'active' };
	&subs::db_update('tickets', $data, { uuid => $uuid });
	$c->render('json' => $data);
};

post '/manager/configure/site_type/manual_change' => sub($c) {
	my $new_site = $c->param('site');
	my $signatorial = &subs::signatorial_designer();

	my $navigation_information = &subs::navigation_information({ signatorial => $signatorial });
	if ($new_site eq 'reset' || $gb::site_types->{$new_site}->{'rating'} >= $navigation_information->{$signatorial}->{'site_rating'}) {

		if ($new_site eq 'reset') {
			&subs::setting_deleter({ app => '__president', setting => $signatorial . '_site_type' });
			&subs::setting_deleter({ app => '__president', setting => $signatorial . '_site_rating' });
		} else {
			&subs::setting_setter({ app => '__president', setting => $signatorial . '_site_type', value => $gb::site_types->{$new_site}->{'name'} });
			&subs::setting_setter({ app => '__president', setting => $signatorial . '_site_rating', value => $gb::site_types->{$new_site}->{'rating'} });
		}
		&subs::cache_delete({ app => 'travel', context => 'navigation_information', subcontext => $signatorial });
		$navigation_information = &subs::navigation_information({ signatorial => $signatorial });
	}
	$c->render(json => $gb::site_types->{$navigation_information->{$signatorial}->{'site_type'}} );
};

get '/manager/random_word' => sub ($c) {
	my $rw = &random_word_grabber($c->param('times'));
	$c->render( text => $rw );
};

sub random_word_grabber($times) {
	$times = $times || 2;
	my ($db,$database,$sql) = &subs::database_grabber();

	my $sentence;
	for (my $t = 0; $t < $times; $t++) {
		my $labour = '%';
		foreach my $n ( 0..3 ) {
			my $r1 = &subs::random_string_creator(100);
			$r1 =~ s/[^0-9]//gi;

			my @r2 = split "", $r1;

			$labour .= $r2[0] . '%';
		}
		$labour .= '%';
		my $query = &subs::db_query('select app from appointments order by random() LIMIT 50');
		my $apps = $query->hashes;
		my @words;
		foreach my $a ( @{$apps} ) {

			my @split = shuffle split '_', $a->{'app'};
			foreach my $sp ( @split ) {
				push @words,$sp if $sp !~ /[^a-zA-z]/;
			}
		}
		@words = shuffle @words;
		$sentence .= $words[rand(50)];
		$sentence .= ' ' if $times > 1;
	}
	return $sentence;
};

sub original_timestamp() {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $original_timestamp = &subs::db_query('select timestamp from security LIMIT 1');
	my $ts = $original_timestamp->hashes;
	return $ts->[0]->{'timestamp'} ;
}

sub log_reader {
	my $disallowable = [];

	# Per-request memo for the pure transforms the per-row loop hammers: app names
	# repeat for every row of the same app and setting values repeat across rows.
	# None of these has side effects, so cached results are identical.
	my (%nmemo, %tmemo, %dmemo);
	my $fname = sub { my $k = $_[0] // ''; $nmemo{f}{$k} //= &subs::format_name($k) };
	my $uname = sub { my $k = $_[0] // ''; $nmemo{u}{$k} //= &subs::unformat_name($k) };
	my $hname = sub { my $k = $_[0] // ''; $nmemo{h}{$k} //= &subs::html_name($k) };
	my $pname = sub { my $k = $_[0] // ''; $nmemo{p}{$k} //= &subs::http_name($k) };
	my $sname = sub { my $k = $_[0] // ''; $nmemo{s}{$k} //= &subs::apostrophe_escape($k) };
	my $tabbr = sub { $tmemo{$_[0] // ''} //= &subs::time_abbrev_translator($_[0]) };
	my $dsay  = sub { $dmemo{$_[0] // ''} //= &subs::duration_sayer($_[0]) };
	my $data = $_[0] || {};
	my ($db,$database,$sql) = &subs::database_grabber();
	my $chosen_app = $data->{'app'};
	my $scope = $data->{'scope'};
	my $timestamp = $data->{'timestamp'};
	my $timeshift_max = $data->{'timeshift_max'};
	my $search = $data->{'search'};
	my $stats = $data->{'stats'};
	#my $misc_settings = &misc_setting_list();
	my $open_appts = $data->{'appts'};
	my $appt_toggle = $data->{'appt_view_toggle'};
	my $sorts = $data->{'sorts'};
	my $account = $data->{'account'};
	my $project = $data->{'project'};
	my $timestamp_selector = $data->{'sorts'} || 'timestamp';
	$timestamp_selector = 'timestamp' if $timestamp_selector eq 'occurrences';
	if ($sorts eq 'server_time') {
		$timestamp_selector = 'server_time';
	}
	my $time_definition = &subs::rightNow();
	my $server_time = $time_definition;
#	$time_definition = $timestamp unless $timestamp_selector eq 'server_time';
	undef @appointments;
	my ($results,$appointments);
	my $original_timestamp = &subs::db_query('select timestamp from security LIMIT 1');
	my $ts = $original_timestamp->hashes;


	my $signatorial = &subs::signatorial_designer();
	my $navigation_information = &subs::navigation_information({ signatorial => $signatorial, cache => 'yes' });
	my $birthday = &subs::duration_sayer(  ($timestamp / 1000 ) - &subs::ago_calc( $config->{'birthday'},$timestamp) / 1000) || (($timestamp / 1000 ) - (&original_timestamp() / 1000 ) );
	my $json;
	my $jdata = encode_json $data;
	my $appts = {
		'__specs' => {
			birthday => $birthday,
			timestamp => $timestamp,
			formatted_timestamp => localtime($timestamp / 1000 )->strftime('%a %D %I:%M:%S%P'),
			server_time => &subs::rightNow(),
			data => $jdata,
			site_type => $gb::site_types->{$navigation_information->{$signatorial}->{'site_type'}}
		},
		'__params' => $data,
	};

	if ($scope && $timestamp && $data->{'view'} eq 'appointment_viewer') {
		# appointment_viewer
		my $t = &subs::time_span($scope, $timestamp); #timestamp at beginning
		my $t1 = ($timestamp - $t);
		my $t2 = ($t1 + $timestamp + $t1);
		# The view is drawn from $t out to the centre and as far again, so anything
		# fetched beyond that right edge sticks to the right edge. Nothing is fetched
		# behind the left edge that could not still be seen from inside the view: a
		# row that stopped within it, which comes in with the span it ran, and a row
		# that never stopped at all - that last is pure presence: its row may be
		# older than anything else fetched, and its band is what the left half of the
		# view is holding on to. The keyboard's checkbox asks for the older view
		# instead: rows whose timestamp is inside the view, and nothing fetched
		# beyond either edge.
		my $in_view_only = (&subs::setting_grabber({ app => 'keyboard', setting => 'timestamp_in_view' }) || '') eq 'checked';
		my $fetch_end = $in_view_only ? ($timestamp + $t1) : $t2;
		# the client prunes by this; the oldest row carried settles it below
		my $fetch_start = $in_view_only ? $t : $t - $t1;
		# A finished appointment behind the view is left alone: it was over before
		# anything on screen, so its dot would pile against the edge with no band to
		# explain it. The line is "stopped inside the window" or "still running".
		# Written as one OR the planner optimizes each branch by one index, and the
		# second branch's "stop_timestamp is null" became a walk over every
		# never-stopped appointment in the table - the one query the poll could not
		# get cheap. Asked as two queries, the first rides the stop_timestamp index
		# and the second reaches the few start/record rows by type. The merge below
		# already de-duplicates and re-sorts whatever both hands back.
		my @stick_clauses = (
			[ 'appointments', '(stop_timestamp between ? and ?)', [ $t, $fetch_end ] ],
			# the still-running line wants the type index: left to choose, the planner
			# takes "stop_timestamp is null" for an equality and walks every
			# never-stopped row (tens of thousands) instead of the dozen start/record
			# rows. idx12_appts (type,app) is the one it should use.
			[ 'appointments indexed by idx12_appts', '(stop_timestamp is null and type in (?,?) and timestamp <= ?)', [ 'start', 'record', $fetch_end ] ],
		);
		my $stick_suffix = '';
		my @stick_suffix_variables;
		if ($data->{'filter'} && $data->{'filter'} ne 'all') {
			$stick_suffix .= " and type = ?";
			push @stick_suffix_variables, $data->{'filter'};
		}
		if ($project && $project ne 'all') {
			$stick_suffix .= " and project = ?";
			push @stick_suffix_variables, $project;
		}
		if ($account && $account ne 'all') {
			$stick_suffix .= " and account = ?";
			push @stick_suffix_variables, $account;
		}
		my $stick_run = sub {
			my ($for_app, $app) = @_;
			foreach my $clause (@stick_clauses) {
				my ($from, $where, $vars) = @{$clause};
				my $q = "select * from $from where " . ($for_app ? "app = ? and " : '')
					. $where . $stick_suffix . " order by timestamp";
				$results = &subs::db_raw($q, ($for_app ? ($app) : ()), @{$vars}, @stick_suffix_variables);
				push @{$appointments}, @{$results};
			}
		};

		$appts->{'__specs'}->{'start'} = $t;
		$appts->{'__specs'}->{'end'} = $fetch_end;
		$appts->{'__specs'}->{'fetch_start'} = $fetch_start;
		if ($appt_toggle eq 'on') {
			my $temp_appointments;

			foreach my $a (@{$open_appts}) {
				my @query_variables = ( $a, $t, $fetch_end );

				my $query;
				if ($data->{'filter'} && $data->{'filter'} ne 'all') {
					$query = "select timestamp,app,server_time,type,duration from appointments where app = ? AND $timestamp_selector between ? and ? and type = ?";
					push @query_variables, $data->{'filter'};
				}
				else {
					$query = "select timestamp,app,server_time,type,duration from appointments where app = ? AND $timestamp_selector between ? and ?";
				}
				if ($project && $project ne 'all') {
					$query .= " and project = ? ";
					push @query_variables, $project;
				}
				if ($account && $account ne 'all') {
					$query .= " and account = ? ";
					push @query_variables, $account;
				}
				$query .=  " order by $timestamp_selector";
				$results = &subs::db_raw($query, @query_variables);
				$temp_appointments = $results;
				push @{$appointments}, @{$temp_appointments};
				unless ($in_view_only) {
					$stick_run->(1, $a);
				}
			}
		}
		else {
			my $query;
			my @query_variables = ( $t, $fetch_end );
			if ($data->{'filter'} && $data->{'filter'} ne 'all') {
				$query = "select distinct(app) as app,* from appointments where $timestamp_selector between ? and ? and type = ?";
				push @query_variables, $data->{'filter'};
			}
			else {
				$query = "select distinct(app) as app,* from appointments where $timestamp_selector between ? and ?";

			}
			if ($project && $project ne 'all') {
				$query .= " and project = ? ";
				push @query_variables, $project;
			}
			if ($account && $account ne 'all') {
				$query .= " and account = ? ";
				push @query_variables, $account;
			}
			$query .= " order by $timestamp_selector LIMIT 500";

			$appointments = &subs::db_raw($query, @query_variables);
			unless ($in_view_only) {
				$stick_run->();
			}
		}
		# a row inside the view can be a stop or a presence too, so both queries
		# can find it: keep the first of each row, and put the list back in time
		# order - last_event, the status and the formatted times all read off its
		# tail. The key cannot be the uuid alone: the per-appointment query does
		# not fetch one.
		$appointments = [] unless $appointments;
		my %seen_row;
		my @merged_rows;
		foreach my $row (sort { ($a->{$timestamp_selector} || 0) <=> ($b->{$timestamp_selector} || 0) } @{$appointments}) {
			my $row_key = join '|', $row->{'app'}, $row->{'timestamp'}, $row->{'type'}, $row->{'duration'};
			next if $seen_row{$row_key}++;
			push @merged_rows, $row;
		}
		$appointments = \@merged_rows;
		# the payload reaches back as far as the rows it carries, so the client
		# prunes by what it was actually handed
		foreach my $row (@merged_rows) {
			if ($row->{'timestamp'} && $row->{'timestamp'} < $appts->{'__specs'}->{'fetch_start'}) {
				$appts->{'__specs'}->{'fetch_start'} = $row->{'timestamp'};
			}
		}
#		my $resulters = &subs::db_query('select * from continent where timestamp >= ? and timestamp <= ?',$t,$t2);
		my $continent = [];#$resulters->hashes;
		my ($last,$next);
		my $n = 0;
		foreach my $con ( @{$continent }) {

			$n = $n + 1;
			my $last = $continent->[$n - 1];
			my $next = $continent->[$n + 1];

			if ($con->{'latitude'} ) {
				push @{$appts->{'__continent'}}, { latitude => $con->{'latitude'}, longitude => $con->{'longitude'} };
			}
		}
	}
	elsif ($search) {
		#search
		my @search_split = split ' ', $search;
		my $searchable = join '%', @search_split;

		my $s = "%" . $searchable . "%";
		my $temp_appointments = &subs::db_raw('select * from appointments where app like ?', $s);
		my (@n,@perfect_n);
		foreach my $a (reverse @{$temp_appointments}) {
			if ($a->{'app'} eq $searchable) {
				unshift @n, $a unless grep { $_->{'app'} eq $a->{'app'} } @n;
			}
			else {
				push @n, $a unless grep { $_->{'app'} eq $a->{'app'} } @n;
			}
		}
		push @{$appointments}, @n;

	}
	elsif ($chosen_app && $data->{'view'} eq 'centre_view') {
		#centre_view
		$appointments = &subs::db_raw("select max(timestamp) as timestamp,stop_timestamp,file,server_time,app,duration,type,status,amount,unit,project,account from appointments where app is not null and app=? and $timestamp_selector <=? order by $timestamp_selector DESC", $chosen_app,$time_definition);
		push @{$appointments}, @{&subs::db_raw("select min(timestamp) as timestamp,stop_timestamp,file,server_time,app,duration,type,status,amount,unit,project,account from appointments where app is not null and app=? and $timestamp_selector >=? order by $timestamp_selector", $chosen_app,$time_definition)};


		@{$appointments} = grep { $_->{'app'} eq $chosen_app } @{$appointments};
		if (scalar @{$appointments} == 0) {
			push @{$appointments}, { app => $chosen_app };
		}
	}
	elsif ($chosen_app && $data->{'view'} eq 'appointment_details') {
		#appointment_details;
		# a scope is required for the window: without one the request used to
		# fall through to the final else below, whose body returns a bare 0, so
		# every row vanished and the details panel read "0 apps" when it was
		# opened without a scope in the request (the client always sends one, but
		# the watch, the boards and hand-made requests do not)
		$scope = 'hour' unless $scope;
		my $t = &subs::time_span($scope, $timestamp); #timestamp at beginning
		my $t1 = ($timestamp - $t);
		my $t2 = ($t1 + $timestamp);
		if ($data->{'uuid'}) {
			$results = &subs::db_raw("select * from appointments where app=? and uuid=? order by server_time DESC", $chosen_app, $data->{'uuid'});
		}
		elsif ($data->{'filter'} ne 'all') {
			$results = &subs::db_raw("select * from appointments where app=? and type=? and (($timestamp_selector >= ? AND $timestamp_selector <= ?) or ($timestamp_selector <= ? and (type=? or type=?))) order by timestamp DESC", $chosen_app, $data->{'filter'}, $t,$t2,$t2,'start','record');
		}
		else {
			$results = &subs::db_raw("select * from appointments where app=? and (($timestamp_selector >= ? AND $timestamp_selector <= ?) or ($timestamp_selector <= ? and (type=? or type=?))) order by timestamp DESC", $chosen_app,$t,$t2,$t2,'start','record');
		}
		$appointments = $results;
	}
	elsif ($chosen_app && $data->{'view'} eq 'appointment_display') {
		# appointment_display (configure)
		$appointments = &subs::db_raw("select * from appointments where app=? order by $timestamp_selector limit 1", $chosen_app,$timestamp_selector);
		if (scalar @{$appointments} == 0) {
			push @{$appointments}, { app => $chosen_app };
		}

	}
	else {
		# Just give it all to me.
#		$results = &subs::db_query("select distinct(app) as app,* from appointments order by $timestamp_selector");
#		$appointments = $results->hashes;
		return 0;
	}

	# The pos/mab markers are the app's place in the world (idea, product, ...).
	# This view reads them only to build __accounts/__projects, and the windows
	# that consume those (account, project, transfer) are rendered server-side
	# from their own fetch - the JSON viewer hands them to no one. The centre view
	# polls once a second, so ~1600 rows were being materialized and formatted to
	# be ignored. The other views keep them bit for bit.
	my $settings = [];
	unless (($data->{'view'} || '') eq 'appointment_viewer') {
		$settings = &subs::db_raw('select app, setting, value, server_time from settings where setting=? or setting=?', 'pos', 'mab');
		foreach my $s (@{$settings}) {
			if (($s->{'setting'} eq 'pos' || $s->{'setting'} eq 'mab') && $s->{'value'} eq 'account') {
				push @{$appts->{'__accounts'}}, { formatted_name => &subs::format_name($s->{'app'}), app => $s->{'app'}} unless grep { $_->{'app'} eq $s->{'app'} } @{$appts->{'__accounts'}};
			}
			if (($s->{'setting'} eq 'pos' || $s->{'setting'} eq 'mab') && $s->{'value'} eq 'project') {
				push @{$appts->{'__projects'}}, { formatted_name => &subs::format_name($s->{'app'}), app => $s->{'app'}} unless grep { $_->{'app'} eq $s->{'app'} } @{$appts->{'__projects'}};
			}
		}
	}
	my @app_names = ( &subs::device_setter() );
	my %seen_app = ( $app_names[0] => 1 );
	my $s_query = 'select * from settings where device = ? and (';
	foreach my $a ( @{$appointments} ) {
		my $an = $a->{'app'};
		unless ( $seen_app{$an} ) {
			$seen_app{$an} = 1;
			push @app_names, $an;
			$s_query .= ' or' if scalar @app_names > 2;
			$s_query .= ' app = ?';
		}
	}
	$s_query .= ')';
	# The subcategory selectors (sc_idea, sc_service, ...) belong to the POS
	# person, and every browser reads them from the POS window itself when it
	# needs them. In this window they are pure weight: two of them alone were
	# 535 KB of the payload the centre view was re-fetching every second. The
	# viewer never looks at them, so here they are neither read nor sent.
	$s_query .= " and substr(setting,1,3) <> 'sc_'" if ($data->{'view'} || '') eq 'appointment_viewer';
	if (scalar @app_names > 1) {
		my @app_settings = @{&subs::db_raw($s_query, @app_names)};

		if ($data->{'view'} eq 'appointment_viewer') {
			if (my @invisible = grep { $_->{'setting'} eq 'visible' && $_->{'value'} ne 'checked' } @app_settings) {
				foreach my $invisible ( @invisible ) {
					@{$appointments} = grep { $_->{'app'} ne $invisible->{'app'} } @{$appointments};
					@app_settings = grep { $_->{'app'} ne $invisible->{'app'} } @app_settings;
				}
			}
		}
		push @{$settings}, @app_settings;
	}

	my ($settings_server_first, $settings_server_last) = (0, 0);
	foreach my $s (@{$settings}) {
		my $st = $s->{'server_time'};
		next unless defined $st && $st =~ /[0-9]/;
		$settings_server_first = $st if !$settings_server_first || $st < $settings_server_first;
		$settings_server_last  = $st if $st > $settings_server_last;
	}
	$appts->{'__specs'}->{'stats'}->{'settings'}->{'first'} = $settings_server_first;
	$appts->{'__specs'}->{'stats'}->{'settings'}->{'last'}  = $settings_server_last;
	# The markers the client echoes back so an unchanged tick can be answered
	# "nothing new": how many rows the window holds and the span of server_time in
	# them. min/max rather than the first and last of the list, because a row
	# edited in the middle bumps its server_time without moving - that is a change
	# too. Zero when the window is empty, so they are always there to be echoed.
	# They are read here, after the visible filter above, because that is the set
	# the client draws: counting the raw window instead made the echoed count
	# disagree whenever an invisible appointment was in the window, so the
	# nothing-new short-circuit could never fire then.
	my ($appt_server_first, $appt_server_last) = (0, 0);
	foreach my $a (@{$appointments}) {
		my $st = $a->{'server_time'};
		next unless defined $st && $st =~ /[0-9]/;
		$appt_server_first = $st if !$appt_server_first || $st < $appt_server_first;
		$appt_server_last  = $st if $st > $appt_server_last;
	}
	$appts->{'__specs'}->{'stats'}->{'appts'}->{'first'} = $appt_server_first;
	$appts->{'__specs'}->{'stats'}->{'appts'}->{'last'}  = $appt_server_last;
	$appts->{'__specs'}->{'stats'}->{'appts'}->{'count'} = scalar @{$appointments};
	if ($stats) {
		# The client echoes the markers above while its view is fresh. When every
		# one of them still matches, the rows and settings the window draws are
		# exactly the ones it is already showing, and the whole per-app build below -
		# the work a one-second poll would otherwise redo - can be skipped. Markers
		# it did not send stay undefined, so a half-known request never reads as "no".
		my $same =
			   defined $stats->{'appts'}->{'count'} && defined $stats->{'appts'}->{'first'} && defined $stats->{'appts'}->{'last'}
			&& defined $stats->{'settings'}->{'first'} && defined $stats->{'settings'}->{'last'}
			&& scalar @{$appointments} == $stats->{'appts'}->{'count'}
			&& $appt_server_last  <= $stats->{'appts'}->{'last'}
			&& $appt_server_first >= $stats->{'appts'}->{'first'}
			&& $settings_server_last  <= $stats->{'settings'}->{'last'}
			&& $settings_server_first >= $stats->{'settings'}->{'first'};
		if ($same) {
			return { updateable => 'no', '__specs' => $appts->{'__specs'} };
		}
	}

	# The three little per-app tables below (model, option, option_category) were
	# read for *every row*, and every row of the same app asked the same three
	# questions again. The centre view polls once a second, so that was ~45
	# SQL::Abstract round trips on every tick, each rebuilding its own statement -
	# the single largest cost of the view. One query per table, asked once for the
	# whole set of apps in the window, answers them all; the rows are grouped by
	# app here and handed back to the loop below.
	my %appt_table_lookup;
	{
		my (%seen_app, @lookup_apps);
		foreach my $a (@{$appointments}) {
			next unless $a->{'app'};
			my $lookup_app = $uname->($a->{'app'});
			next if $seen_app{$lookup_app}++;
			push @lookup_apps, $lookup_app;
		}
		if (@lookup_apps) {
			my $placeholders = join ',', ('?') x scalar @lookup_apps;
			foreach my $at ( qw/model option option_category/ ) {
				my $rows = &subs::db_query("select * from $at where app in ($placeholders)", @lookup_apps);
				foreach my $row ( @{ $rows->hashes } ) {
					push @{ $appt_table_lookup{$at}->{$row->{'app'}} }, $row;
				}
			}
		}
	}

	# The per-row loop below used to re-scan the whole settings list (the pos/mab
	# markers plus every app in the window - better than two thousand rows) once or
	# twice for every appointment. Bucketing by app once answers each lookup with
	# its own short list, which is what the loop actually wanted.
	my %settings_by_app;
	foreach my $s (@{$settings}) {
		push @{ $settings_by_app{$s->{'app'}} }, $s;
	}

	foreach my $a (@{$appointments}) {
		next unless $a->{'app'};
	#	$a->{'file'} = undef if $data->{'view'} eq 'appointment_viewer';
		#unless ($data->{'view'} eq 'appointment_viewer') {
		#	my $cache_check = &subs::cache_get({ app => $a->{'app'}, context => $data->{'view'} });
		#	if ($cache_check) {
		#	#	$appts->{$a->{'app'}} = $cache_check;
		#	#	next;
		#	}
		#}
		$a->{'app'} = $uname->($a->{'app'});
		my @a_settings = @{ $settings_by_app{$a->{'app'}} || [] };
		foreach my $s (@{ $settings_by_app{$a->{'app'}} || [] }) {
			if ($s->{'setting'} eq 'colour' && !length $s->{'value'}) {
				# blank only - an appointment keeps the colour it was given until the
				# user re-themes them from configure/misc_setting_list
				$s->{'value'} = &subs::theme_colour_for_app($s->{'app'}, $s->{'value'}, $s->{'device'});
			}
			$appts->{$a->{'app'}}->{'setting'}->{$s->{'setting'}} = $s->{'value'};
			foreach my $oi ( ($scope) ) {
				if ($s->{'setting'} =~ /warranty|duration/gi) {
					$appts->{$a->{'app'}}->{'setting'}->{$oi . '_' . $s->{'setting'}} = $tabbr->($s->{'value'});
					if (($a->{'type'} eq 'start' || $a->{'type'} eq 'record') && $a->{'timestamp'} < $timestamp) {# && (!$a->{'duration'} || ($a->{'duration'} >= $a->{'timestamp'} - $timestamp))) {
						$a->{'duration'} = $a->{'timestamp'} - $timestamp;
					}
					unless ($a->{'type'} =~ /record|start/) {
						if (my $dur = $a->{'duration'} || $appts->{$a->{'app'}}->{'setting'}->{$oi . '_' . $s->{'setting'}}) {
							$a->{'formatted_' . $s->{'setting'}} = $dsay->(($dur / 1000));
						}
					}
				}
			}

		}
		if ($appts->{$a->{'app'}}->{'setting'}->{'visible'} eq 'unchecked' && $navigation_information->{$signatorial}->{'site_rating'} >= 2) {
			push @{$disallowable}, $a->{'app'};
		}

		foreach my $at ( qw/model option option_category/ ) {
			$appts->{$a->{'app'}}->{$at} = $appt_table_lookup{$at}->{$a->{'app'}} || [];
		}
		if ($data->{'view'} eq 'centre_view') {
			my @bm = sort keys %{$gb::budget_modes};

			$appts->{$a->{'app'}}->{'setting'}->{'budget_modes'} = \@bm;
			foreach my $br ( @bm ) {
				if (my $cache = &subs::cache_get({ app => $a->{'app'}, context => 'budget', subcontext => $br })) {
					$appts->{$a->{'app'}}->{'budget'}->{$br} = $cache;
				}
			}
		}

		if ($a->{'duration'} !~ /[0-9]/) { $a->{'duration'} = 0; }
		$appts->{$a->{'app'}}->{'timestamp'} = $a->{'timestamp'};
		$appts->{$a->{'app'}}->{'name'} = $uname->($a->{'app'});
		$appts->{$a->{'app'}}->{'html_name'} = $hname->($a->{'app'});
		$appts->{$a->{'app'}}->{'http_name'} = $pname->($a->{'app'});
		$appts->{$a->{'app'}}->{'apostrophe_escape'} = $sname->($a->{'app'});
		$appts->{$a->{'app'}}->{'setting'}->{'wiki'} = 'https://en.wikipedia.org/wiki/' . &subs::wiki_name($a->{'app'});
		unless ($data->{'notes'} && $data->{'notes'} eq 'on') {
			$a->{'start_notes'} = 'redacted' if $a->{'start_notes'};
			$a->{'notes'} = 'redacted' if $a->{'notes'};
			$a->{'end_notes'} = 'redacted' if $a->{'end_notes'};
		}
		$appts->{$a->{'app'}}->{'formatted_name'} = $fname->($a->{'app'});
		$appts->{$a->{'app'}}->{'shorthand_name'} = &subs::shorthand_name($appts->{$a->{'app'}}->{'formatted_name'});
		my $lt = localtime($a->{'timestamp'} / 1000 );
		$a->{'formatted_time'} = $lt->strftime('%a %b %d %Y - %I:%M:%S%P');
		$a->{'formatted_server_time'} = localtime($a->{'server_time'} / 1000 )->strftime('%a %b %d %Y - %I:%M:%S%P %Z');
		$appts->{$a->{'app'}}->{'just_time'} = $lt->strftime('%I:%M%P');
		$appts->{$a->{'app'}}->{'just_date'} = $lt->strftime('%a %b %d %Y');

		if (!$a->{'duration'} && grep { 'duration' eq $_->{'setting'} } @a_settings ) {
			$a->{'duration'} = $tabbr->($appts->{$a->{'app'}}->{'setting'}->{'duration'});
		}
		if ($a->{'timestamp'} < $timestamp && ($a->{'type'} eq 'start' || $a->{'type'} eq 'record')) {
			$a->{'duration'} = $a->{'timestamp'} - $timestamp;
		}
		$appts->{$a->{'app'}}->{'duration'} = $a->{'duration'};

		$a->{'formatted_duration'} = $dsay->(abs $a->{'duration'} / 1000);
		$a->{'warranty'} = $a->{'warranty'} || $appts->{$a->{'app'}}->{'setting'}->{'warranty'};
		$appts->{$a->{'app'}}->{'formatted_duration'} = $dsay->($a->{'duration'});
		$appts->{$a->{'app'}}->{'formatted_duration'} = $dsay->((time()  - $a->{'timestamp'})) unless $a->{'duration'};
		$appts->{$a->{'app'}}->{'file'} = $a->{'file'};
		if ($a->{'file'} ) {
			if ($a->{'type'} eq 'snapshot') {
				push @{$a->{'files'}}, { file => $a->{'file'}, file_type => 'img' };
			}
			else {
				my $files = eval { return decode_json $a->{'file'} } || [];
				if (eval { $files->{'f'} }) {
					$files = [ $files ];
				}
				foreach my $file (@{$files}) {
					push @{$a->{'files'}}, &subs::log_reader_file_preparer($file);
				}
			}
		}

		# the old write-only @appointments grep/unshift here grew O(n^2) per view;
		# nothing ever read it, so it is gone
		if ($appts->{$a->{'app'}}->{'total'} || $appts->{$a->{'app'}}->{'amount'}) {
			$a->{'label'} = "transaction";
			$a->{'type'} = "transaction";
			$appts->{$a->{'app'}}->{'total_amount'} += unformat_number($a->{'amount'});
			$appts->{$a->{'app'}}->{'total_tax'} += unformat_number($a->{'tax'});
			$appts->{$a->{'app'}}->{'total_total'} += unformat_number($a->{'total'});
			$appts->{$a->{'app'}}->{'total_quantity'} += unformat_number($a->{'quantity'});
			$appts->{$a->{'app'}}->{'formatted_time'} = localtime($a->{'timestamp'} / 1000 )->strftime('%a %b %d %Y - %I:%M:%S%P');
			push @{$appts->{$a->{'app'}}->{'vendors'}}, $a->{'vendor'};

			$appts->{$a->{'app'}}->{'last_transaction'} = $appts->{$a->{'app'}}->{'timestamp'};
			$appts->{$a->{'app'}}->{'vendor_list'} = encode_json $appts->{$a->{'app'}}->{'vendors'};
		}
		if ($a->{'amount'}) {
			$appts->{$a->{'app'}}->{'total_amount'} -= $a->{'amount'} if $a->{'amount'} < 0;
		}
		my $timestamp = $a->{'timestamp'};
		my $type = $a->{'type'};
		$a->{'formatted_name'} = $fname->($a->{'app'});
		push @{$appts->{$a->{'app'}}->{'list'}}, $a;
		$appts->{$a->{'app'}}->{'last_event'} = $timestamp;
		$a->{'formatted_account'} = $fname->($a->{'account'});
		$a->{'formatted_type'} = $fname->($a->{'type'});
		$a->{'formatted_project'} = $fname->($a->{'project'});
		if ($project && $project ne 'all') {
			$appts->{$a->{'app'}}->{'last_project'} = $project;
		}
		else {
			$appts->{$a->{'app'}}->{'last_project'} = $a->{'project'};
		}
		if ($account && $account ne 'all') {
			$appts->{$a->{'app'}}->{'last_account'} = $account;
		}
		else {
			$appts->{$a->{'app'}}->{'last_account'} = $a->{'account'};
		}
	#	if ($type =~ 'start|record|pause|transaction|reset|note') {
			$appts->{$a->{'app'}}->{'last_reset'} = $timestamp;
	#	}
		if ($json->{'type'} && $json->{'type'} eq 'inventory') {
			$appts->{$a->{'app'}}->{'invs'} += $json->{'inv'};
			$appts->{$a->{'app'}}->{'inv'} = $appts->{$a->{'app'}}->{'resets'} ;
		}
		$a->{'duration'} = '' if $a->{'duration'} eq 'NaN';
		if ($a->{'type'} =~ /start|record/) {
			$appts->{$a->{'app'}}->{'formatted_start_time'} = $a->{'formatted_time'};
			$appts->{$a->{'app'}}->{'formatted_end_time'} = &subs::formatted_time($a->{'timestamp'} + ($a->{'duration'} || 0));
		}
		else {
			$appts->{$a->{'app'}}->{'formatted_end_time'} = $a->{'formatted_time'};
			$appts->{$a->{'app'}}->{'formatted_start_time'} = &subs::formatted_time($a->{'timestamp'} - ($a->{'duration'} || 0));
		}
		push @{$appts->{$a->{'app'}}->{'transactions'}}, grep { $_->{'type'} eq 'transaction' && $_->{'app'} eq $a->{'app'} } @{$appointments};
		$appts->{$a->{'app'}}->{'setting'}->{'status'} = $appts->{$a->{'app'}}->{'list'}->[-1]->{'type'} unless $appts->{$a->{'app'}}->{'setting'}->{'status'} && $appts->{$a->{'app'}}->{'setting'}->{'status'} =~ /record|start|paused|resumed|completed|transaction/;

		#&subs::cache_set({app => $a->{'app'}, context => $data->{'view'} }, $appts->{$a->{'app'}});
	}

	foreach my $disallowed ( @{$disallowable} ) {
		delete $appts->{$disallowed};
	}

	return $appts;
}

get '/manager/voice_prompt' => sub ($c) {
 # &subs::subprocessor(sub {
		if ($device eq 'mobile') {
			my $text;
			if ($c->param('repeater') eq 'yes') {

				while ( lc $text ne 'cancel' && $text ne '' ) {
					my $json = `termux-dialog speech`;
					$json = eval { return decode_json $json } || {};
					$text = $json->{'text'};
					&Websocket::send('server', { console => 'said_it(\'' . $text . '\')' });
					sleep 1;
				}
			}
			else {
				$text = `termux-speech-to-text`;
				chomp($text);
				&Websocket::send('server', { console => 'said_it(\'' . $text . '\')' });
			}
		}
	#}, { name => 'voice_prompt' });
	$c->render('text' => 'ok');
};

get '/download_program' => sub($c) {
	unless ($c->session('downloading_program')) {
		my $download_count = &subs::setting_grabber({ app => '__president', setting => 'download_count' }) || 0;
		my $zipper = `zip -x ./server/* ./config.json ./.git* ./public/images/jonathans/* -r - ./ | cat`;
		my $timestamp = &subs::rightNow();
		$c->render_file(data => $zipper, filename => 'president_' . $timestamp . '.zip');
		$download_count = $download_count + 1;
		&subs::setting_setter({ app => '__president', setting => 'download_count', value => $download_count });
		$c->session('downloading_program', 'no');
	}
};

post '/manager/cache_set' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $context = $c->param('context');
	my $subcontext = $c->param('subcontext');
	my $data = eval { return decode_json $c->param('data') } || {};

	&subs::cache_set({ app => $app, context => $context, subcontext => $subcontext, timestamp => $timestamp }, $data);
	$c->render('text' => 'ok');
};

post '/manager/cache_delete' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	my $context = $c->param('context');
	my $subcontext = $c->param('subcontext');
	&subs::cache_delete({ app => $app, context => $context, subcontext => $subcontext });
	$c->render('text' => 'deleted');
};

get '/manager/cache_get' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	my $context = $c->param('context');
	my $subcontext = $c->param('subcontext');
	my $cache = &subs::cache_get({ app => $app, context => $context, subcontext => $subcontext });
	$c->render(json => $cache);
};


get '/manager/download_file' => sub ($c) {
	my $file = $c->param('file');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $timestamp = $c->param('timestamp');
	my $server_time = $c->param('server_time');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $appt = &subs::db_query('select * from appointments where app = ? and uuid = ?', $app, $uuid)->hashes->[0];
	my $encryption_standard = $appt->{'encryption_standard'};
	my $saved_file = eval { return decode_json $appt->{'file'} } || [{}];
	@{$saved_file} = grep { $_->{'f'} eq $file } @{$saved_file};

	my ($data,$filename);
	if (-e $file) {
		if ($file =~ /\.enc$/gi) {
			my $suds = $c->session('suds');
			my $passwords = &subs::db_query('select * from security where level != ? order by server_time DESC', 'padlock');
			my $pwords = $passwords->hashes;

			foreach my $p ( @{$pwords} ) {
				my $secret = &subs::decrypter($suds, $p->{'credential'});
				my $process_data = `openssl enc -d -k "$secret" -$encryption_standard -pbkdf2 -in $file`;
				my $ft = File::Type->new();
				my $type_from_data = $ft->checktype_contents($process_data);
				if ($type_from_data ne 'application/octet-stream' || ($data =~ /webm/)) {
					$data = $process_data;

					my @file = split '/', $file;
					$filename = $file[-1];
					$filename =~ s/\.enc//gi;
					$filename = $saved_file->[0]->{'of'} if $saved_file->[0]->{'of'};
					last;
				}
			}
		}
		else {
			$data = read_file($file);
			my @file = split '/', $file;
			$filename = $file[-1];
			$filename = $saved_file->[0]->{'of'} if $saved_file->[0]->{'of'};
		}
		$c->render_file(data => $data, filename => $filename);
	}
	else {
		$c->render(text => 'Not Found');
	}
};


post '/manager/upload_file' => sub ($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my @uploads = @{$c->req->uploads};
	my $timestamp = $c->param('timestamp') - 1;
	my $duration = $c->param('duration');
	my $app = $c->param('app');
	my $uuid = $c->param('uuid') || &subs::random_string_creator(22);
	my $seen_appts = [];
	my $notes;
	my @uploaded_files;
	my @uuids;
	if ($c->param('uuid')) {
		$seen_appts = &subs::db_select('appointments', undef, { uuid => $uuid })->hashes;
		if (scalar @{$seen_appts} > 0) {
			my $appt = $seen_appts->[0];
			my $of = eval { return decode_json $appt->{'file'} } || [];
			push @uploaded_files, @{$of};
			$app = $appt->{'app'};
			$notes = &subs::note_decrypter($c->session('suds'), $appt->{'notes'},$appt->{'server_time'}) . '<br>';
			$timestamp = $appt->{'timestamp'};
		}
	}
	my $returner = { uuid => $uuid, app => $app, timestamp => $timestamp };

	my $upload_type;
	my $linux_file;
	my $resolution = &subs::setting_grabber({ app => 'misc', setting => 'photo_size' } ) || '1920x1080';
	foreach my $u ( @uploads ) {
		my $is_enc = 0;
		my $server_time = &subs::rightNow();
		$timestamp++;
		my $filen = &subs::unformat_name($u->filename);
		my @f = split /\./, $filen;
		if (lc $f[-1] eq 'enc') {
			$is_enc = 1;
			pop @f;
		}
		my $ext = pop @f;
		$filen = join '.', @f;
		my $fn = $filen . '_' . $timestamp . '.' . $ext;

		my $upload = {
			type => $u->headers->content_type,
			path => $u->asset->path,
			filename => $fn,
			size => $u->size,
		};
		$app = $upload->{'filename'} unless $c->param('app');
		$app = &subs::unformat_name($app);
		my $init = &subs::setting_initializer($app,$timestamp);
		$app = $init->{'app'};

		my ($folder,$location,$thumb);

		if ($upload->{'type'} =~ /audio/gi) {
			$upload_type = 'audio';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'rec_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		elsif ($upload->{'type'} =~ /video/gi || lc $ext eq 'webm' || lc $ext eq 'avi' || lc $ext eq 'mp4' || lc $ext eq 'mov' || lc $ext eq 'mkv') {
			$upload_type = 'video';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'video_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
			$thumb = $location . '/thumbs';

		}
		elsif ($upload->{'type'} =~ /image/gi || lc $ext eq 'jpg' || lc $ext eq 'png') {
			$upload_type = 'image';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
			$thumb = $location . '/thumbs';
		}
		elsif ($upload->{'type'} =~ /pdf/gi) {
			$upload_type = 'scan';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'document_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		elsif ($upload->{'type'} =~ /application/gi) {
			$upload_type = 'software';
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'download_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}

		else {
			$folder = &subs::setting_grabber( { app => 'misc', setting => 'download_location', device => $device } );
			$location = &subs::home($folder) . '/' . $app;
		}
		`mkdir -p $location` unless -e $location;
		my $filename = $location . '/' . $upload->{'filename'};
		my $new_uuid = &subs::random_string_creator(13);
		if ($is_enc == 1) {
			$filename = $filename . '.enc';
			push @uuids, $new_uuid;
		}
		$u->move_to($filename);
		my $ocr;
		if ($upload_type eq 'image') {
			`magick $filename -resize $resolution $filename` unless lc $resolution eq 'raw';
			$ocr = &ocr_reader($c,$filename);
		}
		$linux_file .= `file $filename` . "\n";
		if ($upload->{'filename'} =~ /avi$|mkv$/gi) {
			my $old_filename = $filename;
			$filename =~ s/avi$|mkv$/mp4/;
			my $tn_o = &subs::terminal_name($old_filename);
			my $tn_f = &subs::terminal_name($filename);
			&subs::subprocessor(sub {
				`ffmpeg -i $tn_o $tn_f & exit /b`;
				`shred -u $tn_o`;
				&subs::file_encrypter({ app => $app });
			}, { name => "Video file converter" });
		}

		my $u_data = { server_time => &subs::rightNow(), ocr => $ocr, f => $filename, uuid => $new_uuid, type => $upload_type };

		if ($thumb) {
			`mkdir -p $thumb` unless -e $thumb;

			$u_data->{'thumb'} = $thumb . '/' . $upload->{'filename'};
			$u_data = &thumbnail_creator($u_data);
		}
		push @uploaded_files, $u_data;
	}
	my $jfile = encode_json \@uploaded_files;

	if (@{$seen_appts} > 0) {
		&subs::db_update('appointments', {
			timestamp => $timestamp,
			notes => &subs::note_encrypter($c->session('suds'),$notes . $linux_file),
			file => $jfile,
			uuid => $uuid,
			duration => $duration || '1000',
			encryption_standard => undef,
		},
		{
			uuid => $uuid,
			app => $app
		});
		&Websocket::send($app, { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');' });
	}
	else {
		my $write = {
			timestamp => $timestamp,
			app => &subs::unformat_name($app),
			notes => &subs::note_encrypter($c->session('suds'),$notes . $linux_file),
			type => $upload_type || $c->param('type') || 'upload',
			file => $jfile,
			uuid => $uuid,
			duration => $duration || '1000',
			browser_tab_id => $c->param('browser_tab_id')
		};

		&appointment_writer($c,$write);
	}
	&subs::file_encrypter({ app => &subs::unformat_name($app) });

	$returner->{'cv'} = &centre_view_grabber({ c => $c, app => &subs::unformat_name($app), timestamp => $timestamp, cached => 'no' });


	$c->render(json => $returner);
};

sub thumbnail_creator($data) {
	if ($data->{'thumb'}) {
		$data = &subs::file_media_information($data,$data->{'f'});

		my $thumbnail_size = &subs::setting_grabber({ app => 'misc', setting => 'thumbnail_size' }) || 'none';
		if ($thumbnail_size ne 'none') {
			my $filename = $data->{'f'};
			my $upload_type = $data->{'type'};
			my $thumb = $data->{'thumb'};
			my @filename = split /\./, $filename;
			my $ext = $filename[-1];

			my @thumb = split /\./, $thumb;
			pop @thumb;
			push @thumb, 'png';
			$thumb = join '.', @thumb;
			$data->{'thumb'} = $thumb;
			if ($upload_type eq 'video') {
				my $command2 = 'ffmpeg -ss 00:00:00.010 -i ' . $filename . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize ' . $thumbnail_size . ' ' . $thumb;
				`$command2`;
			}
			elsif ($upload_type eq 'image' || $upload_type eq 'document') {
				my $command2 = 'magick ' . $filename . ' -resize ' . $thumbnail_size . ' ' . $thumb;
				`$command2`;
			}
			else {
				return $data;
			}
		}
	}

	if ($data->{'app_uuid'} && $data->{'file_uuid'}) {
		my $appt = &subs::db_query('select * from appointments where uuid = ? and file is not null', $data->{'app_uuid'} )->hashes->[0];
		my $files = eval { return decode_json $appt->{'file'} } || [];
		if (scalar @{$files} > 0) {
			my $written = 0;
			foreach my $f ( @{$files} ) {
				if ($f->{'uuid'} eq $data->{'file_uuid'}) {
					$f->{'thumb'} = $data->{'thumb'};
					$f->{'server_time'} = &subs::rightNow();
					$written = 1;
				}
			}
			if ($written == 1) {
				my $jfile = encode_json $files;
				&subs::db_update('appointments', { file => $jfile, server_time => &subs::rightNow() }, { uuid => $appt->{'uuid'}, app => $appt->{'app'} });
			}
		}
	}
	delete $data->{'app_uuid'};
	delete $data->{'file_uuid'};

	return $data;
}

post '/manager/configure/image_function' => sub($c) {
	my $app = $c->param('app');
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $function = $c->param('func');
	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];

	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my $backgrounds = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
	my $diagrams = eval { return decode_json &subs::setting_grabber({ app => 'embedded', setting => 'diagrams' }) } || [];
	my $receipts = eval { return decode_json &subs::setting_grabber({ app => 'budget', setting => 'receipts' }) } || [];
	my $signatorials = eval { return decode_json &subs::setting_grabber({ app => 'customs', setting => 'signatorials' }) } || [];
	unless ($function eq 'map') {
		@{$maps} = grep { $_->{'uuid'} ne $file_uuid } @{$maps};
	}
	unless ($function eq 'background') {
		@{$backgrounds} = grep { $_->{'uuid'} ne $file_uuid } @{$backgrounds};
	}
	unless ($function eq 'diagram') {
		@{$diagrams} = grep { $_->{'uuid'} ne $file_uuid } @{$diagrams};
	}
	unless ($function eq 'receipt') {
		@{$receipts} = grep { $_->{'uuid'} ne $file_uuid } @{$receipts};
	}
	unless ($function eq 'signatorial') {
		@{$signatorials} = grep { $_->{'uuid'} ne $file_uuid } @{$signatorials};
	}

	foreach my $fi ( @{$files} ) {
		if ( $fi->{'uuid'} eq $file_uuid) {
			$fi->{'function'} = $function;
			$fi->{'app'} = $app;
			$fi->{'app_uuid'} = $appt->{'uuid'};
			if ($function eq 'map') {
				push @{$maps}, $fi;
			}
			elsif ($function eq 'background') {
				push @{$backgrounds}, $fi;
			}
			elsif ($function eq 'diagram') {
				push @{$diagrams}, $fi;
			}
			elsif ($function eq 'receipt') {
				push @{$receipts}, $fi;
			}
			elsif ($function eq 'signatorial') {
				push @{$signatorials}, $fi;
			}
		}
	}

	my $jmaps = encode_json $maps;
	my $jbacks = encode_json $backgrounds;
	my $jdiagrams = encode_json $diagrams;
	my $jreceipts = encode_json $receipts;
	my $jsignatorials = encode_json $signatorials;
	&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
	&subs::setting_setter({ app => 'marker', setting => 'backgrounds', value => $jbacks });
	&subs::setting_setter({ app => 'embedded', setting => 'diagrams', value => $jdiagrams });
	&subs::setting_setter({ app => 'budget', setting => 'receipts', value => $jreceipts });
	&subs::setting_setter({ app => 'customs', setting => 'signatorials', value => $jsignatorials });
	my $jfile = encode_json $files;
	$appt->{'file'} = $jfile;
	$appt->{'server_time'} = &subs::rightNow();

	&subs::db_update('appointments', $appt, { uuid => $appt->{'uuid'}, app => $appt->{'app'} });

	$c->render(json => $appt);
	&image_function_sanity_check();
};

post '/manager/configure/image_function_tool' => sub($c) {
	my $app_uuid = $c->param('app_uuid');
	my $app = $c->param('app');
	my $file_uuid = $c->param('file_uuid');
	my $tool = $c->param('tool');
	my $value = $c->param('value');
	my $translate = $c->param('translate');
	$value = eval { return decode_json $value } || {};

	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];

	my $files = eval { return decode_json $appt->{'file'} } || [];

	my $home_plate = eval { return decode_json &subs::setting_grabber({ app => $value->{'legend'}, setting => 'home_plate' }) } || {};
	if ($tool eq 'home_plate') {
		foreach my $hp ( keys %{$home_plate} ) {
			$value->{$hp} = $home_plate->{$hp};
		}
	}
	elsif ($tool eq 'scale') {
		if ($value->{'legend'} =~ /[a-zA-z]/gi) {
			my ($fo,$ev,$uom,$format) = &formula_calculator($value->{'legend'} . ' to m' );
			$value->{'legend'} = $ev;
		}
	}
	foreach my $fi ( @{$files} ) {
		$fi->{$tool} = $value if $fi->{'uuid'} eq $file_uuid;
	}
	foreach my $map ( @{$maps} ) {
		$map->{$tool} = $value if $map->{'uuid'} eq $file_uuid;
	}
	$value->{'formatted_legend'} = &subs::format_name($value->{'legend'});

	my $jmaps = encode_json $maps;
	my $jfiles = encode_json $files;

	&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
	&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $jfiles }, { app => $appt->{'app'}, uuid => $appt->{'uuid'} });

	$c->render(json => $value);
};

# Decrypt a sealed file's bytes, trying each security credential the way
# rock_and_roll does. Returns undef when none open it.
sub sealed_file_bytes {
	my ($suds, $file) = @_;
	return read_file($file) unless $file =~ /\.enc$/i;
	my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
	my $pwords = &subs::db_query('select * from security where level != ? order by server_time DESC', 'padlock')->hashes;
	foreach my $p ( @{$pwords} ) {
		my $secret = &subs::decrypter($suds, $p->{'credential'});
		next unless $secret;
		my $data = `openssl enc -d -k "$secret" -$standard -pbkdf2 -in "$file" 2>/dev/null`;
		next unless $data && length $data;
		my $ft = File::Type->new();
		return $data if $ft->checktype_contents($data) ne 'application/octet-stream';
	}
	return undef;
}

sub travel_map_record {
	my ($uuid) = @_;
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my ($map) = grep { $_->{'uuid'} eq $uuid } @{$maps};
	return ($map, $maps);
}

# A scale legend read off a map ("500 ft") is ground truth only once it is metres:
# the engine measures pixels-per-metre off it, so a plain number is what gets stored.
sub map_legend_metres {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	return undef unless $text =~ /(\d[\d.,]*)\s*([a-zA-Z]+)/;
	(my $n = $1) =~ s/,//g;
	my $u = lc $2;
	my %f = (
		m => 1, metre => 1, meter => 1, metres => 1, meters => 1,
		km => 1000, kilometre => 1000, kilometer => 1000, kilometres => 1000, kilometers => 1000,
		cm => 0.01, mm => 0.001,
		ft => 0.3048, foot => 0.3048, feet => 0.3048,
		mi => 1609.344, mile => 1609.344, miles => 1609.344,
		in => 0.0254, inch => 0.0254, inches => 0.0254,
	);
	return undef unless exists $f{$u};
	return sprintf('%.3f', $n * $f{$u});
}

# The pair of helpers a person setting a map wants: read the scale legend off the
# image (local tesseract), or ask the vision model for the legend and how far the
# picture is off north-up. Both open the sealed image first.
post '/manager/configure/map_helper' => sub($c) {
	my $uuid = $c->param('file_uuid');
	my $mode = $c->param('mode') || 'ocr';
	my ($map) = &travel_map_record($uuid);
	unless ($map && $map->{'f'}) { $c->render(json => { error => 'no such map' }); return; }
	my ($destination,$asset) = &subs::file_device_renamer({ file => $map->{'f'}, app => $map->{'app'}, type => $map->{'type'} });
	my $path = &subs::home($destination . $asset);
	unless (-e $path) { $c->render(json => { error => 'the map image is not on this machine' }); return; }
	my $bytes = &sealed_file_bytes($c->session('suds'), $path);
	unless (defined $bytes && length $bytes) { $c->render(json => { error => 'could not open the map image' }); return; }

	my $tmp = '/tmp/jawn_map_' . &subs::random_string_creator(8) . '.png';
	write_file($tmp, $bytes);

	if ($mode eq 'vision') {
		my $model = &subs::setting_grabber({ app => 'mail', setting => 'visual_assistant' }) || &subs::setting_grabber({ app => '__president', setting => 'visual_assistant' });
		unless ($model) { unlink $tmp; $c->render(json => { error => 'no vision model is set (Configure, Plat, Vision)' }); return; }
		my $system = 'You label a single map screenshot for JawnOS. The map is meant to be north-up.';
		my $ask = 'Return ONLY JSON, no prose: {"legend":"the scale-bar text exactly as printed (e.g. 200 m or 1 km), or empty","rotate":degrees to turn the image CLOCKWISE so its north points up (a number; 0 if already north-up),"bar":{"x1":0.0,"y1":0.0,"x2":0.0,"y2":0.0}}. For bar, give the two ends of the scale bar as fractions of the image width and height, each between 0 and 1 (x1,y1 the left end, x2,y2 the right end). Judge the rotation from the map content (roads, labels, the graticule), not from the scale bar, which is drawn horizontally however the map is turned.';
		my ($text, $err) = &subs::ai_chat($model, [ { role => 'system', content => $system }, { role => 'user', content => $ask, images => [ encode_base64($bytes, '') ] } ]);
		unlink $tmp;
		unless ($text) { $c->render(json => { error => $err || 'the vision model returned nothing' }); return; }
		my ($json) = $text =~ /(\{.*\})/s;
		my $out = eval { return decode_json $json } || {};
		# a map may print more than one bar (500 ft and 200 m); keep the first
		my $legend = $out->{'legend'} // '';
		$legend =~ s/\s+/ /g; $legend =~ s/^\s+|\s+$//g;
		$legend = $1 if $legend =~ /(\d[\d.,]*\s*(?:km|m|cm|ft|mi|metres?|meters?|kilometres?|kilometers?|miles?|feet|foot)\b)/i;
		my $metres = &map_legend_metres($legend);
		$c->render(json => { legend => ($metres // $legend), legend_text => $legend, rotate => $out->{'rotate'}, bar => $out->{'bar'}, raw => $text });
		return;
	}

	my $base = '/tmp/jawn_map_ocr_' . &subs::random_string_creator(8);
	`tesseract "$tmp" "$base" 2>/dev/null`;
	my $ocr = (-e $base . '.txt') ? read_file($base . '.txt') : '';
	unlink $tmp; unlink $base . '.txt';
	my @cands;
	while ($ocr =~ /(\d[\d.,]*\s*(?:km|m|cm|ft|mi|metres?|meters?|kilometres?|kilometers?|miles?|feet|foot)\b)/gi) {
		push @cands, $1;
	}
	my $metres = &map_legend_metres($cands[0]);
	$c->render(json => { legend => ($metres // $cands[0]), legend_text => $cands[0], candidates => \@cands, text => $ocr });
};

post '/manager/configure/map_rotate' => sub($c) {
	my $uuid = $c->param('file_uuid');
	my $rotate = 0 + ($c->param('rotate') || 0);
	my ($map, $maps) = &travel_map_record($uuid);
	unless ($map) { $c->render(json => { error => 'no such map' }); return; }
	foreach my $m ( @{$maps} ) { $m->{'rotate'} = $rotate if $m->{'uuid'} eq $uuid; }
	&subs::setting_setter({ app => 'travel', setting => 'maps', value => encode_json $maps });
	$c->render(json => { rotate => $rotate });
};

# A thin test bed for the multimodal chat layer: hand it a model, a prompt and some
# media - uploads named 'media', or base64 / data: values in image / audio / video /
# files - and it hands back the reply as parts. Nothing routes through it; it is
# here to poke ai_chat while the media features grow.
any '/manager/ai_chat' => sub($c) {
	my $model = $c->param('model') || &subs::setting_grabber({ app => 'mail', setting => 'chatbot_model' });
	unless ($model) { $c->render(json => { error => 'no model given, and no default chatbot model is set' }); return; }
	my $prompt = $c->param('prompt') || 'Describe what you are given.';
	my $system = $c->param('system');
	my $msg = { role => 'user', content => $prompt };
	foreach my $key ( qw/images image audio video files/ ) {
		my $v = $c->param($key);
		next unless defined $v && length $v;
		$msg->{$key} = $v;
	}
	foreach my $u ( @{ $c->req->uploads('media') } ) {
		my $ct = ($u->headers->content_type || 'application/octet-stream');
		my $data = encode_base64($u->slurp, '');
		my $key = $ct =~ m{^image/} ? 'images' : $ct =~ m{^audio/} ? 'audio' : $ct =~ m{^video/} ? 'video' : 'files';
		push @{ $msg->{$key} }, { data => $data, mime => $ct };
	}
	my @msgs = ( ($system ? { role => 'system', content => $system } : ()), $msg );
	my ($parts, $err) = &subs::ai_chat_parts($model, \@msgs);
	if ($err) { $c->render(json => { model => $model, error => $err }); return; }
	$c->render(json => { model => $model, model_used => $subs::ai_last_model, parts => $parts });
};

# Clear a provider's stand-down, so its paid models are offered again at once.
post '/manager/configure/ai_availability_clear' => sub($c) {
	my $bucket = $c->param('bucket') || '';
	unless ($bucket =~ /^[a-z_]+$/) { $c->render(json => { error => 'bad bucket' }); return; }
	&subs::setting_setter({ app => '__president', setting => 'ai_' . $bucket . '_unavailable', value => 0 });
	$c->render(json => { bucket => $bucket, cleared => 1 });
};



sub image_function_sanity_check() {
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my $backgrounds = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
	my $diagrams = eval { return decode_json &subs::setting_grabber({ app => 'handbook', setting => 'diagrams' }) } || [];
	foreach my $map ( @{$maps} ) {
		unless ( -e $map->{'f'} ) {
			@{$maps} = grep { $_->{'uuid'} ne $map->{'uuid'} } @{$maps};
		}
	}

	foreach my $background ( @{$backgrounds} ) {
		unless ( -e $background->{'f'} ) {
			@{$backgrounds} = grep { $_->{'uuid'} ne $background->{'uuid'} } @{$backgrounds};
		}
	}

	foreach my $diagram ( @{$diagrams} ) {
		unless ( -e $diagram->{'f'} ) {
			@{$diagrams} = grep { $_->{'uuid'} ne $diagram->{'uuid'} } @{$diagrams};
		}
	}

	my $jmaps = encode_json $maps;
	my $jbacks = encode_json $backgrounds;
	my $jdiagrams = encode_json $diagrams;

	&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
	&subs::setting_setter({ app => 'marker', setting => 'backgrounds', value => $jbacks });
	&subs::setting_setter({ app => 'handbook', setting => 'diagrams', value => $jdiagrams });
}

post '/manager/configure/image_name' => sub($c) {
	my $name = &subs::unformat_name($c->param('name'));
	my $app_uuid = $c->param('app_uuid');
	my $file_uuid = $c->param('file_uuid');
	my $app = $c->param('app');

	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];

	foreach my $file ( @{$files} ) {
		if ( $file->{'uuid'} eq $file_uuid) {
			$file->{'name'} = $name;
		}
	}
	my $jfiles = encode_json $files;

	&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $jfiles }, { app => $app, uuid => $app_uuid });


	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my $backgrounds = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
	my $diagrams = eval { return decode_json &subs::setting_grabber({ app => 'handbook', setting => 'diagrams' }) } || [];
	foreach my $map ( @{$maps} ) {
		if ( $map->{'uuid'} eq $file_uuid ) {
			$map->{'name'} = $name;
		}
	}

	foreach my $background ( @{$backgrounds} ) {
		if ($background->{'uuid'} eq $file_uuid ) {
			$background->{'name'} = $name;
		}
	}

	foreach my $diagram ( @{$diagrams} ) {
		if ($diagram->{'uuid'} eq $file_uuid) {
			$diagram->{'name'} = $name;
		}
	}

	my $jmaps = encode_json $maps;
	my $jbacks = encode_json $backgrounds;
	my $jdiagrams = encode_json $diagrams;

	&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
	&subs::setting_setter({ app => 'marker', setting => 'backgrounds', value => $jbacks });
	&subs::setting_setter({ app => 'handbook', setting => 'diagrams', value => $jdiagrams });


	$c->render(json => $appt);
};

post '/manager/travel/delete_map' => sub($c) {
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $app = $c->param('app');
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	# a guessed map has no appointment to detach from (the atlas draws it from the
	# travel folder): drop the record and the picture with it
	my ($guess) = grep { $_->{'uuid'} eq $file_uuid && $_->{'guessed'} } @{$maps};
	if ($guess) {
		@{$maps} = grep { $_->{'uuid'} ne $file_uuid } @{$maps};
		&subs::setting_setter({ app => 'travel', setting => 'maps', value => encode_json $maps });
		unlink $guess->{'f'} if $guess->{'f'} && $guess->{'f'} =~ m{/travel/guess_[^/]+\.png$};
		$c->render(json => { uuid => $file_uuid, deleted => 'yes' });
		return;
	}
	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];

	foreach my $file ( @{$files} ) {
		if ($file->{'uuid'} eq $file_uuid) {
			delete $file->{'function'};
			delete $file->{'scale'};
			delete $file->{'home_plate'};
		}
	}
	@{$maps} = grep { $_->{'uuid'} ne $file_uuid } @{$maps};
	my $jfiles = encode_json $files;
	my $jmaps = encode_json $maps;

	&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
	&subs::db_update('appointments', { file => $jfiles, server_time => &subs::rightNow() }, { uuid => $appt->{'uuid'}, app => $app });


	$c->render(json => $maps);
};

post '/manager/continent/record' => sub ($c) {
	my $returner = &continent_record($c);
	$c->render(json => $returner );
};

sub continent_record($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $app = &subs::unformat_name($c->param('app'));
	my $device = $c->param('device') || &subs::device_setter();
	my $server_time = &subs::rightNow();
	my $timestamp = $c->param('timestamp');
	my $signatorial = &subs::signatorial_designer();
	my $warranty = $c->param('warranty') || &subs::ago_calc(&subs::setting_grabber({ app => 'app', setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }),$server_time);
	my $navigation = $c->param('navigation');
	my $next_navigation = $c->param('next_navigation');
	my $returner = {};
	my $purpose = $c->param('purpose');
	my $scope = $c->param('scope');
	my ($uuid,$pre_uuid);
	if ($c->param('uuid')) {
		$pre_uuid = $c->param('uuid');
		$uuid = $c->param('uuid') . '-' . &subs::random_string_creator(8);
	}
	else {
		$uuid = &subs::random_string_creator(25);
		$pre_uuid = $uuid;
	}
	if ($navigation ne 'once') {
		my $continentals = &subs::db_query('select * from continent where app = ? and uuid = ? order by server_time DESC LIMIT 1', $app, $uuid)->hashes;
		if ($continentals->[0]->{'latitude'} eq $c->param('latitude') && $continentals->[0]->{'longitude'} eq $c->param('longitude')) {
			$returner = $continentals->[0];
			if ($device eq 'mobile') {
				my $navigations = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'running_navigation' }) } || {};
			}

			return $returner;
		}
	}
	if (my $alt = $c->param('latitude')) {
		my $speed = $c->param('speed');
		my $altitude = $c->param('altitude');
		$returner = {
			timestamp => $timestamp,
			latitude => $c->param('latitude'),
			longitude => $c->param('longitude'),
			accuracy => sprintf("%.2F", $c->param('accuracy')),
			(defined $speed && $speed =~ /\S/ ? (speed => $speed) : ()),
			(defined $altitude && $altitude =~ /\S/ ? (altitude => $altitude) : ()),
			server_time => $server_time,
			uuid => $uuid,
			type => $purpose,
			app => $app,
			warranty => $warranty,
			signatorial => $signatorial
		};
		&subs::db_insert('continent', $returner);
		# the speed a fix carried is saved as a measure on the appointment it was
		# recorded against, so the evaluation reads it with the rest of the readings
		&subs::continent_speed_measure($app, $pre_uuid, $speed, $timestamp) if defined $speed && $speed =~ /\S/;
		if ($returner->{'accuracy'} < 200) {
			my $treturner = clone $returner;
			$treturner->{'type'} = 'temporary';
			$treturner->{'app'} = '__president';
			$treturner->{'warranty'} = &subs::ago_calc('-5m', &subs::rightNow());
			$treturner->{'uuid'} = &subs::random_string_creator(31);
			&subs::db_delete('continent', { type => 'temporary', signatorial => $signatorial });
			&subs::db_insert('continent', $treturner);
		}
		if ($purpose eq 'proxy_load' && $scope) {
			&Websocket::send('server', { console => 'listProxy(' . $timestamp . ',"' . $uuid . '");' });
		}
		elsif ($purpose eq 'proxy_set' && $scope) {
			&Websocket::send('server', { console => 'setProxy(' . $timestamp . ',"' . $uuid . '");' });
		}
		elsif ($purpose eq 'travel_viewer' && $scope) {
			&Websocket::send('server', { console => 'travelViewer(' . $timestamp . ',"' . $uuid . '");' });
		}
		elsif ($purpose eq 'home_plate') {
			my $json = encode_json $returner;
			&subs::setting_setter({ app => 'me', device => $device, setting => 'home_plate', value => $json });
		}
		&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $pre_uuid .'\');' });
		&subs::navigation_automation($returner) if $returner->{'latitude'};
	}
	if ($returner->{'navigation'} ne 'once') {
		$returner->{'navigation'} = &subs::ago_calc('-' . ($navigation || 60000), $server_time);
	}


	return $returner;
}

post '/manager/continent/record_anyway' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $app = &subs::unformat_name($c->param('app'));
	my $timestamp = $c->param('timestamp');
	my $server_time = &subs::rightNow();

	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		my $watch = &subs::device_lister($timestamp,'teletype') || {};
		my $signatorial = &subs::signatorial_designer();
		my ($uuid,$pre_uuid);
		if ($c->param('uuid')) {
			$pre_uuid = $c->param('uuid');
			$uuid = $c->param('uuid') . '-' . &subs::random_string_creator(8);
		}
		else {
			$uuid = &subs::random_string_creator(25);
			$pre_uuid = $uuid;
		}
		my $warranty => $c->param('warranty') || &subs::ago_calc(&subs::setting_grabber({ app => $app, setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }),$server_time);
		my $purpose = $c->param('purpose') || 'home_plate';

		my $returner = {
			timestamp => $timestamp,
			server_time => $server_time,
			uuid => $uuid,
			type => $purpose,
			app => $app,
			warranty => $warranty,
			signatorial => $signatorial
		};

		my $scope = $c->param('scope');
		$returner = &subs::embedded_location_grabber($returner);

		unless ($returner->{'latitude'}) {
			if ($purpose ne 'app') {
				my $home_plate = &subs::setting_grabber({ 'app' => 'me', setting => 'home_plate' });
				if (my $hp = eval { return decode_json $home_plate }) {

					foreach my $k ( keys %{$hp} ) {
						next if grep { $k eq $_ } qw/altitude speed pathname hostname user_agent protocol/;
						$returner->{$k} = $hp->{$k} unless $returner->{$k};
					}
					&subs::db_insert('continent', $returner);
				}
			}
		}
		else {
			&subs::db_insert('continent', $returner);
			if ($returner->{'accuracy'} < 200) {
				my $treturner = clone $returner;
				$treturner->{'type'} = 'temporary';
				$treturner->{'app'} = '__president';
				$treturner->{'uuid'} = &subs::random_string_creator(31);
				$treturner->{'warranty'} = &subs::ago_calc('-5m', &subs::rightNow());
				&subs::db_delete('continent', { type => 'temporary', signatorial => $signatorial });
				&subs::db_insert('continent', $treturner);
			}
		}

		if ($purpose eq 'proxy_load' && $scope) {
			&Websocket::send('server', { console => 'listProxy(' . $timestamp . ',"' . $uuid . '");' });
		}
		elsif ($purpose eq 'proxy_set' && $scope) {
			&Websocket::send('server', { console => 'setProxy(' . $timestamp . ',"' . $uuid . '");' });
		}
		elsif ($purpose eq 'travel_viewer' && $scope) {
			&Websocket::send('server', { console => 'travelViewer(' . $timestamp . ',"' . $uuid . '");' });
		}
		elsif ($purpose eq 'home_plate') {
			my $json = encode_json $returner;
			&subs::setting_setter({ app => 'me', setting => 'home_plate', value => $json });
		}

		&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $pre_uuid .'\');' });

		&subs::navigation_automation($returner) if $returner->{'latitude'};
	}, { name => 'continent record anyway' });
	$c->render('text' => 'ok');
};

post '/manager/continent/delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $server_time = $c->param('server_time');
	&subs::db_delete('continent', { uuid => $uuid });
	&deletion_registration({ table => 'continent', uuid => $uuid, server_time => $server_time });
	$c->render(json => { uuid => $uuid });
};


sub schedule_maker($c,$schedule,$timestamp) {
	my $app = $c->param('app');
	my $warranty ='';
	my $original_timestamp = $c->param('timestamp');
	$timestamp = $c->param('timestamp');
	my @returner;
	if ($schedule eq 'once') {
		push @returner, $schedule;
	}
	else {
		if ($schedule =~ /for/gi) {
			my @schedule = split ' for ', $schedule;
			$warranty = $schedule[1];
			$schedule = $schedule[0];

		}
		my $renamed_schedule = $schedule;
		$renamed_schedule =~ s/ly$//gi;
		my $rsnumber = $renamed_schedule;
		my $rsword = $renamed_schedule;
		$rsnumber =~ s/[^0-9,.]//gi;
		$rsword =~ s/[^[a-zA-Z]//gi;
		$rsword = &subs::timespan_widener($rsword);
		if (defined( my $t = eval { &subs::time_span($rsword, $timestamp, $rsnumber) } )) {

			my $diff = $timestamp - $t;
			my $settings = &subs::settings_grabber({ app => $c->param('app') });
			$warranty = $settings->{'warranty'} unless $warranty ne '';
			$warranty = &subs::ago_calc($warranty,$c->param('timestamp'));
			my $locking_status = $c->param('lockingStatus');
			my $usual_duration = $settings->{'duration'};
				if ($locking_status eq 'on') {
				$c->param('duration', $usual_duration)
			}
			my $duration = &subs::time_abbrev_translator($c->param('duration'));

			$duration = &subs::time_abbrev_translator($usual_duration) unless $c->param('duration') =~ /[a-z0-9A-Z]/;
			if ($c->param('type') eq 'start' || $c->param('type') eq 'record') {
				$duration = $duration * -1;
			}

			my $count = 0;
			until ($timestamp >= $warranty) {
				if ($timestamp != $original_timestamp || $count != 0) {
					$c->param('timestamp',$timestamp);
					my $stop_timestamp = $c->param('duration') =~ /[a-zA-Z0-9]/ ? $timestamp - ((abs $duration) * -1) : undef;
					push @returner, $timestamp;

					&appointment_writer($c, {
						app => $app,
						timestamp => $timestamp,
						type => $c->param('type'),
						project => $settings->{'project'},
						duration => $duration,
						stop_timestamp => $stop_timestamp,
						source_uuid => $c->param('uuid'),
						uuid => $c->param('uuid') . md5_sum($timestamp - $original_timestamp) . '+' . md5_sum($app . ' ' . $c->param('type'))
					});
				}
				$timestamp = $timestamp + $diff;
				$count++;
			}
		}
		return \@returner;
	}
}

sub remote_relay_request($c, $extra_params = {}) {
	unless ($c->param('remoted') eq 'yes') {
		my $remote_uuid = $c->param('remote_uuid') || $extra_params->{'remote_uuid'};
		my $signatorial = &subs::signatorial_designer();
		if (1 == 1) {
			$c->param('subprocess' => undef);

			my $path = $c->req->url->path;
			my $uuid = $c->param('uuid');
			# a caller that already stamped the request (the task checkbox does)
			# hands its server_time in, so every machine applies and records the
			# change under one clock instead of each guessing its own
			my $server_time = $extra_params->{'server_time'} || &subs::rightNow();
			my $source_signatorial = $c->param('source_signatorial');
			# Gossip id + the machine that handed us this request (never echoed
			# back to it). A broadcast mints the id here (origin); a machine that
			# received one carries it forward. Single-target proxies are neither.
			my $relay_id = $c->param('relay_id');
			my $relay_from = $c->param('relay_from') || $source_signatorial;
			unless ($remote_uuid) {
				if ($relay_id) {
					# receiver: before_dispatch already claimed the id
				}
				else {
					$relay_id = &subs::random_string_creator(30);
					&subs::relay_fresh($relay_id);
				}
			}
			my $remote_machines;
			if ($remote_uuid) {
				$remote_machines = &subs::remote_machine_lister({ connection => 'active', uuid => $remote_uuid });
			}
			else {
				# Flood: hand it to every machine we can currently reach, bar
				# ourselves and whoever handed it to us. The hub is just one peer
				# here, so the fleet still converges while the hub is down;
				# relay_id makes each machine handle the request only once.
				$remote_machines = &subs::db_query('select * from remote_machines where connection=?', 'active')->hashes;
				$remote_machines = [ grep {
						($_->{'signatorial'} || '') ne $signatorial
						&& ($_->{'signatorial'} || '') ne ($relay_from || '')
						&& ($_->{'signatorial'} || '') ne ($source_signatorial || '')
					} @{$remote_machines} ];
			}


			foreach my $rm ( @{$remote_machines} ) {
				$rm = &remote_useragent_maker({ ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'}, rm => $rm });
				my $method = lc $c->req->method;
				my $res;
				if ($extra_params->{'override'} eq 'manual') {
	#				&remote_relay_request($c, { dissemination => 'yes', url => $url, params => $app, type => 'post', override => 'manual' });
					my $params = $extra_params->{'params'};
					if ($extra_params->{'dissemination'} || &subs::device_setter() eq 'server') {
						$params->{'dissemination'} = 'yes';
						$params->{'source_signatorial'} = $signatorial;
					} else {
						$params->{'remoted'} = 'yes';

					}
					if ($extra_params->{'type'} eq 'post') {
						my $url = $rm->{'manager'} . $extra_params->{'url'};
						my $res = $rm->{'ua'}->post($url => form => $params)->result;
					} else {
						my $params = Mojo::Parameters->new(%{$params});
						$params = $params->to_string;
						my $url = $rm->{'manager'} . $extra_params->{'url'} . '?' . $params;
						$res = $rm->{'ua'}->get($url);# => { Accept => '*/*' } => 'Content!');
					}




				}
				elsif ($method eq 'post') {
					my $params = $c->req->body_params->to_hash;
					if (scalar keys %{$params} == 0) {
						$params = $c->req->body_params->{'string'};
					}
					my $all_params = $c->req->query_params;
					my $sp = {};

					for (my $n = 0; $n < scalar @{$all_params->{'pairs'}} - 1; $n++) {
						if ($all_params->{'pairs'}->[$n] eq 'file' || $all_params->{'pairs'}->[$n] eq 'track') {
							$all_params->{'pairs'}->[$n + 1] = url_escape $all_params->{'pairs'}->[$n + 1];
						}
						$params .= '&' . $all_params->{'pairs'}->[$n] . '=' . $all_params->{'pairs'}->[$n + 1];
						$extra_params->{$all_params->{'pairs'}->[$n]} = $all_params->{'pairs'}->[$n + 1];
						$n++;
					}
					foreach my $p ( keys %{$params} ) {
						$extra_params->{$p} = $params->{$p};
					}
					if ($remote_uuid) {
						$extra_params->{'remoted'} = 'yes';
					} else {
						$extra_params->{'dissemination'} = 'yes';
						$extra_params->{'source_signatorial'} = $signatorial;
						$extra_params->{'relay_from'} = $signatorial;
						$extra_params->{'relay_id'} = $relay_id if $relay_id;
					}
					$extra_params->{'server_time'} = $server_time;
					$extra_params->{'uuid'} = $uuid;
					$extra_params->{'remote_uuid'} = $remote_uuid unless $path eq '/file_open' ;
					foreach my $ep ( keys %{$extra_params} ) {
						$params .= '&' . $ep . '=' . $extra_params->{$ep};
					}


#					my $form_data = {
#					};
#					$rm->{'ua'}->inactivity_timeout(3);
					my $url = $rm->{'manager'} . $path;
					my $body;
					eval {
						my $res = $rm->{'ua'}->post($url => form => $extra_params)->result;
						$body = $res->body;
					};




#					$res = $rm->{'ua'}->post($url)->result;
					return $body if $remote_uuid;

				}
				else {
					my $all_params = $c->req->query_params;
					my $params;
					for (my $n = 0; $n < scalar @{$all_params->{'pairs'}} - 1; $n++) {
						if ($all_params->{'pairs'}->[$n] eq 'file' || $all_params->{'pairs'}->[$n] eq 'track') {
							$all_params->{'pairs'}->[$n + 1] = url_escape $all_params->{'pairs'}->[$n + 1];
						}
						$params .= '&' . $all_params->{'pairs'}->[$n] . '=' . $all_params->{'pairs'}->[$n + 1];
						$n++;
					}
					if ($remote_uuid) {
						$extra_params->{'remoted'} = 'yes';
					} else {
						$extra_params->{'dissemination'} = 'yes';
						$extra_params->{'source_signatorial'} = $signatorial;
						$extra_params->{'relay_from'} = $signatorial;
						$extra_params->{'relay_id'} = $relay_id if $relay_id;
					}
					$extra_params->{'server_time'} = $server_time;
					$extra_params->{'uuid'} = $uuid;
					$extra_params->{'remote_uuid'} = $remote_uuid unless $path eq '/file_open' ;
					foreach my $ep ( keys %{$extra_params} ) {
						$params .= '&' . $ep . '=' . $extra_params->{$ep};
					}

					my $url = $rm->{'manager'} . $path . '?' . $params;
      		$rm->{'ua'} = $rm->{'ua'}->max_response_size(0);
					$res = $rm->{'ua'}->get($url);# => { Accept => '*/*' } => 'Content!');

					if ($path eq '/file_open' || $path eq '/play') {
						my $data = $res->res->content->asset->slurp;
						return $data if $remote_uuid;
					}
					else {
						return $res->result->body if $remote_uuid;
					}
				}

				my $additions = eval { return decode_json $rm->{'additions'} } || [];

		#		push @{$additions}, { app => $app, uuid => $uuid, scope => 'single', initialization => &subs::rightNow() };
				my $jadditions = encode_json $additions;
		#		&subs::db_update('remote_machines', { additions => $jadditions }, { uuid => $rm->{'uuid'}, signatorial => $rm->{'signatorial'} });


			}
		}

	}
}


post '/manager/reset' => sub ($c) {
	my $content = &manager_reset($c);
	$c->render(json => $content );

};

sub manager_reset($c) {

	if (($c->param('account') eq 'gallery' && &subs::setting_grabber({ app => 'me', setting => 'gallery_appts' }) eq 'off' )) {
		return { 'cv' => 'inapplicable' };
	}
	my $timestamp = &timestamp_adjuster($c);

	my $app = &subs::unformat_name($c->param('app'));
#	&subs::cache_delete({ app => $app, context => 'template' });
	my $browser_tab_id = $c->param('browser_tab_id');
	my $locking_status = $c->param('lockingStatus');
	my $server_time = $c->param('server_time') || &subs::rightNow() || $timestamp;
	$c->param('server_time' => $server_time);
	my $type = $c->param('type');
#	($app,undef,$type) = &subs::typesetter($app);
	$type = $type || $c->param('type');
	my $init = &subs::setting_initializer($app,$timestamp);
	$app = $init->{'app'};
	$c->param('app' => $app);
	my $uuid = $c->param('uuid') || &subs::random_string_creator(40);
	$c->param('uuid' => $uuid);
	my $returner = { app => $app, timestamp => $timestamp, server_time => $server_time, init => $init, uuid => $uuid };
	my $source = $c->param('source');
	my $measure_is_open = $c->param('measure_is_open');
	my $usual_duration = $init->{'duration'};
	if ($locking_status eq 'on') {
		$c->param('duration', $usual_duration)
	}
	my $appt_header;
	unless (grep { $type eq $_ } qw/resume/) {
		&subs::subprocessor(sub {
		  Mojo::IOLoop->reset;
			&remote_relay_request($c, { dissemination => 'yes' });
		}, { name => 'reset remote relay' });
	}
	my $duration = &subs::time_abbrev_translator($c->param('duration'));

	$duration = &subs::time_abbrev_translator($usual_duration) unless $c->param('duration') =~ /[a-z0-9A-Z]/;
	$c->param('uuid' => $uuid);
	#&subs::setting_setter({ app => $app, setting => 'duration', value => $c->param('duration'), timestamp => $timestamp }) unless $usual_duration;

	my $unit = $c->param('unit');

	my $quantity = $c->param('quantity');
	if ($quantity =~ /[a-zA-Z]/) {
		my $gunit = $quantity;
		$gunit =~ s/[^a-zA-Z]//gi;
		$unit = $gunit if grep { $_ eq $gunit } keys %{$gb::measures};
		$quantity =~ s/[a-zA-Z]//gi;
	}

	my $manufacturer = $c->param('manufacturer');
	my $project = $c->param('project');
	my $camera = $c->param('camera') || 0;
	my $feed = $c->param('feed');
	my $notes = $c->param('notes');
	$notes =~ s/\$/\\\$/gi;
	my $digits = $c->param('digits');
	my $mirror = $c->param('mirror');
	my $file = $c->param('file');
	my $mute = $c->param('mute');
	my $words = $c->param('words');


	my $time_definition = &subs::rightNow();
	my $appointments;
	my $results = &subs::db_query("select max(timestamp) as file,timestamp,notes,app,duration,type,status,amount,unit,account from appointments where app=? and timestamp <=? and type != 'note' order by timestamp", $app,$time_definition);
	$appointments = $results->hashes;
	$results = &subs::db_query("select min(timestamp) as file,timestamp,notes,app,duration,type,status,amount,unit,account from appointments where app=? and timestamp >=? and type != 'note' order by timestamp", $app,$time_definition);
	push @{$appointments}, @{$results->hashes};
	if (scalar @{$appointments} == 0) { $type = "add" };
	my $pos = &subs::setting_grabber({ app => $app, setting => 'pos' } ) || 'idea';
	$notes = &subs::note_encrypter($c->session('suds'),$notes) if $notes;

	my ($status,$announced_time);

	my $warranty_holder = $timestamp;
	$warranty_holder = $server_time if $server_time > $timestamp;
	my $warranty = &subs::ago_calc(($c->param('warranty') || &subs::setting_grabber({ app => $app, setting => 'warranty' }) || '-10y'),$warranty_holder);
	$returner->{'warranty'} = $warranty;
	my $usual_schedule = &subs::setting_grabber({ app => $app, setting => 'schedule' });
	my $schedule = &schedule_maker($c,$c->param('schedule'),$timestamp);
	$schedule = &schedule_maker($c,$usual_schedule,$timestamp) unless $c->param('schedule');
	my $seen = 'yes';
	if ($timestamp > &subs::rightNow() + 1000) {
		$seen = undef;
	}

	if ($type eq 'start' || $type eq 'record') {
		my $jdata;
		if ($type eq 'record') {
			my $recording_type = &subs::setting_grabber({ app => $app, setting => 'record' });
			my $dat = { recorder => $recording_type };
			if ($recording_type eq 'video') {
				$seen = undef;
				$dat->{'camera'} = $camera;
			}
			elsif ($recording_type eq 'audio') {
				$seen = undef;
			}
			elsif ($recording_type eq 'screen') {
				$seen = undef;
			}
			elsif ($recording_type eq 'video_front') {
				$dat->{'camera'} = $camera;
			}
			elsif ($recording_type eq 'security') {
				&record_video({ app => $app, uuid => $uuid, timestamp => $timestamp }) if $seen eq 'yes';
			}
			else {
				&record_audio({ app => $app, uuid => $uuid, timestamp => $timestamp }) if $seen eq 'yes';
			}
			$jdata = encode_json $dat;
		}

		my $source_uuid;
		foreach my $qo ( qw/model option/ ) {
			my $mo = &subs::db_select($qo, undef, { name => $app })->hashes;
			foreach my $ao ( @{$mo} ) {
				my $began = &subs::db_query('select * from appointments where app=? and (type=? or type=?) and timestamp <= ? order by timestamp desc limit 1',$ao->{'app'},'record','start',$timestamp)->hashes;
				$source_uuid = $began->[0]->{'uuid'};
			}
		}

		my $stop_timestamp = $c->param('duration') =~ /[a-zA-Z0-9]/ ? $timestamp - ((abs $duration) * -1) : undef;
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			unit => $unit,
			quantity => $quantity,
			project => $project,
			type => $type,
			status => $status,
			duration => (abs $duration) * -1,
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			data => $jdata,
			'pos' => $pos,
			warranty => $warranty + (abs $duration),
			source => $source,
			uuid => $uuid,
			seen => $seen,
			source_uuid => $source_uuid,
			stop_timestamp => $stop_timestamp,
			browser_tab_id => $browser_tab_id
		});
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
		&subs::setting_setter({ app => $app, setting => 'toggle', value => 'on' }) if $seen eq 'yes';
		&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $app, 'state' => 'on', timestamp => $timestamp });
		my ($model,$options,$jmodel,$joptions) = &subs::usual_appointment_maker({
			app => $app,
			uuid => $uuid,
			timestamp => $timestamp,
			$duration => (abs $duration) * -1,
			type => $type
		},{
			project => $project
		});
		if (!$unit && $model->{'unit'}) {
			$unit = $model->{'unit'};
		}
		elsif ($init->{'unit'}) {
			$unit = $init->{'unit'};
		}
		if (!$quantity && $model->{'quantity'}) {
			$quantity = $model->{'quantity'};
		}
		elsif (!$quantity && $init->{'quantity'}) {
			$quantity = $init->{'quantity'};
		}
		if (!$manufacturer && $model->{'manufacturer'}) {
			$manufacturer = $model->{'manufacturer'};
		}
		elsif ($init->{'manufacturer'}) {
			$manufacturer = $init->{'manufacturer'};
		}
		&subs::db_update('appointments', { server_time => &subs::rightNow(), model => $jmodel, options => $joptions, unit => $unit, quantity => $quantity, manufacturer => $manufacturer }, { uuid => $uuid, app => $app });
		if ($stop_timestamp) {
			&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $app, 'state' => 'off', timestamp => $stop_timestamp });
		}

	}
	elsif ($type eq 'stop') {
		my $recording_type = &subs::setting_grabber({ app => $app, setting => 'record' });
		my $began = &subs::db_query('select * from appointments where app=? and (type=? or type=? or type = ? or type = ? or type = ?) and timestamp <= ? and stop_seen is null order by timestamp asc limit 1',
			$app,'record','start','video', 'audio', 'screen', $timestamp);
		my $old_appts = $began->hashes;

		foreach my $o ( @{$old_appts} ) {
		#	next;
			my $timestamp1 = $o->{'timestamp'};
			$uuid = $o->{'uuid'};
			$c->param('uuid' => $uuid);
			if ($o->{'type'} eq 'record') {
				my $data = eval { return decode_json $o->{'data'} } || {};
				if ($data->{'recorder'} eq 'security') {
					if ($seen eq 'yes') {
						&record_video_stop({ app => $app, timestamp => $timestamp1, uuid => $o->{'uuid'} }) if $o->{'uuid'};
						next;
					}
					else { $type = 'record'; };
				}
				elsif ($data->{'recorder'} eq 'system') {
					if ($seen eq 'yes') {
						&record_audio_stop({ app => $app, timestamp => $timestamp1, uuid => $o->{'uuid'} }) if $o->{'uuid'};
						next;
					}
					else { $type = 'record'; };
				}
				elsif ($seen eq 'yes') {
					&Websocket::send('music', { console => 'jpStop(\'' . $o->{'app'} . '\',\'' . $data->{'recorder'} . '\',\'' . $o->{'uuid'} . '\');' });
				}
			}
			unless ($c->param('duration')) {
				$duration = $timestamp1 - $timestamp;
				my $all_durations = &subs::db_query('select * from appointments where app=? and type=? order by server_time DESC LIMIT 40',$app,'stop')->hashes;
				my $total_durations = abs $duration;
				if ($o->{'end_notes'}) {
					my $n = &subs::note_decrypter($c->session('suds'), $o->{'end_notes'}, $o->{'ost'});
					$n .= "\n" . &subs::note_decrypter($c->session('suds'), $notes);
					$notes = &subs::note_encrypter($c->session('suds'), $n);
				}
				foreach my $ad ( @{$all_durations} ) {
					$total_durations += abs $ad->{'duration'};
				}
				my $new_duration = $total_durations / ( scalar @{$all_durations} + 1);

				&subs::setting_setter({ app => $app, setting => 'duration', value => &subs::duration_sayer($new_duration / 1000 ) });
			}
			else {
				$duration = (abs $duration) * -1;
				$timestamp = $timestamp1 - $duration;
			}
			if ($o->{'type'} eq 'start' || $o->{'type'} eq 'record') {
				$type = 'stop';
			}
			else {
				$type = $o->{'type'};
			}
			if ($seen eq 'yes') {

				&subs::setting_setter({ app => $app, setting => 'toggle', value => 'off' });
				&subs::db_update('appointments', {
					project => $project,
					type => $type,
					duration => $duration,
			#		timestamp => $timestamp,
					end_notes => $notes,
					server_time => $server_time,
					app => $app,
					'pos' => $pos,
					warranty => $warranty,
					source => $source,
					stop_seen => $timestamp <= &subs::rightNow() + 1000 ? 'yes' : undef,
					stop_timestamp => $timestamp,
				}, {
					app => $app,
					uuid => $o->{'uuid'}
				});
			}
			else {
				&subs::db_update('appointments', {
					project => $project,
					duration => $duration,
			#		timestamp => $timestamp,
					end_notes => $notes,
					server_time => $server_time,
					app => $app,
					'pos' => $pos,
					warranty => $warranty,
					source => $source,
					stop_seen => $timestamp <= &subs::rightNow() + 1000 ? 'yes' : undef,
					stop_timestamp => $timestamp >= &subs::rightNow() + 1000 ? $timestamp : undef,
				}, {
					app => $app,
					uuid => $o->{'uuid'}
				});
			}
			$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
			&subs::intelligent_automation_toggle({ appt_uuid => $o->{'uuid'}, app => $app, 'state' => 'off', timestamp => $timestamp });
			my $sources = &subs::db_select('appointments', undef, { source_uuid => $o->{'uuid'} })->hashes;
			my $options = eval { return decode_json $o->{'options'} } || [];
			my $model = eval { return decode_json $o->{'model'} } || {};
			push @{$options}, $model if $model->{'uuid'};
			my %so_seen;
			foreach my $so ( @{$sources} ) {
				next if $so_seen{ $so->{'uuid'} }++;
				push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
				if ( $so->{'type'} eq 'start' ) {
					my @current_option = grep { $_->{'name'} eq $so->{'app'} } @{$options};
					my $co = $current_option[0];
					my $dur = $so->{'timestamp'} - $timestamp;
					my $ts = $timestamp;
					if ($co->{'delay_stop'}) {
						my $t = &subs::time_abbrev_translator($co->{'delay_stop'});
						$ts = $ts + $t;
						$dur = $dur + $t;
					}
					my $so_data = { stop_timestamp => $ts, duration => $dur, server_time => $server_time };
					if ($ts <= &subs::rightNow()) {
						$so_data->{'type'} = $type;
						$so_data->{'stop_seen'} = 'yes';
					}
					&subs::db_update('appointments', $so_data, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
					&budget_runner($so->{'app'});

					&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'off', timestamp => $ts });
					&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
				}
			}

			&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $o->{'uuid'} .'\');'});
		}

	}
	elsif ($type eq 'cancel') {
		my $timestamp1 = &subs::db_select('appointments', ['uuid','timestamp'], { app => $app, type => 'start' })->hash;
		$uuid = $timestamp1->{'uuid'};
		$duration = $timestamp - $timestamp1->{'timestamp'};
		&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $app, 'state' => 'off', timestamp => $timestamp1->{'timestamp'} });
		&subs::db_update('appointments', {
			type => 'cancel',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			server_time => $server_time
		},
		{
			app => $app,
			uuid => $uuid,
		});
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			if ( $so->{'type'} eq 'start' ) {
				&subs::db_update('appointments', { type => $type, duration => $duration, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
				&budget_runner($so->{'app'});
				&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'off', timestamp => $so->{'timestamp'} });
				&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
			}
		}
	}

	elsif ($type =~ 'reset' || $type =~ 'usual') {
		unless ($c->param('duration')) {
			my $udur = &subs::db_query('select duration from appointments where app=? and type=? order by timestamp DESC LIMIT 20',$app,'stop')->hashes;
			my $ucount = scalar @{$udur};
			my $utotal = 0;
			if ($ucount > 1) {
				foreach my $u ( @{$udur} ) {
					$utotal += $u->{'duration'};
				}
				$duration = $utotal / $ucount;
			}
			else {
				my $sduration = eval { return &subs::db_select('settings', ['value'], {app => $app, setting => 'duration', device => $device })->hash->{value} };
				if ($sduration && $duration == undef) {
					$sduration = &subs::time_abbrev_translator($sduration);
					$duration = $sduration;
				}
			}
		}
		if ($duration < 0) {
			$duration = $duration * -1;
		}

		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			type => $type,
			status => 'usual',
			duration => $duration,
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });


		my ($model,$options,$jmodel,$joptions) = &subs::usual_appointment_maker({
			app => $app,
			uuid => $uuid,
			timestamp => $timestamp,
			$duration => (abs $duration),
			type => $type
		}, {
			project => $project
		});
		if (!$unit && $model->{'unit'}) {
			$unit = $model->{'unit'};
		}
		elsif ($init->{'unit'}) {
			$unit = $init->{'unit'};
		}
		if (!$quantity && $model->{'quantity'}) {
			$quantity = $model->{'quantity'} ;
		}
		elsif ($init->{'quantity'}) {
			$quantity = $init->{'quantity'};
		}
		if (!$manufacturer && $model->{'manufacturer'}) {
			$manufacturer = $model->{'manufacturer'};
		}
		elsif ($init->{'manufacturer'}) {
			$manufacturer = $init->{'manufacturer'};
		}
		&subs::db_update('appointments', { server_time => &subs::rightNow(), model => $jmodel, options => $joptions, unit => $unit, quantity => $quantity, manufacturer => $manufacturer }, { uuid => $uuid, app => $app });
	}
	elsif ($type =~ 'sms' && $device eq 'mobile') {
		my $data = {};
		$digits = &subs::setting_grabber({ app => $app, setting => 'phone' });
		($data->{'digits'},$data->{'message'}) = &sms_message_send($digits,$c->param('notes'));

		$data = &subs::note_encrypter($c->{'suds'}, encode_json $data);
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			unit => $unit,
			project => $project,
			type => 'sms',
			status => 'sms',
			duration => '500',
			data => $data,
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});

	}
	elsif ($type eq 'renew') {

		my $appt_db = &subs::db_query('select * from appointments where app = ?',$app);
		my $sames = $appt_db->hashes;
		my $app_warranty = &subs::ago_calc(&subs::setting_grabber({ app => $app, setting => 'warranty' }), $timestamp);
		foreach my $same (@{$sames}) {
			my $new_warranty = $app_warranty - $timestamp + $same->{'timestamp'};
			&subs::db_update('appointments', {
				warranty => $new_warranty,
				server_time => &subs::rightNow()
			},
			{
				app => $same->{'app'},
				uuid => $same->{'uuid'}
			});
			my $websockets = &subs::db_query('select * from websockets where windows like ? and server_time > ? and windows is not null order by timestamp DESC',
				'%app":"' . $app . '%', $server_time - 5000)->hashes;
			if (scalar @{$websockets} > 0) {
				&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $same->{'uuid'} .'\');'});
			}
		}
	}
	elsif ($type eq 'delay') {
		my $appt = &subs::db_select('appointments', undef, {app => $app, type => ['record','start'] }, { -desc => 'timestamp' })->hashes->[0];
		my $timestamp1 = $appt->{'timestamp'};
		$duration = $appt->{'duration'} ? $appt->{'duration'} : $timestamp - $appt->{'timestamp'};
		my $stop_timestamp = $c->param('duration') =~ /[a-z0-9A-Z]/ ? $timestamp + (abs &subs::time_abbrev_translator($c->param('duration') )) : $appt->{'stop_timestamp'} ? $timestamp + (abs $duration): undef;
		$uuid = $appt->{'uuid'};
		&subs::db_update('appointments', {
			unit => $unit,
			project => $project,
			type => 'start',
			status => 'start',
			timestamp => $timestamp,
			notes => $notes,
			server_time => $server_time,
			file => $file,
			duration => $duration,
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			seen => $seen,
			stop_timestamp => $stop_timestamp,
			stop_seen => $stop_timestamp && $stop_timestamp <= $server_time + 1000 ? 'yes' : undef
		}, {
			app => $app,
			uuid => $uuid
		});
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			if ( $so->{'type'} eq 'start' ) {
				&subs::db_update('appointments', { type => 'start', timestamp => $timestamp, duration => $duration, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
				&budget_runner($so->{'app'});
				&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
			}
		}
	}
	elsif ($type eq 'pause') {
		my $last = &subs::db_select('appointments', undef, {app => $app, type => 'start' })->hashes->[0];
		my $timestamp1 = $last->{'timestamp'};
		$uuid = $last->{'uuid'};
		$duration = $timestamp - $timestamp1;
		&subs::db_update('appointments', {
			unit => $unit,
			project => $project,
			type => 'pause',
			status => 'paused',
			duration => $duration,
			timestamp => $timestamp,
			end_notes => $notes,
			server_time => $server_time,
			file => $file,
			warranty => $warranty,
			source => $source,
			seen => $seen
		}, {
			app => $app,
			uuid => $uuid
		});
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			&subs::db_update('appointments', { type => 'pause', status => 'paused', timestamp => $timestamp, duration => $duration, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
			&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
		}
	}
	elsif ($type eq 'resume') {

		my $old = &subs::db_query('select * from appointments where app = ? and (type = ? or type = ?) order by timestamp DESC LIMIT 1', $app, 'stop','cancel')->hashes;
		$duration = $c->param('duration') =~ /0-9a-zA-Z/ ? (abs $c->param('duration') * -1) : $timestamp - $old->[0]->{'timestamp'};
		$uuid = $old->[0]->{'uuid'};
		&subs::intelligent_automation_toggle({ appt_uuid => $uuid, app => $old->[0]->{'app'}, 'state' => 'on', timestamp => $old->[0]->{'timestamp'} });
		&subs::db_update('appointments', {
				type => 'start',
				status => 'start',
				notes => $notes,
				unit => $unit,
				project => $project,
				server_time => $server_time,
				file => $file,
				'pos' => $pos,
				warranty => $warranty,
				source => $source,
				seen => $seen,
				server_time => $server_time,
				duration => ((abs $duration) * -1),
				stop_timestamp => $c->param('duration') =~ /[a-zA-Z0-9]/ ? $old->[0]->{'timestamp'} - ((abs &subs::time_abbrev_translator($c->param('duration'))) * -1) : undef,
				stop_seen => undef
			}, {
				app => $app,
				uuid => $old->[0]->{'uuid'}
			}
		);
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;

		my %so_seen;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
			if ( $so->{'type'} eq 'stop' || $so->{'type'} eq 'cancel' ) {
				&subs::db_update('appointments', { type => 'start', server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
				&budget_runner($so->{'app'});
				&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'on', timestamp => $so->{'timestamp'} });
				&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
			}
		}
	}
	elsif ($type eq 'add') {
		$project = eval { return &subs::db_select('settings', ['app'], { setting => 'pos', value => 'project' },{-desc => 'timestamp'})->hash->{app} } || 'project';
		my $counter = &subs::db_query('select count(*) from appointments where app=?', $app);
		my $count = $counter->hash->{'count(*)'};
		if ($count == 0 && 1 == 0) {
			&subs::db_insert('appointments', {
				app => $app,
				timestamp => $timestamp,
				unit => $unit,
				project => $project,
				type => 'config',
				status => $status,
				duration => $duration,
				start_notes => $notes,
				server_time => $server_time,
				file => $file,
				'pos' => $pos,
				warranty => $warranty,
				source => $source,
				uuid => $uuid,
				seen => $seen,
				browser_tab_id => $browser_tab_id
			});
			$returner->{'added'} = 'yes';
		}
	}
	elsif ($type eq 'camera') {
		my $jdata = encode_json { camera => $camera };

		my $data = {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			unit => $unit,
			type => 'image',
			data => $jdata,
			notes => $notes,
			server_time => $server_time,
			file => '[]',
			duration => '5000',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		};
		&subs::db_insert('appointments', $data);
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
		if ($seen eq 'yes') {
			my ($file,$ocr) = &take_picture($c,{ timestamp => $timestamp, camera => $camera, uuid => $uuid });
		}
	}
	elsif ($type eq 'scan') {
		my $scandata = {
			timestamp => $timestamp,
			feed => $feed,
			uuid => $uuid,
			app => $app,
			source => $source
		};
		my $jdata = encode_json $scandata;
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			unit => $unit,
			type => 'scan',
			start_notes => $notes,
			server_time => $server_time,
			file => '[]',
			data => $jdata,
			duration => '-10s',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});
		$appt_header = &subs::appt_header_printer({ app => $app, timestamp => $timestamp });
		if ($seen eq 'yes') {
			my $file = &scan($c, $scandata);
		}
	}
	elsif ($type eq 'telephone') {
		&subs::db_insert('appointments', {
			app => $app,
			timestamp => $timestamp,
			project => $project,
			unit => $unit,
			type => 'telephone',
			start_notes => $notes,
			server_time => $server_time,
			file => $file,
			duration => '5000',
			'pos' => $pos,
			warranty => $warranty,
			source => $source,
			uuid => $uuid,
			seen => $seen,
			browser_tab_id => $browser_tab_id
		});
		my $send_telephone = &send_telephone($app,$c->param('notes'));
	}
	else {
		my $already_running = 0;
		if ($type eq 'note') {
			my $began = &subs::db_query('select * from appointments where app=? and (type=? or type=?) and timestamp <= ? and timestamp < ? order by timestamp desc limit 1',$app,'record','start',$timestamp,&subs::rightNow());
			my $old_appts = $began->hashes;
			foreach my $o ( @{$old_appts} ) {
				my $n = &subs::note_decrypter($c->session('suds'), $o->{'notes'}, $o->{'ost'});
				$n .= "\n" if $n =~ /[a-zA-Z0-9.,]/gi;
				$n .= &subs::note_decrypter($c->session('suds'), $notes);
				$notes = &subs::note_encrypter($c->session('suds'), $n);
				$already_running = $o->{'uuid'};
			}
		}
		if ($type eq 'video' || $type eq 'audio' || $type eq 'screen') { $seen = undef; }
		my $stop_timestamp = $c->param('duration') =~ /[a-zA-Z0-9]/ ? $timestamp - ((abs $duration) * -1) : undef;

		if ($type eq 'command' || $type eq 'kill') {
			my $settings = &subs::settings_grabber({ app => $app });
			if ($type eq 'command') {
				&subs::run_command($app, $settings->{'command'});
			}
			elsif ($type eq 'kill') {
				&subs::run_command($app, $settings->{'kill'});
			}
		}

		if ($already_running eq 0) {
			my $db_data = {
				app => $app,
				timestamp => $timestamp,
				project => $project,
				unit => $unit,
				type => $type,
				start_notes => $notes,
				server_time => $server_time,
				file => $file,
				duration => '5000',
				'pos' => $pos,
				warranty => $warranty,
				source => $source,
				uuid => $uuid,
				seen => $seen,
				stop_timestamp => $stop_timestamp,
				browser_tab_id => $browser_tab_id
			};
			&subs::db_insert('appointments', $db_data);
		}
		else {
			&subs::db_update('appointments', { notes => $notes, server_time => &subs::rightNow() }, { app => $app, uuid => $already_running });
			$uuid = $already_running;
		}

	}
	undef @appointments;


	if ($measure_is_open eq 'true' && ($type eq 'start' || $type eq 'usual')) {
		&appt_measure_writer($c,{ app => $app, uuid => $uuid, timestamp => $timestamp });
	}
	&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});

	my $todays_date = localtime()->strftime('%A %B %d %Y');
	my $todays_time = localtime()->strftime('%I:%M%P');

#	$appts->{'__stash'}->{'header'} = 'no';
	my $commander;
#	$commander = &subs::run_command($app,$appts->{$app}->{'setting'}->{'record'}) if $appts->{$app}->{'setting'}->{'record'} && $type =~ /record/;
#	&Websocket::send('server', { app => $app, console => &subs::setting_grabber({ app => $app, setting => 'record' }), device => $device, timestamp => $timestamp }) unless $type eq 'stop';
#	&Websocket::send('server', { app => $app, console => &subs::setting_grabber({ app => $app, setting => 'kill' }), device => $device, timestamp => $timestamp }) unless $type eq 'stop';
#	&Websocket::send('server', { app => $app, console => &subs::setting_grabber({ app => $app, setting => 'command' }), device => $device, timestamp => $timestamp }) if $type eq 'command';
#	$commander = &subs::run_command($appts->{$app}->{'setting'}->{'command'}) if $appts->{$app}->{'setting'}->{'command'} && $type =~ /command/;
#	&subs::cache_delete({ app => $app, context => 'template' });

	my $cv = &centre_view_grabber({ c => $c, app => $app, timestamp => $timestamp, header => $appt_header, cached => 'no' });
	&budget_runner($app);
	&padlock_time_extender($c);
	$returner->{'cv'} = $cv;
	$returner->{'uuid'} = $uuid;
	unless ($c->param('account') && $c->param('account') eq 'gallery' && &subs::setting_grabber({ app => 'me', setting => 'gallery_appts' }) eq 'off' ) {
	#	&Websocket::send('tab', { app => $app, window => $cv, timestamp => $timestamp });
	}
	&subs::file_encrypter({ app => $app, suds => $c->session('suds') });
	return $returner;
}

post '/manager/configure/stop_all_appointments' => sub($c) {

	my $timestamp = $c->param('timestamp');

	my ($db,$database,$sql) = &subs::database_grabber();
	my $ap = &subs::db_query('select * from appointments where type = ? or type = ? and timestamp <= ?', 'record','start',$timestamp);
	my $appts = $ap->hashes;

	foreach my $a ( @{$appts}) {
		my $duration = $a->{'timestamp'} - $timestamp;
		my $sq = &subs::db_query('select app,setting,value from settings where app = ? and setting=? and value != ?',$a->{'app'},'duration','');
		my $sqsults = $sq->hashes;
		my $old_appts = &subs::db_query('select * from appointments where type=? and app = ? order by timestamp DESC LIMIT 20', 'stop', $a->{'app'})->hashes;
		if (scalar @{$old_appts} > 2) {
			my $toa = 0;
			foreach my $oa ( @{$old_appts} ) {
				$toa += abs $oa->{'duration'};
			}
			$duration = $toa / @{$old_appts};
		}
		elsif (scalar @{$sqsults} > 0) {
			$duration = &subs::time_abbrev_translator($sqsults->[-1]->{'value'});
			if ($duration && $duration > 0) { $duration = $duration * -1; }
		}
		&subs::db_update('appointments', {
			type => 'stop',
			duration => $duration,
			server_time => &subs::rightNow()
		},{
			app => $a->{'app'},
			uuid => $a->{'uuid'}
		});
	}

	$c->render(text => 'ok');
};

get '/manager/transaction/autocomplete' => sub($c) {
	my $attribute = $c->param('attribute');
	my $value = $c->param('value');
	my $app = $c->param('app');
	my $list;
	if ($attribute) {
		my $query = 'select distinct(app),' . $attribute . ' from appointments where app=? and (type=? or type=?) and ' . $attribute . ' like ? and ' . $attribute . ' != \'\' order by server_time desc limit 5';
		$list = &subs::db_query($query, $app, 'purchase','transaction', '%' . $value . '%')->hashes;
	}
	else {
		my $query = 'select distinct(app) from appointments where app like ? order by server_time desc limit 5';
		$list = &subs::db_query($query, '%' . $value . '%')->hashes;
	}
	foreach my $l ( @{$list} ) {
		$l->{'formatted'} = &subs::format_name($l->{$attribute});
		$l->{'unformatted'} = &subs::unformat_name($l->{$attribute});
	}


	$c->render('json' => $list);

};

get '/manager/transaction/autofill' => sub($c) {
	my $name = &subs::unformat_name($c->param('name'));
	my $app = &subs::unformat_name($c->param('app'));
	my $movement = $c->param('movement');
	my $raw_value = $c->param('value');
	my $value = &subs::unformat_name($c->param('value'));


	my $query = 'select ' . $name . ' from appointments where ' . $name . '=? and app=? and type=? and movement = ? order by timestamp DESC LIMIT 40';
	my $probs = &subs::db_query($query,$value, $app,'transaction',$movement)->hashes;



	my $returner = {};
	foreach my $prob ( @{$probs} ) {
		my $occurrences = 1;
		if ($returner->{$prob->{$name}}) {
			$occurrences = $returner->{$prob->{$name}}->{'occurrences'} + 1;
		}
		$returner->{$prob->{$name}} = {
			unformatted => $prob->{$name},
			formatted => &subs::format_name($prob->{$name}),
			occurrences => $occurrences
		};
	}
	my $probable = {};
	if ($name eq 'quantity') {
		if ($raw_value =~ /[a-zA-Z]/) {
			my $gunit = $raw_value;
			$gunit =~ s/[^a-zA-Z]//gi;
			$probable->{'unit'} = $gunit if grep { $_ eq $gunit } keys %{$gb::measures};

		}
	}

	foreach my $ret ( keys %{$returner} ) {
		if ( $returner->{$ret}->{'occurrences'} > $probable->{'occurrences'} ) {
			$probable = $returner->{$ret};
		}
	}

	if (!$probable->{'unformatted'}) {
		$probable->{'unformatted'} = &subs::unformat_name($raw_value);
	}

	if ($name eq 'item' || $name eq 'vendor' || $name eq 'manufacturer') {
		my $a = $probable->{'unformatted'};
		$a = $app unless $raw_value =~ /[a-zA-Z.,]/gi;
		my $appts = &log_reader({ app => $a, view => 'centre_view' });
		if ($appts->{$a}) {
			foreach my $convert ( qw/app_measures packaging/ ) {
				if (eval { $appts->{$a}->{'setting'}->{$convert} }) {
					$appts->{$a}->{'setting'}->{$convert} = eval { return decode_json $appts->{$a}->{'setting'}->{$convert} } || [];
				}
			}
			$appts->{$a}->{'setting'}->{'source_app'} = $app;
			$probable->{'settings'} = $appts->{$a}->{'setting'};

			foreach my $mo ( @{$appts->{$a}->{'model'}}, @{$appts->{$a}->{'option'}} ) {
				$mo->{'characteristics'} = eval { return decode_json $mo->{'characteristics'} } || [];
				if (my @oc = grep { $_->{'name'} eq 'option_category' } @{$mo->{'characteristics'}}) {
					$mo->{'option_category'} = $oc[0]->{'value'};
				}
				else {
					$mo->{'option_category'} = 'uncategorized';
				}
			}
			if (scalar @{$appts->{$a}->{'model'}} > 0) {
				$probable->{'models'} = $c->render_to_string(
					template => 'apps/transaction/models',
					settings => $appts->{$a}->{'setting'},
					models => $appts->{$a}->{'model'},
					l => $appts->{$a}->{'list'}->[0],
					source => 'transaction',
				);
			}
			if (scalar @{$appts->{$a}->{'option'}} > 0) {
				$probable->{'options'} = $c->render_to_string(
					template => 'apps/transaction/options',
					settings => $appts->{$a}->{'setting'},
					options => $appts->{$a}->{'option'},
					option_categories => $appts->{$a}->{'option_category'},
					l => $appts->{$a}->{'list'}->[0],
					source => 'transaction',
				);
			}
		}
		else {
			$probable = {};
		}
	}
	if ($probable->{'unformatted'}) {
		$probable->{'informations'} = [];
		if ($movement eq 'income') {
			my $invoices = &subs::db_query('select * from appointments where type=? and app = ? order by timestamp', 'invoice', $probable->{'unformatted'})->hashes;
			@{$invoices} = grep { $_->{'status'} ne 'completed' } @{$invoices};
			$probable->{'informations'} = $invoices;
		}
		elsif ($movement eq 'expense') {
			my $purchases = &subs::db_query('select * from appointments where type=? and app = ? order by timestamp', 'purchase', $probable->{'unformatted'})->hashes;
			@{$purchases} = grep { $_->{'status'} eq 'delivered' } @{$purchases};
			$probable->{'informations'} = $purchases;
		}
		if (grep { $name eq $_ } qw/amount tax aux total/ ) {
			if (&subs::price_formatter($value) ne &subs::price_formatter($probable->{'unformatted'})) {
				$probable = {};
			}
		}
	}



	$c->render(json => $probable);
};

get '/manager/transaction/information' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $returner = { autofillers => ['vendor','item', 'manufacturer'] };
	my $transaction = &subs::db_query('select * from appointments where uuid=?', $uuid)->hashes->[0];
	if ($transaction) {
		$transaction->{'data'} = eval { return decode_json $transaction->{'data'} };
		$transaction->{'data'}->{'vendor'} = $transaction->{'app'} || &subs::setting_grabber({ app => 'me', setting => 'store_name' }) unless $transaction->{'data'}->{'vendor'};

		foreach my $af ( @{$returner->{'autofillers'}} ) {
			$transaction->{'data'}->{'formatted_' . $af } = &subs::format_name($transaction->{'data'}->{$af});
		}
	}
	$returner->{'html'} = $c->render_to_string(
		template => 'apps/information',
		app => $transaction
	);
	$returner->{'transaction'} = $transaction;
	$c->render(json => $returner);
};

get '/manager/transaction/history_retriever' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');

	my $query = 'select * from appointments where data is not null and type=? and app=? and timestamp < ? order by timestamp desc limit 1';
	my $transactions = &subs::db_query($query, 'transaction', $app, $timestamp)->hashes->[0];
	unless ($transactions->{'app'}) {
		my $query = 'select * from appointments where data is not null and type=? and app=? and timestamp < ? order by timestamp desc limit 1';
		$transactions = &subs::db_query($query, 'transaction', $app, &subs::rightNow())->hashes->[0];
	}
	$c->render(json => $transactions);
};

post '/manager/transaction/status' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $appt_uuid = $c->param('appt_uuid');
	my $status = $c->param('status');
	my $app = $c->param('app');
	&subs::db_update('appointments', { status => $status }, { app => $app, uuid => $appt_uuid });

	$c->render('text' => 'ok');


};

post '/manager/transaction/record' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();

	my $app = &subs::unformat_name($c->param('app'));
	my $account = $c->param('account');
	my $project = $c->param('project');

	my $timestamp = &timestamp_adjuster($c);

	my $server_time = &subs::rightNow();
	my $duration = $c->param('duration') || 5000;
	my $notes = &subs::note_encrypter($c->session('suds'),$c->param('notes'));
	my $movement = $c->param('movement');
	my $transaction_information = $c->param('transaction_information');
	my $warranty = &subs::ago_calc($c->param('warranty') || '-7y' || &subs::setting_grabber({ app => $app, setting => 'warranty' }), $timestamp);

	my $uuid = &subs::random_string_creator(40);
	my $currency = $c->param('currency') || &subs::setting_grabber({ app => $app, setting => 'currency' });


	my $has_totes = $c->param('has_totes');
	my $has_tax = $c->param('has_tax');
	my $manufacturer = &subs::unformat_name($c->param('manufacturer'));
	my $vendor = &subs::unformat_name($c->param('vendor'));
	my $record_vendor = $c->param('record_vendor');
	my $unit = $c->param('unit');
	my $amount = $c->param('amount');
	my $tax = $c->param('tax');
	my $aux = $c->param('aux');
	my $aux_description = $c->param('aux_description');
	my $total = $c->param('total');
	my $item = &subs::unformat_name($c->param('item'));
	my $state = $c->param('state');
	my $quantity = $c->param('quantity');
	my $model = &subs::db_query('select * from model where uuid=?',$c->param('model'))->hashes->[0];
	my $transfer_amount = $c->param('transfer_amount');
	my $to_account = $c->param('to_account');
	my $jtransactions = $c->param('transactions');
	my $transactions = eval { return decode_json $c->param('transactions') } || {};



	if ($quantity =~ /G$/gi) {
		$quantity =~ s/G$//gi;
	}


	my $returner = { uuid => $uuid, app => $app, timestamp => $timestamp, navigation => 'once' };

	if ($movement eq 'income' || $movement eq 'expense') {
		my $write = {
			timestamp => $timestamp,
			app => &subs::unformat_name($app),
			notes => $notes,
			total => $transactions->{$movement}->{'totals'}->{'total'} || $total,
			amount => $transactions->{$movement}->{'totals'}->{'amount'} || $amount,
			tax => $transactions->{$movement}->{'totals'}->{'tax'} || $tax,
			aux => $transactions->{$movement}->{'totals'}->{'aux'} || $aux,
			type => 'transaction',
			aux_description => $aux_description,
			duration => $duration,
			account => $account,
			project => $project,
			warranty => $warranty,
			item => $item,
			model => $model->{'uuid'},
			manufacturer => $manufacturer,
			vendor => $vendor,
			quantity => $quantity,
			movement => $movement,
			'state' => $state,
			has_tax => $has_tax,
			has_totes => $has_totes,
			unit => $unit,
			uuid => $uuid,
			data => $jtransactions,
			currency => $currency
		};

		&appointment_writer($c,$write);
		if ($transaction_information && $transaction_information ne '' && $vendor) {
			my $inv = &subs::db_query('select * from appointments where app=? and uuid=?', $vendor, $transaction_information)->hashes->[0];
			if ($inv) {
				my $data = eval { return decode_json $inv->{'data'} };
				unless ($data->{'payments'}) {
					$data->{'payments'} = [];
				}
				push @{$data->{'payments'}}, { account => $account, uuid => &subs::random_string_creator(12), appt_uuid => $uuid, amount => $total, timestamp => $timestamp, server_time => &subs::rightNow(), };
				$data->{'numbers'}->{'balance'} = $data->{'numbers'}->{'balance'} - $total;
				$inv->{'data'} = encode_json $data;
				$inv->{'server_time'} = &subs::rightNow();
				if ($data->{'numbers'}->{'balance'} == 0) {
					$inv->{'status'} = 'completed';
				}
				&subs::db_update('appointments', $inv, { uuid => $inv->{'uuid'}, app => $inv->{'app'} });
				&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $vendor . '\',\'' . $inv->{'uuid'} .'\');'});
			}
		}
		if ($vendor && $record_vendor eq 'on') {
			my $init = &subs::settings_grabber({ app => $vendor });

			$init = &subs::setting_initializer($vendor . ' vendor',$timestamp) unless $init->{'pos'};
			$vendor = $init->{'app'};
			&appointment_writer($c, {
				timestamp => $timestamp,
				type => 'purchase',
				account => $account,
				project => $project,
				warranty => $warranty,
				duration => $duration,
				app => $vendor,
				manufacturer => $manufacturer,
				quantity => $quantity,
				unit => $unit,
				movement => $movement,
				item => $item,
				uuid => &subs::random_string_creator(20),
				total => $transactions->{$movement}->{'totals'}->{'total'} || $total,
				amount => $transactions->{$movement}->{'totals'}->{'amount'} || $amount,
				tax => $transactions->{$movement}->{'totals'}->{'tax'} || $tax,
				aux => $transactions->{$movement}->{'totals'}->{'aux'} || $aux,
				source_uuid => $uuid
			});
		}

		foreach my $t ( keys %{$transactions->{$movement}} ) {
			unless ($t eq 'totals') {
				my $tr = $transactions->{$movement}->{$t};
				if ($tr->{'manufacturer'} && $tr->{'record_manufacturer'} eq 'on') {
					my $init = &subs::setting_initializer($tr->{'manufacturer'} . ' manufacturer',$timestamp);
					$manufacturer = $init->{'app'};
					&appointment_writer($c, {
						timestamp => $timestamp,
						type => 'purchase',
						account => $account,
						project => $project,
						warranty => $warranty,
						duration => $duration,
						app => $manufacturer,
						manufacturer => $manufacturer,
						quantity => $tr->{'quantity'},
						unit => $tr->{'unit'},
						movement => $movement,
						item => $tr->{'item'},
						vendor => $vendor,
						uuid => &subs::random_string_creator(18),
						amount => $tr->{'amount'},
						tax => $tr->{'tax'},
						aux => $tr->{'aux'},
						total => $tr->{'total'},
						source_uuid => $uuid,
						currency => $currency
					});
				}
				if ($tr->{'item'} && $tr->{'record_item'} eq 'on') {


					my $item = $tr->{'item'};

					my @items = split ',', $item;
					foreach my $i ( @items ) {
						my $purchase = {
							timestamp => $timestamp,
							type => 'purchase',
							account => $account,
							project => $project,
							warranty => $warranty,
							duration => $duration,
							app => $i,
							amount => $tr->{'amount'} / scalar @items,
							tax => $tr->{'tax'} / scalar @items,
							aux => $tr->{'aux'} / scalar @items,
							total => $tr->{'total'} / scalar @items,
							vendor => $vendor,
							manufacturer => $tr->{'manufacturer'},
							uuid => $uuid . '-' . $t . '-' . scalar @items,
							has_tax => $tr->{'has_tax'},
							has_totes => $tr->{'has_totes'},
							'state' => $tr->{'state'} || $state,
							quantity => $tr->{'quantity'},
							unit => $tr->{'unit'},
							source_uuid => $uuid,
							currency => $currency
						};
						&appointment_writer($c, $purchase);
					}
				}
			}
		}

		my ($db,$database,$sql) = &subs::database_grabber();
		if ($model->{'uuid'}) {
			my $model_data = eval { return decode_json $model->{'inventory'} } || $gb::inventory_states;
			my $new_quantity = ($model->{'inventory'} || 0) + $quantity;
	#		&subs::db_query('update models set inventory=? where uuid=?', $new_quantity, $model->{'uuid'});
		}

		# move stock for the item(s) on this transaction: a sale (income) takes
		# stock out, a purchase (expense) puts it in. Only when we know the place.
		if ($item) {
			my $place = &subs::warehouse_place_for($app, $item);
			if ($place) {
				my $signed = ($movement eq 'income') ? -1 : 1;
				my $q = &subs::numeric_formatter($quantity) + 0;
				foreach my $i ( split ',', $item ) {
					next unless $i;
					&subs::warehouse_movement({
						item => $i,
						quantity => $q * $signed,
						unit => $unit,
						place => $place,
						model => $model->{'uuid'},
						account => $account,
						project => $project,
						warranty => $warranty,
						timestamp => $timestamp,
						app_uuid => $uuid,
						type => 'stock',
						reason => $movement,
						source => $app,
						source_uuid => $uuid
					});
				}
			}
		}
	}
	elsif ($movement eq 'transfer') {
		my $write1_uuid = &subs::random_string_creator(20);
		my $write2_uuid = &subs::random_string_creator(20);
		my $write1 = {
			app => $app,
			amount => $transfer_amount * -1,
			total => $transfer_amount * -1,
			type => 'transaction',
			movement => 'transfer',
			timestamp => $timestamp,
			server_time => &subs::rightNow(),
			account => $account,
			notes => $notes,
			uuid => $write1_uuid,
			warranty => $warranty,
			data => $jtransactions,
			source_uuid => $write2_uuid,
			currency => $currency
		};
		my $write2 = {
			app => $app,
			amount => $transfer_amount,
			total => $transfer_amount,
			type => 'transaction',
			movement => 'transfer',
			timestamp => $timestamp,
			server_time => &subs::rightNow(),
			account => $to_account,
			notes => $notes,
			uuid => $write2_uuid,
			warranty => $warranty,
			source_uuid => $write1_uuid,
			currency => $currency
		};
		&subs::db_insert('appointments', $write1);
		&subs::db_insert('appointments', $write2);
		# a transfer is two money moves, one out and one in; the ledger mirrors both
		&warehouse_money_mirror($write1);
		&warehouse_money_mirror($write2);
	}
	elsif ($movement eq 'inventory') {

		my $write = {
			timestamp => $timestamp,
			app => &subs::unformat_name($app),
			notes => $notes,
			duration => $duration,
			total => $total,
			amount => $amount,
			total => $amount,
			type => 'transaction',
			account => $account,
			project => $project,
			warranty => $warranty,
			item => $item,
			model => $model->{'uuid'},
			quantity => $quantity,
			movement => $movement,
			'state' => $state,
			unit => $unit,
			uuid => $uuid,
			data => $jtransactions,
			currency => $currency
		};
		&subs::db_insert('appointments', $write);
		my $wdata = {
			server_time => &subs::rightNow(),
			timestamp => $timestamp,
			item => &subs::unformat_name($app),
			# kind names the face; type stays 'transaction' so the budget's movement
			# filter (which reads type) keeps the anchor, exactly as the appointment did
			type => 'transaction',
			kind => 'inventory',
			movement => 'inventory',
			app => &subs::unformat_name($app),
			unit => &subs::setting_grabber({ app => $account, setting => 'currency' }),
			quantity => $amount,
			amount => $amount,
			total => $amount,
			uuid => &subs::random_string_creator(40),
			app_uuid => $uuid,
			account => &subs::unformat_name($app),
			project => $project,
			warranty => $warranty
		};
		&subs::db_insert('warehouse', $wdata);



	}
	undef @appointments;
	my $appts = &log_reader({ app => $app, view => 'centre_view' });

#	&appt_measure_writer($c,{ app => $app, uuid => $uuid, timestamp => $timestamp });

	my $header = &subs::appt_header_printer({ appts => $appts, app => $app, timestamp => $timestamp });
	my $content = $c->render_to_string(
		template => 'appointment_wrapper',
		appointments => [ $app ],
		appts => $appts,
		timestamp => $timestamp,
		device => $device,
		header => $header,
		from => 'transaction',
		config => &subs::config_reader(),
		measures => $gb::measures
	);

#	&subs::cache_delete({ app => $app, context => 'template' });
	my $cv = &centre_view_grabber({ c => $c, app => $app, timestamp => $timestamp, cached => 'no' });
#	&Websocket::send('tab', { app => $app, window => $cv, timestamp => $timestamp });
	&budget_runner($app);

	&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	$returner->{'cv'} = '';#&window_maker({ user_agent => $c->param('user_agent'), app => $app, contents => $content }, $timestamp);

	$c->render(json => $returner);
};

sub appt_measure_writer($c,$data) {

	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();

	my $measure = $data->{'measure'};
	my $value = $data->{'value'};
	my $remote_address = $data->{'remote_address'};
	my $setting_only = $c->param('setting_only');
	my $uuid = $data->{'uuid'};
	my $measure_uuid = md5_sum ($app . '-' . $timestamp) . '-' . md5_sum $timestamp . $app . $measure . $value . $uuid;
	my $settings = &subs::settings_grabber({ app => $app, settings => [ 'app_measures', 'duration', 'seen_measures' ] });
	my $app_measure = eval { return decode_json $settings->{'app_measures'} } || {};
	my %appt_measure = %{$app_measure};
	my $appt_measure = \%appt_measure;

	if ($measure) {

		if ($appt_measure->{$measure}->{'unit'} && ($appt_measure->{$measure}->{'type'} eq 'range' || $appt_measure->{$measure}->{'type'} eq 'number')) {
			if ($value =~ /([a-zA-Z])/gi) {
				my $uom = &subs::format_name($1);
				my $formula = $value . ' to ' . $appt_measure->{$measure}->{'unit'};
				my ($fo,$ev,$format);
				($fo,$ev,$uom,$format) = &formula_calculator($formula);
				$value = eval($ev);
				$value =~ s/[a-zA-Z]//gi;
			}
		}
		elsif ($appt_measure->{$measure}->{'type'} eq 'text') {
			$value = &subs::unformat_name($value);
			my $seen_measures = eval { return decode_json $settings->{'seen_measures'} } || [];
			unless ( grep { $_ eq $value } @{$seen_measures} ) {
				push @{$seen_measures}, $value;
				my $jmeas = encode_json $seen_measures;
				&subs::setting_setter({ app => $app, setting => 'seen_measures', value => $jmeas });
				$settings->{'seen_measures'} = $jmeas;
			}
		}
		if ($appt_measure->{$measure}->{'type'} eq 'range' || $appt_measure->{$measure}->{'type'} eq 'number') {
			$value =~ s/[^0-9.]//gi;
		}
		$app_measure = { $measure => $value, ts => $timestamp };

		$appt_measure->{$measure}->{'value'} = $value;

		my $ameasure = encode_json $appt_measure;
		&subs::setting_setter({ app => $app, setting => 'app_measures', value => $ameasure });
	}

	if ( scalar keys %{$app_measure} > 0 && $setting_only ne 'yes') {
		if (!$uuid) {
			my $ago_timestamp = &subs::ago_calc($settings->{'duration'}, $timestamp);
			my $after_timestamp = &subs::ago_calc('-5m', $timestamp);
			my $appt = &subs::db_query('select * from appointments where app=? and type=? and timestamp < ? and timestamp >=? order by timestamp desc limit 1', $app, 'measure',
				$after_timestamp, $ago_timestamp)->hashes->[0];
			if ($appt->{'uuid'} =~ /[A-Za-z0-9]/) {
				$uuid = $appt->{'uuid'};
			}
		}
		if ($uuid) {
			foreach my $am ( keys %{$app_measure} ) {
				$app_measure->{$am} = $appt_measure->{$am}->{'value'};
			}
			$app_measure->{'uuid'} = $measure_uuid;
			$app_measure->{'ts'} = $timestamp || &subs::rightNow();
			my $ca = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
			my $car = eval { return decode_json $ca->{'measures'} } || [];
			push @{$car}, $app_measure;
			my $jcar = encode_json $car;
			&subs::db_update('appointments', { measures => $jcar, server_time => &subs::rightNow() }, { uuid => $uuid, app => $app });
		}
		else {
			$app_measure->{'uuid'} = $measure_uuid;
			$app_measure->{'ts'} = &subs::rightNow();
			my $car = [];
			push @{$car}, $app_measure;
			my $jcar = encode_json $car;
			my $data = {
				app => $app,
				timestamp => $timestamp,
				type => 'measure',
				duration => 1000,
				measures => $jcar,
				uuid => $app_measure->{'uuid'}
			};
			my $appt = &appointment_writer($c,$data);
			$uuid = $appt->{'uuid'};
		}
		my $state = $app_measure->{$measure};
		if ($appt_measure->{$measure}->{'min'} && $appt_measure->{$measure}->{'max'}) {
			my $total = $appt_measure->{$measure}->{'max'} - $appt_measure->{$measure}->{'min'};
			my $state_total = $state - $appt_measure->{$measure}->{'min'};
			$state = $state_total / $total * 100;
		}

		if ($data->{'source'} eq 'embedded') {
			&Websocket::send('tab', { console => '$(\'.appointment[app="' . $app . '"]\').find(\'.app_measure[measure="' . $measure . '"]\').val(\'' . $app_measure->{$measure} . '\');' });
		}
		my $adata = { appt_uuid => $uuid, app => $app, type => $appt_measure->{$measure}->{'type'}, 'state' => $state, measurement => $app_measure->{$measure}, measure => $measure, timestamp => $timestamp, remote_address => $remote_address };
		&subs::intelligent_automation_toggle($adata);
		&appt_measure_action({ appt_uuid => $uuid, uuid => $app_measure->{'uuid'}, appt_measure => $appt_measure->{$measure}, value => $value, 'state' => $state, measure => $measure, timestamp => $timestamp });
		&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
		&Websocket::send('tab', { console => 'continent_record({\'uuid\':\'' . $uuid . '\', \'app\':\'' . $app .'\',\'purpose\':\'app\',\'timestamp\':\'' . $timestamp . '\',\'navigation\':"once" });' });
		&global_appt_measure_writer({
			app => $app,
			measure => $measure,
			value => $value
		});
	}
	return $uuid;
}

sub global_appt_measure_writer($data) {
	my $measures = eval { return decode_json &subs::setting_grabber({ app => 'measures', setting => 'measures' }) };
	foreach my $m ( keys %{$measures} ) {
		if ($measures->{$m}->{'app'} eq $data->{'app'}) {
			if ($measures->{$m}->{'app_measure'} eq $data->{'measure'}) {
				$measures->{$m}->{'pv'} = $data->{'value'};
				&Websocket::send('tab', { console => '$(\'.measures_pv[app="' . $data->{'app'} . '"][measure="' . $data->{'measure'} . '"]\').text(\'' . $data->{'value'} . '\');' });
			}
		}
	}
	my $jmeasures = encode_json $measures;
	&subs::setting_setter({ app => 'measures', setting => 'measures', value => $jmeasures });
}

sub appt_measure_action($data) {
	my $amcm = $data->{'appt_measure'}->{'cm'} || [];
	foreach my $cm ( @{$amcm} ) {
#		next unless $cm->{'match'} && $cm->{'action'};
		my $actable = 0;
		my $chk = $cm->{'match'};
		if ($cm->{'type'} eq 'match') {
			if ($data->{'state'} =~ /\Q$chk/gi) {
				$actable = 1;
			}
		}
		elsif ($cm->{'type'} eq '==') {
			if ($data->{'state'} == $chk) {
				$actable = 1;
			}
		}
		elsif ($cm->{'type'} eq '<') {
			if ($data->{'state'} < $chk) {
				$actable = 1;
			}
		}
		elsif ($cm->{'type'} eq '<=') {
			if ($data->{'state'} <= $chk) {
				$actable = 1;
			}
		}
		elsif ($cm->{'type'} eq '>') {
			if ($data->{'state'} > $chk) {
				$actable = 1;
			}
		}
		elsif ($cm->{'type'} eq '>=') {
			if ($data->{'state'} >= $chk) {
				$actable = 1;
			}
		}
		elsif ($cm->{'type'} eq 'eq') {
			if ($data->{'state'} eq $chk) {
				$actable = 1;
			}
		}
		my $tog = &subs::setting_grabber({ app => $cm->{'app'}, setting => 'toggle' });
		if ($actable == 1) {

			my $awdata = {
				app => $cm->{'app'},
				timestamp => $data->{'timestamp'},
				type => $cm->{'action'},
				source_uuid => $data->{'appt_uuid'},
				subtype => 'measure',
				uuid => $data->{'appt_uuid'} . '-' . $data->{'timestamp'} . '-' . md5_sum $cm->{'app'} . $data->{'timestamp'} . $cm->{'action'}
			};
			if ($tog eq 'off') {
				&subs::setting_setter({ app => $cm->{'app'}, setting => 'toggle', value => 'on' });
				&appointment_writer(undef, $awdata);
			}
		}
		else {
			if ($cm->{'action'} eq 'start' || $cm->{'action'} eq 'record') {
				my $awdata = {
					app => $cm->{'app'},
					type => 'stop',
					source_uuid => $data->{'appt_uuid'},
					subtype => 'measure',
				};
				if ($tog eq 'on') {
					&appointment_writer(undef, $awdata);
					&subs::setting_setter({ app => $cm->{'app'}, setting => 'toggle', value => 'off' });
				}
			}
		}
	}
}

post '/manager/app_measures' => sub ($c) {
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		&remote_relay_request($c, { dissemination => 'yes' });
	}, { name => 'app measures remote relay' });
	my $app = $c->param('app');
	my $measure = $c->param('measure');
	my $value = $c->param('value');
	my $server_time = &subs::rightNow();
	my $measures = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};
	my $setting_only = $c->param('setting_only');
	my $just_one = $c->param('just_one');
	my $timestamp = &timestamp_adjuster($c);
	unless ( eval { %{$measures->{$measure}} } ) {
		$measures->{$measure} = {};
	}

	$measures->{$measure}->{'value'} = $value;
#	if ($value == 0) { $value = "0"; }

	my $jmeasures = encode_json $measures;
	unless ($just_one) {
		&subs::setting_setter({ app => $app, setting => 'app_measures', value => $jmeasures });
	}

	my $running_appts = &subs::db_query('select uuid from appointments where (type = ? or type = ?) and app = ? and timestamp < ? ORDER BY timestamp LIMIT 1', 'record', 'start', $app, $server_time )->hashes;
	if (scalar @{$running_appts} > 0) {
		foreach my $ra ( @{$running_appts} ) {
			&appt_measure_writer($c,{ app => $app, uuid => $ra->{'uuid'}, measure => $measure, value => $value, timestamp => $timestamp });
			&Websocket::send('tab', { console => '$(\'.appointment[app="' . $app . '"]\').find(\'.app_measure[measure="' . $measure . '"]\').val(\'' . $value . '\');' }) if $setting_only ne 'yes';
		}
	}
	else {
		&appt_measure_writer($c, { app => $app, measure => $measure, value => $value, timestamp => $timestamp });
		&Websocket::send('tab', { console => '$(\'.appointment[app="' . $app . '"]\').find(\'.app_measure[measure="' . $measure . '"]\').val(\'' . $value . '\');' }) if $setting_only ne 'yes';
	}

	$c->render(json => { measures => $measures });
};

post '/manager/configure/app_measure_configuration_adder' => sub($c) {
	my $app = $c->param('app');

	my $amway = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};

	$amway->{'new_measure'} = {};

	my $jamway = encode_json $amway;
	&subs::setting_setter({ app => $app, setting => 'app_measures', value => $jamway });

	$amway->{'header'} = join ',', keys %{$amway};
	my $appts = &log_reader({ app => $app, view => 'appointment_display' });

	my $measures = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
	$appts->{$app}->{'setting'}->{'measures'} = join ',', keys %{$measures};
	$appts->{$app}->{'setting'}->{'app_measures'} = $measures;

	$amway->{'config'} = $c->render_to_string(
		template => 'configure/app_measures',
		settings => $appts->{$app}->{'setting'},
		a => $app,
		b => 'app_measures'
	);
	$amway->{'app_measure'} = $c->render_to_string(
		template => 'apps/app_measures',
		settings => $appts->{$app}->{'setting'},
		appts => $appts,
		a => $app
	);
	$c->render('json' => $amway);
};


post '/manager/configure/app_measure_configurator' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $measure = &subs::unformat_name($c->param('measure'));
	my $setting = &subs::unformat_name($c->param('setting'));
	my $value = $c->param('value');
	my $oldvalue = $c->param('oldvalue');
	my $amway = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};
	$amway->{$measure} = {} unless $amway->{$measure};

	if ($setting eq 'options') {
		my @value = split ',', $value;
		$value = \@value;
	}

	foreach my $k ( keys %{$amway} ) {
		unless ( $k =~ /[a-zA-Z0-9.]/gi ) {
			$amway->{$k} = undef;
		}
	}
	if ($setting eq 'measure' && $value =~ /[a-zA-Z0-9]/gi) {

		$value = &subs::unformat_name($value);
		my $changing = 0;
		my $appointments = &subs::db_query('select * from appointments where app=? and measures is not null', $app)->hashes;
		foreach my $apps ( @{$appointments} ) {
			my $j = $apps->{'measures'};
			my $app_changed = 0;
			my $meas = eval { return decode_json $j } || [];
			if (scalar @{$meas} > 0) {
				$changing = 1;
				foreach my $m ( @{$meas} ) {
					if ($m->{$oldvalue}) {
						$m->{$value} = $m->{$oldvalue};
						delete $m->{$oldvalue};
						$app_changed = 1;
					}

				}
				if ($app_changed == 1) {
					my $jam = encode_json $meas;
					&subs::db_update('appointments', { server_time => &subs::rightNow(), measures => $jam }, { uuid => $apps->{'uuid'}, app => $apps->{'app'} });
					&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $apps->{'uuid'} .'\');'});
				}
			}
		}
		if ($changing == 1) {
			$amway->{$value} = $amway->{$oldvalue};
			delete $amway->{$oldvalue};
		}
	}
	else {
		$amway->{$measure}->{$setting} = $value;
	}
	foreach my $k ( keys %{$amway} ) {
		unless ( $k =~ /[a-zA-Z0-9.]/gi ) {
			delete $amway->{$k};
		}
	}
	my $jamway = encode_json $amway;
	&subs::setting_setter({ app => $app, setting => 'app_measures', value => $jamway });

	$amway->{'header'} = join ',', keys %{$amway};
	my $appts = &log_reader({ app => $app, view => 'appointment_display' });

	my $measures = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
	$appts->{$app}->{'setting'}->{'measures'} = join ',', keys %{$measures};
	$appts->{$app}->{'setting'}->{'app_measures'} = $measures;

	$amway->{'config'} = $c->render_to_string(
		template => 'configure/app_measures',
		settings => $appts->{$app}->{'setting'},
		a => $app,
		appts => $appts,
		b => 'app_measures'
	);
	$amway->{'app_measure'} = $c->render_to_string(
		template => 'apps/app_measures',
		settings => $appts->{$app}->{'setting'},
		appts => $appts,
		a => $app
	);
	$c->render('json' => $amway);
};

post '/manager/configuration/app_measure_configuration_matcher' => sub($c) {
	my $app = $c->param('app');
	my $measure = $c->param('measure');
	my $uuid = $c->param('uuid') eq 'new' ? &subs::random_string_creator(22) : $c->param('uuid');
	my $setting = $c->param('setting');
	my $value = $c->param('value');

	my $measures = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};
	$measure = $measures->{$measure};

	my $cms = $measure->{'cm'} || [];
	my ($cm) = grep { $_->{'uuid'} eq $uuid } @{$cms};
	if ($setting eq 'app') { $value = &subs::unformat_name($value); }
	if ($cm->{'uuid'}) {
		$cm->{$setting} = $value;
	}
	else {
		$cm = { uuid => $uuid, $setting => $value };
		push @{$cms}, $cm;
	}
	$measure->{'cm'} = $cms;
	my $jmeasures = encode_json $measures;
	&subs::setting_setter({ app => $app, setting => 'app_measures', value => $jmeasures });


	$c->render(json => $cm);

};

post '/manager/app_measure_delete' => sub($c) {
	my $app = $c->param('app');
	my $app_uuid = $c->param('app_uuid');
	my $uuid = $c->param('uuid');
	my $appts = &subs::db_select('appointments', undef, { uuid => $app_uuid, app => $app })->hashes;

	my $am = eval { return decode_json $appts->[0]->{'measures'} } || [];
	@{$am} = grep { $_->{'uuid'} ne $uuid } @{$am};

	my $jam = encode_json $am;
	&subs::db_update('appointments', { measures => $jam, server_time => &subs::rightNow() }, { uuid => $app_uuid, app => $app });

	&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $app_uuid .'\');'});
	$c->render('text' => 'ok');
};

post '/manager/configure/packaging/save' => sub($c) {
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

};

post '/manager/configure/packaging/delete' => sub($c) {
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
};


get '/manager/transaction/movement' => sub($c) {
	my $movement = $c->param('movement');
	my $app = $c->param('app');
	&subs::setting_setter({ app => $app, setting => 't_movement', value => $movement });
	my $appts = &log_reader({ app => $app, view => 'centre_view' });
	my $informations = [];

	my $html = '<span class="purchase_details" uuid="' . &subs::random_string_creator(10) . '" app="' . $app . '" style=""><br>' .
		$c->render_to_string(
		template => 'apps/transaction/' . $movement,
		app => {},
		appts => $appts,
		a => $app,
	) . '</span>';
	$c->render(json => { html => $html, app => $app });
};


post '/manager/inventory/evaluate' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	# the picker's answer rides the request; the setting behind it is what the
	# nightly run will read
	my $period = $c->param('period');
	# the timeslot counts that used to be tallied here (a scan of every
	# appointment) had no reader left once the raw dump came off the page, so
	# they are gone
	# the numbers are rolled up; let the evaluation agent read them with the model,
	# and hand the page the headline and the chunks the text splits into so its
	# app names can be links
	my $evaluation_report = &subs::evaluation_agent($app || '__president', $period);
	my $returner = { ok => 'yes', app => $app, evaluation_report => $evaluation_report, pieces => &subs::evaluation_report_pieces($evaluation_report) };
	$c->render(json => $returner);
};

post '/manager/inventory/evaluate/nightly' => sub ($c) {
	# the setting remembers the wish, the schedule carries it out, so the control
	# cannot drift from the queue; the answer reports the cadence and schedule that
	# now exist, and the page paints that. checked is the old checkbox, read as
	# daily/off, so a stale control still works
	my $app = &subs::unformat_name($c->param('app')) || '__president';
	my $cadence = $c->param('cadence');
	$cadence = ($c->param('checked') ? 'daily' : 'off') unless defined $cadence && $cadence ne '';
	my $schedule = &subs::evaluation_cadence_apply($app, $cadence);
	$c->render(json => {
		ok => 'yes',
		app => $app,
		cadence => &subs::evaluation_cadence($app),
		next_run => $schedule ? $schedule->{'next_run'} : undef,
	});
};

get '/manager/inventory/information' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $scope = $c->param('scope');
	my $x = $c->param('x');
	my $y = $c->param('y');
	my $start_timestamp = $c->param('start_timestamp');
	my $end_timestamp = $c->param('end_timestamp');
	my $zone = $c->param('zone');
	my $returner = {
		scope => $scope,
		timestamp => $timestamp,
		app => $app
	};
	$returner->{'details'} = &inventory_details($c, &subs::settings_grabber({ app => $app }));

	$returner->{'html'} = $c->render_to_string(
		template => 'apps/inventory_info',
		scope => $scope,
		timestamp => $timestamp,
		app => $app,
		'x' => $x,
		'y' => $y,
		zone => $zone,
		start_timestamp => $start_timestamp,
		end_timestamp => $end_timestamp,
		details => $returner->{'details'}
	);

	$c->render(json => $returner);
};

# A quick, plain-language reading of one cell of the inventory - its value, the
# pace it is on if the app keeps a budget, how it sits against the recent
# periods, and what the activity was made of - written by the same model the
# evaluation uses. The panel asks for it after it has drawn, so a slow model
# only leaves the summary a moment late rather than holding the window shut.
get '/manager/inventory/summary' => sub($c) {
	my $returner = &inventory_cell_summary({
		app => &subs::unformat_name($c->param('app')),
		scope => $c->param('scope'),
		zone => $c->param('zone'),
		timestamp => $c->param('timestamp'),
		start => $c->param('start_timestamp'),
		end => $c->param('end_timestamp'),
	});
	$c->render(json => $returner);
};

sub inventory_cell_summary($data) {
	my $app = $data->{'app'};
	my $scope = &subs::timespan_widener($data->{'scope'} || '') || 'week';
	my $zone = $data->{'zone'} || 'this';
	my $settings = &subs::settings_grabber({ app => $app });
	my $display = $settings->{'s_display'} || 'occurences';
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my ($start, $end) = ($data->{'start'}, $data->{'end'});
	unless ($start && $end) {
		($start, $end) = &father_time({ scope => $scope, ts => $zone, lock => $settings->{'s_lock'}, timestamp => $timestamp });
	}
	my $appts = &subs::db_query('select * from appointments where (app = ? or model = ?) and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? order by timestamp', $app, $app, $start, $end)->hashes;
	my $value = &inventory_window_value($appts, $display, $settings);
	my $format = sub {
		my $n = shift;
		return '-' unless defined $n;
		return &subs::duration_sayer($n / 1000) if $display eq 'duration';
		return &subs::price_formatter($n) if $display eq 'total';
		return sprintf('%.1f', $n);
	};
	# the budget this cell is held against, and the pace when it is the period now
	# running - the same reading the inventory cell and its colour come from
	my $budget;
	if ($settings->{'budget'} && $settings->{'budget'} =~ /[0-9]/) {
		my $b = &budget_calculator({
			app => $app, budget => $settings->{'budget'}, circumstance => $display,
			value => $value, scope => $scope, ts => $zone, settings => $settings
		});
		if ($b->{'budgeted'} && ($b->{'circumstance'} || '') eq $display) {
			$budget = {
				budgeted => $b->{'formatted_budgeted'},
				status => $b->{'status'},
				($zone eq 'this' && defined $b->{'elapsed'} && $b->{'elapsed'} < 1 ? (
					on_track => $b->{'on_track'},
					progress_percent => $b->{'progress'},
					due_by_now => $b->{'formatted_on_target'},
					projected => $b->{'formatted_projected'},
				) : ()),
			};
		}
	}
	# the recent periods of the same clock, so the reading can say rising or falling
	my $trends = &subs::evaluation_period_trends($app, 8);
	# what the number was made of: the appointment types that ran in the window
	my $made = &subs::db_query('select type, count(*) as c from appointments where (app = ? or model = ?) and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? group by type order by c desc', $app, $app, $start, $end)->hashes;
	my @made_of = map { { type => ($_->{'type'} || 'record'), count => ($_->{'c'} + 0) } } @{$made}[0 .. ($#{$made} > 4 ? 4 : $#{$made})];
	my $briefing = {
		app => $app,
		scope => $scope,
		period => &subs::formatted_time($start) . ' to ' . &subs::formatted_time($end),
		period_is_current => ($zone eq 'this' ? 1 : 0),
		measure => $display,
		value => $format->($value),
		($budget ? (budget => $budget) : ()),
		($trends->{$scope} ? (recent_periods_counts => $trends->{$scope}) : ()),
		(scalar @made_of ? (made_of => \@made_of) : ()),
	};
	my $system = 'You summarise one period of one app\'s activity for someone glancing at a single statistic in JawnOS, a house that logs its life as timed appointments. A briefing follows: the app, the clock the period is on (scope: minute, hour, day, week, month or year), the period itself and whether it is the one now running (period_is_current), the measure the cell shows (measure) and its value, the budget if the app keeps one (budgeted, plus on_track, progress_percent, due_by_now and projected when the period is current), the recent counts of the same clock (recent_periods_counts, oldest first, the newest written count/percent so a part-run period is not read as a fall), and what the activity was made of (made_of: the appointment types that ran and how many). Write two to four short sentences, plain and specific, no headings, no bullets and no preamble: what the value is; whether it is on track for its budget, reading the pace when the period is current; how it sits against the recent periods (rising, falling, steady), naming the turn if there is one; and what most made up the number. Do not restate the labels or the raw figures as a list - say what they mean. Use only the numbers given.';
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'eval_assistant' });
	my ($text, $error);
	if ($model) {
		($text, $error) = &subs::evaluation_model_call($model, $system, encode_json($briefing));
	}
	else {
		$error = 'no evaluation model is chosen';
	}
	unless ($text) {
		# a plain fallback the panel can always show when the model is away
		$text = 'This ' . $scope . ' shows ' . $format->($value) . '.';
		if ($budget) {
			$text .= ' The budget is ' . $budget->{'budgeted'} . '.';
			$text .= ' On track: ' . $budget->{'on_track'} . ' (' . $budget->{'progress_percent'} . '% in; ' . $budget->{'due_by_now'} . ' due, projecting ' . $budget->{'projected'} . ').' if defined $budget->{'on_track'};
		}
		$text .= ' Recent periods, oldest first: ' . $trends->{$scope} . '.' if $trends->{$scope};
		$text .= ' Mostly ' . join(', ', map { $_->{'type'} . ' x' . $_->{'count'} } @made_of) . '.' if scalar @made_of;
	}
	return { summary => $text, error => $error, briefing => $briefing };
}

# the value one window shows for the inventory's chosen measure, the way the
# inventory buckets it (a running session read to now, a measure read off the
# appointment's own readings)
sub inventory_window_value($appts, $display, $settings) {
	my $value = 0;
	my $now = &subs::rightNow();
	foreach my $a ( @{$appts} ) {
		if ($display eq 'occurences') { $value += 1; }
		elsif ($display eq 'duration') {
			my $d = abs($a->{'duration'} || 0);
			$d = $now - $a->{'timestamp'} if ($a->{'type'} eq 'start' || $a->{'type'} eq 'record') && $a->{'timestamp'} && $a->{'timestamp'} < $now;
			$value += $d;
		}
		elsif ($display eq 'total') { $value += abs($a->{'total'} || 0); }
		else {
			my $measures = eval { decode_json $a->{'measures'} } || [];
			foreach my $m ( @{$measures} ) {
				$value += $m->{$display} if defined $m->{$display} && $m->{$display} =~ /[0-9]/;
			}
		}
	}
	return $value;
}

get '/manager/inventory/details' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $s_scroll = $c->param('s_scroll');
	if ($s_scroll != 0) {
		&subs::setting_setter({ app => $app, setting => 's_scroll', value => $s_scroll });
	}
	my $settings = &subs::settings_grabber({ app => $app });
	my $returner = &inventory_details($c, $settings);
	$c->render(json => $returner);
};

sub inventory_details($c,$settings) {
	my $app = $c->param('app');
	my $server_time = &subs::rightNow();
	my $timestamp = $c->param('timestamp');
	my $appts = [];
	if ($c->param('display')) {
		$settings->{'s_display'} = $c->param('display');
		$settings->{'s_movement'} = $c->param('movement');
		$settings->{'s_scope_count'} = $c->param('scope_count');
		$settings->{'s_visual'} = $c->param('visual');
		$settings->{'s_calc'} = $c->param('calc');
		$settings->{'s_lock'} = $c->param('lock');
	}
	# the canvas a walk happened on lends its unit to the page button: the fresh
	# gesture carries it on the request, the setting keeps it for the loads after
	my $page_scope = $c->param('page_scope') || $settings->{'s_page_scope'} || '';

	unless ($settings->{'s_display'}) {
		&subs::setting_setter({ app => $app, setting => 's_display', value => 'occurences'});
		$settings->{'s_display'} = 'occurences';
	}
	my $s_display = $settings->{'s_display'};
	$settings->{'s_movement'} = eval { decode_json $settings->{'s_movement'} } || ['all'];
	$appts = &subs::db_query('select * from appointments where app = ? or model = ? order by timestamp', $app, $app)->hashes;
	my $movements = [ 'all' ];
	my %movement_seen = ( all => 1 );
	foreach my $a ( @{$appts} ) {
		push @{$movements}, $a->{'type'} unless $movement_seen{$a->{'type'}}++;
	}
	push @{$movements}, 'start' unless $movement_seen{'start'};
	if ($settings->{'s_movement'} == undef || grep { $_ eq 'all' } @{$settings->{'s_movement'}} ) {
	}
	else {
		my $new_appts = [];
		foreach my $sm ( @{$settings->{'s_movement'}} ) {
			push @{$new_appts}, grep { $_->{'type'} eq $sm } @{$appts};
		}
		$appts = $new_appts;
	}
	my @display_options;
	foreach my $k ( keys %{$gb::budget_modes} ) {
		my $formatted_name = &subs::format_name($k);
		if ($k eq 'quantity') {
			$formatted_name = $formatted_name . ' (' . $settings->{'unit'} . ')';
		}
		my $bm = { name => $k, formatted_name => $formatted_name };
		push @display_options, $bm;

	}
	my $am = eval { return decode_json $settings->{'app_measures'} } || {};
	foreach my $ameas ( keys %{$am} ) {
		my $formatted_name = &subs::format_name($ameas);
		if ($am->{$ameas}->{'unit'}) {
			$formatted_name = $formatted_name . ' (' . $am->{$ameas}->{'unit'} . ')';
		}
		push @display_options, { name => $ameas, formatted_name => $formatted_name } unless grep { $_->{'name'} eq $ameas } @display_options;
	}
	# A measure remembers its own reading: steps is summed, weight averaged. The
	# app's s_calc is only the fallback for one that was never set, and while a
	# measure is displayed its own calc is the one in force - so the statistic, the
	# budget and the panel all agree without re-picking. measure_calc_json rides
	# out to the calc select, so the client knows which ones are measures.
	my %measure_calc;
	foreach my $ameas ( keys %{$am} ) {
		my $mc = &subs::setting_grabber({ app => $app, setting => 'measure_calc', subsetting => $ameas });
		$mc = $settings->{'s_calc'} unless (defined $mc && length $mc);
		$mc = 'sum' unless (defined $mc && length $mc);
		$measure_calc{$ameas} = $mc;
	}
	$settings->{'s_calc'} = $measure_calc{$s_display} if defined $measure_calc{$s_display};
	my $is_measure = defined $measure_calc{$s_display};
	my $measure_calc_json = encode_json(\%measure_calc);

	my @time_scopes;
	my @time_widths;
	my $scope_page = 0;
	my $scope_page_max = 24;

	my @time_lengths = qw/minute hour day week month year/;
	if ($settings->{'s_visual'} eq 'allocation') {
		@time_scopes = undef;
		for (my $n = 0; $n <= 366; $n++) {
			push @time_scopes, $n;
		}
		@time_lengths = qw/second minute hour mday month year wday yday isdst/;
		@time_widths = ( 60, 60, 24, 31, 12, 150, 7, 365, 2 );
	}
	else {
		# the page of periods the rows cover: now first, then the blocks before
		# it (or the ones past next) as a graph is scrolled sideways
		$scope_page = $settings->{'s_scope_page'} || 0;
		$scope_page = $scope_page_max if $scope_page > $scope_page_max;
		$scope_page = -$scope_page_max if $scope_page < -$scope_page_max;
		@time_scopes = &subs::time_scope_page({ count => $settings->{'s_scope_count'} || 30, page => $scope_page });
	}

	if ($c->param('scope')) {
		my $scope = &subs::unformat_name($c->param('scope'));
		my $return_n = 0;
		for ( my $n = 0; $n <= scalar @time_lengths; $n++ ) {
			if ( $time_lengths[$n] eq $scope ) { $return_n = $n - 1; }
			if ($c->param('zone')) {
				if ($return_n > 1) {
					my @timey_widths = ( 60, 24, 7, 30, 12, 10 );
					@time_scopes = ('this','last');
					push @time_widths, $timey_widths[$return_n];
					for (my $n = 2; $n <= $timey_widths[$return_n]; $n++) {
						push @time_scopes, $n . 'last';
					}

				}
			}
		}
		@time_lengths = grep { $_ eq $time_lengths[$return_n] } @time_lengths;
	}
	# when the app happens, as profiles for the "when" wheel: by the hour of the
	# day and by the day of the week, read off the appointments themselves
	my @hour_profile = (0) x 24;
	my @weekday_profile = (0) x 7;
	foreach my $a ( @{$appts} ) {
		next unless ($a->{'timestamp'} || '') =~ /[0-9]/;
		my @lt = localtime( ($a->{'timestamp'} + 0) / 1000 );
		$hour_profile[$lt[2]]++;
		$weekday_profile[$lt[6]]++;
	}
	my @revised_time_scopes = @time_scopes;
	my $returner = {
		longest => $appts->[0],
		shortest => $appts->[0],
		betweens => [],
		between_total => 0,
		between_average => 0,
		longest_between => {},
		shortest_between => {},
		first_seen => $appts->[0],
		'last_seen' => $appts->[0],
		first_recorded => {},
		last_recorded => {},
		average_duration => 0,
		total_duration => 0,
		total_occurences => 0,
		settings => $settings,
		scopes => \@time_scopes,
		time_lengths => \@time_lengths,
		time_widths => \@time_widths,
		timestamp => $timestamp,
		scope_page => $scope_page,
		scope_page_max => $scope_page_max,
		page_scope => $page_scope,
		app => $app,
		hour_profile => \@hour_profile,
		weekday_profile => \@weekday_profile,
		budget_status => {},
	};
	my $bmt = scalar grep { $_ eq $s_display } keys %{$gb::budget_modes};
	# duration_sayer re-parses and re-formats its argument on every call, but the
	# window loops ask for the same handful of values thousands of times
	my %duration_sayer_cache;
	my $duration_sayer = sub {
		my $value = shift;
		my $key = defined $value ? $value : '';
		return $duration_sayer_cache{$key} if exists $duration_sayer_cache{$key};
		return $duration_sayer_cache{$key} = &subs::duration_sayer($value);
	};
	# measures only feed the two custom-measure paths below, so the JSON decode can
	# be skipped entirely for the budget-mode displays
	my $measures_required = ($settings->{'s_visual'} eq 'allocation') || ($bmt == 0);

	if ( scalar @{$appts} > 0 ) {
		# the time windows only depend on the request timestamp, so they are computed
		# once here instead of calling father_time for every appointment
		my @time_windows;
		if ($settings->{'s_visual'} eq 'historical' || $settings->{'s_visual'} eq '') {
			foreach my $ts (@time_scopes) {
				foreach my $scope (@time_lengths) {
					my ($bt, $temp_timestamp) = &father_time({
						scope => $scope,
						ts => $ts,
						lock => $settings->{'s_lock'},
						timestamp => $timestamp
					});
					push @time_windows, [ $ts, $scope, $bt, $temp_timestamp ];
				}
			}
		}
		# constant time membership test for measures promoted to their own appointment
		my %appt_uuids;
		$appt_uuids{$_->{'uuid'}} = 1 for @{$appts};
		foreach my $a ( @{$appts} ) {
			if ($measures_required && $a->{'measures'} && !$a->{'measure_dejsonified'}) {
				$a->{'measures'} = eval { return decode_json $a->{'measures'} } || [];
				$a->{'measure_dejsonified'} = 1;
			}
			if (($a->{'type'} eq 'start' || $a->{'type'} eq 'record')) {
				if ($a->{'timestamp'} < $server_time) {
					$a->{'duration'} = $server_time - $a->{'timestamp'};
				}
				else {
					$a->{'duration'} = &subs::time_abbrev_translator($settings->{'duration'});
				}
			}
			$a->{'duration'} = abs $a->{'duration'};
			if (($s_display eq 'total') && ($a->{'total'} == 0 || $a->{'total'} == undef)) {
				next;
			}
			if ($settings->{'s_visual'} eq 'historical' || $settings->{'s_visual'} eq '') {
				foreach my $window (@time_windows) {
					# half open [bt, tt): an instant on an edge belongs to the window
					# it opens, so the windows never overlap and never leave a gap
					if ($a->{'timestamp'} >= $window->[2] && $a->{'timestamp'} < $window->[3]) {
						# only unpack the matching windows: unpacking all of them is most of
						# what this loop spends its time on
						my ($ts, $scope, $bt, $temp_timestamp) = @{$window};
						# ||= creates the bucket: a plain read of the chain would leave it undef
						my $bucket = $returner->{$ts}->{$scope} ||= {};
						if ($a->{'measures'} && $bmt == 0 ) {

							foreach my $measure ( @{$a->{'measures'}} ) {
								unless ($measure->{$s_display} || $measure->{$s_display} == 0) {
									last;
								}
								foreach my $mk ( grep { $_ ne 'uuid' } keys %{$measure} ) {

									if ($measure->{'ts'} && $measure->{'ts'} ne '') {
										$measure->{'timestamp'} = $measure->{'ts'};
										delete $measure->{'ts'};
									}
									# out once tt arrives, to match the appointment test above
									if (($measure->{'timestamp'} < $bt || $measure->{'timestamp'} >= $temp_timestamp) && $s_display eq $mk) {

										unless ($appt_uuids{$measure->{'uuid'}}) {
											my $new_measure = {
												app => $a->{'app'},
												timestamp => $measure->{'timestamp'} || $measure->{'ts'},
												type => 'measure',
												uuid => $measure->{'uuid'},
												measures => encode_json [ $measure ],
											};
											push @{$appts}, $new_measure;
											$appt_uuids{$new_measure->{'uuid'}} = 1;
										#	@{$a->{'measures'}} = grep { $_->{'uuid'} ne $measure->{'uuid'} } @{$a->{'measures'}};
											next;
										}
										$measure = undef;
									}
									else {
										if (($measure->{$mk} || $measure->{$mk} == 0) && $measure->{$s_display}  eq $measure->{$mk}) {

											$bucket->{$mk . '_occurences'} += 1;
											if ($settings->{'s_calc'} eq 'average' ) {
												$bucket->{'t_' . $mk} += $measure->{$mk};
												my $sprinter = "%.2f";
												if ($measure->{$mk} < 1 && $measure->{$mk} > -1) {
													$sprinter = "%.4f";
												}

												# a zero measure is an average like any other: the divisor
												# is how many it has seen, never the measure itself
												$bucket->{$mk} = sprintf($sprinter, $bucket->{'t_' . $mk} / $bucket->{$mk . '_occurences'});
												$bucket->{$mk} = 0 unless defined $bucket->{$mk};
											}
											elsif ($settings->{'s_calc'} eq 'high') {
												$bucket->{$mk} = $measure->{$mk} unless $bucket->{$mk};

												if ($measure->{$mk} > $bucket->{$mk}) {
													$bucket->{$mk} = $measure->{$mk};
												}
											}
											elsif ($settings->{'s_calc'} eq 'low') {
												$bucket->{$mk} = $measure->{$mk} unless $bucket->{$mk};
												if ($measure->{$mk} < $bucket->{$mk}) {
													$bucket->{$mk} = $measure->{$mk};
												}
											}
											else {
												$bucket->{$mk} += $measure->{$mk};# if $measure->{$mk} != undef;

											}
											$returner->{'total'}->{$scope}->{$mk} += 1;
										}
									}
								}
							}
						}
						elsif ($bmt > 0) {

							if ($s_display eq 'quantity') {
								if ($a->{'unit'} ne $settings->{'unit'}) {
									my $neg = 0;
									if ($a->{'quantity'} < 0) { $neg = 1; }
									$a->{'quantity'} = abs $a->{'quantity'};
									my ($formula,$evaluation,$uom,$format) = &formula_calculator($a->{'quantity'} . $a->{'unit'} . ' to ' . $settings->{'unit'});
									$a->{'quantity'} = $evaluation unless $evaluation == 0;
									$a->{'quantity'} = (abs $a->{'quantity'}) * -1 if $neg == 1;
									$a->{'unit'} = $settings->{'unit'} unless $evaluation == 0;
								}
							}

							if ($settings->{'s_calc'} eq 'average' ) {
								$bucket->{'t_' . $s_display} += $a->{$s_display};
								$bucket->{'c_' . $s_display} += 1;
								my $sprinter = "%.2f";
								if ($a->{$s_display} < 1 && $a->{$s_display} > -1) {
									$sprinter = "%.4f";
								}
								$bucket->{$s_display} = sprintf($sprinter, $bucket->{'t_' . $s_display} / $bucket->{'c_' . $s_display});
								if ($bucket->{$s_display} == 0) {
									$bucket->{$s_display} = 0;
								}
							}
							elsif ($settings->{'s_calc'} eq 'high') {
								$bucket->{$s_display} = 0 unless $bucket->{$s_display};
								if ($a->{$s_display} > $bucket->{$s_display}) {
									$bucket->{$s_display} = $a->{$s_display};
								}
							}
							elsif ($settings->{'s_calc'} eq 'low') {
								$bucket->{$s_display} = $a->{$s_display} unless $bucket->{$s_display};
								if ($a->{$s_display} < $bucket->{$s_display}) {
									$bucket->{$s_display} = $a->{$s_display};
								}
							}
							else {
								$bucket->{$s_display} += $a->{$s_display} unless $s_display eq 'occurences';
							}
						}
						$bucket->{'timestamp'} = $a->{'timestamp'};
						$bucket->{'occurences'} += 1;# unless $s_display eq 'occurences';
						$a->{'occurences'} = 1;

						$bucket->{'formatted_duration'} = $duration_sayer->((abs $bucket->{'duration'}) / 1000);
				#		$bucket->{'total'} += abs $a->{'total'} if $a->{'total'};
				#		$bucket->{'amount'} += abs $a->{'amount'} if $a->{'amount'};
						# the "Nnext" windows reach past this period from the request on,
						# so they hold what it and "next" hold again, and the per period
						# totals and average leave them out
						if ($ts !~ /^[0-9]+next/) {
							$returner->{'total'}->{$scope}->{$s_display} += abs $a->{$s_display};
							$returner->{'count'}->{$scope}->{$s_display} += 1;
							$returner->{'average'}->{$scope}->{$s_display} = sprintf("%.2f", $returner->{'total'}->{$scope}->{$s_display} / $returner->{'count'}->{$scope}->{$s_display});
						}
						# a measure reads its budget value from its own calc (sum or average),
						# not only when the display is summed; a base reading still wants sum
						if ($settings->{'budget'} && $bucket->{$s_display} != 0 && ($settings->{'s_calc'} eq 'sum' || $is_measure)) {
							unless ($returner->{'autocalc'}) {
								$returner->{'autocalc'} = &subs::cache_get({ app => $returner->{'app'}, context => 'autocalc', subcontext => $s_display });
							}
							my $budget = &budget_calculator({
								app => $returner->{'app'},
								budget => $settings->{'budget'},
								circumstance => $s_display,
								value => $bucket->{$s_display},
								scope => $scope,
								ts => $ts,
								appts => $appts,
								settings => $settings
							});

							if ($bucket->{$s_display} && $ts eq 'this' &&
								&subs::timespan_widener($budget->{'scope_name'}) eq &subs::timespan_widener($scope) && $budget->{'is_scope'} eq 'yes' &&
									$s_display eq $budget->{'circumstance'}) {

								$returner->{'cachable'} = $budget if $budget->{'colour'};
							}


							$bucket->{'budget'} = $budget;
							$returner->{'budgets'} = $budget->{'budgets'};
							$returner->{'budget_status'}->{$scope}->{$s_display}->{'expected'} += $budget->{'expected'};
							$returner->{'budget_status'}->{$scope}->{$s_display}->{'actual'} += $budget->{'actual'};

							$returner->{'budget_status'}->{$scope}->{$s_display} = &budget_status_maker($returner->{'budget_status'}->{$scope}->{$s_display});
						}

						if ($s_display eq 'occurences') {
							$returner->{'average'}->{$scope}->{$s_display} = sprintf("%.2f", $returner->{'total'}->{$scope}->{$s_display} / scalar grep { $_ !~ /^[0-9]+next/ } @time_scopes);
						}
						foreach my $d ( @display_options ) {
							my $name = $d->{'name'};
							my $value = $bucket->{$name};
							if ($value > $returner->{'highest'}->{$scope}->{$name}) {
								$returner->{'highest'}->{$scope}->{$name} = $value;
							}
							elsif ($returner->{'highest'}->{$scope}->{$name} == undef) {
								$returner->{'highest'}->{$scope}->{$name} = $value;
							}
							if ($value < $returner->{'lowest'}->{$scope}->{$name}) {
								$returner->{'lowest'}->{$scope}->{$name} = $value;
							}
							elsif ($returner->{'lowest'}->{$scope}->{$name} == undef) {
								$returner->{'lowest'}->{$scope}->{$name} = $value;
							}
							$bucket->{'start_timestamp'} = $bt;
							$bucket->{'end_timestamp'} = $temp_timestamp;

						}
					}
				}
			}
			elsif ($settings->{'s_visual'} eq 'allocation') {
				my @localtime = localtime($a->{'timestamp'} / 1000);
				if ($a->{'measures'}) {
					foreach my $measure ( @{$a->{'measures'}} ) {
						foreach my $mk ( keys %{$measure} ) {
							unless ($measure->{$s_display} || $measure->{$s_display} == 0) {
								last;
							}

							if (!$measure->{'uuid'}) {
								$measure->{'uuid'} = &subs::random_string_creator(15);
							}
							if ($measure->{'ts'} && $measure->{'ts'} ne '') {
								$measure->{'timestamp'} = $measure->{'ts'};
								delete $measure->{'ts'};
							}

							if ($s_display eq $mk) {
								unless ($appt_uuids{$measure->{'uuid'}}) {
									my $new_measure = {
										app => $a->{'app'},
										timestamp => $measure->{'timestamp'} || $measure->{'ts'},
										type => 'measure',
										uuid => $measure->{'uuid'} || &subs::random_string_creator(8),
										$mk => $measure->{$s_display},
										measures => encode_json [ $measure ],
									};
									push @{$appts}, $new_measure;
									$appt_uuids{$new_measure->{'uuid'}} = 1;
									undef $a;
								}
								$measure = undef;
							}
						}
					}
				}
				next unless $a->{'uuid'};
				for (my $n = 0; $n <= scalar @time_lengths; $n++) {
					if (($a->{$s_display} || $a->{$s_display} == 0) || ( $bmt > 0 )) {
						my $scope = $time_lengths[$n];
						my $ts = $localtime[$n];
						if ($scope eq 'month') { $ts += 1; }
						if ($scope eq 'year') { $ts += 1900; }
						my $bucket = $returner->{$ts}->{$scope} ||= {};
					#	if ($scope eq 'wday') { $ts += 1; }
						$bucket->{'occurences'} += 1;
						if ($settings->{'s_calc'} eq 'average' ) {
							$bucket->{'t_' . $s_display} += $a->{$s_display};
							$bucket->{$s_display} = sprintf("%.2f", $bucket->{'t_' . $s_display} / $bucket->{'occurences'});
							if ($bucket->{$s_display} == 0) {
								$bucket->{$s_display} = 0;
							}
						}
						elsif ($settings->{'s_calc'} eq 'high') {
							$bucket->{$s_display} = $a->{$s_display} unless $bucket->{$s_display};
							if ($a->{$s_display} > $bucket->{$s_display}) {
								$bucket->{$s_display} = $a->{$s_display};
							}
						}
						elsif ($settings->{'s_calc'} eq 'low') {
							$bucket->{$s_display} = $a->{$s_display} unless $bucket->{$s_display};
							if ($a->{$s_display} < $bucket->{$s_display}) {
								$bucket->{$s_display} = $a->{$s_display};
							}
						}
						else {
							$bucket->{$s_display} += $a->{$s_display};

						}
						$bucket->{'formatted_duration'} = $duration_sayer->((abs $bucket->{'duration'}) / 1000);
						$bucket->{'total'} += $a->{'total'};
						unless ($bmt > 0) {
							#$bucket->{$s_display} += $a->{$s_display};
						}

						foreach my $d ( @display_options ) {
							my $name = $d->{'name'};
							my $value = $bucket->{$name};
							if ($value > $returner->{'highest'}->{$scope}->{$name}) {
								$returner->{'highest'}->{$scope}->{$name} = $value;
							}
							elsif ($returner->{'highest'}->{$scope}->{$name} == undef) {
								$returner->{'highest'}->{$scope}->{$name} = $value;
							}
							if ($value < $returner->{'lowest'}->{$scope}->{$name}) {
								$returner->{'lowest'}->{$scope}->{$name} = $value;
							}
							elsif ($returner->{'lowest'}->{$scope}->{$name} == undef) {
								$returner->{'lowest'}->{$scope}->{$name} = $value;
							}
						}
					}
				}
			}
			if (abs $a->{'duration'} > abs $returner->{'longest'}->{'duration'}) {
				$returner->{'longest'} = $a;
			}
			if (abs $a->{'duration'} < abs $returner->{'shortest'}->{'duration'}) {
				$returner->{'shortest'} = $a;
			}
			my $between = $a->{'timestamp'} - $returner->{'last_seen'}->{'timestamp'};
			if ($between > $returner->{'longest_between'}->{'duration'}) {
				$returner->{'longest_between'} = clone $a;
				$returner->{'longest_between'}->{'duration'} = $between;
			}
			if ($between < $returner->{'shortest_between'}->{'duration'} || $returner->{'shortest_between'}->{'duration'} == undef) {
				$returner->{'shortest_between'} = clone $a;
				$returner->{'shortest_between'}->{'duration'} = $between;
			}
			push @{$returner->{'betweens'}}, $between;
			$returner->{'last_seen'} = $a;

			if ($a->{'server_time'} > $returner->{'last_recorded'}->{'server_time'}) {
				$returner->{'last_recorded'} = $a;
			}
			if ($a->{'server_time'} < $returner->{'first_recorded'}->{'server_time'} || $returner->{'first_recorded'}->{'server_time'} == undef) {
				$returner->{'first_recorded'} = $a;
			}
			$returner->{'total_duration'} += abs $a->{'duration'};
			$returner->{'total_occurences'} += 1;

		}
		$returner->{'average_duration'} = eval { $returner->{'total_duration'} / $returner->{'total_occurences'} } || undef;

		foreach my $betweens ( @{$returner->{'betweens'}} ) {
			$returner->{'between_total'} += $betweens;
		}
		$returner->{'between_average'} = eval { $returner->{'between_total'} / $returner->{'total_occurences'} } || undef;
	}
	# A row stays only if it holds something for what is on screen. A period that
	# reaches past now can catch a stray future-dated appointment and come back as
	# a bucket that carries no value for the chosen display - a note dated years
	# ahead lands in the year rows that reach it - and that empty row should not
	# take up space in the table or the graph.
	foreach my $ts ( @time_scopes ) {
		my $row = $returner->{$ts};
		my $holds = 0;
		if ($row) {
			foreach my $scope ( @time_lengths ) {
				next unless $row->{$scope} && ref $row->{$scope} eq 'HASH';
				if (defined $row->{$scope}->{$s_display}) { $holds = 1; last; }
			}
		}
		@revised_time_scopes = grep { $_ ne $ts } @revised_time_scopes unless $holds;
	}
	my @sb;
	foreach my $s ( @display_options ) {
		push @sb, $s->{'name'} unless grep { $_ eq $s->{'name'} } keys %{$gb::budget_modes};
	}
	my $jsb = encode_json \@sb;

	@time_scopes = @revised_time_scopes;
	push @time_scopes, qw/average total/;
	if ($returner->{'budgets'}->{$s_display}) {
		&subs::cache_set({ app => $returner->{'app'}, context => 'budget', subcontext => $returner->{'cachable'}->{'circumstance'} },$returner->{'cachable'});
	}
	&Websocket::send('tab', $returner->{'sendable'});
	&subs::appt_header_printer({ app => $returner->{'app'} });
	undef $returner->{'sendable'};
	undef $returner->{'cachable'};
	$returner->{'evaluation'} = &subs::cache_get({ app => $app, context => 'evaluation' });

	$returner->{'content'} = $c->render_to_string(
		template => 'apps/inventory',
		app => $app,
		returner => $returner,
		appts => $appts,
		settings => $settings,
		time_scopes => \@time_scopes,
		time_lengths => \@time_lengths,
		movements => $movements,
		display_options => \@display_options,
		measure_calc_json => $measure_calc_json,
		evaluation => $returner->{'evaluation'}
	);
	return $returner;
}

sub father_time($data) {
	my $start_time = &subs::rightNow();

	my $scope = $data->{'scope'};
	my $ts = $data->{'ts'};
	my $lock = $data->{'lock'} || 'off';
	my $timestamp = $data->{'timestamp'};
	my ($bt, $temp_timestamp);
	# how many periods an "Nnext" window spans, zero for the other ts values
	my $reach = 0;
	# a caller can ask for a window that many periods wide instead of one,
	# keeping its far edge (the budget's multiplier)
	my $periods = $data->{'periods'} || 1;

	# A window is only good for the timestamp it was built from: handing the
	# same one to a later request is what put January's month on screen just
	# after midnight on the first.
	if ($gb::father_time->{$scope}->{$ts}->{$lock}->{$periods}->{'timestamp'} == $timestamp &&
		$gb::father_time->{$scope}->{$ts}->{$lock}->{$periods}->{'st'} > $start_time - 10000) {
		$bt = $gb::father_time->{$scope}->{$ts}->{$lock}->{$periods}->{'bt'};
		$temp_timestamp = $gb::father_time->{$scope}->{$ts}->{$lock}->{$periods}->{'tt'};
		$gb::father_time->{$scope}->{$ts}->{$lock}->{$periods}->{'st'} = $start_time;
	}
	else {
		if ($ts eq 'this') {
			$temp_timestamp = $timestamp;
		}
		elsif ($ts =~ 'last') {
			$temp_timestamp = &subs::time_span($scope, $timestamp);
			if ($ts =~ /(^[0-9])/) {
				my $tas = $ts;
				$tas =~ s/last//gi;
				# the number itself: the words run out at forty, and the pages
				# of periods walk well past that
				$temp_timestamp = &subs::time_span($tas . $scope, $timestamp);
			}
		}
		elsif ($ts =~ 'next') {
			# the span this scope is worth: "next" is the span after this one,
			# "Nnext" is the next N spans counting this one, so 2next in week is
			# this week plus next week
			my $span_bt = &subs::time_span($scope, $timestamp);
			my $span = $timestamp - $span_bt;
			$temp_timestamp = $span + $timestamp;
			if ($ts =~ /(^[0-9])/) {
				my $tas = $ts;
				$tas =~ s/next//gi;
				$reach = $tas + 0;
				$temp_timestamp = $timestamp + $span * $reach;
			}
		}

		if ($lock eq 'on' && grep { &subs::timespan_widener($scope) =~ /\Q$_\E/i } qw/minute hour day week month year/) {
			# Locked windows are counted in whole periods off the one the request
			# is in: "last" is the period before this one, "2next" is this one and
			# the next, and the number in a scope such as "3day" widens them.  The
			# periods come off the calendar, since a day is not always 24 hours
			# long and millisecond steps drift across daylight saving.
			my $unit = lc $scope;
			$unit =~ s/[^a-zA-Z]//gi;
			my $multiplier = $scope;
			$multiplier =~ s/[^0-9.]//gi;
			$multiplier = 1 unless $multiplier;
			my $shift = 0;
			my $units = $multiplier;
			if ($ts =~ 'last') {
				$shift = -1;
				$shift = -$1 if $ts =~ /^(\d+)/;
			}
			elsif ($ts =~ 'next') {
				if ($ts =~ /^(\d+)/ && $1 > 1) { $units = $multiplier * $1 }
				else { $shift = 1 }
			}
			if ($periods > 1) {
				$shift -= ($periods - 1) * $units;
				$units *= $periods;
			}
			my $at = localtime($timestamp / 1000);
			my $period_start = sub {
				my $offset = shift;
				if ($unit eq 'minute') {
					return timelocal(0, $at->min, $at->hour, $at->mday, $at->mon - 1, $at->year) * 1000 + $offset * 60000;
				}
				if ($unit eq 'hour') {
					return timelocal(0, 0, $at->hour, $at->mday, $at->mon - 1, $at->year) * 1000 + $offset * 3600000;
				}
				if ($unit eq 'year') {
					return timelocal(0, 0, 0, 1, 0, $at->year + $offset) * 1000;
				}
				if ($unit eq 'month') {
					my $index = $at->year * 12 + ($at->mon - 1) + $offset;
					return timelocal(0, 0, 0, 1, $index % 12, int($index / 12)) * 1000;
				}
				if ($unit eq 'week') {
					# weeks start on Sunday, so step off the Sunday of this week
					my $sunday = timegm(0, 0, 0, $at->mday, $at->mon - 1, $at->year) - $at->strftime('%w') * 86400;
					my @date = gmtime($sunday + 7 * $offset * 86400);
					return timelocal(0, 0, 0, $date[3], $date[4], $date[5]) * 1000;
				}
				my @date = gmtime(timegm(0, 0, 0, $at->mday, $at->mon - 1, $at->year) + $offset * 86400);
				return timelocal(0, 0, 0, $date[3], $date[4], $date[5]) * 1000;
			};
			$bt = $period_start->($shift);
			# A window that names periods ahead counts from the request: the part
			# of this period already spent is behind the row and belongs to "this",
			# not to the rows past it.  The far edge stays the period the name
			# counts to, and the unlocked windows already start here.
			$bt = $timestamp if ($ts =~ /next/ && $bt < $timestamp);
			$temp_timestamp = $period_start->($shift + $units);
		}
		else {
			$bt = $reach > 1 ? $timestamp : &subs::time_span($scope, $temp_timestamp);
			$bt = $temp_timestamp - ($temp_timestamp - $bt) * $periods if $periods > 1;
		}
	}

	$gb::father_time->{$scope}->{$ts}->{$lock}->{$periods} = { bt => $bt, tt => $temp_timestamp, st => $start_time, timestamp => $timestamp };

	return ($bt,$temp_timestamp);
}


get '/manager/icons' => sub($c) {
	# the desktop's own buttons are rendered with whichever icon set was active at
	# the time, so when the set changes the browser asks what the new one calls
	# each of the paths it is already showing
	my $paths = eval { decode_json $c->param('paths') } || [];
	my %icons;
	foreach my $p ( @{$paths} ) {
		next unless defined $p && $p =~ m{^/};
		$icons{$p} = &subs::icon_for($p);
	}
	$c->render(json => { icons => \%icons });
};

post '/manager/configure/colour_update' => sub($c) {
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
	&Websocket::send('server', { console => 'if (typeof calculator === "function") { calculator(); }' }) if $updated;
	$c->render(json => { updated => $updated, device => $device });
};

get '/manager/configure/appointment_list' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $results = &subs::db_query("select distinct app from settings where setting=? and value=?",'visible','checked');
	my $appointments = $results->hashes;
	foreach my $a (@{$appointments}) {
		$a->{'app'} = &subs::unformat_name($a->{'app'});
		$a->{'formatted_name'} = &subs::format_name($a->{'app'});
	}
	$c->render(
		template => 'configure/appointment_lister',
		appts => $appointments,
		timestamp => &subs::rightNow()
	);
};

get '/manager/configure/appointment_display' => sub($c) {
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
		timestamp => &subs::rightNow()
	);
};

post '/manager/configure/permissions' => sub($c) {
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
	# On the phone the browser prompts are not the whole story: the termux-*
	# commands need Android runtime permissions too, so also raise the JawnOS API
	# grant-all screen, which owns them (it is exported for exactly this).
	if (&subs::device_setter() eq 'mobile') {
		system('/system/bin/am', 'start', '-n', 'com.termux.api/com.termux.api.JawnGrantAllActivity');
	}
	$c->render(json => { av_data => $av_data, constraints => $constraints });
};

get '/manager/configure' => sub($c) {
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
};


post '/manager/configure' => sub ($c) {

	my $app = $c->param('app');
#	&subs::cache_delete({ app => $app });
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $timestamp = $c->param('timestamp');
	my $source = $c->param('source');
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
	if (grep { $setting eq $_ } qw/ollama_key cloudflare_token openai_key anthropic_key xai_key google_key mistral_key groq_key openrouter_key deepseek_key/ ) {
		$log->info($value);
		$value = &subs::note_encrypter(&subs::suds_grabber(), $value);
		$log->info($value);
	}
	my $setting_data = { app => $app, setting => $setting, value => $value, timestamp => $timestamp, source => 'panel' };
	&subs::setting_setter($setting_data);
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

	&Websocket::send($app, { console => '$(\'.appointment[app="' . $app . '"]\').attr(\'' . $setting . '\', \'' . $value . '\');' });
	if ($source eq 'panel') {

		my $window = &centre_view_grabber({ c => $c, app => $c->param('app'), timestamp => $timestamp, cached => 'no' });
		$c->render(text => $window);

	}
	else {
		$c->render(
			template => 'configure/appointment_list',
			appts => $preferred_appts,
			abilities => $gb::abilities,
			timestamp => &subs::rightNow()
		);
	}
};



get '/manager/configure/system_list' => sub($c) {
	my $local_storage = eval { return decode_json $c->param('local_storage') } || {};
	my $settings = { };
	my ($db,$database,$sql) = &subs::database_grabber();
	foreach my $dt ( @gb::device_types ) {
		$settings->{$dt} = &subs::settings_grabber({ app => '__president', device => $dt });
	}
	my $stats = [];
	# list the tables from the metadata table instead of shelling out to the
	# sqlite3 binary on every load of the system settings page
	my $table_names = &subs::db_query("select name from sqlite_master where type = 'table' order by name")->hashes;
	foreach my $row ( @{$table_names} ) {
		my $d = $row->{'name'};
		my $results = &subs::db_query('select count(*) from ' . $d);
		push @{$stats}, { formatted_table => &subs::format_name($d), table => $d, count => $results->hash->{'count(*)'} };
	}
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
		settings => $settings,
		last_restart => $last_restart,
		device => $device
	);
};

post '/manager/configure/sys_setting' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $setting = &subs::unformat_name($c->param('setting'));
	my $value = $c->param('value');
	my $device = &subs::unformat_name($c->param('device'));
	my $set = &subs::setting_setter({ app => '__president', setting => $setting, value => $value, device => $device });
	$c->render(json => $set);
};

post '/manager/configure/system_monitor' => sub($c) {
	my $all_params = $c->req->query_params;
	my $data;
	for (my $n = 0; $n < scalar @{$all_params->{'pairs'}} - 1; $n++) {

		$data->{$all_params->{'pairs'}->[$n]} = $all_params->{'pairs'}->[$n + 1];
		$n++;
	}
	$c->render(json => {});
};

get '/manager/configure/utility_controller' => sub($c) {
	my $html = $c->render_to_string(
		template => 'configure/utility_controller',
	);

	$c->render(json => { html => $html });

};

post '/manager/configure/utility_controller/save' => sub($c) {
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
#		&remote_relay_request($c, { dissemination => 'yes' });
	}, { name => 'utility remote relay' });
	my $device = $c->param('device');
	my $control = $c->param('control');
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $real_device = &subs::device_setter();
	my $signatorial = &subs::signatorial_designer();
	my $controls = eval { return decode_json &subs::setting_grabber({ app => '__president', setting => 'utility_controller' }) } || {};
	if (scalar keys %{$controls} == 0) {
		foreach my $dt ( (&subs::signatorial_designer(), @gb::device_types ) ) {
			$controls->{$dt} = clone $gb::timeouts;
		}
	}
	if ($setting eq 'interval') {
		# the field shows a duration such as "2m"; a bare number is seconds, so
		# typing 120 cannot silently become 120 minutes
		$value = ($value =~ /^\s*-?\d+(\.\d+)?\s*$/)
			? ($value + 0)
			: &subs::time_abbrev_translator($value,$timestamp) / 1000;
	}

	# Write the row that was edited and stamp its own last_change. The runtime
	# reads only the signatorial key, and the old code always bumped the
	# signatorial's last_change even when a device-type row was what changed.
	$controls->{$device}->{$control}->{$setting} = $value;
	my $now = &subs::rightNow();
	$controls->{$device}->{'__settings'}->{'last_change'} = $now;
	$controls->{$device}->{'__settings'}->{$setting}->{'last_change'} = $now;
	# a stale page may still post a device-type row; on the machine that owns that
	# type, fold it onto the signatorial key the runtime reads
	if ($device ne $signatorial && $device eq $real_device) {
		$controls->{$signatorial}->{$control}->{$setting} = $value;
		$controls->{$signatorial}->{'__settings'}->{'last_change'} = $now;
		$controls->{$signatorial}->{'__settings'}->{$setting}->{'last_change'} = $now;
	}
	my $jcontrols = encode_json $controls;

	&subs::setting_setter({ app => '__president', setting => 'utility_controller', value => $jcontrols });
	my $html = $c->render_to_string(
		template => 'configure/utility_controller',
	);

	$c->render(json => { html => $html, controls => $controls });

};






get '/manager/configure/restore_list' => sub($c) {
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
};


post '/manager/configure/new_database' => sub($c) {
	my ($db,$database) = &subs::database_grabber();
	&subs::db_query('VACUUM');
	my $timestamp = $c->param('timestamp');
	$c->param('reason' => 'new_database');
	$c->render(text => $database) unless $c->param('credential');
	my $president = $c->param('president');
	$president = &subs::home($president);
	my $old_db = $database;
	my $download_location = &subs::home('~/.president');
	my $temp_folder = &subs::home($download_location . '/' . &subs::random_string_creator(10)) . '/';
	`mkdir -p $temp_folder` unless -e "$temp_folder";

	$database = $temp_folder . $president . '.db';
	my $enc_file = $temp_folder . $president . '.enc';
	my $secret = $c->param('credential');
	my $credential = $c->session('suds');
	my $misc_setting_list = &misc_setting_list();
	my $server_time = &subs::rightNow();
	`touch $database`;
	my $schema_file = $temp_folder . 'schema.sql';
	# the statistics tables are internal: replaying their CREATE is a parse
	# error, and ANALYZE builds them again where they are wanted
	`sqlite3 $old_db .schema | grep -v sqlite_stat > $schema_file`;
	my $command = `sqlite3 $database < $schema_file`;
	`shred -u $schema_file`;
	$sql = Mojo::SQLite->new('sqlite:' . $database);
	$db = $sql->db;
	$db->query('PRAGMA cache_size = -200000');
	$db->query('PRAGMA synchronous = NORMAL');
	$db->query('PRAGMA mmap_size=266435456');
	$db->query('PRAGMA temp_store=MEMORY');
	$db->query('PRAGMA busy_timeout = 5000;');
	my $secretive = &subs::encrypter($secret,$secret);
	my $warranty = &subs::ago_calc(&subs::setting_grabber({ app => 'me', setting => 'warranty' }) || '-10d', $timestamp);

	$db->insert('security', { level => 1, database => $database, timestamp => $timestamp, server_time => $server_time, credential => $secretive, uuid => &subs::random_string_creator(30) });
	foreach my $set ( qw/misc/ ) {
		my $settings = &subs::db_select('settings', undef, { app => $set })->hashes;
		foreach my $s ( @{$settings} ) {
			$db->insert('settings', $s);
		}
	}

	my $data = &qrcode_generator({
		timestamp => $timestamp + 1,
		app => '__president',
		name => 'citizen',
		privilege => 'citizen',
		project => 'personal',
		debriefer => '{}',
		nic => 'lo',
		suds => $secret,
		warranty => '-100y',
		db => $db,
		database => $database
	});
	$db->insert('tickets', $data);

	my $backup = `sqlite3 $database ".backup '$database.1.db'"`;
	my $encryption_standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' } ) || "aes-256-ctr";
	my $encrypt =	`openssl enc -e -k "$secret" -$encryption_standard -pbkdf2 -in $database.1.db -out $enc_file`;
	my $appendage = $universal_splitter . &subs::encrypter($secret,$encryption_standard);
	`echo "$appendage" >> $enc_file`;
#	my $devices = &subs::device_lister($timestamp);

#	&subs::backup_now($c);
	`shred -u $database`;
#	`shred -u $database.1.db`;
	`shred -u $database-shm`;
	`shred -u $database-wal`;
	my $new_enc_file = &subs::home($config->{'start_dir'}) . $president . '.enc';
	`mv -v $enc_file $new_enc_file`;
#	`rm -R $temp_folder`;
#	$database = $old_db;
	&subs::say_it('New Database ' . $c->param('president'));
	$c->render(text => $database);
};


post '/manager/configure/restore_now' => sub($c) {
	my $filename = $c->param('filename');
	my $path = $filename;
	$c->param('reason' => 'restore_database');
	my ($db) = &subs::database_grabber();
	my $credentials = &subs::db_select('security', ['level','credential'], {  });
	my $creds = $credentials->hashes;
	@{$creds} = grep { $_->{'level'} ne 'padlock' } @{$creds};
	@{$creds} = reverse @{$creds};
	my $disposition->{'status'} = 'fail';
	my $encryption_standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' } ) || "aes-256-ctr";
	foreach my $cred ( @{$creds} ) {
		my $cr = &subs::decrypter($c->session('suds'),$cred->{'credential'});
		if ($path =~ /enc$/gi) {
			$filename =~ s/.enc$//gi;
			my $t_database = $filename.'.db';
#			my $scrypt = `printf "$cr" | scrypt dec -P $path $t_database`;
			my $data = `tail $path`;
			my @split_data = split $universal_splitter, $data;
			$encryption_standard = &subs::decrypter($cr, $split_data[1]);
			my $scrypt = `openssl enc -d -k "$cr" -$encryption_standard -pbkdf2 -in $path -out $t_database`;
			if (-s $t_database > 5000) {
				&subs::backup_now($c);
				`shred -u $database`;
				`shred -u $database-shm`;
				`shred -u $database-wal`;
				$database = $t_database;
				$sql = Mojo::SQLite->new('sqlite:' . $database);
				my $db = $sql->db;

				my $secret = &subs::decrypter($cr,&subs::db_select('security', ['credential'], { level => 1 })->hash->{credential});
				if (secure_compare $cr, $secret) {
					$disposition->{'disposition'} = $database;
					$c->session('suds' => $secret);
					$c->session('database' => $database);
					$disposition->{'status'} = 'succeed';
					last;
				}
				else {
					$c->session('authentication' => 'rejected');
				}
			}
		}
	}

	$disposition = encode_json $disposition;
	$c->render(text => $disposition);
};



get '/manager/configure/database_vacuum' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $html = "You are about to clean up settings from the following orphaned apps<br><br>";

	my @unique_settings = &database_vacuum_bag();

	foreach my $us ( @unique_settings ) {
		$html .= '<input type="checkbox" checked="checked" app="' . $us . '" class="database_vacuum_checkbox">' . &subs::format_name($us) . "<br>";
	}

	$html .= '<img src="/images/decipherable/vacuum.png" id="database_vacuum_confirm" class="medium_thumb">';
	$html = "Your house is clean!" if scalar @unique_settings == 0;
	$html .= '<img src="/images/make believe/cancel_button.png" id="alert_cancel"  class="medium_thumb">';
	$c->render(json => { html => $html });
};

sub database_vacuum_bag() {
	my @protection = @gb::protected;
	push @protection, keys %{$gb::known_appts};
	my $settings = &subs::db_query('select * from settings where setting !=?', 'uuid')->hashes;

	foreach my $protect ( @protection ) {
		@{$settings} = grep { $_->{'app'} ne $protect } @{$settings};
	}
	my $appts = &subs::db_query('select distinct(app) from appointments')->hashes;
	my @unique_settings;
	foreach my $s ( @{$settings} ) {
		unless ( grep { $_->{'app'} eq $s->{'app'} } @{$appts} ) {
			push @unique_settings, $s->{'app'} unless grep { $_ eq $s->{'app'} } @unique_settings;
		}
	}
	return @unique_settings;
}

post '/manager/configure/database_vacuum_confirm' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $checkboxes = $c->param('checkboxes');
	$checkboxes = eval { return decode_json $checkboxes } || [];
	my $html = "You have cleaned:<br><br>";
	foreach my $us ( @{$checkboxes} ) {
		&subs::db_delete('settings', { app => $us });
		$html .= &subs::format_name($us) . "<br>";
	}

	$html .= '
		<img src="/images/make believe/cancel_button.png" id="alert_cancel"  class="medium_thumb">';
	$c->render(json => { html => $html });
};

get '/manager/configure/database_doctor' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $returner = { tables => [], auuid => &subs::random_string_creator(20) };
	my $tables = `sqlite3 $database .tables`;
	@{$returner->{'tables'}} = split ' ', $tables;


	$returner->{'html'} = '<h2>You are about to perform surgery on ' . $database . '</h2>
		<h4>This process is irreversible, unless you have backups or whatever!</h4>';
	foreach my $table ( @{$returner->{'tables'}} ) {
		my $counter = &subs::db_query('select count(*) from ' . $table);
		my $count = $counter->hash->{'count(*)'};
		$returner->{'count'}->{$table} = $count;
		my $existing = &subs::db_query('select * from ' . $table)->hashes;
		my $delta = ($count - scalar @{$existing});
		my $colour = 'black';
		my $repairable = [];
		if ($delta != 0) {
			$colour = 'red';
			#if ($existing->[-1]->{'app'}) {
				my $repairs = &subs::db_query('select distinct(app) from ' . $table)->hashes;
				if ($table eq 'settings') {
				#	push @{$repairs}, ({ app => 'me' }, { app => 'misc' }, { app => '__president' });
				}
				foreach my $a ( @{$repairs} ) {
					my $ok = &subs::db_select($table, undef, { app => $a->{'app'} })->hashes;
					push @{$repairable}, @{$ok};
			#	}
			}
		}


		$returner->{'html'} .= '<span style="color:' . $colour .';"><b><u style="font-size:20px;"> ' . $table . '</u> Count:</b> ' . $count . ' <b>Shows:</b> ' . scalar @{$existing} . ' <b>Delta:</b> ' . $delta;
		if (scalar @{$repairable} > 0) {
			$returner->{'html'} .= ' <b>Repair: </b>' . scalar @{$repairable};
		}
		$returner->{'html'} .= '</span><br>';
	}
	$returner->{'html'} .= '
		<img src="/images/jbuttons/doctor.png" id="database_doctor_confirm" class="medium_thumb">
		<img src="/images/make believe/cancel_button.png" id="alert_cancel"  class="medium_thumb">';
	$c->render(json => $returner);
};

post '/manager/configure/database_doctor_confirm' => sub($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $auuid = $c->param('auuid') || &subs::random_string_creator(20);

	my $returner = { tables => [], count => {} };
	my $html = '<h2>Now repairing ' . $database . '</h2><br><h4></h4><br><button id="alert_cancel">Hide</button>';
	&Websocket::send('server', { yellow => $html, uuid => $auuid });
	my $download_location = &subs::home('~/.president');
	my $temp_folder = &subs::home($download_location . '/' . &subs::random_string_creator(10));
	`mkdir -p $temp_folder` unless -e "$temp_folder";
	my $ndatabase = $temp_folder . '/' . &subs::random_string_creator(21) . '.db';
	my $tdatabase = $temp_folder . '/' . &subs::random_string_creator(20) . '.db';
	`touch $tdatabase`;
	`touch $ndatabase`;
	`sqlite3 $database .schema | grep -v sqlite_stat > $temp_folder/schema.sql`;
	my $backup = `sqlite3 $database ".backup '$tdatabase'"`;

	my $command = `sqlite3 $ndatabase < $temp_folder/schema.sql`;
	my $nsql = Mojo::SQLite->new('sqlite:' . $ndatabase);
	my $ndb = $nsql->db;
	my $tsql = Mojo::SQLite->new('sqlite:' . $tdatabase);
	my $tdb = $tsql->db;
	my $tables = `sqlite3 $ndatabase .tables`;
	@{$returner->{'tables'}} = split ' ', $tables;

	foreach my $table ( @{$returner->{'tables'}} ) {
		my $counter = $tdb->query('select count(*) from ' . $table);
		my $count = $counter->hash->{'count(*)'};
		$returner->{'count'}->{$table} = $count;

		my $existing = $tdb->query('select * from ' . $table)->hashes;
		if (scalar @{$existing} != $count) {
			my $html = '<h2>Now repairing ' . $count . ' ' . $table . '</h2><br><h4></h4><br><button id="alert_cancel">Hide</button>';
			&Websocket::send('server', { yellow => $html, uuid => $auuid });

			my $repairable = [];
			#if ($existing->[-1]->{'app'}) {
				my $repairs = $tdb->query('select distinct(app) from ' . $table)->hashes;
				foreach my $a ( @{$repairs} ) {
					my $ok = $tdb->select($table, undef, { app => $a->{'app'} })->hashes;
					foreach my $okay ( @{$ok} ) {
						my $check = $tdb->select($table, $okay)->hashes;
						if (scalar @{$check} == 0) {
							eval { $ndb->insert($table, $okay) };
						}
						else {

						}

					}
					push @{$repairable}, @{$ok};
				}
			#}

		}
		else {
			my $html = '<h2>Now inserting ' . $count . ' ' . $table . '</h2><br><h4></h4><br><button id="alert_cancel">Hide</button>';
			&Websocket::send('server', { yellow => $html, uuid => $auuid });
			foreach my $i ( @{$tdb->select($table, undef, {})->hashes} ) {
				$ndb->insert($table, $i);
			}
		}
	}
	$backup = `sqlite3 $ndatabase ".backup '$database'"`;
	`shred -u $temp_folder/schema.sql`;
	`shred -u $tdatabase`;
	`shred -u $ndatabase`;
	`rm -R $temp_folder`;
	$c->render(json => $returner);
};

get '/manager/configure/vacuum_app' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $html = '<h2>You are about to delete</h2><h1>' . &subs::format_name($app) . '</h1>
		<h4>This process is irreversible, unless you have backups or whatever!</h4>
		<img src="/images/decipherable/vacuum.png" id="vacuum_app_confirm" app="'. $app . '" class="medium_thumb">
		<img src="/images/make believe/cancel_button.png" id="alert_cancel"  class="medium_thumb">';

	$c->render(text => $html );
};

post '/manager/configure/vacuum_app_confirm' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	&subs::vacuum_app($app);
	&deletion_registration({ table => 'appointments', app => $app, scope => 'vacuum' });
	my $html = '<h1>' . &subs::format_name($app) . ' is gone forever!</h1>
	<h4>I hope you thought long and hard about it!</h4></button><button id="alert_cancel">Close</button>';
	$c->render(text => $html );
};


post '/manager/configure/merge_database' => sub($c) {

	my $filename = $c->param('filename');
	my $action = $c->param('action');
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		my $configuration = {
			file => $filename,
			signatorial => &subs::signatorial_designer(),
			misc_settings => &misc_setting_list()
		};
		my $disposition = &merge_database($c,$configuration);
		my $temporary_file = $disposition->{'temporary_file'};
		#`shred -u $temporary_file` if -e $temporary_file;
		#`shred -u $temporary_file-shm` if -e $temporary_file;
		#`shred -u $temporary_file-wal` if -e $temporary_file;
		$disposition = encode_json $disposition;
	}, { name => 'merge database' });
	my $disposition = { status => 'working' };
	$c->render(json => $disposition);
};

sub merge_database($c,$configuration) {
	&update_database($c);
	my $filename = $configuration->{'file'};
	my $remote_misc_settings = $configuration->{'misc_settings'};
	my $misc_settings = &misc_setting_list();
	my $device = &subs::device_setter();
	my $deletions = eval { return decode_json $configuration->{'remote'}->{'deletions'} } || [];

	my $rdel = &subs::db_select('remote_machines', [ 'deletions' ], {})->hashes;
	foreach my $rd ( @{$rdel} ) {
		my $all_deletions = eval { return decode_json $rd->{'deletions'} } || [];
		push @{$deletions}, @{$all_deletions};
	}


	my $port = $config->{'ssh_port'};
	my $auuid = &subs::random_string_creator(10);
	my $colour = $configuration->{'colour'};
	my $html = '<h3>Starting Merge ' . $filename . '</h3>';
	&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
	my ($db,$database) = &subs::database_grabber();
	my $disposition->{'status'} = 'fail';
	my $path = $filename;
	my $download_location = &subs::home('~/.president');
	my $temp_folder = &subs::home($download_location . '/' . &subs::random_string_creator(10));
	`mkdir -p $temp_folder` unless -e "$temp_folder";
	my $temporary_file = $temp_folder . '/tmpman.db';
	my $credentials = &subs::db_query('select level,credential from security where level != ? order by server_time DESC', 'padlock');
	my $creds = $credentials->hashes;
	my $signatorial = &subs::signatorial_designer();
	my $last_update_time = &subs::db_select('backups', undef, { recipient => $signatorial, signatorial => $configuration->{'signatorial'} })->hashes->[-1];
	$last_update_time = $last_update_time->{'server_time'} || 0;
	$last_update_time = $configuration->{'gimme'} if $configuration->{'gimme'};
	@{$creds} = grep { $_->{'level'} ne 'padlock' } @{$creds};
	@{$creds} = reverse @{$creds};
	my $encryption_standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' } ) || "aes-256-ctr";
	my @updateables;
	my @cache_bucket_updateables;
	my $suds = $c->session('suds') || &subs::suds_grabber();
	foreach my $cred ( @{$creds} ) {
		my $crud = &subs::decrypter($suds,$cred->{'credential'});
		my $html = '<h3>Testing Keys</h3>';

		&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
		if ($path =~ /enc$/gi) {
			my $data = `tail $path`;

			my @split_data = split $universal_splitter, $data;

			next unless $data =~ /\Q$universal_splitter/gi;

			$encryption_standard = &subs::decrypter($crud, $split_data[1]);
			`openssl enc -d -k "$crud" -$encryption_standard -pbkdf2 -in $path -out $temporary_file -nopad`;

			my $tsql = Mojo::SQLite->new('sqlite:' . $temporary_file);
			if (-s $temporary_file > 5000 &&  eval { $tsql->db } && $tsql->dsn !~ /:$/) {
				my $tdb = $tsql->db;

				my $backups = &subs::db_query('select * from backups order by server_time DESC' )->hashes;

				my $start_server_time = 0;
				if ( scalar @{$backups} > 1 ) {
					$start_server_time = $backups->[1]->{'server_time'};
				}

				my $html = '<h3>Now merging</h3>';
				&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
				$disposition->{'temporary_file'} = $temporary_file;
				my $stats = [];
				my $tables = `sqlite3 $temporary_file .tables`;

				my @u = sort split ' ', $tables;

				my $count = 0;
				my $universal_settings = {};
				foreach my $q ( @u ) {
					next if grep { $q eq $_ } @{$gb::forbidden->{'tables'}};
					my $query;
					if ($configuration->{'remote'}->{'manager'} ) {
						$query = $tdb->query('select * from ' . $q );#. ' where server_time >= ?', $last_update_time);
					}
					else {
						$query = $tdb->query('select * from ' . $q);
					}
					my $results = $query->hashes;
					my $results_size = scalar @{$results};
					if ($results_size > 0) {
						my @resulters;
						#&subs::say_it('Now merging ' . $results . ' ' .$q);
						my $progress = $count / scalar @u * 100;
						my $html = '<h3>Now merging ' . scalar @{$results} . ' ' . $q . '</h3><br>';
						&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
						my $percentage = 0;
						my $last_percent = 0;
						my $last_alert = &subs::rightNow();
						my $start_time = $last_alert;
						for (my $n = 0; $n <= $results_size; $n++ ) {
							my $r = $results->[$n];
							my @resulters = @{&subs::db_select($q, undef, { uuid => $r->{'uuid'} })->hashes};
							my $h = $resulters[0];
							$percentage = sprintf("%.2f", $n / $results_size * 100);
							if ($r->{'timestamp'}) {
								if ($percentage >= $last_percent && $results_size > 1 && &subs::rightNow() >= ($last_alert + 250)) {
									my $speed = abs sprintf("%.2f", $n / ($start_time - &subs::rightNow()) * 1000);
									my $remaining = &subs::duration_sayer(((&subs::rightNow() - $start_time) / $percentage) * (100 - $percentage) / 1000);
									my $html = '<b style="font-size:20px">' . $n . ' / ' . scalar @{$results} . ' ' . &subs::format_name($q) . ' ' . $percentage . '% @ ' . $speed . '/sec ' . $remaining . '</b><br>' .
										'<progress style="width:70%;height:60px;" value="' . $n . '" max="' . $results_size . '"></progress>';
									$last_percent = $percentage;
									$last_alert = &subs::rightNow();
									&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
								}
								if ($q eq 'websites') {
									&web_history_deleter($r->{'app'});
								}
								if ($q eq 'continent') {
									if ($r->{'type'} eq 'temporary' && $r->{'app'} eq '__president') {
										my $continents = &subs::db_query('select * from continent where app = ? and type = ? and signatorial = ? and server_time > ?', $r->{'app'}, $r->{'type'}, $r->{'signatorial'}, $r->{'server_time'})->hashes;
										if (scalar @{$continents} > 0) {
											next;
										}
										else {
											&subs::db_delete('continent', { app => $r->{'app'}, type => $r->{'type'}, signatorial => $r->{'signatorial'} });
										}
									}
								}
								if ($q eq 'settings') {
									# The utility controller keeps every machine's jobs in one blob keyed
									# by that machine's signatorial. The generic whole-row replace below
									# would let whichever peer synced last win outright, wiping the other
									# machines' keys (their runtimes then reseed to the built-in
									# defaults - the "jobs all turned off" that started this). Merge the
									# blob per key instead: union the keys, and for a key both sides
									# hold keep the one whose __settings.last_change is newer (ours is
									# always authoritative for our own signatorial).
									if (($r->{'setting'} || '') eq 'utility_controller' && ($r->{'app'} || '') eq '__president') {
										my $sig = &subs::signatorial_designer();
										my %device_key = map { $_ => 1 } @gb::device_types;
										my $local = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'utility_controller', benign => 1 }) } || {};
										my $theirs = eval { decode_json $r->{'value'} } || {};
										my $merged = {};
										foreach my $k ( keys %{$local} ) { $merged->{$k} = $local->{$k}; }
										foreach my $k ( keys %{$theirs} ) {
											if (!$merged->{$k}) { $merged->{$k} = $theirs->{$k}; next; }
											next if $k eq $sig || $device_key{$k};
											my $la = $merged->{$k}->{'__settings'}->{'last_change'} || 0;
											my $lb = $theirs->{$k}->{'__settings'}->{'last_change'} || 0;
											$merged->{$k} = $theirs->{$k} if $lb > $la;
										}
										my $jmerged = encode_json $merged;
										my $jcur = encode_json $local;
										if ($jmerged ne $jcur) {
											&subs::setting_setter({ app => '__president', setting => 'utility_controller', value => $jmerged, server_time => &subs::rightNow() });
										}
										next;
									}
									$universal_settings->{$r->{'app'}} = &subs::settings_grabber({ app => $r->{'app'}, device => $device, benign => 1 }) unless $universal_settings->{$r->{'app'}};
									my $protected = 0;
									foreach my $pr ( @gb::protected ) {
										if ($r->{'app'} eq $pr) {
											$protected = 1;
										}
									}
									#next if $protected == 1;
									unless ($universal_settings->{$r->{'app'}}->{'unique'} eq 'checked' || $protected == 1) {
										push @cache_bucket_updateables, $r->{'app'} unless grep { $_ eq $r->{'app'} } @cache_bucket_updateables;
										my $time_check = $r->{'subsetting'} ? &subs::db_query('select app,setting,value from settings where app=? and setting=? and subsetting = ? and server_time > ?',
												$r->{'app'}, $r->{'setting'}, $r->{'subsetting'}, $r->{'server_time'})->hashes :
											&subs::db_query('select app,setting,value from settings where app=? and setting=? and server_time > ?',
												$r->{'app'}, $r->{'setting'}, $r->{'server_time'})->hashes;
										if (scalar @{$time_check} == 0) {
											eval {
												&subs::setting_setter({
													app => $r->{'app'},
													setting => $r->{'setting'},
													value => $r->{'value'},
													server_time => $r->{'server_time'},
													uuid => &subs::random_string_creator(20),
													device => $device,
													subsetting => $r->{'subsetting'}
												});
											};
										}
										$universal_settings->{$r->{'app'}} = &subs::settings_grabber({ app => $r->{'app'}, device => $device });
										next;
									}
								#	push @cache_bucket_updateables, $r->{'app'} unless grep { $_ eq $r->{'app'} } @cache_bucket_updateables;
								#	&subs::setting_setter($r);
									next;
								}
								if ($q eq 'security') {
									if ($r->{'level'} == 1) {
										my $sec_uuid = &subs::db_select('security', ['uuid'], { level => 1 })->hash->{uuid};
										$r->{'level'} = 2 unless $sec_uuid eq $r->{'uuid'};
									}
								}

								if ($r->{'app'} && ($r->{'measures'} || $h->{'measures'})) {
									my $r_measures = eval { return decode_json $r->{'measures'} } || [];
									my $h_measures = eval { return decode_json $h->{'measures'} } || [];
									my $change = 0;
									foreach my $h_m ( @{$h_measures} ) {
										my @r_m = grep { $_->{'uuid'} eq $h_m->{'uuid'} } @{$r_measures};
										my $r_m = $r_m[0];
										$r_m->{'timestamp'} = $r_m->{'timestamp'} || $r_m->{'ts'} || $r_m->{'server_time'};
										if (scalar @r_m == 0) {
											push @{$r_measures}, $h_m;
											$change = 1;
										}
										elsif ($h_m->{'timestamp'} > $r_m->{'timestamp'}) {
											@{$r_measures} = grep { $_->{'uuid'} ne $h_m->{'uuid'} } @{$r_measures};
											push @{$r_measures}, $h_m;
											$change = 1;
										}
										$r->{'measures'} = encode_json $r_measures if $change == 1;
									}
								}

								if ($configuration->{'remote'}->{'manager'} && $r->{'app'} && ($r->{'file'} || $h->{'file'}) && $r->{'type'} ne 'snapshot' && $r->{'type'} ne 'backup' && $r->{'account'} ne 'gallery') {
									my $files = eval { return decode_json $r->{'file'} } || [];
									my $h_files = eval { return decode_json $h->{'file'} } || [];
									if (eval { $files->{'f'} }) { $files = [ $files ]; }
									if (eval { $h_files->{'f'} }) { $h_files = [ $h_files ]; }
									if ($q eq 'appointments') {
										$universal_settings->{$r->{'app'}}->{'enc'} = &subs::setting_grabber({ app => $r->{'app'}, device => $device, benign => 1 }) unless $universal_settings->{$r->{'app'}}->{'enc'};
										if ($universal_settings->{$r->{'app'}}->{'enc'} eq 'on' && !$r->{'encryption_standard'} && $r->{'server_time'} > &subs::ago_calc('10m', &subs::rightNow()) && scalar @{$files} > 0) {
											next;
										}
									}

									if (scalar @resulters > 0) {
										foreach my $home_file ( @{$h_files} ) {
											if ($home_file->{'server_time'} <= $r->{'server_time'} ) {
												unless ( grep { $home_file->{'uuid'} eq $_->{'uuid'} } @{$files}) {
												#	&delete_file({ app => $h->{'app'}, app_uuid => $h->{'uuid'}, file_uuid => $home_file->{'uuid'} });
													push @{$files}, $home_file;
													$r->{'server_time'} = &subs::rightNow();
												}
											}
											else {
												unless ( grep { $home_file->{'uuid'} eq $_->{'uuid'} } @{$files}) {
													push @{$files}, $home_file;
												}
											}
										}
									}
									my $file_count = 0;
									foreach my $fi ( @{$files} ) {
										$file_count++;
										foreach my $file_type ( qw/f thumb/ ) {
											next unless $fi->{$file_type};
											my $file = $fi->{$file_type};
											$last_percent = $percentage;
											$percentage = sprintf("%.2f", ($n + ($file_count / scalar @{$files})) / $results_size * 100);


											if ($percentage >= $last_percent && $results_size > 0 && &subs::rightNow() >= ($last_alert + 250)) {
												my $speed = abs sprintf("%.2f", $n / ($start_time - &subs::rightNow()) * 1000);
												my $remaining = &subs::duration_sayer(((&subs::rightNow() - $start_time) / $percentage) * (100 - $percentage) / 1000);
												my $html = '<b style="font-size:20px">' . sprintf("%.2f", ($n + ($file_count / scalar @{$files}))) . ' / ' . scalar @{$results} . ' ' . &subs::format_name($q) . ' ' . $percentage . '% @ ' . $speed . '/sec ' . $remaining .'</b><br>' .
													'<progress style="width:70%;height:60px;" value="' . $n . '" max="' . $results_size . '"></progress>';
												$last_percent = $percentage;
												$last_alert = &subs::rightNow();
												&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
											}
											my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $file, app => $r->{'app'}, misc_settings => $misc_settings, type => $fi->{'type'} });
											$fi->{'type'} = $type unless $fi->{'type'};
											my $dest = $destination . $asset;

											if (my @h_fil = grep { $_->{'uuid'} eq $fi->{'uuid'} } @{$h_files} ) {
												my $h_file = $h_fil[0];

												my ($hdestination,$hasset) = &subs::file_device_renamer({ file => $h_file->{$file_type}, app => $h->{'app'}, misc_settings => $misc_settings, type => $h_file->{'type'} });
												unless ($asset eq $hasset) {
													if (-e $destination . $hasset) {
														my $hassethoff = $destination . $hasset;
														`shred -u $hassethoff`;
													}
												}
											}

											unless (-e $dest) {
												`mkdir -p $destination`;
												$destination = $destination . $asset;
												if ($configuration->{'remote'}) {
													#$file = url_unescape $file;
													my $url = $configuration->{'remote'}->{'manager'} . '/file_open?timestamp=' . $r->{'server_time'} . '&as_is=yes&file=' . $file;
													my $file_data = $configuration->{'remote'}->{'ua'}->get($url)->result;
													if ($file_data) {
														unless ($file_data->body eq 'not found') {
															my $fd = $file_data->body;
															$fd = decode_base64 $fd;
															write_file($dest,$fd);
														}
													}
												}
											}
											$file = $dest;
											$fi->{$file_type} = $file;
										}
									}
									$r->{'file'} = encode_json $files;
								}
								unless ( grep { ($_->{'uuid'} eq $r->{'uuid'} ) && $_->{'table'} eq $q } @{$deletions} ) {
									if (scalar @resulters == 0) {
										eval { &subs::db_insert($q,$r)};
									}
									else {
										eval { &subs::db_update($q,$r, { uuid => $r->{'uuid'} } ) } unless $h->{'server_time'} >= $r->{'server_time'};
									}
									if ($q eq 'appointments' && (!$h->{'server_time'} || $r->{'server_time'} > $h->{'server_time'})) {
										push @updateables, { app => $r->{'app'}, uuid => $r->{'uuid'} } unless grep { $_->{'app'} eq $r->{'app'} } @updateables;
									}
								}
							}
						}
					}
					$disposition->{'disposition'} = $database;
					$disposition->{'status'} = 'succeed';
					my $known_backup = &subs::db_select('backups', undef, { uuid => $backups->[0]->{'uuid'} })->hashes;
					if ($known_backup->[0]->{'reason'} =~ /remote/gi) {
						my $defunct_backups = &subs::db_query('delete from backups where recipient=? and signatorial=? and destination=? and server_time < ? and uuid != ?',
							$backups->[0]->{'recipient'}, $backups->[0]->{'signatorial'}, $backups->[0]->{'destination'}, $backups->[0]->{'server_time'}, $backups->[0]->{'uuid'});
						$disposition->{'backup_uuid'} = $backups->[0]->{'uuid'};
					}
				}
				last;
			}
		}
	}
	my $percentage = 0;
	my $last_percent = 0;
	my $last_alert = &subs::rightNow();
	my $start_time = $last_alert;
	my $results_size = scalar @updateables;
	for (my $n = 0; $n <= scalar @updateables; $n++) {
		my $u = $updateables[$n];
		if ($u->{'app'}) {
			&budget_runner($u->{'app'});
			&subs::appt_header_printer({ app => $u->{'app'}, timestamp => &subs::rightNow() });
			&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $u->{'app'} . '\',\'' . $u->{'uuid'} .'\');' });
			$percentage = sprintf("%.2f", $n / $results_size * 100);
			if ($percentage == 0) { $percentage = .0000001; }
			if ($percentage >= $last_percent && $results_size > 1 && &subs::rightNow() >= ($last_alert + 250)) {
				my $speed = abs sprintf("%.2f", $n / ($start_time - &subs::rightNow()) * 1000);
				my $remaining = &subs::duration_sayer(((&subs::rightNow() - $start_time) / $percentage) * (100 - $percentage) / 1000);
				my $html = '<b style="font-size:20px">' . $n . ' / ' . scalar @updateables . ' ' . &subs::format_name('informations') . ' ' . $percentage . '% @ ' . $speed . '/sec ' . $remaining . '</b><br>' .
					'<progress style="width:70%;height:60px;" value="' . $n . '" max="' . $results_size . '"></progress>';
				$last_percent = $percentage;
				$last_alert = &subs::rightNow();
				&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
			}

		}
	}
	&deletion_performer($configuration->{'remote'}->{'deletions'});
	if ( scalar @cache_bucket_updateables > 0 ) {
		my $buc = &subs::cache_get({ app => 'relational', context => 'buckets' });
		my $bub = &subs::cache_get({ app => 'relational', context => 'bubbles' });

		foreach my $cbd ( @cache_bucket_updateables ) {
			delete $buc->{$cbd};
			delete $bub->{$cbd};
		}

		&subs::cache_set({ app => 'relational', context => 'buckets' }, $buc);
		&subs::cache_set({ app => 'relational', context => 'bubbles' }, $bub);


	}


	&Websocket::send('tab', { yellow => 'close', 'close' => 'yes', uuid => $auuid, colour => $colour });
	&subs::say_it('fail') unless $disposition->{'status'} eq 'succeed';
	`shred -u $temporary_file` if -e $temporary_file;
	`shred -u $temporary_file-shm` if -e $temporary_file;
	`shred -u $temporary_file-wal` if -e $temporary_file;
	`rm -R $temp_folder`;
	return $disposition;
}



get '/manager/budget' => sub($c) {
	my $totals = {};
	my $tally = {};
	my $budgets = {};
	my $new_settings = eval { return decode_json $c->param('new_settings') } || {};
	foreach my $ns ( keys %{$new_settings} ) {
		if ($new_settings->{$ns} =~ /[A-Za-z0-9.,-]/gi) {
			if ($ns =~ /_time/gi) {
				$new_settings->{$ns} = &subs::ago_calc($new_settings->{$ns}, &subs::rightNow());
			}
			&subs::setting_setter({ app => 'budget', setting => $ns, value => $new_settings->{$ns} });
		}
		else {
			&subs::setting_deleter({ app => 'budget', setting => $ns });
		}
	}
	my @dollas = qw/amount tax aux total/;
	my @categories = qw/category subcategory/;
	my $categories = { };
	for (my $n = 1; $n <= 100; $n++) {
		my $u = 'subcategory' . $n;
		push @categories, $u;
	#	$categories->{$u} = {};
	}

	my $timestamp = $c->param('timestamp');
	my $time_machine = $c->param('time_machine');

	my $settings = &subs::settings_grabber({ app => 'budget' });
	my $display = $c->param('display') || $settings->{'display'};
	if ($settings->{$display . '_display'} ne '') {
		my $d = eval { decode_json $settings->{$display . '_displays'} };
		foreach my $k ( keys %{$d->{$settings->{$display . '_display'}}} ) {
			$c->param($k, $d->{$settings->{$display . '_display'}}->{$k});
			&subs::setting_setter({ app => 'budget', setting => $k, value => $d->{$settings->{$display . '_display'}}->{$k} });
		}
		$d->{$settings->{$display . '_display'}}->{$display . '_display'} = $settings->{$display . '_display'};
		$settings = &subs::settings_grabber({ app => 'budget' });
	}
	my $display_categorization = $settings->{'display_categorization'};
	my $scope = $settings->{'scope'} || 'hour';
	my $movement = eval { decode_json $c->param('movement') || $settings->{'movement'} } || ['all'];

	my $project = eval { decode_json $c->param('projects') || $settings->{'projects'} } || ['all'];
	my $account = eval { decode_json $c->param('accounts') || $settings->{'accounts'} } || ['all'];
	my $columns = eval { decode_json $c->param('columns') || $settings->{'columns'} } || ['all'];
	my $timeshift = $c->param('timeshift');
	my ($db,$database,$sql) = &subs::database_grabber();
	my @columns = qw/app when occurences occurence_budget duration duration_budget duration_percent total_budget manufacturer item vendor account project amount tax aux total/;
	my $tr = {};

	my @time_scopes = ('next', 'this','last');
	my @time_widths;

	my @time_lengths = qw/minute hour day week month year/;
	if ($settings->{'s_visual'} eq 'allocation') {
		@time_scopes = undef;
		for (my $n = 0; $n <= 366; $n++) {
			push @time_scopes, $n;
		}
		@time_lengths = qw/second minute hour mday month year wday yday isdst/;
		@time_widths = ( 60, 60, 24, 31, 12, 150, 7, 365, 2 );
	}
	else {
		for (my $n = 2; $n <= 30; $n++) {
			push @time_scopes, $n . 'last';
			unshift @time_scopes, $n . 'next';
		}
	}


	my ($bt,$t1,$t2);
	# a father_time window ends on the next period's first instant, so that bound
	# is exclusive; an end_time the user picked stays inclusive
	my $t2_comp = '<=';
	if ($settings->{'start_time'} || $settings->{'end_time'}) {
		$bt = $settings->{'start_time'};
		$t2 = $settings->{'end_time'};
		if ($settings->{'start_time'} && !$settings->{'end_time'}) {
			$t2 = &subs::rightNow();
		}
		elsif (!$settings->{'start_time'} && $settings->{'end_time'}) {
			$bt = &subs::rightNow();
		}
	}
	else {
		if ($time_machine) {
			$timestamp = &subs::ago_calc($time_machine,$timestamp);
		}
		if ($timeshift) {
			$timestamp = &subs::ago_calc($timeshift,$timestamp);
		}
		$bt = &subs::time_span($scope, $timestamp); #timestamp at beginning
		$t1 = ($timestamp - $bt);
		$t2 = ($timestamp);
		# the multiplier widens the window in whole periods, the same way the
		# inventory's Nnext windows read it
		($bt, $t2) = &father_time({
			scope => $scope,
			ts => $settings->{'time_when'},
			lock => $settings->{'s_lock'},
			timestamp => $timestamp,
			periods => $settings->{'when_multiplier'} || 1
		});
		$t2_comp = '<';
	}
	my $total_duration = $t2 - $bt;
	my $last_inventory = $bt;
	my $accountals = &subs::db_query('select distinct(app) from settings where (setting=? or setting =?) and value=? order by app', 'pos', 'mab', 'account');
	my $accounts = $accountals->hashes;

	push @{$accounts}, { app => 'gallery' };
	unshift @{$accounts}, { app => 'all' };

	my $all_accounts = $accounts;
	unless (grep { $_ eq 'all' } @{$account}) {
		my @acco;
		foreach my $a ( @{$account} ) {
			push @acco, grep { $_->{'app'} eq $a } @{$accounts};
		}
	$accounts = \@acco;
	}

	my $acc = {};

	my $all_columns = \@columns;
	if (grep { $_ eq 'all' } @{$columns}) {
		$columns = $all_columns;
	}

	my $projections = &subs::db_query('select distinct(app) from settings where (setting=? or setting=?) and value=? order by app', 'pos', 'mab', 'project');
	my $projects = $projections->hashes;
	unshift @{$projects}, { app => 'all' };
	my $all_projects = $projects;
	unless (grep { $_ eq 'all' } @{$project}) {
		my @proj;
		foreach my $a ( @{$project} ) {
			push @proj, grep { $_->{'app'} eq $a } @{$projects};
		}
		$projects = \@proj;
	}

	# the invoices display is a document ledger, not a money tally: collect the
	# documents once. (The old code ran this query inside the account loop as well,
	# which returned the same unrestricted window once per account and multiplied
	# every transaction - and its total - by the number of accounts.)
	my $documents = [];
	if ($display eq 'invoices') {
		my $docr = &subs::db_query("select * from appointments where type in ('invoice','quote') and timestamp >= ? and timestamp $t2_comp ? order by timestamp desc", $last_inventory, $t2)->hashes;
		foreach my $doc ( @{$docr} ) {
			$doc->{'data'} = eval { return decode_json $doc->{'data'} } || {};
			my $numbers = $doc->{'data'}->{'numbers'} || {};
			my $paid = 0;
			foreach my $p ( @{$doc->{'data'}->{'payments'} || []} ) {
				$paid += $p->{'amount'} if defined $p->{'amount'} && $p->{'amount'} =~ /[0-9]/;
			}
			$doc->{'paid'} = $paid;
			$doc->{'balance'} = defined $numbers->{'balance'} ? $numbers->{'balance'} : ($numbers->{'total'} || 0) - $paid;
			$doc->{'formatted_type'} = &subs::format_name($doc->{'type'});
			$doc->{'formatted_item'} = &subs::format_name($doc->{'data'}->{'item'});
			$doc->{'formatted_total'} = &subs::price_formatter($numbers->{'total'} || 0);
			$doc->{'formatted_paid'} = &subs::price_formatter($paid);
			$doc->{'formatted_balance'} = &subs::price_formatter($doc->{'balance'});
			$doc->{'formatted_status'} = $doc->{'status'} ? &subs::format_name($doc->{'status'}) : ($doc->{'type'} eq 'quote' ? 'Draft' : 'Open');
			$totals->{'documents'}->{'count'}++;
			$totals->{'documents'}->{$doc->{'type'}}->{'count'}++;
			foreach my $key ( qw/total paid balance/ ) {
				my $value = $key eq 'total' ? ($numbers->{'total'} || 0) : $key eq 'paid' ? $paid : $doc->{'balance'};
				$totals->{'documents'}->{$key} += $value;
				$totals->{'documents'}->{$doc->{'type'}}->{$key} += $value;
			}
		}
		push @{$documents}, @{$docr};
	}
	my $transactions;
	foreach my $accounting ( @{$accounts}) {
		next if $acc->{$accounting->{'app'}};
		$accounting->{'balance'} = 0;
		$accounting->{'settings'} = &subs::settings_grabber({ app => $accounting->{'app'} });
		my $inventory = &subs::db_query('select * from appointments where app=? and type=? and movement=? order by timestamp', $accounting->{'app'}, 'transaction','inventory');
		my $inv = $inventory->hashes;
		my $final_t = {};
		foreach my $i ( @{$inv} ) {
			if ($i->{'timestamp'} < $bt) {
				$accounting->{'balance'} = $i->{'amount'};
				$accounting->{'starting_balance'} = $i->{'amount'};
				push @{$accounting->{'journals'}}, { amount => $accounting->{'balance'}, timestamp => $i->{'timestamp'} };
				$last_inventory = $i->{'timestamp'};
				$final_t = $i;
				$final_t->{'timestamp'} = $bt;
			}
		}
#		push @{$transactions}, $final_t if $final_t->{'timestamp'};
		# the money moves now come from the warehouse ledger; the balance anchors
		# (inventory-movement appointments) are kept where they are for now, so the
		# statement is unchanged while the money it tallies lives on the ledger
		my $money_moves = &subs::db_query("select * from warehouse where kind = 'money' and account = ? and timestamp >= ? and timestamp $t2_comp ? order by timestamp",
			$accounting->{'app'},$last_inventory,$t2)->hashes;
		my $money_anchors = &subs::db_query("select * from appointments where account = ? and type != ? and movement = ? and timestamp >= ? and timestamp $t2_comp ? order by timestamp",
			$accounting->{'app'}, 'inventory', 'inventory', $last_inventory,$t2)->hashes;
		push @{$transactions}, sort { $a->{'timestamp'} <=> $b->{'timestamp'} } (@{$money_moves}, @{$money_anchors});
		if (grep { $_ eq 'all' } @{$movement}) {

		}
		else {
			my $transactionality = [];
			foreach my $m ( @{$movement} ) {
				push @{$transactionality}, grep { $_->{'type'} eq $m } @{$transactions};
			}
			$transactions = $transactionality;
		}
		$last_inventory = $bt;
		$acc->{$accounting->{'app'}} = $accounting;
	}
	unless ( grep { $_ eq 'all' } @{$project} ) {
		my $tp = [];
		foreach my $tr ( @{$project} ) {
			push @{$tp}, grep { $_->{'project'} eq $tr } @{$transactions};
		}
		$transactions = $tp;
	}

	foreach my $t ( @{$transactions} ) {
		if ($t->{'movement'} eq 'inventory') {
			$acc->{$t->{'account'}}->{'balance'} = $t->{'amount'};
			push @{$acc->{$t->{'account'}}->{'journals'}}, { amount => $acc->{$t->{'account'}}->{'balance'}, timestamp => $t->{'timestamp'} };
			$last_inventory = $t->{'timestamp'};
			next;
		}
		$tally->{$t->{'app'}} = {
			income => [],
			expense => [],
			transfer => [],
			totals => {},
			settings => &subs::settings_grabber({ app => $t->{'app' } })
		} unless $tally->{$t->{'app'}};


		my $pushable = $display_categorization;

		if ($display_categorization eq 'category') {
			$pushable = $tally->{$t->{'app'}}->{'settings'}->{'category'};
			if ($pushable eq '') {
				$pushable = 'unknown';
			}
		}
		elsif ($display_categorization eq undef || $display_categorization eq '') {
			$pushable = $t->{'app'};
		}
		else {
			$pushable = $t->{$display_categorization};
		}

		$tally->{$pushable} = {
			income => [],
			expense => [],
			transfer => [],
			totals => { },
			settings => &subs::settings_grabber({ app => $pushable })
		} unless $tally->{$pushable};

	#	$t->{'movement'} = 'expense' unless $t->{'movement'};
		$acc->{$t->{'account'}}->{'balance'} = $acc->{$t->{'account'}}->{'balance'} + $t->{'total'};
		push @{$acc->{$t->{'account'}}->{'journals'}}, { amount => $acc->{$t->{'account'}}->{'balance'}, timestamp => $t->{'timestamp'} };
		if ($t->{'timestamp'} < $bt) {
			$acc->{$t->{'account'}}->{'starting_balance'} = $acc->{$t->{'account'}}->{'balance'};
		}
		elsif ($t->{'timestamp'} >= $bt && $t->{'timestamp'} <= $t2) {
			foreach my $dolla (@dollas) {
				for (my $ca = 0; $ca <= scalar @categories; $ca++) {
					my $cat = $categories[$ca];
					my $cath = $cat;
					if ($tally->{$t->{'app'}}->{'settings'}->{$cat}) {
						my $distinct = $tally->{$t->{'app'}}->{'settings'}->{$cat};
						if (0 == 0) {
							$cath = $distinct;
						}
						unless ($categories->{$cath}->{'info'}->{$distinct}) {
							$categories->{$cath}->{'info'}->{$distinct} = &subs::settings_grabber({ app => $tally->{$t->{'app'}}->{'settings'}->{$cat} });
						}
						if ($ca > 1) {
							$cath = $categories->{$cath}->{'info'}->{'subcategory' . ($ca - 1)};
						}
						elsif ($ca > 0) {
							$cath = $categories->{$cath}->{'info'}->{'category'};
						}
						$categories->{$cath}->{$tally->{$t->{'app'}}->{'settings'}->{$cat}}->{'ca'} = $ca;
						if ($dolla eq 'amount') {
							push @{$categories->{$cath}->{$tally->{$t->{'app'}}->{'settings'}->{$cat}}->{'list'}}, $t;
						}
						$categories->{$cath}->{$tally->{$t->{'app'}}->{'settings'}->{$cat}}->{$dolla} += $t->{$dolla} if $t->{$dolla} =~ /[0-9]/;
					}
				}
			}
			if ($t->{'movement'} eq 'income') {
				$t->{'t'} = 'income';
				$t->{'occurences'} = 1;
				$t->{'duration'} = abs $t->{'duration'};
				foreach my $dolla ( @dollas ) {
					$t->{$dolla} = abs $t->{$dolla} if $t->{$dolla} =~ /[0-9]/;
				}
				foreach my $col ( @columns ) {
					$totals->{'income'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			elsif ($t->{'movement'} eq 'transfer') {
				$t->{'t'} = 'transfer';
				$t->{'occurences'} = 1;
				$t->{'duration'} = abs $t->{'duration'};
				#unless (grep { $_->{'uuid'} eq $t->{'uuid'} } @{$tally->{$t->{'app'}}->{$t->{'movement'}}}) {
					foreach my $col ( @columns ) {
						$totals->{'transfer'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
					}
				#}
			}
			elsif ($t->{'movement'} eq 'expense') {
				$t->{'t'} = 'expense';
				$t->{'movement'} = 'expense';
				$t->{'occurences'} = 1;
				$t->{'duration'} = (abs $t->{'duration'}) * -1;
				foreach my $dolla ( @dollas ) {
					$t->{$dolla} = ($t->{$dolla});# * -1;
				}
				foreach my $col ( @columns ) {
					$totals->{'expense'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			foreach my $col ( @columns ) {
				unless ($t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/) {
					$totals->{'total'}->{$col} += $t->{$col};
					$tally->{$pushable}->{'totals'}->{$t->{'movement'}}->{$col} += $t->{$col};
				}
			}
			push @{$tally->{$pushable}->{$t->{'movement'}}}, $t;
			@{$tally->{$pushable}->{$t->{'movement'}}} = sort { $b->{'timestamp'} <=> $a->{'timestamp'} } @{$tally->{$pushable}->{$t->{'movement'}}};
		}
	}
	foreach my $d ( keys %{$gb::transaction_types} ) {
		$totals->{$d}->{'duration_percent'} = &subs::percent_formatter(abs $totals->{$d}->{'duration'} / $total_duration);
		$totals->{$d}->{'duration'} = &subs::duration_sayer(abs $totals->{$d}->{'duration'} / 1000);
	}
	foreach my $app ( keys %{$tally} ) {
		foreach my $dr ( keys %{$gb::budget_modes} ) {
			my $budget = &budget_calculator({
				app => $app,
				budget => $tally->{$app}->{'settings'}->{'budget'},
				circumstance => $dr,
				scope => $scope,
				value => $tally->{$app}->{'totals'}->{$dr},
				settings => $tally->{$app}->{'settings'}
			});
			$tally->{$app}->{'budget'}->{$dr} = $budget if $budget->{'eval'};
		}
	}
	if ($display eq 'budgets') {
		$settings->{'budget_displays'} = eval { return decode_json $settings->{'budget_displays'} } || {};
	}
	elsif ($display eq 'statement') {
		$settings->{'statement_displays'} = eval { return decode_json $settings->{'statement_displays'} } || {};
	}
	elsif ($display eq 'daily_sheet') {
		$settings->{'daily_sheet_displays'} = eval { return decode_json $settings->{'daily_sheet_displays'} } || {};
	}
	my $data = {
		timestamp => $timestamp,
		accounts => $acc,
		categories => $categories,
		all_accounts => $all_accounts,
		account => $account,
		tally => $tally,
		transactions => $transactions,
		documents => $documents,
		budgets => $budgets,
		all_projects => $all_projects,
		projects => $projects,
		project => $project,
		totals => $totals,
		template => 'budget',
		time_machine => $time_machine,
		scope => $scope,
		movement => $movement,
		timeshift => $timeshift,
		display => $display,
		start => $bt,
		end => $t2,
		total_duration => $total_duration,
		settings => $settings,
		all_columns => $all_columns,
		columns => $columns,
		dollas => \@dollas,
		time_scopes => \@time_scopes,
		time_lengths => \@time_lengths
	};


	my $content = $c->render_to_string(%{$data});
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'budget', title => 'Budget', contents => $content },$timestamp);
	$data->{'html'} = $contents;
	$c->render(json => $data);
};

post '/manager/budget/edit' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $circumstance = $c->param('circumstance');
	my $value = $c->param('value');
	my $existing_budgets = $value;
	&subs::cache_delete({ app => $app, context => 'autocalc' });
	foreach my $br ( keys %{$gb::budget_modes} ) {
		my $budget = &budget_calculator({
			app => $app,
			circumstance => $br,
			value => 1,
			scope => 'hour',
			budget => &subs::setting_grabber({ app => $app, setting => 'budget' })
		});

		if ($budget->{'circumstance'} && $budget->{'circumstance'} ne $circumstance) {
			if ($existing_budgets) {
				$existing_budgets = $existing_budgets . ',' . $budget->{'budget'};
			}
			else {
				$existing_budgets = $budget->{'budget'};
			}
		}

	}
	&subs::setting_setter({ app => $app, setting => 'budget', value => $existing_budgets });
	$c->render(json => { existing_budgets => $existing_budgets, new_budget => $value });
};

post '/manager/budget/display/save' => sub($c) {
	my $name = &subs::unformat_name($c->param('name'));
	my $timestamp = $c->param('timestamp');
	my $data = eval { return decode_json $c->param('data') } || [];
	my $type = $c->param('type') || 'statement';

	if (scalar @{$data} == 0) {
		$c->render(json => {});
	}
	my $settings = &subs::settings_grabber({ app => 'budget' });

	my $display_settings = { start_time => $settings->{'start_time'}, end_time => $settings->{'end_time'} };
	foreach my $s ( keys %{$settings} ) {
		if (my @ds = grep { $_ eq $s } @{$data}) {
			$display_settings->{$s} = $settings->{$s};
		}
	}
	my $returner = { data => $data, config => $display_settings };

	my $cd = eval { return decode_json $settings->{$type . '_displays'} } || {};
	$cd->{$name} = $display_settings;
	my $jcd = encode_json $cd;
	&subs::setting_setter({ app => 'budget', setting => $type . '_displays', value => $jcd });


	$c->render(json => $returner);
};

post '/manager/budget/display/delete' => sub($c) {
	my $name = &subs::unformat_name($c->param('name'));
	my $display = $c->param('display');
	my $sd = eval { return decode_json &subs::setting_grabber({ app => 'budget', setting => $display . '_displays' }) } || {};
	if ($sd->{$name}) {
		$sd->{$name} = undef;
	}
	my $jsd = encode_json $sd;
	&subs::setting_setter({ app => 'budget', setting => $display . '_displays', value => $jsd });
	$c->render(json => $sd);
};


get '/manager/budget/current_information' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $circumstance = $c->param('circumstance');

	my $ci = &budget_current_information($app,$circumstance,$timestamp);

	$c->render(text => $ci->{'template'});
};

# A circumstance's own reading, written the way the budget panel shows it: a base
# mode (occurences, duration, total, quantity) wears that mode's formatter, and a
# measure wears its own name, the way the autocalc writes one ("8681.139steps").
# The lookup is guarded on purpose: a bare chained deref of an absent measure
# would autovivify the key in %{$gb::budget_modes}, and then every later
# budget_calculator in this process would take the measure for a base mode and
# skip reading it (its budget value came back undef).
sub budget_value_formatter {
	my ($circumstance, $value) = @_;
	my $mode = $gb::budget_modes->{$circumstance};
	if ($mode && $mode->{'formatted'}) {
		my $formatted = eval { &{$mode->{'formatted'}}($value) };
		return $formatted if defined $formatted;
	}
	return sprintf("%.3f", $value) . $circumstance;
}

sub budget_current_information($app,$circumstance,$timestamp) {

	my $autocalc = &subs::cache_get({ app => $app, context => 'autocalc', subcontext => $circumstance });
	my $budget = &subs::cache_get({ app => $app, context => 'budget', subcontext => $circumstance });
	unless ($autocalc->{$budget}) {
		$autocalc = &Manager::budget_autocalc({
			app => $app,
			circumstance => $circumstance,
		});
	}

	my $ov = sprintf("%.5f", $autocalc->{$budget->{'scope_name'}}->{'result'} - $budget->{'budgeted'});
	my $improvement = {
		difference => $budget->{'value'} - $budget->{'budgeted'},
		overall => &budget_value_formatter($circumstance, $ov),
		formatted_difference => &budget_value_formatter($circumstance, $budget->{'value'} - $budget->{'budgeted'}),
		percentage => eval { return &subs::percent_formatter(($budget->{'value'} - $budget->{'budgeted'}) / $autocalc->{$budget->{'scope_name'}}->{'result'}) } || 0,
		overall_percentage => eval { return &subs::percent_formatter(($autocalc->{$budget->{'scope_name'}}->{'result'} - $budget->{'budgeted'}) / $autocalc->{$budget->{'scope_name'}}->{'result'})} || 0
	};
	my $goal = &goal_reading($app, $circumstance);
	my $c = &subs::controller_builder();
	my $template = $c->render_to_string(
		template => 'apps/budget_current_information',
		circumstance => $circumstance,
		improvement => $improvement,
		budget => $budget,
		autocalc => $autocalc,
		goal => $goal
	);
	return { template => $template, circumstance => $circumstance, improvement => $improvement, autocalc => $autocalc, budget => $budget, goal => $goal };
}

sub budget_runner($app) {
	&subs::subprocessor(sub {
		my ($db) = &subs::database_grabber();
		my $scope;
		my $timestamp = &subs::rightNow();
		my $budgets = &subs::db_query('select distinct(app) as app,* from settings where app=? and setting = ? and device = ? and value is not null',$app,'budget', $device)->hashes;
		my $sb = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'special_budgets' }) } || [];
		my $am = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};
		# the base readings, any special budgets, and the app's measures: a measure
		# budget (19869steps/week, 175weight/month) is a budget like any other and
		# gets its light the same way
		my @budget_modes = ( @{$sb}, keys %{$gb::budget_modes}, keys %{$am} );
		foreach my $b ( @{$budgets} ) {
			my $app = $b->{'app'};
			my @buds = split /,/, $b->{'value'};
			foreach my $circumstance ( @budget_modes ) {
				my $cache_budget = &subs::cache_get({ app => $app, context => 'budget', subcontext => $circumstance });
				if ($cache_budget->{'scope'}) {
					$scope = $cache_budget->{'scope'};
				}
				foreach my $bud ( @buds ) {
					my @bt = split '/', $bud;
					$scope = $bt[-1];

					my $budget = &Manager::budget_calculator({
						app => $app,
						circumstance => $circumstance,
						scope => $scope,
						budget => $bud
					});
					if ($budget->{'is_scope'} && $circumstance eq $budget->{'circumstance'}) {
						&subs::cache_set({ app => $app, context => 'budget', subcontext => $circumstance }, $budget);
						my $msg = {
							app => $app,
							type => 'budget',
							budget => {
								colour => $budget->{'colour'},
								circumstance => $budget->{'circumstance'},
							}
						};
						&Websocket::send('tab', $msg);
						my $ci = &budget_current_information($app,$circumstance,$timestamp);
						&Websocket::send('tab', {
							type => 'html',
							content => $ci->{'template'},
							selector => '.budget_current_information[app="' . $app .'"][circumstance="' . $circumstance . '"]'
						});

					}
				}
			}
		}
		&centre_view_grabber({ app => &subs::unformat_name($app), timestamp => &subs::rightNow(), cached => 'no' });

	}, { name => 'budget runner' });
}


# The calc a measure reads with: its own remembered one (steps sum, weight
# average), else the app's s_calc as the fallback. Used wherever a measure's
# value is taken - the budget runner, the panel - so a steps budget and a weight
# budget read right at the same time, whatever the display is showing.
sub measure_calc_for {
	my ($app, $measure, $fallback) = @_;
	my $calc = &subs::setting_grabber({ app => $app, setting => 'measure_calc', subsetting => $measure });
	$calc = $fallback unless (defined $calc && length $calc);
	return (defined $calc && length $calc) ? $calc : 'sum';
}


# One budget/goal entry read apart: a leading "<=" or ">=" says which way it
# runs (under is good, or over is good), the number is the target, the name that
# follows is the measure ($ for money, absent for occurences), and "/<scope>"
# makes it a rate rather than a fixed level.
sub budget_entry_parse {
	my $entry = shift;
	my $direction = 'floor';
	my $e = $entry;
	if ($e =~ s/^<=//) { $direction = 'ceiling'; }
	elsif ($e =~ s/^>=//) { $direction = 'floor'; }
	my ($body, $scope) = split '/', $e, 2;
	my ($value, $measure);
	if ($body =~ /^\$(.*)$/) { $measure = '$'; $value = $1; }
	elsif ($body =~ /^([0-9.\-]+)([a-zA-Z_]*)$/) { $value = $1; $measure = $2; }
	else { $value = $body; $measure = ''; }
	return { raw => $entry, direction => $direction, value => $value, measure => $measure, scope => $scope, fixed => (defined $scope ? 0 : 1) };
}

# The measure's own trend: a least-squares line through its readings, as
# value-per-day, with the latest reading and the reading count. The stretch it
# reads is the floor given unless the measure is recorded more sparsely than
# that: the window is widened to about a dozen readings when the median gap
# between them is longer than the floor of a dozen dozen, so a level recorded
# once a month or once a year is not judged on the few points a fixed 90 days
# would hold. Times are measured from the first reading so the huge millisecond
# stamps do not cancel the fit.
sub measure_trend($app, $measure, $floor_days) {
	my $floor = ($floor_days || 90) * 86400000;
	my $appts = &subs::db_query('select timestamp,measures from appointments where app = ? and measures is not null order by timestamp desc limit 600', $app)->hashes;
	my @pts;
	foreach my $a ( @{$appts} ) {
		my $ms = eval { return decode_json $a->{'measures'} } || [];
		foreach my $m ( @{$ms} ) {
			next unless defined $m->{$measure} && $m->{$measure} =~ /[0-9]/;
			push @pts, [ ($a->{'timestamp'} + 0), ($m->{$measure} + 0) ];
		}
	}
	@pts = sort { $a->[0] <=> $b->[0] } @pts;
	return (undef, undef, scalar @pts) if scalar @pts < 2;
	# how often it is recorded: the median gap over the recent readings
	my @gaps;
	for (my $i = $#pts; $i > 0 && scalar @gaps < 50; $i--) {
		my $g = $pts[$i][0] - $pts[$i-1][0];
		push @gaps, $g if $g > 0;
	}
	my $window = $floor;
	if (scalar @gaps) {
		my @sorted = sort { $a <=> $b } @gaps;
		my $gap = $sorted[int($#sorted / 2)];
		my $span = $gap * 12;
		$window = $span if $span > $window;
	}
	# fit the readings the window reaches back over, so a sparsely kept level is
	# read over the long stretch it needs and a dense one stays on its recent pace
	my $cut = $pts[-1][0] - $window;
	my @fit = grep { $_->[0] >= $cut } @pts;
	@fit = @pts if scalar @fit < 2;
	my $t0 = $fit[0][0];
	my ($n, $sx, $sy, $sxx, $sxy) = (0, 0, 0, 0, 0);
	foreach my $p ( @fit ) {
		my $x = $p->[0] - $t0;
		$n++; $sx += $x; $sy += $p->[1]; $sxx += $x * $x; $sxy += $x * $p->[1];
	}
	my $denom = $n * $sxx - $sx * $sx;
	return (undef, $fit[-1][1], scalar @pts) if $denom == 0;
	my $slope = ($n * $sxy - $sx * $sy) / $denom;
	return ($slope * 86400000, $fit[-1][1], scalar @pts);
}

# A goal read for one circumstance: the target, where the measure stands now, and
# - the part a budget cannot give a scopeless entry - when the current trend
# carries it to the goal. A trend moving the wrong way has no date.
sub goal_reading($app, $circumstance) {
	my $raw = &subs::setting_grabber({ app => $app, setting => 'goals' });
	return undef unless ($raw || '') =~ /\S/;
	my $entry;
	foreach my $e ( split ',', $raw ) {
		my $p = &budget_entry_parse($e);
		if ($p->{'measure'} eq $circumstance) { $entry = $e; last; }
	}
	return undef unless defined $entry;
	my $reading = &budget_calculator({ app => $app, circumstance => $circumstance, budget => $entry });
	my $target = $reading->{'budgeted'};
	my $current = $reading->{'value'};
	my $dir = $reading->{'direction'} || 'floor';
	my ($slope, $last, $samples) = &measure_trend($app, $circumstance, 90);
	my ($eta_days, $reached);
	# a scoped goal is a rate and already has a period pace; the date-to-goal is
	# what a fixed (scopeless) level is missing
	if ($reading->{'fixed'} && defined $target) {
		my $need = ($dir eq 'ceiling') ? ($current - $target) : ($target - $current);
		if ($need <= 0) { $reached = 1; $eta_days = 0; }
		elsif ($slope) {
			my $toward = ($dir eq 'ceiling') ? -$slope : $slope;
			$eta_days = ($toward > 0) ? ($need / $toward) : undef;
		}
	}
	my $eta_text;
	if ($reached) { $eta_text = 'reached'; }
	elsif (defined $eta_days) { $eta_text = localtime((&subs::rightNow() + $eta_days * 86400000) / 1000)->strftime('%b %d, %Y at %l:%M%P'); $eta_text =~ s/\s+/ /g; }
	return {
		entry => $entry,
		direction => $dir,
		target => $target,
		current => $current,
		slope => $slope,
		samples => ($samples || 0),
		eta_days => $eta_days,
		eta_text => $eta_text,
	};
}


sub budget_calculator($data) {
	my $app = $data->{'app'};

	my $circumstance = $data->{'circumstance'};
	# A measure is any circumstance that is not one of the base budget modes,
	# worked out once with a key test that never autovivifies a measure into the
	# modes (which would make this very test, and later ones, read it wrong).
	my $is_measure = ( scalar grep { $_ eq $circumstance } keys %{$gb::budget_modes} ) == 0;
	my $value = $data->{'value'};
	my $scope = $data->{'scope'};
	# the window the reading is for: the caller says when it is one of the blocks
	# before or after now, so a pace is only read off the one now running
	my $ts = $data->{'ts'} || 'this';
	my $settings = $data->{'settings'} || &subs::settings_grabber({ app => $app });
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $returner = { app => $app, scope_name => &subs::timespan_widener($scope), value => $value };
	my $budget = $data->{'budget'};
	my $server_time = &subs::rightNow();
	$budget = $data->{'budget'} || &subs::setting_grabber({ 'app' => $app, setting => 'budget' }) unless $data->{'budget'} =~ /[0-9]/gi;
	my @budgets = split ',', $budget;
	foreach my $b ( @budgets ) {
		$returner->{'app'} = $app;
		$returner->{'budget'} = $b;
		# A leading "<=" or ">=" says which way the goal runs: under is good (a
		# ceiling, like a weight to hold at or below) or over is good (a floor, like
		# steps to reach). Nothing, and a bare number, is a floor.
		my $direction = 'floor';
		if ($b =~ s/^<=//) { $direction = 'ceiling'; }
		elsif ($b =~ s/^>=//) { $direction = 'floor'; }
		$returner->{'direction'} = $direction;
		my @bud = split '/', $b;
		next unless $bud[-1];
		# No "/scope" is a fixed level, not a rate: a weight sits at a target, it
		# does not accumulate, so it is read against the column's own window and is
		# never prorated (the pace is what made a 160 lb budget project 756 lb).
		my $fixed = scalar(@bud) == 1 ? 1 : 0;
		$returner->{'fixed'} = $fixed;
		if ($fixed) {
			my $window = ($scope && $scope =~ /^[0-9]*[a-zA-Z]+$/ && &subs::time_abbrev_translator($scope, $server_time)) ? $scope : 'month';
			$window = 1 . $window unless $window =~ /^[0-9]/;
			$returner->{'scope_name'} = &subs::timespan_widener($window);
			$returner->{'duration'} = &subs::time_abbrev_translator($window, $server_time);
			$returner->{'scope'} = $returner->{'duration'};
		}
		else {
			$bud[-1] = 1 . $bud[-1] unless $bud[-1] =~ /[0-9]/;
			$returner->{'scope_name'} = &subs::timespan_widener($bud[-1]);
			$returner->{'duration'} = &subs::time_abbrev_translator($bud[-1],&subs::rightNow());
			unless ($scope) {
				$returner->{'scope'} = $returner->{'duration'} ;
			}
			else {
				$returner->{'scope'} = &subs::time_abbrev_translator($bud[-1]);
				$returner->{'duration'} = $returner->{'scope'} unless $value;
			}
		}
		unless ($value) {
			my ($db) = &subs::database_grabber();
			my $appts = $data->{'appts'};
			unless ($data->{'appts'}) {
				my $ft_data = {
					scope => $returner->{'scope_name'},
					ts => 'this',
					lock => $settings->{'s_lock'},
					timestamp => $timestamp
				};
				my ($bt, $temp_timestamp) = &father_time($ft_data);

				my @params = ( $app, $temp_timestamp, $bt );
				my $query = 'select * from appointments where app = ? and timestamp < ? and timestamp >= ? ';

				if ($settings->{'s_movement'}) {
					my $bail = 0;
					unless ($settings->{'sss_movement'}) {
						$settings->{'sss_movement'} = eval { return decode_json $settings->{'s_movement'} } || [];
					}
					$bail = 1 if grep { $_ eq 'all' } @{$settings->{'sss_movement'}};
					if ($bail == 0) {
						if (scalar @{$settings->{'sss_movement'}} > 0 ) { $query .= 'and ( '; }
						foreach my $sm ( @{$settings->{'sss_movement'}} ) {
							$query .= 'type = ? ' if scalar @params == 3;
							$query .= ' or type = ? ' if scalar @params > 3;
							push @params, $sm;
						}
						if (scalar @{$settings->{'sss_movement'}} > 0 ) { $query .= ' ) '; }
					}
				}
				$query .= ' order by timestamp DESC';
				$appts = &subs::db_query($query, @params)->hashes;
				$data->{'appts'} = $appts;
			}

			my ($m_sum, $m_count) = (0, 0);
			foreach my $appt ( @{$appts} ) {
				if ($circumstance eq 'duration') {
					if ($appt->{'type'} eq 'start' || $appt->{'type'} eq 'record') {
						$appt->{'duration'} = $server_time - $appt->{'timestamp'};
					}
					$value += abs $appt->{'duration'};
				}
				elsif ($circumstance eq 'occurences') {
					$value += 1;
				}
				elsif ($circumstance eq 'total') {
					$value += (abs $appt->{'total'} || 0) if $value;
				}
				else {
					# a measure: sum, or average, it across the window's appointments -
					# the measure decides (steps summed, weight averaged), so its
					# budget reads right whatever the display is showing.
					next unless $appt->{'measures'};
					unless ($appt->{'measured'}) {
						$appt->{'measures'} = eval { return decode_json $appt->{'measures'} } || [];
						$appt->{'measured'} = 'yes';
					}
					foreach my $m ( @{$appt->{'measures'}} ) {
						next unless defined $m->{$circumstance};
						$m_sum += $m->{$circumstance};
						$m_count++;
					}
				}
			}
			# a measure is not a base mode: its value is the summed or averaged
			# measure, per the measure's own calc
			if ($is_measure) {
				# a fixed level (no scope) is a level, so it reads as an average whatever
				# the measure's own calc is; a rate reads with the measure's calc
				my $mcalc = $fixed ? 'average' : &measure_calc_for($app, $circumstance, $settings->{'s_calc'});
				$value = ( $mcalc eq 'average' && $m_count ) ? ($m_sum / $m_count) : $m_sum;
			}
			$value = 0 if scalar @{$appts} == 0;
			$returner->{'value'} = $value;
		}
		if ($bud[0] =~ /^\$/gi) {
			my $bu = $bud[0];
			$bu =~ s/\$//gi;
			$returner->{'budgets'}->{'total'} = $b;
			if ($circumstance eq 'total') {
				$returner->{'circumstance'} = 'total';
				$returner->{'budgeted'} = abs $bu;
				$returner->{'formatted_value'} = abs $value;
				last;
			}
		}
		elsif ($bud[0] =~ /[a-zA-Z]/gi) {

			if ($circumstance eq 'duration') {
				$returner->{'budgets'}->{'duration'} = $b;
				$returner->{'circumstance'} = 'duration';
				$bud[0] = 1 . $bud[0] unless $bud[0] =~ /[0-9]/;
				$returner->{'budgeted'} = &subs::time_abbrev_translator($bud[0],&subs::rightNow());
				if ($value != 0) {
					$returner->{'formatted_value'} = &subs::duration_sayer($value / 1000);
				}
				else {
					$returner->{'formatted_value'} = 0;
				}
				last;
			}
			elsif ($is_measure) {
				$returner->{'budget_name'} = $bud[0];
				$returner->{'budget_name'} =~ s/[0-9.]//gi;
				next unless $returner->{'budget_name'} eq $circumstance;
				$returner->{'budgeted'} = $bud[0];
				$returner->{'budgets'}->{$circumstance} = $b;
				$returner->{'circumstance'} = $circumstance;

				$returner->{'budgeted'} =~ s/[^0-9.]//gi;
				$returner->{'formatted_value'} = sprintf("%.3f", $value) . $circumstance;
				last;
			}
		}
		else {
			$returner->{'budgets'}->{'occurences'} = $b;

			if ($circumstance eq 'occurences') {
				$returner->{'circumstance'} = 'occurences';
				$returner->{'budgeted'} = $bud[0];
				$returner->{'formatted_value'} = abs $value;
				last;
			}
		}
	}

	if ($returner->{'budget'} && $returner->{'budgeted'}) {
		if ($returner->{'duration'} eq $returner->{'scope'} && $returner->{'circumstance'} eq $circumstance) {
			$returner->{'is_scope'} = 'yes';
		}

		$returner->{'expected'} = sprintf("%.19f",$returner->{'budgeted'} / $returner->{'duration'});
		$returner->{'formatted_budgeted'} = sprintf("%.3f", $returner->{'expected'} * $returner->{'scope'}) . ($is_measure ? $circumstance : '') . '/' . $returner->{'scope_name'};
		$returner->{'formatted_budgeted'} = &subs::duration_sayer($returner->{'expected'} * $returner->{'duration'} / 1000) . '/' . $returner->{'scope_name'} if $circumstance eq 'duration';
		$returner->{'actual'} = sprintf("%.19f", $returner->{'value'} / $returner->{'scope'});
		$returner->{'threshold'} = $returner->{'expected'} * $returner->{'scope'};
		$returner->{'eval'} = $returner->{'actual'} - $returner->{'expected'};
		$returner->{'timestamp'} = $timestamp;
		if (!$returner->{'fixed'} && $scope ne $returner->{'scope_name'} && $returner->{'circumstance'} eq $circumstance) {
			$returner->{'is_scope'} = 'no';
			my $scoped = $returner->{'scope'} / &subs::time_abbrev_translator(1 . $scope ,&subs::rightNow());
			$returner->{'expected'} = $returner->{'expected'} * $scoped;
			$returner->{'actual'} = $returner->{'actual'} * $scoped;
			$returner->{'expected'} = sprintf("%.19f",$returner->{'budgeted'} / ( $returner->{'duration'} * $scoped));
			$returner->{'actual'} = sprintf("%.19f", ($returner->{'value'} * $scoped) / ($returner->{'scope'} * $scoped));
		}
		# A budget locked to the calendar is read against a period still running:
		# on Monday a week holds a seventh of its value, so holding that part against
		# the whole week's target would call an on-pace start a collapse and leave
		# nothing meaningful to read until the week is done. The pace is read
		# instead - the part of the period the moment stands at - and the target is
		# prorated by that same part, so being on track means the value has reached
		# its share of the period so far, and the projection carries the pace to the
		# period's end. An unlocked window rolls a whole period back from now, so it
		# is already run and its pace is 1, as is any block before or after now.
		# Every column is read this way, not only the one the budget is set to: a
		# weekly budget graphed over the month is still a part-run month, and its
		# column reads the same way (the target was scaled to the column above).
		#
		# The first stretch of a period carries no target, since so little is due that
		# a single blip reads as far ahead of pace, and that stretch is often spent
		# asleep or otherwise away from it. The budget is spread over what is left: a
		# day's first two fifths are the night (so its target only starts around nine
		# in the morning), an hour's first quarter, and the longer clocks their first
		# tenth. The projection keeps the exact elapsed, so it still reads the whole
		# period rather than only the part not slept through.
		my %pace_floor = ( hour => 0.25, day => 0.4, week => 0.1, month => 0.1, year => 0.1 );
		my $unit = $scope ? &subs::timespan_widener($scope) : $returner->{'scope_name'};
		my $elapsed = 1;
		if ($ts eq 'this' && ($settings->{'s_lock'} || '') eq 'on' && $unit =~ /^(?:hour|day|week|month|year)$/) {
			(undef, undef, $elapsed) = &subs::period_bounds($unit, $timestamp);
		}
		# a fixed level is not a period being run: it is not prorated, and its pace
		# is not carried anywhere
		$elapsed = 1 if $returner->{'fixed'};
		my $floor = $pace_floor{$unit} // 0.1;
		my $early = ($elapsed > 0 && $elapsed <= $floor) ? 1 : 0;
		my $pace_elapsed = $early ? 0 : (($elapsed - $floor) / (1 - $floor));
		$pace_elapsed = 0 if $pace_elapsed < 0;
		$pace_elapsed = 1 if $pace_elapsed > 1;
		# the whole target the column's value is held against - already scaled to the
		# column's own period when the budget is set to a different one
		my $full_target = $returner->{'expected'} * $returner->{'scope'};
		$returner->{'elapsed'} = $elapsed;
		$returner->{'early'} = $early;
		$returner->{'pace_floor'} = $floor;
		$returner->{'progress'} = sprintf('%.0f', $elapsed * 100);
		$returner->{'on_target'} = sprintf('%.19f', $full_target * $pace_elapsed);
		$returner->{'on_track'} = ($returner->{'value'} >= $returner->{'on_target'}) ? 'yes' : 'no';
		$returner->{'projected'} = $elapsed > 0 ? sprintf('%.19f', $returner->{'value'} / $elapsed) : $returner->{'value'};
		my $pace_format = sub {
			my $n = shift;
			return '-' unless defined $n;
			return &subs::duration_sayer($n / 1000) if $circumstance eq 'duration';
			return &subs::price_formatter($n) if $circumstance eq 'total';
			return sprintf('%.1f', $n);
		};
		$returner->{'formatted_projected'} = $pace_format->($returner->{'projected'});
		$returner->{'formatted_on_target'} = $early ? '0' : $pace_format->($returner->{'on_target'});
		# The status and the graph line are held against the share of the target due
		# by now, not the whole of it, so an on-pace start reads as on pace rather
		# than a collapse; formatted_budgeted still names the whole period.
		$returner->{'full_expected'} = $returner->{'expected'};
		$returner->{'threshold'} = $full_target * $pace_elapsed;
		if ($early) {
			$returner->{'expected'} = 0;
		}
		elsif ($elapsed > 0 && $elapsed < 1 && $returner->{'expected'} > 0) {
			$returner->{'expected'} = sprintf('%.19f', $returner->{'expected'} * $pace_elapsed);
		}
		$returner->{'eval'} = $returner->{'actual'} - $returner->{'expected'};
		$returner = &budget_status_maker($returner);
		# A ceiling reads the mirror of the floor the status table is written for:
		# at or under the target is settled, over it is the alarm. Re-read the status
		# from the value against the target, not from the ratio.
		if (($returner->{'direction'} || 'floor') eq 'ceiling') {
			my $target = $returner->{'budgeted'} || 0;
			my $value = $returner->{'value'} || 0;
			$returner->{'on_track'} = ($value <= $target) ? 'yes' : 'no';
			my $ceiling = 'budgeted';
			if ($target > 0 && $value > $target * 1.2) { $ceiling = 'overkill'; }
			elsif ($target > 0 && $value > $target) { $ceiling = 'burnt_out'; }
			$returner = &{$gb::budget_statuses->{$ceiling}->{'notifier'}}($returner);
		}
	}
	else {
	#	$returner = {};
	}
	return $returner;
}


sub budget_status_maker($returner) {
	# a target of nothing - a period only just opened, or a budget of zero - has
	# nothing to fall behind: the value is read as on track, rather than the
	# ratio's 0 >= 0 landing on "overkill"
	if (!defined $returner->{'expected'} || $returner->{'expected'} <= 0) {
		return &{$gb::budget_statuses->{'budgeted'}->{'notifier'}}($returner);
	}
	my $status;
	if ($returner->{'actual'} < $returner->{'expected'} - ( $returner->{'expected'} * .0000000001) && $returner->{'actual'} >= $returner->{'expected'} - ($returner->{'expected'} * .2)) {
		$status = 'budgeted';
		$returner->{'synth'} = 'play -v .3 "| sox -n -p synth .51 sine 391 && play | sox -n -p synth .51 triangle 500"';
	}
	elsif ($returner->{'actual'} >= $returner->{'expected'} * 2) {
		$status = 'overkill';
		$returner->{'synth'} = 'play -v .15 "| sox -n -p synth .51 pinknoise 1125 && play | sox -n -p synth .51 whitenoise 100"';
	}
	elsif ($returner->{'actual'} >= $returner->{'expected'} * 1.2) {
		$status = 'burnt_out';
		$returner->{'synth'} = 'play -v .15 "| sox -n -p synth .51 square 125 && play | sox -n -p synth .51 square 100"';
	}
	elsif ($returner->{'actual'} >= $returner->{'expected'}) {
		$status = 'accomplished';
		$returner->{'synth'} = 'play -v .15 "| sox -n -p synth .26 pluck 329.64 && play | sox -n -p synth .26 pluck 391.99 && play | sox -n -p synth .26 pluck 369.99 && play | sox -n -p synth .26 pluck 293.672"';
	}
	elsif ($returner->{'actual'} <= $returner->{'expected'} / 4) {
		$status = 'abandoned';
		$returner->{'synth'} = 'play -v .15 "| sox -n -p synth .51 triangle 261.64 && play | sox -n -p synth .51 triangle 261.64"';
	}
	elsif ($returner->{'actual'} <= $returner->{'expected'} / 2) {
		$status = 'neglected';
		$returner->{'synth'} = 'play -v .15 "| sox -n -p synth .26 saw 349.23 && play | sox -n -p synth .26 saw 329.63 && play | sox -n -p synth .26 saw 415.3 && play | sox -n -p synth .26 saw 439.99"';
	}
	elsif ($returner->{'actual'} <= $returner->{'expected'}) {
		$status = 'achievable';
		$returner->{'synth'} = 'play -v .15 "| sox -n -p synth .26 pluck 293.67 && play | sox -n -p synth .26 pluck 349.23 && play | sox -n -p synth .26 pluck 349.23 && play | sox -n -p synth .26 pluck 311.13"';
	}
	$returner = &{$gb::budget_statuses->{$status}->{'notifier'}}($returner);

	return $returner;
}

get '/manager/budget/autocalc' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $circumstance = $c->param('circumstance');
	&subs::cache_delete({ app => $app, context => 'autocalc', subcontext => $circumstance });
	&subs::cache_delete({ app => $app, context => 'budget', subcontext => $circumstance });
	my $returner = &budget_autocalc({
		app => $app,
		circumstance => $circumstance,
	});
	$c->render(json => $returner );
};

sub budget_autocalc($data) {
	my $app = $data->{'app'};
	my $scope = $data->{'scope'};
	my $circumstance = $data->{'circumstance'};
	my $timestamp = $data->{'timestamp'};
	my $server_time = &subs::rightNow();
	if (my $cache = &subs::cache_get({ app => $app, context => 'autocalc', subcontext => $circumstance })) {
		return $cache;
	}
	my $returner = {
		minute => { symbol => 'm' },
		hour => { symbol => 'h' },
		day => { symbol => 'd' },
		week => { symbol => 'w' },
		month => { symbol => 'M' },
		year => { symbol => 'y' },
	};
	my $settings = &subs::settings_grabber({ app => $app });
	# The six windows this reads, named once so 'data' (added below) is never
	# mistaken for one of them.
	my @windows = keys %{$returner};
	# A measure reads with its own calc (steps summed, weight averaged); every other
	# circumstance is a budget mode and reads the plain way.
	my $is_measure = !( $circumstance eq 'occurences' || $circumstance eq 'duration' || $circumstance eq 'total' );
	my $mcalc = $is_measure ? &measure_calc_for($app, $circumstance, $settings->{'s_calc'}) : undef;
	# The whole history, not the last thousand: a window can reach a year back, and
	# the cap left the long scopes reading only the recent stretch. Read by
	# timestamp (app,timestamp is indexed) and only the columns the walk needs.
	my $cols = 'timestamp';
	$cols .= ',duration' if $circumstance eq 'duration';
	$cols .= ',total' if $circumstance eq 'total';
	$cols .= ',measures' if $is_measure;
	my $appts = $data->{'appts'} || &subs::db_query("select $cols from appointments where app = ? order by timestamp ASC", $app)->hashes;
	if ($scope && $timestamp) {
		my $duration = &subs::time_abbrev_translator(1 . $scope, $server_time);
		my $beginning = $server_time - ( $duration * ($settings->{'s_scope_count'} || 1) );
		@{$appts} = grep { $_->{'timestamp'} > $beginning } @{$appts};
	}

	# One pass to number each appointment and pull the value the walk slides over:
	# a duration, an amount, or a measure's summed samples (with the sample count,
	# so an averaged window can tell a level from an empty one). An appointment
	# with no measures is left out of a measure's walk - it offers that measure
	# nothing, and an averaged window may not be read from it.
	my @rows;
	foreach my $appt ( @{$appts} ) {
		my ($sum, $samples) = (0, 0);
		if ($circumstance eq 'duration') {
			$sum = abs( $appt->{'duration'} || 0 );
		}
		elsif ($circumstance eq 'total') {
			$sum = $appt->{'total'} + 0;
		}
		elsif ($is_measure) {
			next unless $appt->{'measures'};
			unless ($appt->{'measured'}) {
				$appt->{'measures'} = eval { return decode_json $appt->{'measures'} } || [];
				$appt->{'measured'} = 'yes';
			}
			foreach my $m ( @{$appt->{'measures'}} ) {
				next unless defined $m->{$circumstance};
				$sum += $m->{$circumstance};
				$samples++;
			}
		}
		push @rows, { ts => ($appt->{'timestamp'} + 0), sum => $sum, samples => $samples };
	}
	@rows = sort { $a->{'ts'} <=> $b->{'ts'} } @rows;
	my $n = scalar @rows;

	foreach my $r ( @windows ) {
		my $width = &subs::time_abbrev_translator(1 . $returner->{$r}->{'symbol'}, $server_time);
		$returner->{$r}->{'duration'} = $width;
		my $half = $width / 2;
		# A window per appointment, walked with two pointers over the sorted rows:
		# as the appointment moves forward both edges move forward too, so every
		# window is read in one pass - O(n) a window, not the O(n^2) scan of the
		# whole list that made the full history too slow to read.
		my ($lo, $hi, $wsum, $wsamples) = (0, 0, 0, 0);
		my ($total, $count) = (0, 0);
		for (my $k = 0; $k < $n; $k++) {
			my $right = $rows[$k]->{'ts'} + $half;
			my $left = $rows[$k]->{'ts'} - $half;
			while ($hi < $n && $rows[$hi]->{'ts'} <= $right) {
				$wsum += $rows[$hi]->{'sum'};
				$wsamples += $rows[$hi]->{'samples'};
				$hi++;
			}
			while ($lo < $hi && $rows[$lo]->{'ts'} < $left) {
				$wsum -= $rows[$lo]->{'sum'};
				$wsamples -= $rows[$lo]->{'samples'};
				$lo++;
			}
			my $value;
			if ($circumstance eq 'occurences') {
				$value = $hi - $lo;
			}
			elsif ($is_measure && $mcalc eq 'average') {
				# an averaged measure is read only from a window that holds a
				# sample; an empty one is no level at all and is left out
				next unless $wsamples;
				$value = $wsum / $wsamples;
			}
			else {
				$value = $wsum;
			}
			$total += $value;
			$count++;
		}
		$returner->{$r}->{'result'} = $count ? ($total / $count) : 0;
		if ($circumstance eq 'occurences') {
			$returner->{$r}->{'formatted_result'} = sprintf("%.3f", $returner->{$r}->{'result'}) . '/' . $r;
		}
		elsif ($circumstance eq 'total') {
			$returner->{$r}->{'formatted_result'} = &subs::price_formatter( $returner->{$r}->{'result'} ) . '/' . $returner->{$r}->{'symbol'};
		}
		elsif ($circumstance eq 'duration') {
			$returner->{$r}->{'formatted_result'} = &subs::duration_sayer($returner->{$r}->{'result'} / 1000) . '/' . $r;
		}
		else {
			$returner->{$r}->{'formatted_result'} = sprintf("%.3f", $returner->{$r}->{'result'}) . $circumstance . '/' . $r;
		}
	}

	$returner->{'data'} = {};

	$returner->{'data'}->{'circumstance'} = $circumstance;
	$returner->{'data'}->{'app'} = $app;
	$returner->{'data'}->{'formatted_app'} = &subs::format_name($app);
	$returner->{'data'}->{'timestamp'} = &subs::rightNow();

	&subs::cache_set({app => $app, context => 'autocalc', subcontext => $circumstance }, $returner);
	return $returner;
}

get '/manager/notifications/list' => sub($c) {
	my $content = &notification_grabber({});
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'notifications', title => 'Notifications', contents => $content },$c->param('timestamp'));
	$c->render(text => $contents);
};

get '/manager/notes' => sub($c) {
	# Every note, newest first: the plain rows subs::voice_note_store and the app's
	# own input write. Notes are no longer appointments - a note is just its text.
	my $notes = &subs::db_query('select text, timestamp, uuid from notes order by timestamp desc limit 300')->hashes;
	my $content = $c->render_to_string(
		template => 'notes/notes',
		notes => $notes
	);
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'notes', title => 'Notes', contents => $content }, $c->param('timestamp'));
	$c->render(text => $contents);
};

post '/manager/note_save' => sub($c) {
	# Write a note by hand, or save one being edited: a uuid that is already a note
	# updates in place, anything else is a new note. Every open Notes window is
	# refreshed, so the list stays live.
	my $uuid = $c->param('uuid');
	my $text = $c->param('text');
	$text = '' unless defined $text;
	$text =~ s/\r\n/\n/g;
	$text =~ s/^\s+|\s+$//g;
	my $now = &subs::rightNow();
	my $exists = $uuid ? &subs::db_select('notes', ['uuid'], { uuid => $uuid })->hash : undef;
	my $created = 0;
	if ($exists && $exists->{'uuid'}) {
		&subs::db_update('notes', { text => $text, server_time => $now }, { uuid => $uuid });
	}
	else {
		$uuid = &subs::random_string_creator(21);
		&subs::db_insert('notes', {
			uuid => $uuid,
			app => 'notes',
			text => $text,
			timestamp => $now,
			server_time => $now
		});
		$created = 1;
	}
	&Websocket::send('tab', { console => 'notesReload();' });
	$c->render(json => { uuid => $uuid, text => $text, created => $created });
};

post '/manager/note_delete' => sub($c) {
	# The Notes app's X (two-click: arm, then delete). Notes live in their own
	# table now, so this is scoped to it.
	my $uuid = $c->param('uuid');
	&subs::db_delete('notes', { uuid => $uuid });
	&Websocket::send('tab', { console => 'notesReload();' });
	$c->render(json => { uuid => $uuid });
};

post '/manager/note_to_appt' => sub($c) {
	# A note dragged onto an appointment window. Dropped on one of the window's
	# appointment rows (an .appointment_detail, which carries its own uuid) the
	# note's text is appended to THAT appointment's notes; dropped anywhere else on
	# the window it becomes a new appointment for the app. Either way the notes are
	# encrypted exactly the way manager_reset encrypts a reset's notes.
	my $uuid = $c->param('uuid');
	my $app = &subs::unformat_name($c->param('app'));
	my $appt_uuid = $c->param('appt_uuid');
	my $note = &subs::db_select('notes', undef, { uuid => $uuid })->hash;
	return $c->render(json => { error => 'no such note' }) unless $note && defined $note->{'text'};
	my $text = $note->{'text'};
	my $suds = $c->session('suds');
	my $now = &subs::rightNow();
	if ($appt_uuid) {
		my $appt = &subs::db_select('appointments', undef, { uuid => $appt_uuid })->hash;
		return $c->render(json => { error => 'no such appointment' }) unless $appt && $appt->{'uuid'};
		my $existing = $appt->{'notes'} ? &subs::note_decrypter($suds, $appt->{'notes'}, $appt->{'server_time'}) : '';
		$existing .= "\n" if $existing =~ /\S/;
		&subs::db_update('appointments', { notes => &subs::note_encrypter($suds, $existing . $text), server_time => $now }, { uuid => $appt->{'uuid'} });
		&Websocket::send('tab', { console => 'appointmentDetailGrabber("' . $app . '","' . $appt->{'uuid'} . '");' });
		return $c->render(json => { app => $app, uuid => $appt->{'uuid'}, created => 0 });
	}
	my $new_uuid = &subs::random_string_creator(21);
	&subs::db_insert('appointments', {
		app => $app,
		timestamp => $now,
		server_time => $now,
		type => 'note',
		pos => &subs::setting_grabber({ app => $app, setting => 'pos' }),
		notes => &subs::note_encrypter($suds, $text),
		uuid => $new_uuid,
		seen => 'yes'
	});
	&Websocket::send('tab', { console => 'appointmentDetailGrabber("' . $app . '","' . $new_uuid . '");' });
	$c->render(json => { app => $app, uuid => $new_uuid, created => 1 });
};

sub notification_grabber($data) {

	my $timestamp = &subs::rightNow();
	my @notifications;
	my $settings = &subs::settings_grabber({ app => 'notifications', benign => 1 });
	my $notifications = { titles => [], apps => [], settings => $settings };
	my ($db,$database,$sql) = &subs::database_grabber();
	my $q = &subs::db_query('select * from notifications order by timestamp DESC LIMIT 100');
	my $more_notifications = $q->hashes;
	if ($device eq 'mobile') {
		my $nl = `termux-notification-list`;
		my $notifications = decode_json($nl);
		foreach my $n ( @{$notifications} ) {
			if ($n->{'title'} && !grep { $_->{'id'} eq $n->{'id'} } @{$more_notifications}) {
				my $ts = &subs::ago_calc($n->{'when'},$timestamp);
				&subs::db_insert('notifications', {
					id => $n->{'id'},
					app => &subs::unformat_name($n->{'title'}),
					timestamp => $ts,
					tag => $n->{'tag'},
					message => $n->{'content'},
					title => $n->{'title'},
					key => $n->{'key'},
					image => "/images/make believe/face.png",
					uuid => &subs::random_string_creator(20)
				});
			}
		}
	}

	$q = &subs::db_query('select * from notifications order by timestamp DESC');
	$more_notifications = $q->hashes;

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
	return $notifications;
}

post '/manager/notifications/remove' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $tag = $c->param('tag');
	my $title = $c->param('title');
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $server_time = $c->param('server_time');
	my $scope = $c->param('scope');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $deletions = [];
	if ($tag) {
		if ($device eq 'mobile') {
			`termux-notification-remove $tag`;
		}
	}
	if ($scope eq 'all') {
		my $notifications = &notification_grabber({ delete => 'yes' });
		foreach my $n ( @{$notifications->{'list'}} ) {
			&subs::db_delete('notifications', { uuid => $n->{'uuid'} });
			push @{$deletions}, $n->{'uuid'};
			&deletion_registration({ table => 'notifications', uuid => $n->{'uuid'}, server_time => $n->{'server_time'} });
		}
	}
	else {
		&subs::db_delete('notifications', { timestamp => $timestamp, title => $title, uuid => $uuid });
		&deletion_registration({ table => 'notifications', uuid => $uuid, server_time => $server_time });
		push @{$deletions}, $uuid;
	}
	$c->render(json => $deletions );
};

get '/manager/notifications/filter' => sub($c) {
	my $app = $c->param('app');
	&subs::setting_setter({ app => 'notifications', setting => 'filter', value => $app });
	my $returner = notification_grabber({});
	$c->render(json => $returner);
};

get '/manager/notifications/search' => sub($c) {
	my $search = $c->param('search');
	&subs::setting_setter({ app => 'notifications', setting => 'search', value => $search });
	my $returner = &notification_grabber({});
	$c->render(json => $returner);
};

get '/manager/notifications/scroll' => sub($c) {
	my $returner = &notification_grabber({ scroll => 'down', position => $c->param('position') });
	$c->render(json => $returner);
};

get '/manager/configure/backup_now' => sub($c) {

	unless ($c->param('reason')) {
		$c->param('reason' => 'backup');
	}
	else {
		my $remote_ip = $c->tx->remote_address;
	}
	my $disposition = &subs::backup_now($c);
	$c->render(json => $disposition);
};

post '/manager/configure/delete_backup' => sub($c) {

	my $backup = $c->param('filename');
	if (-e $backup) {
		`shred -u $backup`;
	}
	$c->render(text => 'backup deleted');
};


get '/manager/appointment_viewer' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $readable = $c->param('readable');
	my $timeshift = $c->param('timeshift');
	my $scope = $c->param('scope');
	my $sorts = $c->param('sorts');
	my $time_machine = $c->param('time_machine');
	my $filter = $c->param('filter');
	my $account = $c->param('account');
	my $project = $c->param('project');
	my $appt_view_toggle = $c->param('appt_view_toggle');
	my $layout = $c->param('layout');
	my $stats = eval { return decode_json $c->param('stats') } || {};
	my $timeshift_max;
	my $chosen_appts;
	if ($c->param('appts')) {
		$chosen_appts = decode_json $c->param('appts');
	}
	else { $chosen_appts = \@appointments; }
	if ($time_machine) {
		$timestamp = &subs::ago_calc($time_machine,$timestamp);
	}
	# The centre the time machine alone stands for. The timeline writes a slide back
	# into #time_machine as a relative string, and that string must anchor here -
	# anchoring it on the final centre would fold the separate timeshift into it,
	# and the server would apply the timeshift a second time on every poll, so the
	# view marched further back with every slide.
	my $time_machine_timestamp = $timestamp;
	if ($timeshift && $timeshift =~ /[0-9]/) {
		$timestamp = &subs::ago_calc($timeshift,$timestamp);
	#	$timestamp = $timestamp - ($timeshift);
	}
	my $period = eval { &subs::time_span($scope, $timestamp) };

	my $appts = &log_reader({
		appts => $chosen_appts,
		project => $project,
		account => $account,
		scope => $scope,
		sorts => $sorts,
		'timestamp' => $timestamp,
		filter => $filter,
		appt_view_toggle => $appt_view_toggle,
		view => 'appointment_viewer',
		stats => $stats
	});
	$appts->{'__specs'}->{'layout'} = $layout;
	$appts->{'__specs'}->{'time_machine_timestamp'} = $time_machine_timestamp;
	if ($appts->{'updateable'} eq 'no') {
		$c->render(json => { updateable => 'no', '__specs' => $appts->{'__specs'} });
		$c->rendered;
		return;
	}
	my @results;
	my @log_watch;
	foreach my $a (@{$chosen_appts}) {
		next if $appts->{$a}->{'setting'}->{'visible'} eq 'unchecked';



		foreach my $type (qw/list/) {
			last unless $appts->{$a}->{$type};
			if (@{$appts->{$a}->{$type}} && scalar @{$appts->{$a}->{$type}} > 0) {
				if (my @present = grep { $_->{'timestamp'} > $period && $_->{'timestamp'} < ($timestamp + ($timestamp - $period)) } @{$appts->{$a}->{$type}}) {
					$appts->{$a}->{$scope . '_occurrences'} = scalar @present;

					foreach my $p (@present) {

						$p->{'formatted_name'} = &subs::format_name($p->{'app'});

						my $point = $p->{'timestamp'} - $period;
						my $total = $timestamp - $period;
						my $percent = $point / $total;
						$appts->{$a}->{$scope . '_percent'} = $percent;
						if ($p->{'duration'}) {
							my $point = $p->{'timestamp'} - $p->{'duration'} - $period;
							my $total = $timestamp - $period;
							my $percent = $point / $total;
							$p->{$scope . '_start_percent'} = $percent;
						}


						$p->{$scope . '_percent'} = $percent;
						$p->{$scope . '_occurrences'} = $appts->{$a}->{$scope . '_occurrences'};
						$p->{'start_notes'} = undef;
						$p->{'end_notes'} = undef;

						if ($p->{'type'} eq 'transaction') {
							if ($p->{'amount'} && !$p->{'tax'} && $p->{'total'} > $p->{'amount'}) {
								$appts->{$a}->{$scope . '_tax' } += sprintf("%.2f",($p->{'amount'} * 1.13) - $p->{'amount'});
							}
							$appts->{$a}->{$scope . '_tax' } += sprintf("%.2f", ($p->{'tax'})) if $p->{'tax'};
							$appts->{$a}->{$scope . '_total' } += unformat_number($p->{'total'} || $p->{'amount'}) if $p->{'total'} || $p->{'amount'};
							$appts->{$a}->{$scope . '_amount' } += unformat_number($p->{'amount'}) if $p->{'amount'};
						}
						$appts->{$a}->{$scope . '_quantity' } += $p->{'quantity'} if $p->{'_occurrences'};
						$appts->{$a}->{'since'} = ($timestamp - $p->{'timestamp'}) / 1000;
						if ($p->{'type'} =~ 'start|pause|record' ) {
							$appts->{$a}->{'setting'}->{'status'} = $p->{'type'};
							$appts->{$a}->{$scope . '_duration'} += $timestamp - $p->{'timestamp'};
							$appts->{$a}->{'formatted_since'} = &subs::duration_sayer(($timestamp - $p->{'timestamp'}) / 1000);

						}
						else {
							$appts->{$a}->{$scope . '_duration'} += abs $p->{'duration'} || $appts->{$a}->{'setting'}->{$scope . '_duration'} if (abs $p->{'duration'} || $appts->{$a}->{'setting'}->{$scope . '_duration'});
							$appts->{$a}->{'formatted_since'} = &subs::duration_sayer(($timestamp - $appts->{$a}->{'last_reset'}) / 1000) if $appts->{$a}->{'last_reset'};
						}
						$appts->{$a}->{'formatted_since'} = 'in ' . $appts->{$a}->{'formatted_since'} if ($timestamp - $p->{'timestamp'}) < 0;

						$appts->{$a}->{$scope . '_timestamp'} = $p->{'timestamp'};

						if ($sorts eq 'log') {
							push @{$appts->{'__logwatch'}}, $p;
						}
						foreach my $ts ( &subs::time_span_list() ) {
							if ($type eq 'list') {
								$appts->{'__stash'}->{$ts . '_total_' . $sorts} += (unformat_number($p->{'total'} || $p->{'amount'})) if $p->{'total'} || $p->{'amount'};
							}
							else {
								$appts->{'__stash'}->{$ts . '_total_' . $sorts} += -(unformat_number($p->{'total'} || $p->{'amount'})) if $p->{'total'} || $p->{'amount'};
							}

						}
						$appts->{$a}->{$scope . '_duration_percent'} =  ($appts->{$a}->{$scope . '_duration'} / abs &subs::time_span($scope, 0)) * 100 if $appts->{$a}->{$scope . '_duration'};
						$appts->{$a}->{$scope . '_duration_percent'} = sprintf("%.2f",$appts->{$a}->{$scope . '_duration_percent'}) . "%" if ($appts->{$a}->{$scope . '_duration_percent'} );
					}
				}

			}
			$appts->{$a}->{$scope . '_formatted_duration'} = &subs::duration_sayer($appts->{$a}->{$scope . '_duration'} / 1000) if $appts->{$a}->{$scope . '_duration'};
		}
	};
	$appts->{'__specs'}->{'pseudonyms'} = &pseudonym_maker('viewer','');
	my $clothesline = eval { return decode_json &subs::setting_grabber({ app => '__president', setting => 'clothesline' }) } || [];
	if ($c->param('background_images') eq 'on') {
		$appts->{'__specs'}->{'backgrounds'} = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
		$appts->{'__specs'}->{'background'} = $appts->{'__specs'}->{'backgrounds'}->[rand(scalar @{$appts->{'__specs'}->{'backgrounds'}})];
	}
	$c->render(
		json => {
			appts => $appts,
			timestamp => $timestamp,
			clothesline => $clothesline
		}
	);
};

get '/manager/tasks' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $tasks = &subs::task_grabber($app);
	$c->render(json => $tasks);
};


post '/manager/tasks' => sub ($c) {
	my $server_time = $c->param('server_time') || &subs::rightNow();
	$c->param('server_time' => $server_time);
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		&remote_relay_request($c, { dissemination => 'yes', server_time => $server_time });
	}, { name => 'task remote relay' });
	my $papp = &subs::unformat_name($c->param('papp'));
	my $app = &subs::unformat_name($c->param('app'));
	# A checkbox change reads the whole tasks row, edits it and writes it back,
	# and the prefork workers can run two at once: one would read before the
	# other wrote and drop the other's check. A per-app lock serializes them on
	# this machine; the shared server_time does the same across machines.
	my $task_lock = &subs::home('~/.president/.task_lock_' . &subs::shorthand_name($app || 'app', 20));
	my $task_lock_fh;
	open($task_lock_fh, '>>', $task_lock);
	flock($task_lock_fh, LOCK_EX) if $task_lock_fh;

	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $name = $c->param('name');
	my $value = $c->param('value');
	my $colour = $c->param('colour');
	my $tasks = &subs::task_writer($c,{
		papp => $papp,
		app => $app,
		timestamp => $timestamp,
		uuid => $uuid,
		name => $name,
		value => $value,
		colour => $colour,
		project => $c->param('project'),
		account => $c->param('account'),
		movement => $c->param('movement'),
		server_time => $server_time
	});

	my $tasks_json = encode_json $tasks;
	# the row wears the same server_time every machine recorded the change under,
	# so a later database merge compares like with like and cannot let one
	# machine's older copy win a tie the clocks decided
	&subs::setting_setter({ app => $app, setting => 'tasks', value => $tasks_json, server_time => $server_time });
	flock($task_lock_fh, LOCK_UN) if $task_lock_fh;
	close($task_lock_fh) if $task_lock_fh;
	$c->render(json => &subs::task_grabber($papp));

};


post '/manager/tasks/delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $papp = $c->param('papp');
	my $tasks_json = &subs::setting_grabber({ app => $app, setting => 'tasks' }) || '[]';
	my $tasks =  decode_json $tasks_json;
	@{$tasks} = grep { $_->{'uuid'} ne $uuid } @{$tasks};
	$tasks_json = encode_json $tasks;
	&subs::setting_setter({ app => $app, setting => 'tasks', value => $tasks_json });
	$c->render(json => &subs::task_grabber($papp));
};

get '/manager/appointment_measures' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $timestamp = $c->param('timestamp');

	my $appts = &log_reader({ app => $app, view => 'centre_view' });
	$appts->{$app}->{'settings'}->{'ia'} = eval { return decode_json $appts->{$app}->{'setting'}->{'ia'} } || {};




	$appts->{$app}->{'setting'}->{'app_measures'} = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
	$c->render(
		template => 'apps/app_measures',
		settings => $appts->{$app}->{'setting'},
		a => $app,
		appts => $appts
	);
};

get '/manager/appointment_details' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $timestamp = $c->param('timestamp');
	my $time_machine = $c->param('time_machine');
	my $timeshift = $c->param('timeshift');
	my $scope = $c->param('scope');
	my $sorts = $c->param('sorts');
	my $filter = $c->param('filter');
	my $uuid = $c->param('uuid');

	if ($time_machine) {
		$timestamp = &subs::ago_calc($time_machine,$timestamp);
	}
	if ($timeshift) {
		$timeshift = &subs::time_abbrev_translator($timeshift);
		$timestamp = $timestamp - ($timeshift);
	}
	my $appts = &log_reader({ uuid => $uuid, app => $app, filter => $filter, timeshift => $timeshift, timestamp => $timestamp, sorts => $sorts, scope => $scope, view => 'appointment_details' });
	my @details;
	my $pseudonyms = &pseudonym_maker('viewer', '');
	my $settings = $appts->{$app}->{'setting'};
	$settings->{'home_plate'} = eval { return decode_json $settings->{'home_plate'} } || {};
	my $main_home_plate = eval { return decode_json &subs::setting_grabber({ app => 'me', setting => 'home_plate' }) } || {};
	push @details, @{$appts->{$app}->{'list'}} if $appts->{$app}->{'list'};
	my $sum = scalar @details;
	foreach my $d ( @details ) {
		if ($d->{'files'}) {

			$sum += scalar @{$d->{'files'}};
		}
	}


	#splice @details, 10;



	my $models = &subs::db_query('select * from model where app=? order by timestamp desc', $app)->hashes;
	my $options = &subs::db_query('select * from option where app=? order by timestamp desc', $app)->hashes;
	my $option_categories = &subs::db_query('select * from option_category where app=? order by timestamp desc', $app)->hashes;
	foreach my $mo ( @{$models}, @{$options} ) {
		$mo->{'characteristics'} = eval { return decode_json $mo->{'characteristics'} } || [];
		if (my @oc = grep { $_->{'name'} eq 'option_category' } @{$mo->{'characteristics'}}) {
			$mo->{'option_category'} = $oc[0]->{'value'};
		}
		else {
			$mo->{'option_category'} = 'uncategorized';
		}
	}

	my $home_plate = &subs::setting_grabber({ app => 'me', setting => 'home_plate' });
	my $hp = eval { return decode_json $home_plate } || {};
	foreach my $l ( @details ) {
		if ($l->{'data'}) {
			$l->{'data'} = eval { return decode_json $l->{'data'} } || $l->{'data'};
		}
		if ($l->{'duties'}) {
			$l->{'duties'} = eval { return decode_json $l->{'duties'} } || [];
		}
		$l->{'options'} = eval { return decode_json $l->{'options'} } || [];
		$l->{'model'} = eval { return decode_json $l->{'model'} } || {};
		$l->{'model'}->{'home_plate'} = eval { return decode_json &subs::setting_grabber({ app => &subs::unformat_name($l->{'model'}->{'name'}), setting => 'home_plate' }) } || {};
		my ($continental,$src);
		if ($l->{'source_uuid'}) {
			$continental = &subs::db_query('select * from continent where (app = ? and uuid like ?) or uuid like ? order by server_time',$app, $l->{'uuid'} . '%',$l->{'source_uuid'} . '%')->hashes;
			my $source = &subs::db_select('appointments', undef, { uuid => $l->{'source_uuid'} })->hashes->[0];
			$l->{'src'} = $source;
		}
		else {
			$continental = &subs::db_query('select * from continent where app = ? and uuid like ? order by timestamp',$app, $l->{'uuid'} . '%')->hashes;
		}
		$l->{'measures'} = eval { return decode_json $l->{'measures'} } || [];
		my @p = grep { $_->{'name'} eq $l->{'type'} } @{$pseudonyms};
		$l->{'total_distance'} = 0;
		my $last_visitor;
		my @homebase_plate;
		if ($main_home_plate->{'latitude'} && $main_home_plate->{'longitude'}) {
			my $hp = $main_home_plate;
			@homebase_plate = (deg2rad($hp->{'longitude'}), deg2rad(90 - $hp->{'latitude'}));
		}
		my $c_count = 0;
		foreach my $continent ( @{$continental} ) {
			if ($continent->{'latitude'}) {
				my $radius = $gb::planet_radius;
				my @home_plate;

				if ($l->{'model'}->{'home_plate'}->{'latitude'} && $l->{'model'}->{'home_plate'}->{'longitude'}) {
					my $hp = $l->{'model'}->{'home_plate'};
					@home_plate = (deg2rad($hp->{'longitude'}), deg2rad(90 - $hp->{'latitude'}));
				}
				elsif ($settings->{'home_plate'}->{'latitude'} && $settings->{'home_plate'}->{'longitude'}) {
					my $hp = $settings->{'home_plate'};
					@home_plate = (deg2rad($hp->{'longitude'}), deg2rad(90 - $hp->{'latitude'}));
				}
				else {
					@home_plate = (deg2rad($hp->{'longitude'}), deg2rad(90 - $hp->{'latitude'}));
				}
				my @visitor = (deg2rad($continent->{'longitude'}), deg2rad(90 - $continent->{'latitude'}));
				my $distance = sprintf("%.3f", great_circle_distance(@home_plate, @visitor, $radius));



				if ($main_home_plate->{'latitude'} && $main_home_plate->{'longitude'}) {
					$continent->{'home_distance'} = sprintf("%.3f", great_circle_distance(@homebase_plate, @visitor, $radius));
				}
				my ($speed,$increment_distance);
				if ($last_visitor->{'visitor'}) {
					$increment_distance = great_circle_distance(@visitor, @{$last_visitor->{'visitor'}}, $radius);
					$speed = &travel_speed_calculator({ distance => $increment_distance, start => $last_visitor->{'continent'}->{'timestamp'}, end => $continent->{'timestamp'} });
					$l->{'total_distance'} += sprintf("%.4f", $increment_distance);
					if ($speed) {
						$l->{'speed'} = &travel_speed_calculator({ distance => $l->{'total_distance'}, start => $continental->[0]->{'timestamp'}, end => $continental->[$c_count]->{'timestamp'} });
					}
				}


				$last_visitor = { visitor => \@visitor, continent => $continent };
				if ($continent->{'timestamp'} eq $l->{'timestamp'}) {
					$continent->{'timestamp'} = $continent->{'server_time'};
				}
				push @{$l->{'distance'}}, {
					server_time => $continent->{'server_time'},
					home_distance => $continent->{'home_distance'},
					distance => sprintf("%.4f", $distance),
					uuid => $continent->{'uuid'},
					timestamp => $continent->{'timestamp'},
					increment_speed => sprintf("%.2f", $speed),
					increment_distance => sprintf("%.2f", $increment_distance)
				};

			}
			$c_count++;
		}
		$l->{'pseudonym'} = $p[0];
		if ($l->{'type'} eq 'website') {
			$l->{'content'} = &subs::db_select('websites', [ 'internal_url' ], { timestamp => $l->{'timestamp'} })->{content}->{hash};
		}
	}

	$c->render(
		template => 'appointment_details',
		appts => $appts,
		a => $app,
		details => \@details,
		settings => $settings,
		models => $models,
		options => $options,
		option_categories => $option_categories,
		device => $device,
		remote_machines => &subs::db_select('remote_machines', undef, { connection => 'active' })->hashes
	);
};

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

post '/manager/delete_duty' => sub($c) {


	my $duuid = $c->param('duuid');
	my $server_time = $c->param('server_time');
	my $app_uuid = $c->param('app_uuid');
	my $app = &subs::unformat_name($c->param('app'));

	my $appt = &subs::db_select('appointments', undef, { uuid => $app_uuid, app => $app })->hashes->[0];
	my $duties = eval { return decode_json $appt->{'duties'} } || [];
	@{$duties} = grep { $_->{'duuid'} ne $duuid } @{$duties};

	my $jduties = encode_json $duties;

	&subs::db_update('appointments', { duties => $jduties, server_time => &subs::rightNow() }, { app => $app, uuid => $appt->{'uuid'} });
	$c->render(json => { duuid => $duuid });
};

post '/manager/configure/home_plate/save' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $app_uuid = $c->param('uuid');

	my $continent = &subs::db_select('continent', undef, { uuid => $uuid })->hashes->[0];
	my $homeplate = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate' }) } || {};

	my $data = {
		latitude => $continent->{'latitude'},
		longitude => $continent->{'longitude'},
		accurancy => $continent->{'accuracy'},
		uuid => $uuid
	};
	&subs::db_query('update continent set type=?, server_time=? where type=? and app=?', 'app', &subs::rightNow(), 'home_plate', $app);
	&subs::db_update('continent', { type => 'home_plate', server_time => &subs::rightNow() }, { uuid => $uuid });

	my $jplate = encode_json $data;
	&subs::setting_setter({ app => $app, setting => 'home_plate', value => $jplate });
	$c->render(json => $jplate);
};


post '/manager/configure/home_plate/manual' => sub($c) {
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $device = $c->param('device');
	my $app = $c->param('app');

	my $home_plate = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate', device => $device }) } || {};
	$home_plate->{$setting} = $value;

	my $jplate = encode_json $home_plate;
	&subs::setting_setter({ app => $app, device => $device, setting => 'home_plate', value => $jplate });
	$c->render(json => $home_plate);
};

post '/manager/configure/home_plate/settings' => sub($c) {
	my $home_plate = eval { return decode_json $c->param('home_plate') } || {};
	$home_plate->{'app'} = &subs::unformat_name($home_plate->{'app'});
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $settings = &subs::settings_grabber({ app => $app, settings => [ 'home_plate', 'home_plate_duties'] });
	my $home_plate_duties = eval { return decode_json $settings->{'home_plate_duties'} } || [];

	if (grep { $_->{'uuid'} eq $home_plate->{'uuid'} } @{$home_plate_duties}) {
		@{$home_plate_duties} = grep { $_->{'uuid'} ne $home_plate->{'uuid'} } @{$home_plate_duties};
	}
	push @{$home_plate_duties}, $home_plate;

	$settings->{'home_plate_duties'} = encode_json $home_plate_duties;
	&subs::setting_setter({ app => $app, setting => 'home_plate_duties', value => $settings->{'home_plate_duties'} });

	$home_plate = eval { return decode_json $settings->{'home_plate'} } || {};
	$settings->{'app_home_plate'} = $home_plate;
	$settings->{'home_plate'} = $home_plate->{'latitude'} . ' ' . $home_plate->{'longitude'};

	my $html = $c->render_to_string(
		template => 'configure/home_plate',
		app => $app,
		settings => $settings
	);

	$c->render(json => { home_plate => $home_plate, html => $html });

};

post '/manager/configure/home_plate/settings/delete' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');

	my $hpd = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'home_plate_duties' }) } || [];
	@{$hpd} = grep { $_->{'uuid'} ne $uuid } @{$hpd};
	#if (scalar @{$hpd} > 0) {
		my $jhpd = encode_json $hpd;
		&subs::setting_setter({ app => $app, setting => 'home_plate_duties', value => $jhpd });
	#}
	#else { &subs::setting_deleter({ app => $app, setting => 'home_plate_duties' }); }

	$c->render(text => 'ok');
};

post '/manager/palette' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $duty = $c->param('duty');
	my $value = $c->param('value');
	my $file = $c->param('file');
	my $type = $c->param('type');
	my $uuid = $c->param('uuid');
	my $returner = {};
	my $job = { ext => '.png' };
	my $image;
	my $duties = eval { return decode_json $c->param('duties') } || [];
	my $sd = &subs::home($config->{'start_dir'}) . &subs::random_string_creator() . $job->{'ext'};
	if ($type eq 'snapshot') {
	}
	else {
		$job = &rock_and_roll($c);
		my $data = $job->{'data'};
		$sd = &subs::home($config->{'start_dir'}) . &subs::random_string_creator() . $job->{'ext'};
		chomp $data;
		write_file($sd, $data);

	}
	my $original = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid })->hashes;
	my $files = eval { return decode_json $original->[0]->{'file'} } || [];
	foreach my $d ( @{$duties} ) {
		$duty = $d->{'duty'};
		$value = $d->{'value'};
		unless (grep { $_ eq $duty } qw/save copy/ ) {
			`magick $sd -$duty $value $sd`;
		}
	}
	if ($duty eq 'copy') {
		foreach my $fi ( @{$files} ) {
			my $f = $fi->{'f'};
			my $tf = $fi->{'thumb'};
			if ($f eq $file) {
				my @folder = split '/', $f;
				pop @folder;
				my $folder = join '/', @folder;
				my $thumb_folder = $folder . '/thumbs';
				my @f = split /\./, $f;
				$f[0] = &subs::random_string_creator(12);
				my $nf = $folder . '/' . join '.', @f;
				my $tnf = $thumb_folder . '/' . join '.', @f;
				my %fil = %{$fi};
				my $fil = \%fil;
				$fil->{'server_time'} = &subs::rightNow();
				$fil->{'uuid'} = &subs::random_string_creator(32);
				$fil->{'f'} = $nf;

				`cp -v $f $nf`;
				if ($fil->{'thumb'}) {
					$fil->{'thumb'} = $tnf;
					`cp -v $tf $tnf`;
				}
				push @{$files}, $fil;
			}
		}
		my $modified_file = encode_json $files;
		&subs::db_update('appointments', {
			server_time => &subs::rightNow(),
			file => $modified_file,
			encryption_standard => undef,
		},
		{ uuid => $uuid, app => $app });
		&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });
		&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	}
	if ($duty eq 'save') {
		my $data = read_file($sd);
		write_file($file, $data);
		my $new_file = $file;
		$new_file =~ s/\.enc$//gi;
		`mv -v $file $new_file`;
		my ($db) = &subs::database_grabber();


		foreach my $fi ( @{$files} ) {
			my $f = $fi->{'f'};

			if ($f eq $file) {

				$f =~ s/\.enc$//gi;
				$fi->{'f'} = $f;
				if ($fi->{'thumb'}) {
					my $thumb = $fi->{'thumb'};
					`shred -u $thumb`;
					$fi = &thumbnail_creator($fi);
				}
				$fi->{'server_time'} = &subs::rightNow();
			}

		}
		my $modified_file = encode_json $files;
		&subs::db_update('appointments', {
			server_time => &subs::rightNow(),
			file => $modified_file,
			encryption_standard => undef,
		},
		{ uuid => $uuid, app => $app });
		&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });
		&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	}
	else {
		$returner->{'image'} = 'data:' . $job->{'fd'} . ';base64,' . encode_base64 read_file($sd);
	}
	`shred -u $sd`;
	$c->render(json => $returner);
};

get '/manager/share' => sub($c) {
	my $src = $c->param('src');
	my $type = $c->param('type');
	my $returner;
	if ($device eq 'mobile') {
		$returner = `termux-share -a $type -d $src`;
	}
	$c->render('text' => $returner);
};

get '/manager/note_retriever' => sub ($c) {
	my $app_timestamp = $c->param('app_timestamp');
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $reflected_server_time = $c->param('server_time');
	my $uuid = $c->param('uuid');
	my $s = $c->session('suds');
	my $notekeeper = &subs::note_retriever($app, $uuid);
	$c->render(json => { notes => $notekeeper });
};



get '/manager/torch' => sub($c) {
	my $torch = $c->param('torch');
	my $timestamp = $c->param('timestamp');
	my $returner;
	if ($device eq 'mobile') {
		if ($torch eq 'off') {
			`termux-torch on`;
			$returner = 'on';
		}
		else {
			`termux-torch off`;
			$returner = 'off';
		}
	}
	return $c->render(text => $returner);
};

get '/manager/centre_view' => sub($c) {
	# the app arrives either as its JSON object or as a bare name. A bare name
	# used to fall through and then be dereferenced as a hash ("Can't use
	# string as a HASH ref"), which killed the worker and dropped the
	# connection instead of answering - the app's own centre_view calls always
	# carry the object, but the watch, the boards and any hand-made request do
	# not, and they took the worker down with them.
	my $ap = eval { return decode_json $c->param('app') };
	$ap = { name => $c->param('app'), app => $c->param('app') } if ref $ap ne 'HASH';
	my $app = $ap;
	my $jp_report = eval { return decode_json $c->param('jp_report') } || {};
	my $timestamp = $c->param('timestamp');
	if ($app->{'name'}) {
		&padlock_time_extender($c);
		my $window = &centre_view_grabber({ c => $c, app => $app->{'name'}, timestamp => $timestamp, jp_report => $jp_report });
		if ($c->param('source') ne 'ws') {
			&Websocket::send('tab', { browser_tab_id => $c->param('browser_tab_id'), not_me => 1, console => 'appointmentGrabber(\'' . $app->{'name'} . '\',\'' . $timestamp .'\',\'ws\');' });
		}
	#	&Websocket::send('tab', { browser_tab_id => $c->stash('browser_tab_id'), app => $app, window => $window, timestamp => $timestamp, not_me => 1 });
		$c->render(text => $window);
	}
	else {
		$c->render(text => '');
	}
};

sub centre_view_grabber($data) {
	my $c = $data->{'c'} || &subs::controller_builder();
	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'};
	my $jp_report = $data->{'jp_report'} || [];
	$app = &subs::unformat_name($app);
	my $server_time = &subs::rightNow();

	if ($app) {
		my $appointments = [ $app ];
		my $signature = &subs::render_signature();
		if (my $cache_data = &subs::cache_get({ context => 'template', app => $app })) {
			if (($cache_data->{'signature'} || '') eq $signature && ($data->{'cached'} ne 'no' || $cache_data->{'timestamp'} + 200 > $server_time)) {
				my $window = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => $app, contents => $cache_data->{'contents'} }, $timestamp);
				return $window;
			}
		}
		my $string;
		my $appointment = &subs::db_query('select app,server_time,timestamp from appointments where app=? LIMIT 1',$app);
		# the header worker hands its appointments over so this render does not
		# fetch the same set again
		my $appts = $data->{'appts'} || &log_reader({ app => $app, view => 'centre_view'  });
		if (!$appts->{$app}) {
			$string = $c->render_to_string(
				template => 'denial',
			);
			$app = 'Denied';
		} else {
			$appts->{$app}->{'setting'}->{'app_measures'} = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
			my $header = $data->{'header'};
			unless ($header || $data->{'resetting'} eq 'yes' || $data->{'cached'} eq 'no') {
				my $hc = &subs::cache_get({ app => $app, context => 'header' });
				$header = $hc->{'header'} if ($hc->{'signature'} || '') eq $signature;
			}
			unless ($header) {
				$header = &subs::appt_header_printer({ appts => $appts, app => $app, timestamp => $timestamp, source => 'centre_view_grabber' });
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
		&subs::subprocessor(sub {
			&subs::cache_set({app => $app, context => 'template', warranty => '-10d' }, { contents => $string, settings => $window->{'settings'}, signature => $signature });
		}, { name => 'centre view cache set' });
		return $window->{'window'};
	}
}

get '/manager/keyup_search' => sub($c) {
	my $search = $c->param('search');
	my $timestamp = $c->param('timestamp');
	if ($search) {
		my $movement;
		($search,undef,$movement) = &subs::typesetter(&subs::unformat_name($search),'no');
		$search = &subs::format_name($search);
		my @search = split ' ', $search;

		$search = join '%', @search;

		$search = '%' . $search . '%';
		my ($db) = &subs::database_grabber();
		# the music player writes the tracks it plays with account gallery, and the
		# dock's search is not the place for those to surface as apps
		my $results = &subs::db_query('select DISTINCT(app) from settings where device = ? and setting=? and value = ? and app like ? and app not in (select distinct app from appointments where account = ? and app is not null) LIMIT 7', $device, 'visible','checked', $search, 'gallery')->hashes;
		my $resulted = $c->render_to_string(template => 'search/manager', results => $results);

		$c->render(json => { results => $resulted, count => scalar @{$results}, timestamp => $timestamp });
	}
	else {
		$c->render(json => { count => 0, timestamp => $timestamp });
	}
};

get '/manager/search' => sub($c) {
	my $search = &subs::unformat_name($c->param('search')) || &subs::unformat_name($c->param('s'));
	my $chosen_appts = $c->param('chosen_appts');
	my $timestamp = $c->param('timestamp');

	my $appts = &log_reader({ search => $search }) if $search;

	my (@s_appointments);
	my ($template);

	if ($search) {
		while (my ($a, $value) = each %{$appts}) {

			if ($a eq $search) {
				unshift @s_appointments, $a unless grep { lc $_ eq lc $appts->{$a}->{'formatted_name'}} @s_appointments;
				$appts->{$a}->{'header'} = 	&subs::appt_header_printer({ app => $a, timestamp => $timestamp });
			}
			elsif ($a =~ /($search)/) {

				push @s_appointments, $a unless grep { lc $_ eq lc $appts->{$a}->{'formatted_name'}} @s_appointments;
				$appts->{$a}->{'header'} = 	&subs::appt_header_printer({ app => $a, timestamp => $timestamp });
			}
		}
		@appointments = @s_appointments;
	}
	else { }
	$template = 'appointment_wrapper';
	$appts->{'__stash'}->{'header'} = 'yes';
	my $search_engines = $config->{'search_engines'};
	my $contents;
	if ($timestamp =~ /[0-9]/) {
		$contents = $c->render_to_string(
			template => $template,
			appointments => \@appointments,
			appts => $appts,
			timestamp => $timestamp,
			search => $search,
			device => $device,
			from => 'search',
			config => &subs::config_reader(),
			measures => $gb::measures,
			header => '',
			search_engines => $search_engines
		);

		$contents = &window_maker({ user_agent => $c->param('user_agent'), app => $search, title => 'search', contents => $contents },$timestamp);


	}
	$c->render(text => $contents);
};

post '/manager/configure/environment/qr' => sub ($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $pos = $c->param('pos');
	my $qr = `qrencode -o - $pos`;
	my $returner = { qr => $qr, app => $app, 'pos' => $pos };
	$c->render(json => $returner);
};

post '/manager/clipboard_setter' => sub ($c) {
	my $clipboard = $c->param('clipboard');
	if ($device eq 'mobile') {
	#	`echo "$clipboard" | termux-clipboard-set`;
	}
	elsif ($device eq 'computer') {
	#	`xclip -i "$clipboard"`;
	}
	return $c->render(text => $clipboard);
};

get '/manager/clipboard_getter' => sub ($c) {
	my $returner;
	if ($device eq 'mobile') {
		$returner = `termux-clipboard-get`;
	}
	elsif ($device eq 'computer') {
		$returner = eval { return `xclip -o` };
	}
	$c->render(text => $returner);
};

get '/manager/search_engine_grabber' => sub($c) {
	$c->render(text => &search_engine_grabber($c));
};

sub search_engine_grabber($c) {

	my $search_engines;
	my $timestamp = (&subs::rightNow());
	my $search = $c->param('search');
	my $website = $c->param('website');
	my $contents = &website_grabber({
		app => $c->param('app'),
		search => $search,
		website => $website,
		timestamp => $timestamp
	});
	my $window_data = { app=> $c->param('app'), contents => &website_grabber($c) };
	if ($c->param('view') eq 'iframe') {
		$window_data->{'iframe'} = $website;
	}
	my ($window,$internal_url) = &window_maker($window_data, $timestamp);

	return $window;
}


get '/manager/web' => sub ($c) {
	my $timestamp = $c->param('timestamp');

	my $contents = $c->render_to_string(
		template => 'web/web',
		app => ''
	);


	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'web', contents => $contents }, $timestamp);
	$c->render(text => $website);
};

get '/manager/web/measure/toggle' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');

	my $website = &subs::db_select('websites', undef, { app => $app, uuid => $uuid })->hashes->[0];

	my $dom = Mojo::DOM->new($website->{'content'});

	my $m = &subs::db_query('select * from settings where app=? and setting = ? and device = ?', $app, 'app_measures', $device)->hashes->[0];
	my $measures = eval { return decode_json $m->{'value'} } || {};
	foreach my $ma ( keys %{$measures} ) {
		$measures->{$ma}->{'formatted'} = &subs::format_name($ma);
	}
	$c->render(json => { app => $app, uuid => $uuid, measures => $measures });
};

post '/manager/web/measure/set' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $selector = $c->param('selector');
	my $text = $c->param('text');
	my $measure = $c->param('measure');
	my $website = &subs::db_select('websites', undef, { app => $app, uuid => $uuid })->hashes->[0];
	my $dom = Mojo::DOM->new($website->{'content'});
	my $s = $dom->find($selector);

	my $possibilities = [];
	my $count = 0;
	$s->each(sub {
		if ($text eq $_->text || $text == $_->text) {

			my $data = {
				count => $count,
				text => $_->text,
				formatted => &subs::format_name($_->text),
				type => 'exact',
				selector => $selector
			};
			#$data->{'formatted'} =~  s/[^\x00-\x7F]+//gi;
			if ($s->[$count - 1]) {
				$data->{'prev'} = { text => $s->[$count - 1]->text, formatted => &subs::format_name($s->[$count - 1]->text) };
			}
			if ($s->[$count + 1]) {
				$data->{'next'} = { text => $s->[$count + 1]->text, formatted => &subs::format_name($s->[$count + 1]->text) };
			}
			push @{$possibilities}, $data;

		}
		$count++;
	});

	my $confirmation = $c->render_to_string(
		template => 'web/web_measure_confirm',
		possibilities => $possibilities,
		app => $app,
		measure => $measure,
		selector => $selector
	);

	$c->render(json => {
		app => $app,
		uuid => $uuid,
		selector => $selector,
		possibilities => $possibilities,
		confirmation => $confirmation
	});

};

post '/manager/web/measure/submit' => sub($c) {
	my $app = $c->param('app');
	my $measure = $c->param('measure');
	my $count = $c->param('count');
	my $prev = $c->param('prev');
	my $next = $c->param('next');
	my $selector = $c->param('selector');


	my $data = {
		count => $count,
		prev => $prev,
		next => $next,
		measure => $measure,
		selector => $selector
	};

	my $web_measure_data = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'web_measure_data', subsetting => $measure }) } || {};
	my $jdata = encode_json $data;
	&subs::setting_setter({ app => $app, setting => 'web_measure_data', subsetting => $measure, value => $jdata });

	$c->render(json => $data);
};

post '/manager/web/measure/delete' => sub($c) {
	my $app = $c->param('app');
	my $measure = $c->param('measure');

	my $web_measures = &subs::db_query('select * from settings where app=? and setting = ? and subsetting = ?', $app, 'web_measure_data', $measure)->hashes;
	foreach my $wm ( @{$web_measures} ) {
		&deletion_registration({ table => 'settings', uuid => $wm->{'uuid'}, scope => 'single', server_time => $wm->{'server_time'} });
		&subs::db_delete('settings', { app => $wm->{'app'}, setting => 'web_measure_data', uuid => $wm->{'uuid'} });
	}
	$c->render(json => $web_measures);

};

post '/manager/web/delete' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $del = &subs::db_select('websites', undef, { uuid => $uuid, app => $app })->hashes->[0];
	&subs::db_delete('websites', { app => $app, uuid => $uuid });
	&deletion_registration({ table => 'websites', uuid => $uuid, scope => 'single', server_time => $del->{'server_time'} });
	$c->render(json => { app => $app, uuid => $uuid });

};


get '/manager/website_get' => sub ($c) {
	my $app = $c->param('app');
	my ($window,$internal_url,$uuid,$timestamp) = &website_grabber({
		app => $app,
		website => $c->param('website'),
		timestamp => $c->param('timestamp'),
		user_agent => $c->param('user_agent'),
		uuid => $c->param('uuid')
	});
	$c->render(json => { internal_url => $internal_url, window => $window, uuid => $uuid, app => &subs::format_name($app), timestamp => $timestamp });
};

sub website_grabber($data) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $app = &subs::unformat_name($data->{'app'});
	my $settings = &subs::settings_grabber({ app => $app });
	my $website = $data->{'website'} || $settings->{'web'};
	my $server_time = &subs::rightNow();
	my $uuid = $data->{'uuid'};
	my $timestamp = $data->{'timestamp'};
	my $user_agent = $data->{'user_agent'} || $user_agent;
	my $signatorial = &subs::signatorial_designer();
	my $saved_website;
	my $internal_url = $website;
	my $window;
	if ($uuid) {
		$saved_website = &subs::db_select('websites', ['app','timestamp','internal_url','url','content'], { app => $app, url => $website, uuid => $uuid })->hash;
		$timestamp = $saved_website->{'timestamp'} || &subs::rightNow();
		$window = $saved_website->{'content'};
	}
	else {
		$uuid = &subs::random_string_creator(39);

		$saved_website = &subs::db_select('websites', ['app','timestamp','internal_url','url','content'], { timestamp => $timestamp, url => $website })->hash;
		$timestamp = $saved_website->{'timestamp'} || &subs::rightNow();
		my $raw_html = $saved_website->{'content'};

		my $ua = Mojo::UserAgent->new;
		my $res = eval { $ua->get($website => {user_agent => $user_agent})->result } ;
		$internal_url = $website || $saved_website->{'internal_url'} || "No Page";

		if (eval { $res->is_success } ) {
			$raw_html = $res->body;
			if ($settings->{'web_format'} eq 'json') {
				my $json = eval { return decode_json $raw_html };
				if ($json) {
					my $c = &subs::controller_builder();
					$raw_html = $c->render_to_string(
						template => 'web/json_prettyfy',
						jdata => $json
					);
				}


			}
			my $hs = HTML::Strip->new(
				striptags   => [ 'iframe','script' ],
				emit_spaces => 0
			);
			my $content = $hs->parse( $raw_html );



			$internal_url = $saved_website->{'internal_url'};
			if ($saved_website->{url}) {
				$uuid = $saved_website->{'uuid'};
				&subs::db_update('websites',
					{
						content => $raw_html,
						timestamp => $timestamp,
						url => $website,
						internal_url => $internal_url,
						server_time => $server_time
					},
					{
						url => $website,
						app => $app
					}
				);
			}
			else {
				$internal_url = &subs::random_string_creator();
				&subs::db_insert('websites', {
					content => $raw_html,
					timestamp => $timestamp,
					url => $website,
					internal_url => $internal_url,
					app => $app,
					server_time => $server_time,
					uuid => $uuid
				});
			}
			&web_history_deleter($app);
			my $wmd = &subs::db_query('select * from settings where app = ? and setting = ? and (device=? or device=?)', $app, 'web_measure_data', &subs::device_setter(), $signatorial)->hashes;
			if (scalar @{$wmd}) {
				my $uuid;
				my $dom = Mojo::DOM->new($raw_html);
				my $c = &subs::controller_builder();
				foreach my $wm ( @{$wmd} ) {
					my $data = eval { return decode_json $wm->{'value'} } || next;
					my $s = $dom->find($data->{'selector'});

					my $possibilities = [];
					my $count = 0;
					if (eval { $s->[$data->{'count'}]->text } ) {
						my $measure = $s->[$data->{'count'}]->text;

						if (1 || $s->[$data->{'count'} - 1] eq $data->{'prev'} && $s->[$data->{'count'} + 1] eq $data->{'next'}) {

							$measure =~  s/[^\x00-\x7F]+//gi;
							$uuid = &appt_measure_writer($c,{ app => $app, measure => $wm->{'subsetting'}, value => $measure, timestamp => &subs::rightNow(), uuid => $uuid });
							&Websocket::send('tab', { console => '$(\'.appointment[app="' . $app . '"]\').find(\'.app_measure[measure="' . $wm->{'subsetting'} . '"]\').val(\'' . $measure . '\');' });
							&Websocket::send('tab', { console => '$(\'.appointment[app="' . $app . '"]\').find(\'.app_measure_display[measure="' . $wm->{'subsetting'} . '"]\').text(\'' . $measure . '\');' });
						}
					}
				}
			}
		}
		elsif (eval {$saved_website->{'internal_url'}}) {
			$internal_url = $saved_website->{'internal_url'};
		}
		else {
			$internal_url = "No Page";
		}

		$saved_website->{'title'} = "web";
		my $c = &subs::controller_builder();
		my $web_toolbar = $c->render_to_string(
			template => 'web/web',
			app => $app
		);
		$window = &window_maker({ user_agent => $data->{'user_agent'}, app => 'web', contents => $web_toolbar . $saved_website->{'content'} }, $timestamp);
	}

	return ($window,$internal_url,$uuid,$timestamp);
}

sub web_history_deleter($app) {
	my $web_archives = &subs::setting_grabber({ app => $app, setting => 'web_archives' });
	my $history = &subs::db_query('select * from websites where app=? order by timestamp desc', $app)->hashes;
	if (scalar @{$history} > 1) {
		for (my $n = scalar @{$history}; $n >= ($web_archives || 1); $n--) {
			if ($history->[$n]){
				&deletion_registration({ table => 'websites', uuid => $history->[$n]->{'uuid'}, scope => 'single', server_time => $history->[$n]->{'server_time'} });
				&subs::db_delete('websites', { uuid => $history->[$n]->{'uuid'}, app => $app });
			}
		}
	}
}


get '/manager/browser' => sub ($c) {
	my $internal_url = $c->param('internal_url');
	my $app = &subs::unformat_name($c->param('app'));
	my $uuid = $c->param('uuid');

	my $timestamp = $c->param('timestamp');
	my ($db,$database,$sql) = &subs::database_grabber();
	if ($internal_url eq 'none') {
		$c->render(text => "<h1>None</h1>");
	}
	else {
		my $results;
		if ($uuid) {
			$results = &subs::db_select('websites', ['app','content','url','internal_url'],{ uuid => $uuid, app => $app });
		}
		else {
			$results = &subs::db_select('websites', ['app','content','url','internal_url'],{ internal_url => $internal_url });
		}
		my $saved_websites = $results->hashes;
		my $settings = &subs::settings_grabber({ app => $app, settings => [ 'web_format' ] });
		my $website = $saved_websites->[-1]->{'content'};



		#$saved_websites->[-1]->{'title'} = $saved_websites->[-1]->{'app'} + ' website';
		#my $window = &window_maker($saved_websites->[-1], $timestamp);

		$c->render(text => $website);
	}
};

get '/manager/media_window' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	my $settings = &subs::settings_grabber({ app => $app });
	my $id = $c->param('id');
	my $misses = eval { return decode_json $c->param('misses') } || {};
	if (!$misses->{$id}) {
		$misses->{$id} = &subs::random_string_creator(25,"Aa");
	}
	my $contents = $c->render_to_string(
		template => 'apps/video',
		id => $id,
		source => $c->param('source'),
		remote_address => $c->tx->remote_address,
		local_address => $c->tx->local_address,
		crate => { settings => $settings },
		misses => $misses
	);
	if ($c->param('window_maker')) {
		$c->render('text' => &window_maker({ user_agent => $c->param('user_agent'), app => $app, timestamp => $c->param('timestamp'), contents => $contents }, $timestamp));
	}
	else {
		$c->render(json => { html => $contents, settings => $settings, app => $app, timestamp => $timestamp });
	}
};

get '/manager/window_maker' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $contents = $c->param('contents');
	$c->render('text' => &window_maker({ user_agent => $c->param('user_agent'), app => $app, timestamp => $timestamp, contents => $contents },$timestamp));
};

sub window_maker($type,$timestamp) {
	$timestamp = &subs::rightNow() unless $timestamp;
	my $window = "Window";
	my $app = $type->{'app'};
	my $window_settings = [ 'pos', 'main_image', 'dimensions', 'colour', 'uuid', 'navigation', 'ci', 'scrollTop', 'jopen' ];
	my $settings = $type->{'settings'} || &subs::settings_grabber({ app => $app, settings => $window_settings });
	my $temp_s = {};
	foreach my $win_s ( @{$window_settings} ) {
		$temp_s->{$win_s} = $settings->{$win_s};
	}
	$settings = $temp_s;


	unless ($settings->{'uuid'}) {
		$settings = &subs::setting_initializer($app,$timestamp);
	}
	my ($db,$database,$sql) = &subs::database_grabber();


	my $user_agent = $type->{'user_agent'};
	my $websockets = &subs::db_query('select * from websockets where app=? and user_agent = ? and windows like ? and windows is not null order by timestamp DESC',
		'tab', $user_agent, '%app":"' . $type->{'app'} . '%')->hashes;
	my $jws = undef;
	foreach my $w ( @{$websockets} ) {
		my $ws = eval { return decode_json $w->{'windows'} } || {};
		if ($ws->{$app}) {
			$jws = &subs::apostrophe_escape(encode_json $ws);
			last;
		}
	}

	my $contents;
	my $title;
	my $drawer;
	my $formatted_name = &subs::format_name($type->{'app'});
	my $unformatted_name = &subs::unformat_name($type->{'app'});
	my $html_name = &subs::html_name($type->{'app'});
	my $http_name = &subs::http_name($type->{'app'});
	my $apostrophe_escape = &subs::apostrophe_escape($type->{'app'});

	my $jp = $apostrophe_escape;
	if ($jp =~ /cam$|scr$|aud$/gi) {
		$jp =~ s/_cam$|_scr$|_aud$//gi;
	}
	if ($type->{'internal_url'}) {
		my $iframe_src = '"/manager/browser?internal_url=' . $type->{'internal_url'} . '&timestamp='.$timestamp.'"';
		$contents = '<iframe src=' . $iframe_src . ' style="width:100%;height:100%;"></iframe>';
		$title = 'browser';
	}
	elsif ($type->{'iframe'}) {
		my $iframe_src = '"' . $type->{'iframe'} . '"';
		$contents = '<iframe src=' . $iframe_src . ' style="width:100%;height:100%;"></iframe>';
		$title = 'browser';
	}
	else {
		$contents = $type->{'contents'};
	}
	if ($type->{'title'}){
		$title = $type->{'title'};
	}
	if ($settings->{'navigation'} && $settings->{'navigation'} ne 'once') {
		$settings->{'navigation'} = &subs::time_abbrev_translator($settings->{'navigation'});
	}

	my $main_image = &subs::main_icon_maker({ app => $unformatted_name, timestamp => $timestamp, settings => $settings, size => 'tiny' });
	# the window controls wear the icon set when it offers them, and the old text
	# glyphs when it does not (the hand-drawn set, or no set at all)
	my $window_control = sub {
		my ($name, $glyph) = @_;
		my $icon = &subs::icon_path($name, '');
		return $icon ? '<img class="window_control_icon" src="' . $icon . '">' : $glyph;
	};
	my $pre_dimensioned = 0;
	if ($settings->{'dimensions'} && ($user_agent !~ /Android/gi || $user_agent !~ /Mobile/gi)) {
		$settings->{'dimensions'} = eval { return decode_json $settings->{'dimensions'} } || {};
		$pre_dimensioned = 1;
	}
	else {
		$settings->{'dimensions'} = {};
	}
	if (!$settings->{'colour'} || $settings->{'colour'} !~ /^#/) {
		$settings->{'colour'} = '#' . &subs::random_colour_grabber();
		&subs::setting_setter({ app => $app, setting => 'colour', value => $settings->{'colour'} });
	}

	my $display =
		'<div class="wind" id="window_' . $timestamp . '" pre_dimensioned="' . $pre_dimensioned . '"  style="background-color:var(--panel);
			position:fixed;left:' . ($settings->{'dimensions'}->{'left'}) . 'px;top:' . ($settings->{'dimensions'}->{'top'} || 100) . 'px;width:' . ($settings->{'dimensions'}->{'width'} || 411) . 'px;height:' . ($settings->{'dimensions'}->{'height'} || 546) . 'px" app="'. $unformatted_name .'" visible="yes" timestamp="' . $timestamp . '" navigation="' . ($settings->{'navigation'} || 'once') . '"
			locked="yes" current_information="' . $settings->{'ci'} . '" scrollTop="' . $settings->{'scrollTop'} . '">
			<div id="top_navbar_' . $timestamp . '" class="top_navbar" app="' . $unformatted_name . '" background_colour="' . ($settings->{'colour'} || '#ffec1f') . '" style="height:var(--navbar_h, 36px);max-height:var(--navbar_h, 36px);position:absolute;width:100%;border:var(--window_border, 3px) solid var(--window_border_colour, var(--line));background-color:'. ($settings->{'colour'} || '#ffec1f') .
				';" app="' . $unformatted_name .'">
					<span class="window_icon_holder">' . $main_image . '</span>
				<span class="appointment_name">
					<span>
						<img class="medium_thumb unlock droppable" app="' . $unformatted_name . '" style="display:none;" src="/images/make believe/lock.png">
						<img class="medium_thumb jack droppable" app="' . $unformatted_name . '" style="display:none;" src="/images/studio/jack.png">
					</span>

					<span class="name_text" style="color:' . &subs::contrast_ink($settings->{'colour'}) . ';"  app="\'' . $unformatted_name .'\'">' . $formatted_name . '</span>
					<span style="float:right;">

						<span class="navbar_buttons">
							<button id="window_' . $timestamp . '_help" class="' . $unformatted_name . '_help_button window_action help_button" timestamp="' . $timestamp . '" app="' . $apostrophe_escape . '" hint="Help">' . $window_control->('help', '?') . '</button>
							<button id="window_' . $timestamp . '_minify" class="' . $unformatted_name . '_minify_button window_action minimize_button" timestamp="'. $timestamp . '" app="' . $apostrophe_escape . '">' . $window_control->('minimize', '_') . '</button>
							<button id="window_' . $timestamp . '_restore" style="display:none;" class="' . $unformatted_name . '_restore_button window_action restore_button" timestamp="' . $timestamp . '" app="' . $apostrophe_escape . '">' . $window_control->('restore', '#') . '</button>
							<button id="window_' . $timestamp . '_maximize" class="' . $unformatted_name . '_maximize_button window_action maximize_button">' . $window_control->('maximize', '&#9634;') . '</button>
							<button id="window_' . $timestamp . '_close" class="' . $unformatted_name . '_close_button window_action close_button" timestamp="' . $timestamp . '" app="' . $apostrophe_escape . '">' . $window_control->('close', 'X') . '</button>
						</span>
					</span>
				</span>
			</div>
			<div id="window_drawer_' . $timestamp . '" class="window_drawer" style="position:absolute;top:calc(var(--navbar_h, 36px) - 2px);background-color:' . ($settings->{'colour'} || '#ffec1f') . ';width:100%;display:none;height:calc(100% - var(--navbar_h, 36px) + 2px);overflow:scroll;">
			<img src="/images/make believe/space.png" style="position:absolute;left:30%;height:24px;width:30%;" class="window_drawer_closer hover">
			<div id="window_drawer_contents_' . $timestamp . '" class="window_drawer_contents" style="padding-top:20px;background-color:var(--panel);">' . $drawer . '</div></div>
			<div id="window_contents_' . $timestamp .'" class="window_contents" style="display:flex;background-color:var(--panel);height:calc(100% - var(--navbar_h, 36px) + 2px);">' . $contents . '</div>

		<script id="window_script_' . $timestamp .'">
			jopen = \'' . $settings->{'jopen'} . '\';
			jws = \'' . $jws . '\';
			var w = $("#window_' . $timestamp . '");
			var wc = $("#window_contents_' . $timestamp . '");
			var t = $("#top_navbar_' . $timestamp . '");
			// the contents tuck a hair under the title bar (the navbar paints over
			// them, so there is no seam) and run right to the foot of the window:
			// the height below already carries the +2px the box needs, so a padding
			// of navbar-2 leaves the whole box exactly 100% tall and the frame bottom
			// edge lands on the contents bottom edge. Reading the same variable keeps
			// it right when the navbar slider moves the bar.
			wc.css({ \'padding-top\': \'calc(var(--navbar_h, 36px) - 2px)\' });
			$(\'#main_display\').css({ \'display\':\'flex\', \'height\':\'83%\', \'width\': \'93%\' });
			var wl = $("#little_window_' . $timestamp . '");
		</script>		</div>';
	return { window => $display, settings => $settings } if $type->{'source'} eq 'centre_view_grabber';
	return $display;
};

get '/manager/text_editor/create' => sub($c) {
	my $id = $c->param('id');
	my $contents = $c->param('contents');
	my $placeholder = $c->param('placeholder');
	my $context = &text_area_context($c->param('magic_vars'));
	my $p_id = $id . '_text_editor';
	my $html = $c->render_to_string(
		template => 'text_editor',
		id => $id,
		p_id => $p_id,
		contents => $contents,
		placeholder => $placeholder,
		variables => &text_editor_variables($context)
	);

	$c->render(json => { html => $html, p_id => $p_id, id => $id });
};

get '/manager/terminal' => sub ($c) {

	my $timestamp = $c->param('timestamp');
	my $whoami = `whoami`;
	chomp $whoami;
	my $hostname = `hostname`;
	chomp $hostname;
	my $settings = &subs::settings_grabber({ app => 'terminal' });
	$settings->{'errors'} = eval { return decode_json $settings->{'errors'} } || [];
	$settings->{'log'} = eval { return decode_json $settings->{'log'} } || [];
	my $contents = $c->render_to_string(
		template => 'terminal/terminal',
		window_maker => 'yes',
		whoami => $whoami,
		hostname => $hostname,
		settings => $settings
	);
	if ($c->param('window_maker') eq 'yes') {
		my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'terminal', contents => $contents }, $timestamp);
		$c->render(text => $website);
	}
	else {
		$c->render(text => $contents);
	}
};



post '/manager/termina/error_report' => sub($c) {
	if (1 == 0) {
		my $errors = eval { return decode_json $c->param('errors') } || [];
		my $browser_tab_id = $c->param('browser_tab_id');
		if (scalar @{$errors} > 0) {
			my $old_errors = eval { return decode_json &subs::setting_grabber({ app => 'terminal', setting => 'errors' }) } || [];
			push @{$old_errors}, @{$errors};
			my $jerrors = encode_json $old_errors;
			&subs::setting_setter({ app => 'terminal', setting => 'errors', value => $jerrors });
		}
	}
	my $errors = [];
	$c->render(json => $errors);

};

post '/manager/window_closer' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	&subs::window_closer($app, $c->param('browser_tab_id'));
	my $settings = &subs::settings_grabber({ app => &subs::unformat_name($app) });

	if ($settings->{'enc'} eq 'on') {
		&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });
	}
	else {
		&subs::file_decrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });
	}
	$c->render('text' => 'ok');
};

post '/manager/terminal' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	$c->render(text => 'ok');

	if ($c->param('command') eq 'telephone') {
		&subs::telephone_contacts_check();
		&subs::telephone_call_log_check();
	}
	else {
		my $return = &subs::run_command('terminal',$c->param('command'),$timestamp);
	}
	$c->render('text' => 'ok');
};

get '/manager/gallery' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $shuffle = $c->param('shuffle');
	my $view = $c->param('view');
	my $search = $c->param('search');
	my $count = $c->param('count');
	my $source = $c->param('source');
	my $load_images = $c->param('loadImages');
	my $file_uuid = $c->param('file_uuid');
	my $new_settings = eval { return decode_json $c->param('new_settings') } || {};
	foreach my $ns ( keys %{$new_settings} ) {
		&subs::setting_setter({ app => 'gallery', setting => $ns, value => $new_settings->{$ns} });
	}

	if ($view ne 'load') {
		&subs::setting_setter({ app => 'gallery', setting => 'apps', value => $c->param('apps') });
		&subs::setting_setter({ app => 'gallery', setting => 'search', value => $search });
		&subs::setting_setter({ app => 'gallery', setting => 'view', value => $view });
		&subs::setting_setter({ app => 'gallery', setting => 'count', value => $count });
	}
	my $settings = &subs::settings_grabber({ app => 'gallery' });
	$search = $settings->{'search'};
	$view = $settings->{'view'};
	$count = $settings->{'count'};
	my $unlock = $c->param('unlock') || $settings->{'combo_unlock'};
	my $padlock_sighting = eval { return decode_json &subs::setting_grabber({app => '__president', setting => 'padlock_contexts' }) } || [];
	unless ( grep { $_ eq 'gallery' } @{$padlock_sighting} ) {
		$unlock = undef;
	}
	my $apps = eval { return decode_json $settings->{'apps'} } || [];
	my $jfiles = $c->param('files');


	if ($jfiles) {
		push @{$apps}, 'ide';
		$view = 'photo';
	}
	if (scalar @{$apps} == 0) {
		$settings->{'home_toggled'} = 'on';
	}

	if (!$view) { $view = 'photo';
		if ($settings->{'home_toggled'} eq 'on') {
			$view = 'home';
		}
	}
	my $permissive = 0;
	if ($unlock) {
		if (help_at_home() && secure_compare(&subs::note_decrypter($c->session('suds'), $unlock), &subs::note_decrypter($c->session('suds'), &subs::setting_grabber({ app => 'gallery', setting => 'combo_unlock' })) ) ) {
			$permissive = 1;
		}
	}

	my $images = [];
	my $total_files = 0;
	my $total_appts = 0;
	my $total_absentees = 0;
	my $asettings = {};
	my @chosen;
	my $send_count = 0;
	my $last_send = 0;
	my $seen_chosen = 0;
	my $skip_processing = 0;
	# a photo whose local copy is gone may still be in the archive: one manifest
	# request, made only when a missing file is actually met
	my $archive_lookup;
	foreach my $app_name ( @{$apps} ) {
		$asettings->{$app_name} = &subs::settings_grabber({ app => $app_name, settings => ['main_image', 'visible' ] }) unless $asettings->{$app_name};
		next if $asettings->{$app_name}->{'visible'} ne 'checked' && $permissive == 0;
		my $files = [];
		if ($app_name eq 'ide' && $jfiles) {
			$files = decode_json $jfiles;
			foreach my $f ( @{$files} ) {
				my $jf = encode_json [$f];
				$f = { file => $jf, app => 'ide', server_time => &subs::rightNow(), uuid => &subs::random_string_creator(12) };
			}
			$view = 'photo';
			$load_images = 1;
			$skip_processing = 1;
		}
		else {
			if ($view eq 'photo' && $skip_processing == 0) {
				if ($settings->{'search'}) {
					$files = &subs::db_query('select * from appointments where (app like ? or file like ?) and file is not null order by timestamp ' . ($settings->{'scroll_direction'} || 'desc') . '',
						'%' . $settings->{'search'} . '%', '%' . $settings->{'search'} . '%')->hashes;
				} else {
					$files = &subs::db_query('select * from appointments where file is not null and app = ? order by timestamp ' . $settings->{'scroll_direction'}, $app_name)->hashes;

				}
				if ($shuffle eq 'on') {
					@{$files} = shuffle @{$files};
				}
			}
		}
		if ($view eq 'photo' && $load_images != 0) {
			&subs::subprocessor(sub {
		    Mojo::IOLoop->reset;

				my ($last_appt, $last_file);
				foreach my $fi ( @{$files} ) {

					$total_appts++;
					my $absentees = [];
					$last_appt = 1 if $total_appts >= scalar @{$files};
					my $filer = eval { return decode_json $fi->{'file'} } || [];
					if ($settings->{'search'}) {
						my $search = $settings->{'search'};
						unless ($fi->{'app'} =~ /\Q$search/gi) {
							@{$filer} = grep { $_->{'name'} =~ /\Q$search/gi } @{$filer};
						}
					}

					if ($settings->{'scroll_direction'} eq 'asc') {
						@{$filer} = sort { $a->{'server_time'} cmp $b->{'server_time'} } @{$filer};
					}
					else {
						@{$filer} = sort { $b->{'server_time'} cmp $a->{'server_time'} } @{$filer};
					}
					foreach my $f ( @{$filer} ) {
						$total_files++;

						$f->{'app'} = $fi->{'app'};
						unless (-e $f->{'f'} ) {
							if ($skip_processing == 0 && ($settings->{'archive'} || '') eq 'on') {
								$archive_lookup = &subs::archive_image_lookup({}) unless $archive_lookup;
							}
							my $archived = ($archive_lookup && $archive_lookup->{'locate'}) ? $archive_lookup->{'locate'}->($f->{'f'}) : undef;
							if ($archived) {
								# shown from the machine holding it, and kept out of the
								# absentees, which is what used to have it deleted
								$f->{'f'} = $archived->{'path'};
								$f->{'remote_uuid'} = $archived->{'remote_uuid'};
							}
							elsif ($skip_processing == 0) {
								push @{$absentees}, $f;

								next;
							}
						}
						$f->{'original_file'} = $f->{'f'};
						my @ext = split /\./, $f->{'f'};

						if (grep { $ext[-2] eq $_ || $ext[-1] eq $_ } qw/png jpg svg bmp gif mp4 webm/ ) {
							$f->{'file'} = '/play?app=' . $fi->{'app'} . '&track=' . uri_encode $f->{'f'} . '&timestamp=' . $fi->{'server_time'} . ($f->{'remote_uuid'} ? '&remote_uuid=' . $f->{'remote_uuid'} : '');
							$f->{'type'} = $fi->{'type'} unless $f->{'type'};
							$f->{'server_time'} = $fi->{'server_time'};
							$f->{'timestamp'} = $fi->{'timestamp'},
							$f->{'app_uuid'} = $fi->{'uuid'};
							if ($f->{'uuid'} eq $file_uuid) {
								$seen_chosen = 1;
								$count = scalar @{$images};
							}
						}

						push @{$images}, $f if $fi->{'account'} ne 'gallery' || $f->{'uuid'} eq $file_uuid;
					}
					if (scalar @{$absentees} > 0) {
						foreach my $f ( @{$absentees} ) {
							@{$filer} = grep { $_->{'uuid'} ne $f->{'uuid'} } @{$filer};
							&delete_file({ app => $fi->{'app'}, file_uuid => $f->{'uuid'}, app_uuid => $fi->{'uuid'} });
						}
						$total_absentees+= scalar @{$absentees};
					}
					$send_count++;
					if ($total_files - $last_send > 56 || $last_appt == 1) {
						my @sender;
						for (my $k = $last_send; $k <= $total_files; $k++) {
							push @sender, $images->[$k] if $images->[$k]->{'uuid'};
						}
						&Websocket::send('music', { patience => 1, browser_tab_id => $c->param('browser_tab_id'), type => 'gallery_images', count => $count, images => \@sender, seen_chosen => $seen_chosen, last_send => $last_send, total_files => $total_files });
						$seen_chosen = 0;
						$last_send = $total_files;
					}
				}
			}, { name => 'gallery processor' });
		}
	}
	if ($shuffle eq 'on') {
		@{$images} = shuffle @{$images};
	}
	my $contents = $c->render_to_string(
		template => 'apps/gallery',
		window_maker => 'yes',
		settings => $settings,
		images => $images,
		view => $view,
		unlock => $unlock,
		permissive => $permissive,
		asettings => $asettings,
		apps => $apps,
		count => $count,
		search => $search,
		c => $c
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'gallery', contents => $contents }, $timestamp);
	$c->render(json => { window => $website, view => $view, images => $images, settings => $settings, apps => $apps, search => $search });
};

get '/manager/gallery/scroll' => sub($c) {
	my $settings = &subs::settings_grabber({ app => 'gallery' });
	my $apps = eval { return decode_json $c->param('apps') } || [];
	my $unlock = $c->param('unlock');
	my $search = $c->param('search');
	my $count = $c->param('count');
	my $count_timestamp = $c->param('count_timestamp');
	my $direction = $c->param('direction');
	my $first_count = $c->param('first_count');
	my $returner = { apps => $apps, count => $count, count_timestamp => $count_timestamp };
	my $permissive = 0;
	if ($unlock) {
		if (help_at_home() && secure_compare(&subs::note_decrypter($c->session('suds'), $unlock), &subs::note_decrypter($c->session('suds'), &subs::setting_grabber({ app => 'gallery', setting => 'combo_unlock' })) ) ) {
			$permissive = 1;
		}
	}
	$returner->{'html'} = $c->render_to_string(
		template => 'apps/gallery_album',
		settings => $settings,
		asettings => {},
		permissive => $permissive,
		pre_count => $count,
		first_count => $first_count,
		view => 'album',
		apps => $apps,
		load => $direction,
		appts => []
	);
	$c->render(json => $returner);
};

get '/manager/file/information' => sub($c) {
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
		$file->{'ocr'} = &subs::note_decrypter($c->session('suds'), $file->{'ocr'}, $file->{'server_time'});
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
};

post '/manager/file/information_updater' => sub($c) {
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

};

get '/manager/cards' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $mode = &subs::setting_grabber({ app => 'cards', setting => 'mode' });
	my $history = eval { return decode_json &subs::setting_grabber({ app => 'cards', setting => $mode }) } || [];
	my $contents = $c->render_to_string(
		template => 'cards',
		history => $history,
		mode => $mode
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'cards', contents => $contents }, $timestamp);
	$c->render('text' => $website);
};


get '/manager/card_picker' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $new_card = $c->param('new_card');
	my $tree = &subs::inventory_grabber();

	my $mode = &subs::setting_grabber({ app => 'cards', setting => 'mode' });


	my $history = [];

	if ($mode && $mode ne 'all') {
		$history = eval { return decode_json &subs::setting_grabber({ app => 'cards', setting => $mode }) } || [];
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

	my ($card,$stream,$title);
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
			my @cards;
			for (my $n = 0; $n <= 2; $n++) {
				my ($ca,$car);

				$ca = &random_card_picker();
				$car = './public/images/cards/' . &subs::terminal_name($ca);
				while (grep { $car eq $_ } @cards) {

					$ca = &random_card_picker();
					$car = './public/images/cards/' . &subs::terminal_name($ca);

				}

				$cards[$n] = $car;
				my $montage_cmd = 'magick montage ' . $cards[0] . ' ' . $cards[1] . ' ' . $cards[2] . ' -';
				my $montage = `$montage_cmd`;
				$ca =~ s/.png$//gi;
				$title .= &subs::format_name($ca) . '<br> ';
				$stream = 'data:image/png;base64,' . encode_base64 $montage;
				splice @{$history}, 10;
			}
		}
		else {
			$card = &random_card_picker();
			$title = $card;
			$title =~ s/.png$//gi;
		}
	}
	else {
		if ($history->[0]->{'stream'}) {
			$stream = $history->[0]->{'stream'};
			$title = $history->[0]->{'title'};
		}
		else {
			$card = $history->[0]->{'title'} . '.png';
			$title = $history->[0]->{'title'};
		}
	}

	if (($mode eq 'free' || $mode eq 'cycle' || $mode eq 'spread') && $new_card eq 'new') {
		splice @{$history}, 40;
		unshift @{$history}, { title => $title, timestamp => $timestamp, stream => $stream };
		my $jhistory = eval { return encode_json $history };
		&subs::setting_setter({ app => 'cards', setting => $mode, value => $jhistory });
	}

	foreach my $h ( @{$history} ) {
		$h->{'description'} = $tree->{$h->{'title'} . '.png'};

	}
	my $html = $c->render_to_string(
		template => 'cards',
		history => $history,
		mode => $mode
	);
	$c->render(json => {
		html => $html,
		description => $tree->{$card},
		title => &subs::format_name($title),
		filename => $card,
		history => $history,
		mode => $mode,
		stream => $stream
	});
};

sub random_card_picker() {
	my $cards = `ls public/images/cards`;
	my @cards = shuffle split /\n/, $cards;

	@cards = shuffle grep { $_ ne 'title.png' && $_ ne 'back.png' } shuffle @cards;
	my $card = $cards[rand(scalar @cards)];

	return $card;
}

sub card_of_the_day() {
	my $card;
	my $cards = eval { decode_json &subs::setting_grabber({ app => 'cards', setting => 'day' }) } || [];
	splice @{$cards}, 40;
	my $last_card = $cards->[0];
	$card = $last_card->{'title'};
	my @time = localtime($last_card->{'timestamp'} / 1000);
	my @now = localtime(&subs::rightNow() / 1000);

	if ($time[3] != $now[3]) {
		my $new_card = &random_card_picker();
		$new_card =~ s/.png$//gi;
		my $car = { title => $new_card, timestamp => &subs::rightNow() };
		$card = $car->{'title'};
		unshift @{$cards}, $car;
		my $jcards = encode_json $cards;
		&subs::setting_setter({ app => 'cards', setting => 'day', value => $jcards });
	}

	return $card . '.png';
}

sub card_of_the_week() {
	my $card;
	my $cards = eval { decode_json &subs::setting_grabber({ app => 'cards', setting => 'week' }) } || [];
	splice @{$cards}, 40;
	my $last_card = $cards->[0] || {};
	$card = $last_card->{'title'};
	# the week a moment is in, named by the Sunday it opens on, so the card turns
	# over with the week the rest of the house counts - father_time's weeks start
	# on Sunday. This used to divide yday by seven, which drifts across the year
	# and here happened to turn the card on a Monday.
	my $week_opens = sub {
		my $ms = shift || 0;
		my @t = localtime($ms / 1000);
		my $sunday = timegm(0, 0, 0, $t[3], $t[4], $t[5]) - $t[6] * 86400;
		my @d = gmtime($sunday);
		return sprintf('%04d-%02d-%02d', $d[5] + 1900, $d[4] + 1, $d[3]);
	};
	if ($week_opens->($last_card->{'timestamp'}) ne $week_opens->(&subs::rightNow())) {
		my $new_card = &random_card_picker();
		$new_card =~ s/.png$//gi;
		my $car = { title => $new_card, timestamp => &subs::rightNow() };
		$card = $car->{'title'};
		unshift @{$cards}, $car;
		my $jcards = encode_json $cards;
		&subs::setting_setter({ app => 'cards', setting => 'week', value => $jcards });
	}
	return $card . '.png';
}

sub card_of_the_month() {
	my $card;
	my $cards = eval { decode_json &subs::setting_grabber({ app => 'cards', setting => 'month' }) } || [];
	splice @{$cards}, 40;
	my $last_card = $cards->[0];
	$card = $last_card->{'title'};
	my @time = localtime($last_card->{'timestamp'} / 1000);
	my @now = localtime(&subs::rightNow() / 1000);
	if ($time[4] != $now[4]) {
		my $new_card = &random_card_picker();
		$new_card =~ s/.png$//gi;
		my $car = { title => $new_card, timestamp => &subs::rightNow() };
		$card = $car->{'title'};
		unshift @{$cards}, $car;
		my $jcards = encode_json $cards;
		&subs::setting_setter({ app => 'cards', setting => 'month', value => $jcards });
	}
	return $card . '.png';
}

sub card_of_the_year() {
	my $card;
	my $cards = eval { decode_json &subs::setting_grabber({ app => 'cards', setting => 'year' }) } || [];
	splice @{$cards}, 40;
	my $last_card = $cards->[0];
	$card = $last_card->{'title'};
	my @time = localtime($last_card->{'timestamp'} / 1000);
	my @now = localtime(&subs::rightNow() / 1000);
	if ($time[5] != $now[5]) {
		my $new_card = &random_card_picker();
		$new_card =~ s/.png$//gi;
		my $car = { title => $new_card, timestamp => &subs::rightNow() };
		$card = $car->{'title'};
		unshift @{$cards}, $car;
		my $jcards = encode_json $cards;
		&subs::setting_setter({ app => 'cards', setting => 'year', value => $jcards });
	}
	return $card . '.png';
}

get '/manager/synth' => sub ($c) {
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
};

get '/manager/studio' => sub ($c) {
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
};

get '/manager/studio/plug/select' => sub($c) {
	my $constraints = eval { return decode_json $c->param('constraints') } || {};
	my $apps = eval { return decode_json $c->param('apps') } || [];
	my $screen_share = $c->param('screenShare');
	my $channel = $c->param('channel');
	my $direction = $c->param('direction');
	my $html = $c->render_to_string(
		template => 'studio/plug_selection',
		constraints => $constraints,
		channel => $channel,
		screen_share => $screen_share,
		apps => $apps,
		direction => $direction
	);
	$c->render(json => {
		constraints => $constraints,
		channel => $channel,
		apps => $apps,
		screen_share => $screen_share,
		html => $html
	});
};

post '/manager/studio/save' => sub ($c) {
	my $app = &subs::unformat_name($c->param('app')) || 'studio';
	my $timestamp = $c->param('timestamp');
	my $name = $c->param('name');
	my $init = &subs::setting_initializer($app,$timestamp);
	my $jdata = $c->param('studio');
	my $data = eval { decode_json $jdata };
	my $duration = $c->param('duration');
	my $notepad = $c->param('notepad');
	my $uuid = &subs::random_string_creator(20);
	my @files;
	foreach my $u ( @{$c->req->uploads} ) {
		my $folder = &subs::setting_grabber( { app => 'misc', setting => 'rec_location', device => $device } );
		my $location = &subs::home($folder) . '/' . $app;
		my $take_uuid = &subs::random_string_creator(17);
		my @filename = split '_', (split /\./, $u->filename)[0];
		my $channel = $filename[-2];
		my $take = $filename[-1];
		$data->{$channel}->{'mixer'}->{'out'}->[$take]->{'uuid'} = $take_uuid;
		my $filename = $location . '/' . $u->filename;
		`mkdir -p $location` unless -e $location;
		$u->move_to($filename);
		push @files, { f => $filename, uuid => $take_uuid, type => 'recording' };
	}
	my $jfile = encode_json \@files;

	$jdata = encode_json $data;
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		data => $jdata,
		notes => &subs::note_encrypter($c->session('suds'),$notepad),
		type => 'studio',
		file => $jfile,
		uuid => $uuid,
		duration => $duration || '1000',
		server_time => &subs::rightNow()
	};

#	&appointment_writer($c,$write);

	if ($c->param('uuid') && $c->param('uuid') ne 'undefined') {
		$uuid = $c->param('uuid');
		$write->{'uuid'} = $uuid;
		my $song_saved = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
		my $old_files = eval { return decode_json $song_saved->{'file'} } || [];
		push @files, @{$old_files};
	 	$write->{'file'} = encode_json \@files;
		&subs::db_update('appointments', $write, { uuid => $uuid, app => $app });
	}
	else {
		&appointment_writer($c,$write);
	}

	&subs::setting_setter({ app => 'studio', setting => 'last_song', value => $uuid });
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });
	my $songs = &subs::db_select('appointments', undef, { type => 'studio' })->hashes;
	my $song_select = $c->render_to_string(
		template => 'studio/song_select',
		songs => $songs,
		last_song => $uuid
	);
	$c->render(json => { app => $app, uuid => $uuid, studio => $data, songs => $songs, song_select => $song_select });
};

get '/manager/studio/load' => sub($c) {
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
};

post '/manager/studio/delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $studio = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid, type => 'studio' })->hashes->[0];
	my $deleter = &delete_app($studio->{'app'},$studio->{'uuid'},$studio->{'server_time'},'studio delete');
	$c->render(json => { 'status' => 'ok' });
};

get '/manager/relational' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $cache = $c->param('cache');
	my $website = &relationalizer({
		timestamp => $timestamp,
		c => $c,
		cache => $cache
	});
	$c->render(text => $website->{'window'});
};

sub relationalizer($data) {
	my $timestamp = $data->{'timestamp'};
	my $c = $data->{'c'};
	my $settings = $data->{'settings'} || &subs::settings_grabber({ app => 'relational' });
	$settings->{'open_buckets'} = eval { return decode_json $settings->{'open_buckets'} } || {};
	my $all_settings = {};

	my $returner = {};
	$returner->{'contents'} = $c->render_to_string(
		settings => $settings,
		template => 'relational/relational',
		window_maker => $c->param('window_maker'),
		category_search => $settings->{'category_search'},
		contents_search => $settings->{'contents_search'},
	);
	$returner->{'window'} = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'relational', contents => $returner->{'contents'} }, $timestamp);
	return $returner;
}

get '/manager/relational/select' => sub($c) {
	my $construct = $c->param('construct');
	my $setting = $c->param('setting');
	&subs::setting_setter({ 'app' => 'relational', setting => $setting, value => $construct });
	my $server_time = &subs::rightNow();
	my $settings = &subs::settings_grabber({ app => 'relational' });
	my $relationals;
	%{$relationals} = %{$gb::relationals};
	foreach my $sc ( keys %{$gb::relationals} ) {
		$relationals->{$sc}->{'list'} =	&subs::db_query('select * from settings where (setting = ? or setting = ?) and value = ?', 'pos', 'mab', $gb::relationals->{$sc}->{'sing'})->hashes;
	}
	my $returner = { settings => $settings, relationalizer => &relationalizer({ settings => $settings, timestamp => $server_time, c => $c }) };

	$c->render(json => $returner);
};

post '/manager/relational/adder' => sub($c) {
	my $construct = $c->param('construct');
	my $server_time = &subs::rightNow();
	my $addition = &subs::unformat_name($c->param('addition'));
	my $settings = &subs::settings_grabber({ app => $addition });
	if (!$settings->{'pos'}) {
		$settings = &subs::setting_initializer($addition . '_' . $construct,$server_time);
	}
	elsif (!$settings->{'mab'} && $settings->{'pos'} ne $construct) {
		&subs::setting_setter({ app => $addition, setting => 'mab', value => $construct });
		$settings->{'mab'} = $construct;
	}


	my @constructs = grep { $_->{'sing'} eq $construct } values %{$gb::relationals};

	my $pconstructs = { list => [] };


	my $returner = { settings => $settings, sc => $constructs[0] };
	my $relational_settings = &subs::settings_grabber({ app => 'relational' });
	$returner->{'category'} = $c->render_to_string(
		template => 'relational/category',
		sc => $constructs[0],
		all_settings => {},
		settings => $settings,
		pconstructs => $pconstructs,
		category_search => $relational_settings->{'category_search'},
		contents_search => $relational_settings->{'contents_search'},
	);



	$c->render(json => $returner);
};

get '/manager/relational/search' => sub($c) {
	my $server_time = &subs::rightNow();
	if ($c->param('search_tool') eq 'categories') {
		&subs::setting_setter({ app => 'relational', 'setting' => 'category_search', 'value' => &subs::unformat_name($c->param('search')) });
	}
	else {
		&subs::setting_setter({ app => 'relational', 'setting' => 'contents_search', 'value' => &subs::unformat_name($c->param('search')) });
	}
	my $settings = &subs::settings_grabber({ app => 'relational' });
	my $returner = { settings => $settings, relationalizer => &relationalizer({ timestamp => $server_time, c => $c }) };
	$c->render(json => $returner);

};

post '/manager/relational/sorter' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $construct = $c->param('construct');
	my $b_uuid = $c->param('b_uuid');
	my $b_construct = $c->param('b_construct');
	my $movement = $c->param('movement');


	my $bubble = &subs::settings_grabber({ uuid => $uuid });
	my $bucket = &subs::settings_grabber({ uuid => $b_uuid });
	$b_construct = $bucket->{'pos'};
	$construct = $bubble->{'pos'};
	my $sc = eval { return decode_json $bucket->{'sc_' . $construct} } || [];

	push @{$sc}, $bubble->{'uuid'} unless grep { $_ eq $bubble->{'uuid'} } @{$sc};

	if ($movement eq 'delete') {
		@{$sc} = grep { $_ ne $bubble->{'uuid'} } @{$sc};
	}
	@{$sc} = grep { $_ ne 'all' } @{$sc};



	my $bc = eval { return decode_json $bubble->{'sc_' . $b_construct} } || [];
	push @{$bc}, $bucket->{'uuid'} unless grep { $_ eq $bucket->{'uuid'} } @{$bc};

	if ($movement eq 'delete') {
		@{$bc} = grep { $_ ne $bucket->{'uuid'} } @{$bc};
	}
	@{$bc} = grep { $_ ne 'all' } @{$bc};


	my $jsc = encode_json $sc;
	&subs::setting_setter({ app => $bucket->{'app'}, setting => 'sc_' . $construct, value => $jsc });
	my $jbc = encode_json $bc;
	&subs::setting_setter({ app => $bubble->{'app'}, setting => 'sc_' . $b_construct, value => $jbc });
	$bucket->{'sc_' . $construct} = $jsc;
	$bubble->{'sc_' . $b_construct} = $jbc;
	$gb::relational_construct->{$construct}->{'list'} = [];
	$gb::relational_construct->{$b_construct}->{'list'} = [];

	my $settings = &subs::settings_grabber({ app => 'relational' });
	my $returner = { movement => $movement, bucket_uuid => $bucket->{'uuid'}, bubble => $bubble, bucket => $bucket, sc => $sc, bc => $bc };
	$returner->{'bucket'} = $c->render_to_string(
		template => 'relational/bucket',
		all_settings => {},
		settings => $settings,
		const => $bucket,
		contents_search => $settings->{'contents_search'}
	);

	$returner->{'bubble'} = $c->render_to_string(
		template => 'relational/bucket',
		all_settings => {},
		settings => $settings,
		const => $bubble,
		contents_search => $settings->{'contents_search'}
	);

	$c->render(json => $returner);

	my $cd = &subs::cache_get({ app => 'relational', context => 'buckets' });
	$cd->{$bucket->{'app'}} = $returner->{'bucket'};
	$cd->{$bubble->{'app'}} = $returner->{'bubble'};
	&subs::cache_set({ app => 'relational', context => 'buckets', warranty => '-5y' }, $cd);
};

post '/manager/relational/autocalc' => sub($c) {
	my $uuid = $c->param('uuid');
	my $construct = $c->param('construct');
	my $returner = {
		tasks => [],
		model => [],
		option => [],
		optioncategory => [],
		subcategory => [],
		transactions => [],
		locations => []
	};
	my $rel = &subs::db_query('select * from settings where setting=? and value=?', 'uuid', $uuid)->hashes->[0];
	my $settings = &subs::settings_grabber({ app => $rel->{'app'} });
	foreach my $a ( qw/model option option_category subcategory/ ) {
		my $as = &subs::db_query('select * from ' . $a . ' where app=? or name=?',$rel->{'app'},$rel->{'app'})->hashes;
		foreach my $at ( @{$as} ) {
			my $name = $at->{'app'} eq $rel->{'app'} ? $at->{'name'} : $at->{'app'};
			my $set = &subs::settings_grabber({ app => $name });
			push @{$returner->{$a}}, { uuid => $set->{'uuid'}, app => $set->{'app'}, settings => $set };
		}
	}
	my $tasks = &subs::task_grabber($rel->{'app'});

	foreach my $t ( grep { $_->{'task'} } @{$tasks->{'tasks'}}) {
		my $set = &subs::settings_grabber({ app => $t->{'task'} });
		push @{$returner->{'tasks'}}, { uuid => $set->{'uuid'}, app => $set->{'app'}, settings => $set };
	}

	my $appts = &subs::db_query('select * from appointments where app=? and type=? and data is not null', $rel->{'app'}, 'transaction')->hashes;
	foreach my $appt ( @{$appts} ) {
		my $data = eval { return decode_json $appt->{'data'} } || {};
		foreach my $dk ( keys %{$data} ) {
			foreach my $d ( keys %{$data->{$dk}} ) {
				foreach my $i ( qw/item vendor manufacturer/ ) {
					if ($data->{$dk}->{$d}->{$i}) {
						my $tapp = &subs::unformat_name($data->{$dk}->{$d}->{$i});
						unless ( grep { $_->{'app'} eq $tapp } @{$returner->{'transactions'}}) {
							my $set = &subs::settings_grabber({ app => $tapp });
							push @{$returner->{'transactions'}}, { uuid => $set->{'uuid'}, app => $set->{'app'}, settings => $set };
						}
					}
				}
			}
		}
	}
	if ($settings->{'home_plate'}) {
		my $hp = eval { return decode_json $settings->{'home_plate'} };
		my $mult = .00001;
		my $continent = &subs::db_query('select distinct(app) from continent where latitude >= ? and latitude <= ? and longitude >= ? and longitude <= ?',
			($hp->{'latitude'} - $mult), ($hp->{'latitude'} + $mult), ($hp->{'longitude'} + $mult), ($hp->{'longitude'} - $mult))->hashes;
		foreach my $con ( @{$continent} ) {
			my $set = &subs::settings_grabber({ app => $con->{'app'} });
			push @{$returner->{'locations'}}, { uuid => $set->{'uuid'}, app => $set->{'app'}, settings => $set };
		}
	}

	# What the house has noticed running beside this app, so a relationship it
	# found can be filed by hand: the apps whose occurrences the evaluation's
	# event scan puts around this one more than chance would, each shown with the
	# lift and ticked to relate right here.
	my @noticed;
	my %noticed_seen = ( $rel->{'app'} => 1 );
	foreach my $entry ( @{ &subs::evaluation_context_scan($rel->{'app'}, &subs::rightNow() - 60 * 86400000, 30 * 60000, 6) } ) {
		next if $noticed_seen{ $entry->{'app'} }++;
		my $set = &subs::settings_grabber({ app => $entry->{'app'} });
		next unless $set->{'uuid'};
		push @noticed, { uuid => $set->{'uuid'}, app => $set->{'app'}, settings => $set, lift => $entry->{'lift'}, hits => $entry->{'hits'} };
	}
	$returner->{'noticed'} = \@noticed;

	$returner->{'html'} = $c->render_to_string(
		template => 'relational/autocalc',
		returner => $returner,
		uuid => $uuid,
		construct => $construct
	);



	$c->render(json => $returner);
};

get '/manager/relational/tree' => sub($c) {
	my $uuid = $c->param('uuid');

	my $rel = &subs::db_select('settings', undef, { setting => 'uuid', value => $uuid })->hashes->[0];
	my $settings = &subs::settings_grabber({ app => $rel->{'app'} });
	$settings->{'formatted_name'} = &subs::format_name($settings->{'app'});
	my $relationships = {};
	foreach my $s ( grep { $_ =~ /^sc_/gi } keys %{$settings} ) {
		my $sc = $s;
		$sc =~ s/^sc_//gi;
		$settings->{$s} = eval { return decode_json $settings->{$s} } || [];
		foreach my $scs ( @{$settings->{$s}} ) {
			my $rel_settings = &subs::db_query('select * from settings where setting=? and value=?', 'uuid', $scs)->hashes->[0];
			$rel_settings->{'formatted_name'} = &subs::format_name($rel_settings->{'app'});
			push @{$relationships->{$sc}}, $rel_settings;
		}
	}

	my $returner = { rel => $rel, settings => $settings, relationships => $relationships };

	$returner->{'html'} = $c->render_to_string(
		template => 'relational/tree',
		rel => $rel,
		settings => $settings,
		relationships => $relationships
	);

	$c->render(json => $returner);
};



get '/manager/twirl' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $contents = $c->render_to_string(
		settings => &subs::settings_grabber({ app => 'twirl' }),
		template => 'twirl',
		window_maker => $c->param('window_maker')
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'twirl', contents => $contents }, $timestamp);
	$c->render(text => $website);
};

post '/manager/folders' => sub($c) {
	my $timestamp = $c->param('timestamp');
	# a machine picked in the toolbar: the listing has to come from that machine,
	# which is also the only machine that can stat its own paths
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			# the relay hands the reply back as a plain string and the browser
			# parses it as JSON, so put the content type back
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	my $folder = $c->param('folder') || &subs::home('~');
	my $command = $c->param('command');
	my $settings = &subs::settings_grabber({ app => 'folders' });

	my $fo = &folders_opener({ folder => $folder, command => $command, c => $c });
	my $contents = $c->render_to_string(
		template => 'folders/folders',
		settings => $settings,
		fo => $fo,
		folder => $folder,
		machines => &subs::remote_machine_lister({ self => 'no' }),
		remote_uuid => $c->param('remote_uuid')
	);

	my $html = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'folders', contents => $contents }, $timestamp);
	$c->render(json => { html => $html, fo => $fo });
};

# The app a path belongs to: the first segment under a known location root
# (~/Pictures/<app>/...). Used to apply the visibility rule to a listing.
sub folders_owning_app($path) {
	return undef unless defined $path && length $path;
	my $misc = &misc_setting_list();
	my $device = &subs::device_setter();
	foreach my $k ( keys %{ $misc->{$device} || {} } ) {
		next unless $k =~ /_location$/;
		my $root = $misc->{$device}->{$k};
		next unless defined $root && length $root;
		$root = &subs::home($root);
		$root =~ s{/+$}{};
		next unless length $root;
		next unless index($path, $root . '/') == 0;
		my $rest = substr($path, length($root) + 1);
		my ($seg) = split '/', $rest;
		return $seg if defined $seg && length $seg;
	}
	return undef;
}

sub folders_opener($data) {
	my $folder = $data->{'folder'};
	my $command = $data->{'command'};
	my $c = $data->{'c'};
	if ($command eq 'up') {
		my @folders = split '/', $folder;
		pop @folders if scalar @folders;
		$folder = join '/', @folders;
	}
	elsif ($command eq 'home') {
		$folder = &subs::home('~/');
	}
	my $formatted_folder = &subs::terminal_name($folder);


	my $files = [];
	my $listing = `ls $formatted_folder`;
	my $total_size = 0 ;
	foreach my $f ( split /\n/, $listing ) {
		my $file = folders_property_grabber({ folder => $folder, file => $f });
		$total_size += $file->{'size'} unless $file->{'type'} eq 'folder';
		push @{$files}, $file;
	}
	# a thing the person hid (visible ne checked) is not listed unless its padlock
	# is open and we are at home - the same rule the gallery reads
	my $revealed = help_media_revealed();
	@{$files} = grep {
		my $app = folders_owning_app($_->{'path'});
		!($app && help_app_hidden($app) && !$revealed);
	} @{$files};
	my @folders = grep { $_->{'type'} eq 'folder' } @{$files};
	@{$files} = grep { $_->{'type'} ne 'folder' } @{$files};
	my $disk = {
		folders => scalar @folders,
		files => scalar @{$files},
		total_size => &subs::data_size($total_size)
	};
	unshift @{$files}, @folders;
	my $df = `df -h $formatted_folder`;
	my @df = split /\n/, $df;
	my @first_line = split(/\s+/, $df[0]);
	my @data_line = split(/\s+/, $df[1]);

	for ( my $n = 0; $n <= scalar @first_line; $n++) {
		$disk->{$first_line[$n]} = $data_line[$n];

	}
	return { files => $files, formatted_folder => $formatted_folder, folder => $folder, folders => \@folders, disk => $disk };
}

sub folders_property_grabber($data) {
	my $folder = $data->{'folder'};
	my $f = $data->{'file'};
	my $path = $folder . '/' . $f;
	my $file = {
		name => $f,
		path => $path
	};
	my $ftype = &file_type_recognizer($path);
	$file->{'type'} = $ftype->{'type'};
	$file->{'icon'} = $ftype->{'icon'};
	my $thumb_dir = $folder . '/thumbs';
	if (-e $thumb_dir && $file->{'type'} eq 'video') {
		my $formatted_thumbs_dir = &subs::terminal_name($thumb_dir);
		my $thumbs = `ls $formatted_thumbs_dir`;
		my @f = split /\./, $f;
		pop @f;
		my $f_thumb = join '.', @f;
		my @thumbs = grep { $_ =~ /\Q$f_thumb/ } split /\n/, $thumbs;
		$file->{'thumbs'} = [ map { $thumb_dir . '/' . $_ }  @thumbs ];
		$file->{'icon'} = '/file_open?file=' . uri_encode $thumb_dir . '/' . $thumbs[0];

	}



	$file->{'stat'} = stat($path);
	$file->{'size'} = -s $path;

	$file->{'path'} = $path;

	return $file;
}

# One name inside a folder, as a file manager means it: no slash, no climbing
# out of the folder, and nothing that is only whitespace.
sub folders_name_cleaner {
	my $name = shift;
	return undef unless defined $name;
	$name =~ s{^\s+|\s+$}{}g;
	return undef if ($name eq '' || $name eq '.' || $name eq '..');
	return undef if $name =~ m{/};
	return $name;
}

# What a folders command works on: what is selected, else the file the menu was
# opened on, else nothing at all. The background menu names no item.
sub folders_command_items {
	my $folders = shift;
	my @items = grep { defined $_->{'path'} && length $_->{'path'} } @{$folders->{'selected'} || []};
	push @items, { path => $folders->{'path'} } if (!scalar @items && $folders->{'path'});
	return @items;
}

# Take a folders selection away. Anything an appointment has attached goes
# through the app's own file deletion first, so the appointment lets go of it,
# the thumb goes with it, and the other machines hear about it; the rows
# besides appointments that named the file - a mailbox's attachments, the
# store's rows - are trimmed of it, and a backup whose sealed file it was goes
# the way a pruned backup goes. Whatever is left after that is deleted or
# shredded where it lies. Returns the errors.
sub folders_delete_away {
	my ($command, $items) = @_;
	my @errors;
	foreach my $item ( @{$items} ) {
		my $path = $item->{'path'};
		foreach my $attached ( @{ &subs::folders_appt_entries($path) } ) {
			&delete_file($attached);
		}
		&subs::folders_entry_trim($path);
		&folders_delete_backups($path);
		next unless -e $path;
		my $error = ($command eq 'shred') ? &subs::folders_job_shred($path) : &subs::folders_job_take_away($path);
		push @errors, $error if $error;
	}
	return \@errors;
}

# A backup whose sealed file is being taken away goes with it: the row is
# deleted and the other machines are told to drop it, the same as when
# backup_now rotates a backup out. Returns how many were pruned.
sub folders_delete_backups {
	my $path = shift;
	return 0 unless (defined $path && length $path);
	my @names = (-d $path) ? &subs::folders_job_files([ { path => $path } ]) : ( $path );
	my %wanted = map { $_ => 1 } @names;
	my $backups = &subs::db_query('select uuid, server_time, enc_file from backups where enc_file is not null and enc_file != ?', '')->hashes;
	my $pruned = 0;
	foreach my $backup ( @{$backups} ) {
		next unless $wanted{ $backup->{'enc_file'} };
		&deletion_registration({ table => 'backups', uuid => $backup->{'uuid'}, scope => 'single', server_time => $backup->{'server_time'} });
		&subs::db_delete('backups', { uuid => $backup->{'uuid'} });
		$pruned++;
	}
	return $pruned;
}

post '/manager/folders/context' => sub($c) {
	my $file = $c->param('file');
	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $context = $c->param('context');
	my $returner = {
		call_uuid => &subs::random_string_creator(21),
		folders => $folders
	};

	$returner->{'html'} = $c->render_to_string(
		template => 'folders/context',
		folders => $folders,
		uuid => $returner->{'call_uuid'},
		context => $context
	);
	$c->render(json => $returner);
};

get '/manager/folders/context/command' => sub($c) {
	my $command = $c->param('command');
	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $folder = $c->param('folder');
	my $context = $c->param('context');
	my $uuid = &subs::random_string_creator(255);
	my $returner = {};
	my $box;
	my @items = &folders_command_items($folders);
	my @names = map { &subs::format_name( (split '/', $_->{'path'})[-1] ) } @items;

	if ($command eq 'new_file') {
		$box = {
			name => 'New File',
			inputs => [{
				placeholder => 'Filename',
				name => 'filename'
			}]
		};
	}
	elsif ($command eq 'new_folder') {
		$box = {
			name => 'New Folder',
			inputs => [{
				placeholder => 'Folder Name',
				name => 'foldername'
			}]
		};
	}
	elsif ($command eq 'rename') {
		my @parts = split '/', ($folders->{'path'} || '');
		my $name = pop @parts;
		$box = {
			name => 'Rename ' . (&subs::format_name($name) || ''),
			inputs => [{
				placeholder => 'Filename',
				name => 'filename',
				value => $name
			}]
		};
	}
	elsif ($command eq 'archive') {
		$box = {
			name => 'Archive'
		};
	}
	elsif ($command eq 'delete' || $command eq 'shred') {
		my $text = ($command eq 'delete')
			? 'Delete ' . scalar(@items) . " item(s)? A folder goes with everything in it.\n\n"
			: 'Shred ' . scalar(@items) . " item(s)? Nothing shredded can be read again.\n\n";
		$box = {
			name => &subs::format_name($command),
			text => $text . join("\n", @names),
			height => '320px'
		};
	}
	elsif ($command eq 'encrypt' || $command eq 'decrypt') {
		my $text = ($command eq 'encrypt')
			? 'Seal ' . scalar(@items) . " item(s) with the suds? Every file gets a name of its own and the plaintext is shredded behind it.\n\n"
			: 'Open ' . scalar(@items) . " sealed item(s) with the suds? The seal is shredded once the file is out.\n\n";
		$box = {
			name => &subs::format_name($command),
			text => $text . join("\n", @names),
			height => '320px'
		};
	}
	elsif ($command eq 'paste') {

	}
	elsif ($command eq 'properties') {
		# the background menu asks about the folder being looked at, which is
		# not a selection of anything
		@items = ( { path => $folders->{'folder'} } ) if (!scalar @items && $folders->{'folder'} && length $folders->{'folder'});
		my $total_size = 0;
		my @files;
		foreach my $item ( @items ) {
			my @parts = split '/', $item->{'path'};
			my $name = pop @parts;
			my $file = &folders_property_grabber({ file => $name, folder => join('/', @parts) });
			$total_size += $file->{'size'} unless (($file->{'type'} || '') eq 'folder');
			push @files, $file;
		}
		my $text = $c->render_to_string(
			template => 'folders/properties',
			total_size => $total_size,
			files => \@files,
			folders => $folders
		);


		$box = {
			ok => 'no',
			cancel => 'no',
			height => '60%',
			name => 'Properties',
			content => $text
		};
	}
	if ($box) {
		$box->{'command'} = $command;
		my $dialog = $c->render_to_string(
			template => 'folders/dialog_box',
			folders => $folders,
			box => $box,
			uuid => $uuid
		);
		$returner->{'dialog'} = $dialog;
	}
	$c->render(json => $returner);
};

# What the OK of a folders dialog does. The things that only touch the folder
# being looked at happen here; anything that walks a disk - a paste, a seal, an
# opening - is queued for the worker, and the answer is a dialog the app keeps
# asking after until the job is done with.
post '/manager/folders/context/command' => sub($c) {
	my $command = $c->param('command');
	my $inputs = eval { return decode_json $c->param('inputs') } || {};
	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $folder = $folders->{'folder'};
	my $returner = {};
	my $answer = sub {
		my $box = shift;
		$returner->{'dialog'} = $c->render_to_string(
			template => 'folders/dialog_box',
			folders => $folders,
			box => $box,
			uuid => &subs::random_string_creator(10)
		);
		return;
	};

	if ($command eq 'new_file' || $command eq 'new_folder') {
		my $is_folder = ($command eq 'new_folder') ? 1 : 0;
		my $name = &folders_name_cleaner($inputs->{ $is_folder ? 'foldername' : 'filename' });
		my $name_of = $is_folder ? 'New Folder' : 'New File';
		if (!defined $name || !defined $folder || !length $folder) {
			$answer->({ name => $name_of, text => 'That is not a name a file can have.', cancel => 'no' });
		}
		elsif (-e $folder . '/' . $name) {
			$answer->({ name => $name_of, text => &subs::format_name($name) . ' is already there.', cancel => 'no' });
		}
		else {
			if ($is_folder) { Mojo::File->new($folder . '/' . $name)->make_path; }
			else { open my $fh, '>', $folder . '/' . $name; close $fh; }
			$returner->{'status'} = 'ok';
		}
	}
	elsif ($command eq 'rename') {
		my $path = $folders->{'path'};
		my $name = &folders_name_cleaner($inputs->{'filename'});
		my @parts = split '/', ($path || '');
		my $was = pop @parts;
		my $into = join '/', @parts;
		if (!defined $name || !defined $path || !length $path) {
			$answer->({ name => 'Rename', text => 'That is not a name a file can have.', cancel => 'no' });
		}
		elsif ($name eq $was) {
			$returner->{'status'} = 'ok';
		}
		elsif (-e $into . '/' . $name) {
			$answer->({ name => 'Rename', text => &subs::format_name($name) . ' is already there.', cancel => 'no' });
		}
		elsif (rename($path, $into . '/' . $name)) {
			$returner->{'status'} = 'ok';
		}
		else {
			$answer->({ name => 'Rename', text => &subs::format_name($was) . ' could not be renamed.', cancel => 'no' });
		}
	}
	elsif ($command eq 'delete' || $command eq 'shred') {
		my @errors = @{ &folders_delete_away($command, [ &folders_command_items($folders) ]) };
		if (scalar @errors) {
			$answer->({ name => &subs::format_name($command), text => join("\n", @errors), cancel => 'no' });
			$returner->{'status'} = 'error';
			$returner->{'error'} = join '; ', @errors;
		}
		else {
			$returner->{'status'} = 'ok';
		}
	}
	elsif ($command eq 'paste') {
		my @items = @{$folders->{'clipboard'} || []};
		my $move = (($folders->{'command'} || '') eq 'cut') ? 1 : 0;
		if (!scalar @items) {
			$answer->({ name => 'Paste', text => 'The clipboard is empty.', cancel => 'no' });
		}
		elsif (!defined $folder || !length $folder || !-d $folder) {
			$answer->({ name => 'Paste', text => 'The folder to paste into is not there.', cancel => 'no' });
		}
		else {
			my $id = &subs::minion_grabber()->enqueue(folders_copy => [ { items => \@items, to => $folder, move => $move } ] => { retries => 1 });
			$answer->({
				name => $move ? 'Moving' : 'Copying',
				text => scalar(@items) . ' item(s) into ' . $folder,
				job => $id,
				progress => 'starting',
				ok => 'no',
				cancel => 'no',
				height => '220px'
			});
			$returner->{'status'} = 'ok';
		}
	}
	elsif ($command eq 'encrypt' || $command eq 'decrypt') {
		my @items = &folders_command_items($folders);
		my $suds = eval { &subs::suds_grabber() };
		if (!scalar @items) {
			$answer->({ name => &subs::format_name($command), text => 'Nothing is selected.', cancel => 'no' });
		}
		elsif (!defined $suds || !length $suds) {
			$answer->({ name => &subs::format_name($command), text => 'There is no suds on duty to use.', cancel => 'no' });
		}
		else {
			my $task = ($command eq 'encrypt') ? 'folders_encrypt' : 'folders_decrypt';
			my $id = &subs::minion_grabber()->enqueue($task => [ { items => \@items, suds => $suds } ] => { retries => 1 });
			$answer->({
				name => ($command eq 'encrypt') ? 'Encrypting' : 'Decrypting',
				text => scalar(@items) . ' item(s)',
				job => $id,
				progress => 'starting',
				ok => 'no',
				cancel => 'no',
				height => '220px'
			});
			$returner->{'status'} = 'ok';
		}
	}
	$c->render(json => $returner);
};

# How a job the folders app queued is getting on: the note the worker last
# wrote on it and where it ended, which is what the dialog box that started it
# shows while it runs.
get '/manager/folders/job' => sub($c) {
	my $job = &subs::minion_grabber()->job($c->param('id'));
	unless ($job) {
		$c->render(json => { status => 'error', error => 'no such job' });
		return;
	}
	my $info = $job->info || {};
	my $payload = $info->{'result'} || $info->{'error'} || {};
	$payload = {} unless ref $payload;
	$c->render(json => {
		status => 'ok',
		state => $info->{'state'},
		progress => ($info->{'notes'} || {})->{'progress'},
		errors => $payload->{'errors'},
		payload => $payload
	});
};

# Stop a queued job, or ask a running one to stop. A job that has not started
# is simply removed; one that is already going cannot be killed from this
# process, so it is told instead and looks for the note between files.
post '/manager/folders/job/cancel' => sub($c) {
	my $job = &subs::minion_grabber()->job($c->param('id'));
	unless ($job) {
		$c->render(json => { status => 'error', error => 'no such job' });
		return;
	}
	my $state = $job->info->{'state'};
	if ($state eq 'active') {
		$job->note(cancel => 1);
		$c->render(json => { status => 'ok', state => $state, asked => 1 });
		return;
	}
	$job->remove;
	$c->render(json => { status => 'ok', state => 'removed' });
};

# Open what is selected with whatever this machine opens that kind of file
# with: the desktop's own choice, which is the one thing a file manager can
# offer that the apps cannot. A remote listing is read-only and never gets
# here, so this always opens on the machine in front of the screen.
post '/manager/folders/open_with' => sub($c) {
	my $folders = eval { return decode_json $c->param('folders') } || {};
	my @paths = map { $_->{'path'} } grep { -e $_->{'path'} } &folders_command_items($folders);
	&subs::subprocessor(sub {
		my $opener;
		if ($ENV{'TERMUX_VERSION'} || -d '/data/data/com.termux') { $opener = 'termux-open' }
		elsif (-x '/usr/bin/xdg-open') { $opener = '/usr/bin/xdg-open' }
		return unless $opener;
		foreach my $path ( @paths ) {
			system($opener, $path);
		}
	}, { name => 'folders open with' });
	$c->render(json => { status => 'ok', opened => scalar @paths });
};

post '/manager/folders/archive' => sub($c) {
	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $items = $folders->{'selected'} || [];
	# the background menu archives the folder being looked at, which is not a
	# selection of anything
	@{$items} = ( { path => ($folders->{'path'} || $folders->{'folder'}), type => 'folder' } ) if !scalar @{$items} && ($folders->{'path'} || $folders->{'folder'});
	my $device = &subs::device_setter();
	my $misc = &Manager::misc_setting_list();
	my $plan = &subs::archive_plan({
		items => $items,
		settings => $misc->{$device} || {},
		machines => &subs::remote_machine_lister({})
	});
	my $minion = &subs::minion_grabber();
	my @queued;
	foreach my $item ( @{$plan->{'jobs'}} ) {
		push @queued, { %{$item}, id => $minion->enqueue(archive_transfer => [ $item ] => { retries => 3 }) };
	}
	$log->info('archive: queued ' . scalar(@queued) . ' item(s), refused ' . scalar @{$plan->{'refused'}});
	# the answer the folders app shows: plain text, the dialog template escapes it
	my @refused_text = map { $_->{'path'} . ' (' . $_->{'reason'} . ')' } @{$plan->{'refused'}};
	my $text = 'Nothing to archive.';
	if (scalar @queued && scalar @refused_text) {
		$text = scalar(@queued) . ' item(s) queued for the archive; not queued: ' . join '; ', @refused_text;
	}
	elsif (scalar @queued) {
		$text = scalar(@queued) . ' item(s) queued for the archive.';
	}
	elsif (scalar @refused_text) {
		$text = 'Nothing was queued: ' . join '; ', @refused_text;
	}
	my $dialog = $c->render_to_string(
		template => 'folders/dialog_box',
		folders => $folders,
		box => { name => 'Archive', text => $text, cancel => 'no', height => '220px' },
		uuid => &subs::random_string_creator(10)
	);
	$c->render(json => { status => 'ok', queued => \@queued, refused => $plan->{'refused'}, dialog => $dialog });
};

# Stop a queued item, or ask a running one to stop. A job that has not started
# is simply removed; one that is already going cannot be killed from this
# process, so it is told instead and the transfer checks between files.
post '/manager/folders/archive/cancel' => sub($c) {
	my $minion = &subs::minion_grabber();
	my $job = $minion->job($c->param('id'));
	unless ($job) {
		$c->render(json => { status => 'error', error => 'no such job' });
		return;
	}
	my $state = $job->info->{'state'};
	if ($state eq 'active') {
		$job->note(cancel => 1);
		$c->render(json => { status => 'ok', state => $state, asked => 1 });
		return;
	}
	$job->remove;
	$c->render(json => { status => 'ok', state => 'removed' });
};

# Put a failed or finished item back on the queue. The transfer skips whatever
# already landed, so the retry only carries what did not.
post '/manager/folders/archive/retry' => sub($c) {
	my $minion = &subs::minion_grabber();
	my $job = $minion->job($c->param('id'));
	unless ($job) {
		$c->render(json => { status => 'error', error => 'no such job' });
		return;
	}
	$job->retry({ delay => 0 });
	$c->render(json => { status => 'ok', id => $c->param('id') });
};

# Which location an archived path belongs to and where it sits inside it, asked
# of the machine that owns the drive. A caller that only has a path on that
# machine - a selection in folders, a track, a photo - asks this first, and the
# answer is what a fetch needs.
post '/manager/folders/archive/locate' => sub($c) {
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	my $root = &subs::archive_root();
	if (!$root || !-d $root) {
		$c->render(json => { status => 'error', error => 'this machine is not an archive' });
		return;
	}
	my $path = $c->param('path');
	$path =~ s{/+$}{} if defined $path;
	foreach my $location ( &subs::location_types() ) {
		my $folder = $root . '/' . $location;
		next unless (defined $path && $path =~ m{^\Q$folder\E/});
		$c->render(json => {
			status => 'ok',
			location => $location,
			relative => substr($path, length($folder) + 1),
			folder => $folder,
			folder_path => (-d $path ? 1 : 0)
		});
		return;
	}
	$c->render(json => { status => 'error', error => 'not inside any archive location' });
};

# Bring something that lives in an archive back to this machine. The path as it
# is on the other machine is enough: that machine says which location it is and
# where it sits inside it, and this one puts it back where it came from. One
# item per request, folder or file, so a series or an album comes home whole.
post '/manager/folders/archive/fetch' => sub($c) {
	my $remote_uuid = $c->param('remote_uuid');
	my $path = $c->param('path');
	unless ($remote_uuid && defined $path && length $path) {
		$c->render(json => { status => 'error', error => 'a path and the machine holding it are needed' });
		return;
	}
	my $located = &subs::archive_remote_locate({ remote_uuid => $remote_uuid, path => $path });
	if ($located->{'error'}) {
		$c->render(json => { status => 'error', error => $located->{'error' } });
		return;
	}
	my $into = &subs::archive_local_destination({ location => $located->{'location'}, relative => $located->{'relative'} });
	if ($into->{'error'}) {
		$c->render(json => { status => 'error', error => $into->{'error'} });
		return;
	}
	my $id = &subs::minion_grabber()->enqueue(archive_fetch_home => [ {
		remote_uuid => $remote_uuid,
		location => $located->{'location'},
		relative => $located->{'relative'},
		folder => $located->{'folder_path'},
		archive_path => $path
	} ] => { retries => 2 });
	$c->render(json => {
		status => 'ok',
		id => $id,
		location => $located->{'location'},
		relative => $located->{'relative'},
		to => $into->{'path'}
	});
};

# The queue as the folders app shows it: every archive job this machine holds,
# newest first, with the note the worker last wrote on it, and the locations
# this device archives so the panel can offer a rescan for one.
get '/manager/folders/archive' => sub($c) {
	my $list = &subs::minion_grabber()->backend->list_jobs(0, 200, { tasks => ['archive_transfer', 'archive_manifest_rescan', 'archive_fetch_home'] })->{'jobs'} || [];
	my @jobs;
	foreach my $job ( @{$list} ) {
		my $item = ($job->{'args'} || [])->[0] || {};
		my $result = $job->{'result'} || {};
		push @jobs, {
			id => $job->{'id'},
			task => $job->{'task'},
			state => $job->{'state'},
			attempts => $job->{'attempts'},
			retries => $job->{'retries'},
			created => $job->{'created'},
			finished => $job->{'finished'},
			item => $item,
			progress => ($job->{'notes'} || {})->{'progress'},
			sent => $result->{'sent'},
			skipped => $result->{'skipped'},
			bytes => $result->{'bytes'},
			files => $result->{'files'},
			rows => $result->{'rows'},
			errors => $result->{'errors'}
		};
	}
	my $misc = &Manager::misc_setting_list();
	my $device = &subs::device_setter();
	my $machines = &subs::remote_machine_lister({ self => 'no' });
	my %machine_for;
	foreach my $rm ( @{$machines} ) {
		$machine_for{$rm->{'signatorial'}} = $rm if $rm->{'signatorial'};
	}
	my @locations;
	foreach my $location ( &subs::location_types() ) {
		my $where = $misc->{$device}->{$location . '_location'};
		my $archive = $misc->{$device}->{$location . '_archive'};
		next unless ($where && $archive);
		push @locations, {
			location => $location,
			where => $where,
			remote_uuid => $machine_for{$archive} ? $machine_for{$archive}->{'uuid'} : '',
			remote_hostname => $machine_for{$archive} ? $machine_for{$archive}->{'hostname'} : $archive
		};
	}
	$c->render(json => { status => 'ok', jobs => \@jobs, locations => \@locations });
};

# Where a finished transfer puts what it delivered: one line for the whole job,
# because the listing underneath is only rewritten when the journal piles up.
post '/manager/folders/archive/manifest/append' => sub($c) {
	my $location = $c->param('location');
	my $rows = eval { return decode_json $c->param('rows') } || [];
	my $dest = &subs::archive_destination({ location => $location, path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my @clean;
	foreach my $row ( @{$rows} ) {
		next unless (ref $row && defined $row->{'relative'} && length $row->{'relative'});
		# resolved the way a receive would resolve it, so what is listed is what
		# would be written and nothing can point outside the location folder
		my $into = &subs::archive_destination({ location => $location, path => $row->{'relative'} });
		next if $into->{'error'};
		push @clean, { %{$row}, relative => $into->{'relative'} };
	}
	Mojo::File->new($dest->{'folder'})->make_path;
	write_file($dest->{'folder'} . '/manifest.jsonl', { append => 1 }, encode_json(\@clean) . "\n") if scalar @clean;
	# fold the journal into the listing once it has piled up, so a read is not a
	# hundred lines to walk through every time
	my $manifest = &subs::archive_manifest_read({ dir => $dest->{'folder'} });
	my $compacted = 0;
	if ($manifest->{'journal_lines'} > 200) {
		&subs::archive_manifest_write({ dir => $dest->{'folder'}, rows => $manifest->{'rows'} });
		$compacted = 1;
	}
	$log->info('archive: manifest for ' . $location . ' +' . scalar(@clean) . ' row(s)' . ($compacted ? ', compacted' : ''));
	$c->render(json => { status => 'ok', rows => scalar @clean, compacted => $compacted });
};

# What an archive holds for a location: relative paths, sizes, times and the
# media facts, so a library can be built from one small request instead of a
# walk over the tunnel.
post '/manager/folders/archive/manifest' => sub($c) {
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	my $location = $c->param('location');
	my $dest = &subs::archive_destination({ location => $location, path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $manifest = &subs::archive_manifest_read({ dir => $dest->{'folder'} });
	$c->render(json => {
		status => 'ok',
		location => $location,
		folder => $dest->{'folder'},
		rows => $manifest->{'rows'},
		journal_lines => $manifest->{'journal_lines'}
	});
};

# Read an archive location again from the drive, as a job, because it opens
# every file it finds.
post '/manager/folders/archive/manifest/rescan' => sub($c) {
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	my $location = $c->param('location');
	my $dest = &subs::archive_destination({ location => $location, path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $id = &subs::minion_grabber()->enqueue(archive_manifest_rescan => [ { location => $location } ] => { retries => 1 });
	$c->render(json => { status => 'ok', id => $id, location => $location });
};

# The archive root's per-location folders, made and checked on demand, so the
# folders app can show what an archive holds.
get '/manager/folders/archive/dirs' => sub($c) {
	$c->render(json => &subs::archive_scaffolder());
};

# An archive machine answering for its own root. A sending machine asks first
# whether the item is already there, so a second pass over a folder costs one
# small request per file instead of the file itself.
post '/manager/folders/archive/probe' => sub($c) {
	my $dest = &subs::archive_destination({ location => $c->param('location'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $exists = -e $dest->{'path'} ? 1 : 0;
	my @stat = $exists ? stat($dest->{'path'}) : ();
	$c->render(json => {
		status => 'ok',
		path => $dest->{'path'},
		exists => $exists,
		# so the sender can skip a file it has already delivered unchanged
		size => $exists ? -s $dest->{'path'} : undef,
		mtime => $exists ? $stat[9] : undef
	});
};

# The upload half of archiving: the item is posted here and lands in
# <archive root>/<location>/<path>, so transfers ride the same tunnel and
# session as every other manager to manager request instead of rsync.
post '/manager/folders/archive/receive' => sub($c) {
	my @uploads = @{$c->req->uploads};
	my $upload = $uploads[0];
	unless ($upload) {
		$c->render(json => { status => 'error', error => 'no file in the request' });
		return;
	}
	my $dest = &subs::archive_destination({ location => $c->param('location'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	Mojo::File->new($dest->{'parent'})->make_path;
	eval { $upload->move_to($dest->{'path'}) };
	if ($@) {
		$c->render(json => { status => 'error', error => "$@", path => $dest->{'path'} });
		return;
	}
	my $written = -s $dest->{'path'};
	# keep the source's time, so the next pass over the same folder can tell an
	# unchanged file from a changed one by size and time instead of by the file
	my $mtime = $c->param('mtime');
	utime $mtime, $mtime, $dest->{'path'} if ($mtime && $mtime =~ /^\d+$/);
	$log->info('archive: received ' . $dest->{'path'} . ' (' . $written . ' bytes)');
	$c->render(json => { status => 'ok', path => $dest->{'path'}, size => $written });
};

post '/manager/folders/file/open' => sub ($c) {

	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $type = $folders->{'type'};
	my $path = $folders->{'path'};
	my ($raw_files,$files) = [];
	my $app;

	if ($type eq 'image') {
		$app = 'gallery';
	} elsif ($type eq 'audio') {
		$app = 'music';
	} elsif ($type eq 'video') {
		$app = 'music';
	} elsif ($type eq 'document' || $type eq 'subtitles') {
		$app = 'ide';
	}
	if (@{$folders->{'selected'}} > 0) {
		my @types;
		foreach my $fs ( @{$folders->{'selected'}} ) {
			next unless $fs->{'type'} eq $type;

			my @stat = stat($fs->{'path'});
			my $temp = {};
			$temp->{'size'} = $stat[7];
			$temp->{'modified'} = $stat[9];
			$temp->{'created'} = $stat[10];
			$temp->{'accessed'} = $stat[8];
			push @{$raw_files}, $fs->{'path'};
			push @{$files},	{
				app => '__president',
				source => 'folders',
				f => $fs->{'path'},
				file => $fs->{'path'},
				uuid => &subs::random_string_creator(10),
				server_time => $temp->{'created'} * 1000,
				type => $fs->{'type'}
			};
		}
	}
	my $returner = { raw_files => $raw_files, files => $files, app => $app };


	$c->render(json => $returner);

};

sub file_type_recognizer($f) {

	my $file_type;
	$file_type = 'image' if $f =~ /jpg|png|bmp|tiff|xcf/;
	$file_type = 'audio' if $f =~ /wav|mp3|aiff|weba|m4a|flac/;
	$file_type = 'video' if $f =~ /mp4|avi|mov|webm|mkv/;
	$file_type = 'pdf' if $f =~ /pdf/;
	$file_type = 'document' if $f =~ /doc|docx|xls|xlsx|pub|pubx|txt|rtf/;
	$file_type = 'subtitles' if $f =~ /vtt|srt/;
	my $file = {
		type => $file_type,
		icon => '/images/decipherable/file.png'
	};
	if ( -d $f) {
		$file->{'type'} = 'folder';
		$file->{'icon'} = '/images/decipherable/folder.png';
	}
	elsif ($f =~ /\.enc$/i) {
		# a sealed file wears the extension of what it holds - sealing keeps
		# it so opening can hand the file back as itself - so a picture inside
		# can still show itself and open in the images app, which reads it
		# through /file_open like any other picture; anything else says only
		# that it is sealed
		if ($file_type && $file_type eq 'image') {
			$file->{'icon'} = '/file_open?file=' . uri_encode $f;
		}
		else {
			$file->{'type'} = 'encrypted';
			$file->{'icon'} = '/images/make believe/lock.png';
		}
	}
	elsif ($file_type eq 'image' || $file_type eq 'video') {
		$file->{'icon'} = '/file_open?file=' . uri_encode $f;
	}
	elsif ($file_type eq 'subtitles') {
		$file->{'icon'} = '/images/decipherable/list.png';
	}
	elsif ($file_type eq 'audio') {
		$file->{'icon'} = '/images/make believe/music.png';
	}
	return $file;
}

get '/manager/ide' => sub ($c) {
	my $timestamp = $c->param('timestamp');

	my $website = &ide_opener({ timestamp => $timestamp });
	$c->render(json => $website);
};

sub ide_opener($data) {
	my $timestamp = $data->{'timestamp'};
	my $c = &subs::controller_builder();
	my $settings = &subs::settings_grabber({ app => 'ide' });
	my $search = $data->{'search'};
	my $folder = $data->{'folder'};
	my $files = &subs::ide_files(&subs::home($folder) || &subs::home($settings->{'folder_selector'}) || './');

	if ($search) {
		my $searched_files;
		foreach my $f ( @{$files} ) {
			my $fi = $folder . $f->{'file'};
			if ($folder ne './') { $fi = $f->{'file'}; }


			my $contents;
			if (-e $fi) {
				$contents = read_file($fi);
			}
			if ($contents =~ /\Q$search/gi || $fi =~ /\Q$search/gi ) {
				push @{$searched_files}, $f, unless grep { $_->{'file'} eq $f->{'file'} } @{$searched_files};
			}
			$files = $searched_files;
		}

	}


	my $open_tabs = eval { return decode_json $settings->{'open_tabs'} } || {};
	my $tabs = {};
	foreach my $f ( keys %{$open_tabs} ) {
		if ($open_tabs->{$f}->{'status'} eq 'open') {
			my ($tab,$content,$file) = &ide_file_open($f,'load');
			$tabs->{$f} = { tab => $tab, content => $content, file => $file};

		}
	}
	my $bgc = &subs::setting_grabber({ app => 'misc', setting => 'ide_sidebar_container_background_colour', device => $device });
	my $contents = $c->render_to_string(
		files => $files,
		template => 'ide',
		tabs => $tabs,
		window_maker => $c->param('window_maker'),
		background_colour => $bgc,
		misc_settings => &misc_setting_list(),
		device => $device,
		settings => $settings,
		search => $search
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'ide', contents => $contents }, $timestamp);
	return { html => $website, tabs => $tabs, settings => $settings };
}

post '/manager/ide/folder_selector' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $folder = $c->param('folder');
	my $search = $c->param('search');
	&subs::setting_setter({ app => 'ide', setting => 'folder_selector', value => $folder });
	my $website = &ide_opener({ timestamp => $timestamp, folder => $folder, search => $search });
	$c->render(json => $website);
};

post '/manager/ide/file_create' => sub($c) {
	my $filename = &subs::terminal_name($c->param('filename'));
	my $timestamp = $c->param('timestamp');
	`touch $filename`;
	$c->render('text' => 'ok');
};

post '/manager/ide/file_delete' => sub($c) {
	my $file = &subs::terminal_name($c->param('file'));
	my $type = $c->param('type');
	my @ext = split /\./,$file;
	if ($type eq 'file') {
		my $command = 'shred -u ' . $file;

		`$command`;
	}
	else {
		`rm -R $file`;
	}

	$c->render(json => { file => $file, type => $type });
};

get '/manager/ide/file_open' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $file = $c->param('file');
	my $location = $c->param('location');
	my @file = split /\./, $file;
	my $files;
	my $open_app;
	my $file_number = 0;
	my $count = 0;
	if ($file[-1] eq 'enc') {
		pop @file;
	}
	if (grep { $_ eq $file[-1] } qw/jpeg jpg png bmp tiff mpg webm webv/) {
		$open_app = 'gallery';

		my @folder = split '/', $file;
		pop @folder;

		my $folder = join '/', @folder;
		my @files = split /\n/, `ls $folder`;
		foreach my $fi ( @files ) {
			if ($location eq './') {
				$fi = $gb::pwd . '/' . $fi;
			}
			else {
				$fi = $folder . '/' . $fi;
			}
			next if -d $fi;
			my @stat = stat($fi);
			my $temp = {};
			$temp->{'size'} = $stat[7];
			$temp->{'modified'} = $stat[9];
			$temp->{'created'} = $stat[10];
			$temp->{'accessed'} = $stat[8];
			if ($fi eq $file) {

				$file_number = $count;
			}
			my $f = { f => $fi, app => '__president', source => 'ide', file => $fi, server_time => $temp->{'created'} * 1000, uuid => &subs::random_string_creator(12) };
			push @{$files}, $f;
			$count++;
		}
	}

	my ($seen,@before,@after);
	foreach my $f ( @{$files} ) {
		if ( $file eq $f->{'f'} ) {
			$seen = 1;
		}
		if ($seen != 1) {
			unshift @before, $f;
		}
		else {
			unshift @after, $f;
		}
	}
	@{$files} = (@before, @after);

	my ($tab,$content,$f);
	if ($seen != 1 && !$open_app) {
		($tab,$content,$f) = &ide_file_open($file,'open');
	}

	my $open_tabs = eval { return decode_json &subs::setting_grabber({ app => 'ide', setting => 'open_tabs' }) } || {};
	$open_tabs->{$file} = { status => 'open' } unless $open_app;
	my $ot = encode_json $open_tabs;
	&subs::setting_setter({ app => 'ide', setting => 'open_tabs', value => $ot });
	$c->render(json => { content => $content, tab => $tab, file_number => $file_number, file => $file, open_app => $open_app, files => $files });
};

sub ide_file_open($file,$source) {
	my $content = `cat $file`;
	my @file_name = split '/', $file;
	my $status = '';
	if ($source eq 'open') {
		$status = 'active';
	}
	my $tab = '<span class="ide_tab ' . $status . ' hover" style="vertical-align:top;font-size:20px;" file="' . $file . '">' . $file_name[-1] . '<button class="ide_close_tab hover" file="' . $file . '">X</button></span>';
	return ($tab,$content,$file);
}


post '/manager/ide/file_close' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $file = $c->param('file');
	my $open_tabs = eval { return decode_json &subs::setting_grabber({ app => 'ide', setting => 'open_tabs' }) } || {};
	$open_tabs->{$file} = { status => 'closed' };
	my $ot = encode_json $open_tabs;
	&subs::setting_setter({ app => 'ide', setting => 'open_tabs', value => $ot });
};

post '/manager/ide/save' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $file = $c->param('file');
	my $content = $c->param('content');

	write_file($file, $content);
	$c->render(json => { status => 'success' });
};

get '/manager/mailbox' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $contents = &mail_checker($c)->{'contents'};
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'mailbox', contents => $contents }, $timestamp);
	$c->render(text => $website);
#	&appointment_writer($c, {
#		app => 'mailbox',
#		timestamp => $timestamp,
#		type => 'open'
#	});
};

get '/manager/mail/picker' => sub ($c) {
	my $timestamp = $c->param('timestamp');

	my $contents = &mail_checker($c)->{'contents'};
	my $returner = { html => &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'mailbox', contents => $contents }, $timestamp) };
	$c->render(json => $returner);
};

get '/manager/mail/contact' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $contents = &mail_checker($c)->{'contents'};
	my $returner = { html => &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'mailbox', contents => $contents }, $timestamp) };
	$c->render(json => $returner);
};

get '/manager/mail/phone' => sub($c) {
	my $timestamp = $c->param('timestamp');

	my $contents = &mail_checker($c)->{'contents'};
	my $returner = { html => &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'mailbox', contents => $contents }, $timestamp) };
	$c->render(json => $returner);
};

get '/manager/mail/email' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $contents = &mail_checker($c)->{'contents'};
	my $returner = { html => &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'mailbox', contents => $contents }, $timestamp) };
	$c->render(json => $returner);
};

get '/manager/mail/email/configure' => sub($c) {
	my $screen = $c->param('screen');
	my $template = $c->param('template');
	if ($template) { &subs::setting_setter({ app => 'mailbox', setting => 'email_template_config_select', value => $template }); }
	if ($screen) { &subs::setting_setter({ app => 'mailbox', setting => 'email_config_screen', value => $screen }); }
	my $content = $c->render_to_string(
		template => 'mail/email_configure',
	);
	my $returner = { html => $content };
	$c->render(json => $returner);
};

get '/manager/mail/email/receive' => sub($c) {
	my $s_and_r = &subs::email_receiver();
	$c->render(json => $s_and_r);
};


post '/manager/mail/email/configure' => sub($c) {
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $uuid = $c->param('uuid') eq 'new' ? &subs::random_string_creator(25) : $c->param('uuid');
	my $subsetting = $c->param('subsetting');
	my $folder = $c->param('folder');


	my $esa = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_config' }) } || [];
	@{$esa} = grep { $_->{'uuid'} eq $uuid } @{$esa};
	my $es = $esa->[0] ? $esa->[0] : {};
	if ($setting eq 'folder') {
		$es->{'folders'}->{$folder}->{$subsetting} = $value;
	}
	elsif ($setting eq 'password') {
		$value = &subs::note_encrypter($c->session('suds'), $value);
		$es->{$setting} = $value;
	}
	else {
		$es->{$setting} = $value;
	}
	$es->{'uuid'} = $uuid;

	@{$esa} = grep { $_->{'uuid'} ne $uuid } @{$esa};
	push @{$esa}, $es;

	my $jesa = encode_json $esa;
	&subs::setting_setter({ app => 'mailbox', setting => 'email_config', value => $jesa });

	$c->render(json => $es);
};

post '/manager/mail/email/server/add' => sub($c) {
	my $email_servers = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_config' }) } || [];
	push @{$email_servers}, { uuid => &subs::random_string_creator(21) };

	my $jemail_servers = encode_json $email_servers;
	&subs::setting_setter({ app => 'mailbox', setting => 'email_config', value => $jemail_servers });
	my $html = $c->render_to_string(
		template => 'mail/email_configure'
	);

	$c->render(json => { html => $html });
};

post '/manager/mail/email/server/delete' => sub($c) {
	my $uuid = $c->param('uuid');
	my $email_servers = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_config' }) } || [];
	@{$email_servers} = grep { $_->{'uuid'} ne $uuid } @{$email_servers};
	my $jemail_servers = encode_json $email_servers;
	&subs::setting_setter({ app => 'mailbox', setting => 'email_config', value => $jemail_servers });
	$c->render(json => $email_servers);
};

post '/manager/mail/email/server/delete' => sub($c) {
	my $uuid = $c->param('uuid');

	my $email_templates = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_templates' }) } || [];
	@{$email_templates} = grep { $_->{'uuid'} ne $uuid } @{$email_templates};

	my $jemail_templates = encode_json $email_templates;

	&subs::setting_setter({ app => 'mailbox', setting => 'email_templates', value => $jemail_templates });
	my $html = $c->render_to_string(
		template => 'mail/email_configure'
	);

	$c->render(json => { templates => $email_templates, html => $html });
};

get '/manager/mail/email/compose' => sub($c) {
	my $email = $c->param('email');
	my $app = $c->param('app');
	my $draft_selection = $c->param('draft_selection');

	if ($app) {
		my $setting_email = &subs::setting_grabber({ app => $app, setting => 'email' });
		$email = $setting_email ? $setting_email : $email;
	}

	# whoever the letter is to: an address that belongs to a customer makes
	# ${self} answer for them and the newest thing they were sent, wherever
	# the compose was asked for
	my $magic_vars = '';
	my $email_app = &subs::db_query('select app from settings where setting = ? and value = ?', 'email', $email)->hashes->[0];
	if ($email_app && $email_app->{'app'}) {
		my $cx_row = &subs::db_select('settings', undef, { setting => 'uuid', app => $email_app->{'app'} })->hashes->[0];
		$magic_vars = 'customer:' . $cx_row->{'value'} if $cx_row;
	}

	my $draft = {};
	my $drafts = [];
	if ($draft_selection) {
		$drafts = &subs::db_query('select * from mailbox where uuid=?', $draft_selection)->hashes;
		$draft = $drafts->[0];
		$email = $draft->{'email'};
		$draft->{'attachments'} = eval { return decode_json $draft->{'attachments'} } || [];
		if ($draft->{'status'} eq 'outbox') {
			&subs::db_update('mailbox', { status => 'draft' }, { uuid => $draft->{'uuid'} });
		}

	} else {
		$drafts = &subs::db_query('select * from mailbox where email=? and status=? order by server_time asc', $email, 'draft')->hashes;
		if (scalar @{$drafts} > 0) {

			$draft = $drafts->[-1];

		}
	}
	if ($draft) {
		foreach my $e ( qw/from_email email subject body uuid/ ) {
			$draft->{$e} = &subs::note_decrypter($c->session('suds'), $draft->{$e});

		}
		$draft->{'attachments'} = eval { return decode_json $draft->{'attachments'} } || [];
	}
	my $content = $c->render_to_string(
		template => 'mail/email_compose',
		email => $email,
		draft => $draft,
		drafts => $drafts,
		attachments => $draft->{'attachments'} || [],
		timestamp => $draft->{'timestamp'} || &subs::rightNow(),
		magic_vars => $magic_vars
	);
	$c->render(json => {
		email => $email,
		html => $content,
		draft => $drafts,
		drafts => $drafts
	});
};

post '/manager/mail/email/draft' => sub($c) {
	my $m = $c->param('m');
	my $msg = eval { return decode_json $m } || {};
	my $message = $msg->{'msg'};

	if ($message->{'to'}) {
		$message->{'subject'} = &subs::note_encrypter($c->session('suds'), $message->{'subject'});
		$message->{'body'} = &subs::note_encrypter($c->session('suds'), $message->{'body'});
		if ($message->{'attachments'}) {
			$message->{'attachments'} = encode_json $message->{'attachments'};
		}

		if ($message->{'uuid'}) {
			&subs::db_update('mailbox', {
				email => $message->{'to'},
				subject => $message->{'subject'},
				body => $message->{'body'},
				status => 'draft',
				attachments => $message->{'attachments'},
				server_time => &subs::rightNow(),
				sender => $message->{'sender'},
				timestamp => $message->{'timestamp'}
			},
			{
				uuid => $message->{'uuid'}
			});
		}
		else {
			$message->{'uuid'} = &subs::random_string_creator(23);
			&subs::db_insert('mailbox', {
				email => $message->{'to'},
				subject => $message->{'subject'},
				body => $message->{'body'},
				uuid => $message->{'uuid'},
				attachments => $message->{'attachments'},
				timestamp => $message->{'timestamp'},
				sender => $message->{'sender'},
				status => 'draft'
			});

		}
		&Websocket::send('tab', { console => '$(\'.wind[app="' . $message->{'app'} . '"]\').find(\'.email_compose_form\').attr(\'uuid\', \'' . $message->{'uuid'} . '\')' });
	}
	$c->render(json => $message);
};

get '/manager/mail/email/read' => sub($c) {
	my $uuid = $c->param('uuid');
	my $m = &subs::db_select('mailbox', undef, { uuid => $uuid })->hashes->[0];

	my $html = $c->render_to_string(
		template => 'mail/email',
		'm' => $m
	);
	$c->render(json => { html => $html });



};


get '/store/email' => sub($c) {
	my $returner;
	my $uuid = $c->param('uuid');
	my $cx_uuid = $c->param('cx_uuid');
	my $type = $c->param('type');

	my $cx = &subs::db_query('select * from settings where setting=? and value=?', 'uuid', $cx_uuid)->hashes->[0];
	my $settings = &subs::settings_grabber({ app => $cx->{'app'} });
	my $draft = {};
	my $drafts = &subs::db_query('select * from mailbox where email=? and status=? order by server_time asc', $settings->{'email'}, 'draft')->hashes;
	if (scalar @{$drafts} > 0) {
		foreach my $e ( qw/from_email email subject body uuid/ ) {
			$drafts->[-1]->{$e} = &subs::note_decrypter($c->session('suds'), $drafts->[-1]->{$e});
		}
		$draft = $drafts->[-1];
		$draft->{'attachments'} = eval { return decode_json $draft->{'attachments'} } || [];
	}
	my $printer = &store_printer({
		type => $type,
		cx_uuid => $cx_uuid,
		uuid => $uuid,
		visibility => 'show'
	});
	my $attachments = [{
			type => 'printer',
			html => $c->render_to_string(%{$printer}),
			printer => $printer,
			uuid => $printer->{'uuid'}
		}
	];


	my $content = $c->render_to_string(
		template => 'mail/email_compose',
		email => $settings->{'email'},
		draft => $draft,
		drafts => $drafts,
		timestamp => $draft->{'timestamp'} || &subs::rightNow(),
		attachments => $attachments,
		# ${self} in the body answers for this quote/invoice and its customer
		magic_vars => 'document:' . $uuid . ',customer:' . $cx_uuid
	);
	foreach my $att ( @{$attachments} ) {

	}

	$c->render(json => { html => $content });
};

post '/manager/mail/email/template/save' => sub($c) {
	my $uuid = $c->param('uuid');
	my $name = &subs::unformat_name($c->param('name'));
	my $subject = $c->param('subject');
	my $body = $c->param('body');
	my $purpose = $c->param('purpose');
	my $templates = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_templates' }) } || [];
	my $data = {
		uuid => $uuid,
		name => $name,
		purpose => $purpose,
		subject => $subject,
		body => $body
	};
	if ($uuid eq 'new') {
		$data->{'uuid'} = &subs::random_string_creator(15);
		push @{$templates}, $data;
		&subs::setting_setter({ app => 'mailbox', setting => 'email_template_config_select', value => $data->{'uuid'} });
	}
	else {
		foreach my $t ( @{$templates} ) {
			if ($t->{'uuid'} eq $uuid) {
				$t = $data;
			}
		}
	}

	my $jtemplates = encode_json $templates;
	&subs::setting_setter({ app => 'mailbox', setting => 'email_templates', value => $jtemplates });
	my $html = $c->render_to_string(
		template => 'mail/email_configure'
	);

	$c->render(json => { data => $data, html => $html });

};

get '/manager/mail/email/template' => sub($c) {
	my $uuid = $c->param('uuid');
	my $email_templates = eval { return decode_json &subs::setting_grabber({ app => 'mailbox', setting => 'email_templates' }) } || [];
	@{$email_templates} = grep { $_->{'uuid'} eq $uuid } @{$email_templates};
	my $template = $email_templates->[0];

	$c->render(json => $template);
};

post '/manager/mail/email/send' => sub($c) {
	my $from = $c->param('from');
	my $email = $c->param('to');
	my $subject = $c->param('subject');
	my $body = $c->param('body');
	my $uuid = $c->param('uuid');
	my $jattachments = $c->param('attachments');
	my $timestamp = $c->param('timestamp') ? $c->param('timestamp') : &subs::rightNow();
	my $sender = $c->param('sender') || &subs::device_setter();
	my $attachments = eval { return decode_json $jattachments } || [];
	my $magic_vars = $c->param('magic_vars');

	# the words are said before the letter leaves: the subject plainly (prose
	# has no illusions), the body keeping them for whoever reads it back
	if ($magic_vars) {
		my $context = &text_area_context($magic_vars);
		$subject = ( &text_area_magic($subject, $context, { plain => 1, self_only => 1 }) )[0];
		$body = ( &text_area_magic($body, $context) )[0];
	}

	&subs::db_delete('mailbox', { status => 'draft', uuid => $uuid });

	my $result = &subs::db_insert('mailbox', {
		uuid => $uuid,
		email => $email,
		from_email => $from,
		sender => $sender,
		subject => &subs::note_encrypter($c->session('suds'), $subject),
		body => &subs::note_encrypter($c->session('suds'), $body),
		attachments => $jattachments,
		status => 'outbox',
		timestamp => $timestamp
	});

	# the letter goes out now rather than on the next tick of the timer: the row
	# above is the record, not a queue. The session goes with it so the words
	# just written are the words that decrypt, and a letter that fails waits in
	# the outbox for the sweep to try again.
	$result = &subs::email_sender($uuid, $c);

	$c->render(json => $result);
};


get '/manager/mail/email/attachment_preparer' => sub($c) {
	my $src = $c->param('src');
	my $app = $c->param('app');
	my $type = $c->param('type');
	my $app_data = [];
	my $url = Mojo::URL->new($src);
	my $params = $url->query->to_hash;
	my $edited_src = $params->{'file'} ? $params->{'file'} : $params->{'track'};

	my @file = split '/', $edited_src;
	$edited_src = $file[-1];
	if ($app && $app ne 'undefined') {

		$app_data = &subs::db_query('select * from appointments where app=? and file like ?', $app, '%' . $edited_src . '%')->hashes;
	} else {

		$app_data = &subs::db_query('select * from appointments where file like ?', '%' . $edited_src . '%')->hashes;
	}
	$app_data = $app_data->[0];
	$app_data->{'file'} = eval { return decode_json $app_data->{'file'} } || [];
	my ($file) = grep { $_->{'f'} =~ /\Q$edited_src/gi } @{$app_data->{'file'}};
	if ($file->{'uuid'}) {
		$type = $file->{'type'} ? $file->{'type'} : $type;
	}
	my $uuid = $file->{'uuid'} || &subs::random_string_creator(12);
	my $att = {
		uuid => $uuid,
		src => $src,
		file => $file
	};


	my $html = $c->render_to_string(
		template => 'mail/email_attachment_preparer',
		att => $att
	);


	$c->render(json => { html => $html, file => $file, type => $type, uuid => $uuid, app => $app });
};

get '/manager/mail/scroll' => sub($c) {
	my $mc = &mail_checker($c);
	$c->render(json => $mc);
};

# Advertising is the house's half of the dial: a citizen opens the set of
# appointments they are currently tuned to, and guests may then tune the same
# set. Pressing it again closes the channel to guests. Only a citizen holds
# the dial's public face - a resident or guest may tune, not advertise.
post '/manager/mail/public_channel' => sub($c) {
	unless ($c->session('privilege') eq 'citizen') {
		$c->render(json => { public => 0, error => 'denied' });
		return;
	}
	my $picker = eval { return decode_json $c->param('picker') } || {};
	unless (&mailws_picker_dialled($picker)) {
		$c->render(json => { public => 0, error => 'no dial' });
		return;
	}
	my $channels = eval { return decode_json &subs::setting_grabber({ app => 'mail', setting => 'public_channels' }) } || [];
	my $key = &mail_channel_key(&mailws_constructs($picker));
	my $found = 0;
	my @kept;
	foreach my $ch ( @{$channels} ) {
		next unless ref $ch eq 'HASH';
		if (&mail_channel_key(&mailws_constructs($ch)) eq $key) {
			$found = 1;
			next;
		}
		push @kept, $ch;
	}
	my $public = 0;
	if (!$found) {
		push @kept, &mailws_constructs($picker);
		$public = 1;
	}
	&subs::setting_setter({ app => 'mail', setting => 'public_channels', value => encode_json \@kept });
	$c->render(json => { public => $public, count => scalar @kept });
};

sub mail_checker($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $incoming_data = eval { return decode_json $c->param('incoming_data') } || {};
	my $pre_settings = $incoming_data->{'settings'} || [];
	foreach my $ps ( @{$pre_settings} ) {
		$log->info('setting ' . $ps->{'setting'} . ' to ' . $ps->{'value'} );
		&subs::setting_setter({ app => 'mail', setting => $ps->{'setting'}, value => $ps->{'value'} });
	}



	my $bgc = &subs::setting_grabber({ app => 'misc', setting => 'mail_sidebar_container_background_colour', device => $device });
	my $contacters = &subs::db_query('select * from tickets');
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $contacts = $contacters->hashes;
	my $picker = eval { return decode_json $c->param('picker') } || {};
	my $settings = &subs::settings_grabber({ app => 'mail' });
	my $privilege = $c->session('privilege');
	my $dialled = &mailws_picker_dialled($picker);
	my $channel_key = $dialled ? &mail_channel_key(&mailws_constructs($picker)) : '';
	my $channel_public = $dialled ? &mail_public_channel_allows($picker) : 0;
	my $me = &manager_file_maker($c->session('name'));
	$settings->{'mail_config'} = eval {return decode_json $settings->{'mail_config'} } || {};
	foreach my $contact ( @{$contacts} ) {
		$contact->{'contact_name'} = lc &manager_file_maker($contact->{'name'});
		$contact->{'app'} = $contact->{'contact_name'};
	}
	my $contact = $c->param('mail_contact');
	my $phone = $c->param('phone');
	my $email = $c->param('email');
	my $main_title;
	if ($privilege eq 'guest') {
		# a guest's dial is honoured only when the house advertises it; any
		# other dial puts them back on the ticket thread the house opened
		if ($dialled && $channel_public) {
			$contact = undef;
		}
		else {
			$dialled = 0;
			$channel_key = '';
			$contact = $c->session('ticket_uuid');
		}
		# a guest speaks through the box, not a phone or a mailbox server
		$phone = undef;
		$email = undef;
	}
	elsif ($privilege eq 'resident' && $dialled) {
		# a resident's dial is the thread they mean to read
		$contact = undef;
		$phone = undef;
		$email = undef;
	}
	if ($privilege ne 'citizen') {
		# a visitor has one dial, not the house's sections
		$settings->{'subsection'} = 'dial';
	}
	my $last_sc;
	my $chatbot_models;

	foreach my $scons ( sort { $a->{'order'} cmp $b->{'order'} } values %{$gb::social_constructs} ) {
		my $sc = $scons->{'name'};
		if (1 == 1 || $scons->{'order'} == 0 || scalar @{$gb::social_constructs->{$last_sc}->{'list'}} > 0) {
			my $construct = &subs::db_query('select * from settings where (setting=? or setting =?) and value=?', 'pos', 'mab', $gb::social_constructs->{$sc}->{'sing'});
			$gb::social_constructs->{$sc}->{'list'} = $construct->hashes;
			$gb::social_constructs->{$sc}->{'value'} = $picker->{$sc};
			$last_sc = $sc;
		}
	}
	my $list = [];
	my $q;
	my @selection = split '---', $settings->{'mail_list'};
	if ($settings->{'subsection'} eq 'list') {
		my $listing = &subs::db_query('select * from mailbox where timestamp < ? and community is not null and club is not null and team is not null and project is not null and account is not null order by timestamp desc', $timestamp)->hashes;
		foreach my $l ( @{$listing} ) {
			my $seen = 0;
			foreach my $soc_con ( keys %{$gb::social_constructs} ) {
				my @ls = grep { $_->{$gb::social_constructs->{$soc_con}->{'sing'}} eq $l->{$gb::social_constructs->{$soc_con}->{'sing'}} } @{$list};
				if (scalar @ls > 0) { $seen++; }
			}
			if ($seen < scalar keys %{$gb::social_constructs}) {
				my $uuid;
				foreach my $sc ( sort keys %{$gb::social_constructs} ) {
					$uuid .= $l->{$gb::social_constructs->{$sc}->{'sing'}} . '---';
				}
				$l->{'uuid'} = $uuid;
				$l->{'config'} = $settings->{'mail_config'}->{$uuid};
				push @{$list}, $l;
			}
		}

		$q = &subs::db_query('select * from mailbox where timestamp < ? and account=? and club = ? and community = ? and person = ? and project = ? and team = ? and contact is null order by timestamp desc LIMIT 30',
			$timestamp,
			$selection[0],
			$selection[1],
			$selection[2],
			$selection[3],
			$selection[4],
			$selection[5],
		);
		foreach my $s ( @selection ) {
			$main_title .= &subs::format_name(&subs::shorthand_name($s,50)) . ' ';
		}
	}
	elsif ($settings->{'subsection'} eq 'pen') {

	  $chatbot_models = &subs::pen_model_list();
		push @{$chatbot_models}, @{&subs::cloudflare_model_list()};
		$q = &subs::db_query('select * from mailbox where timestamp < ? and contact = ? and conversation_uuid = ? order by timestamp desc LIMIT 30', $timestamp, 'pen', $settings->{'chatbot_conversation'});
		&subs::db_query('delete from mailbox where contact = ? and conversation_uuid is null', 'pen');
		$main_title = 'Pen';
	}
	elsif ($phone) {
		$phone =~ s/\D+//gi;
		$phone =~ s/^1//;
		$q = &subs::db_query('select * from mailbox where timestamp < ? and phone = ? order by timestamp desc LIMIT 30', $timestamp, $phone);
		$main_title = &subs::format_name(&subs::db_select('settings', undef, { setting => 'phone', value => $phone })->hashes->[0]->{'app'}) . ' ' . $phone;
	}
	elsif ($email) {
		$q = &subs::db_query('select * from mailbox where timestamp < ? and email = ? order by timestamp desc LIMIT 30', $timestamp, $email);
		$main_title = &subs::format_name(&subs::db_select('settings', undef, { setting => 'email', value => $email })->hashes->[0]->{'app'}) . ' ' . $email;
	}
	elsif ($contact) {
		$q = &subs::db_query('select * from mailbox where timestamp < ? and contact = ? order by timestamp desc LIMIT 30', $timestamp, $contact);
		my @cont = grep { $_->{'uuid'} eq $contact } @{$contacts};
		$main_title = &subs::format_name($cont[0]->{'name'});
	}
	else {
		$q = &subs::db_query('select * from mailbox where timestamp < ? and project = ? and account = ? and community = ? and team = ? and club = ? and person = ? order by timestamp desc LIMIT 30',
			$timestamp,
			($picker->{'projects'} || $gb::social_constructs->{'projects'}->{'def'}),
			($picker->{'accounts'} || $gb::social_constructs->{'accounts'}->{'def'}),
			($picker->{'communities'} || $gb::social_constructs->{'communities'}->{'def'}),
			($picker->{'teams'} || $gb::social_constructs->{'teams'}->{'def'}),
			($picker->{'clubs'} || $gb::social_constructs->{'clubs'}->{'def'}),
			($picker->{'people'} || $gb::social_constructs->{'people'}->{'def'}),
		);
		$main_title = &subs::format_name(($picker->{'projects'} || $gb::social_constructs->{'projects'}->{'def'}) . ' ' .
			($picker->{'accounts'} || $gb::social_constructs->{'accounts'}->{'def'}) . ' ' .
			($picker->{'communities'} || $gb::social_constructs->{'communities'}->{'def'}) . ' ' .
			($picker->{'teams'} || $gb::social_constructs->{'teams'}->{'def'}) . ' ' .
			($picker->{'clubs'} || $gb::social_constructs->{'clubs'}->{'def'}) . ' ' .
			($picker->{'people'} || $gb::social_constructs->{'people'}->{'def'}));
	}
	my $mails = $q->hashes;
	&subs::subprocessor(sub {
		foreach my $m ( @{$mails} ) {
			if ($m->{'status'} eq 'public' && $c->session('privilege') eq 'citizen') {
				&subs::db_query('update mailbox set status=?, body =? where uuid =?', 'sent', &subs::note_encrypter($c->session('suds'), $m->{'body'}, $m->{'timestamp'}), $m->{'uuid'});
			}
			else {
				$m->{'body'} = &subs::note_decrypter(&subs::suds_grabber(),$m->{'body'},$m->{'ost'});
			}
			if ($m->{'subject'}) {
				$m->{'subject'} = &subs::note_decrypter($c->session('suds'),$m->{'subject'},$m->{'ost'});
			}

			if ($m->{'phone'} && $m->{'status'} eq 'sent') {
				$m->{'manager_file'} = $me;
			}
			$log->info($m->{'body'});
			$m->{'decrypted'} = 'yes';
			my $content = $c->render_to_string(
				template => 'mail/message',
				'm' => $m,
				me => $me
			);
			&Websocket::send('tab', {  type => 'mailbox_message', selector => '.mailbox_message[uuid="' . $m->{'uuid'} . '"]', content => $content, browser_tab_id => $c->param('browser_tab_id') });
		}
	}, { name => 'mail message processor' });
	# the advertised dials, each carrying its label and comparison key so the
	# template can list a house's public face without walking the tuples itself
	my $channel_list = [];
	foreach my $ch ( @{&mail_public_channels()} ) {
		push @{$channel_list}, { %{$ch}, label => &mail_channel_label($ch), key => &mail_channel_key($ch), picker => encode_json $ch };
	}
	my $combined_data = {
		template => 'mail/mailbox',
		mail => $mails,
		window_maker => $c->param('window_maker'),
		background_colour => $bgc,
		contacts => $contacts,
		sc => ($privilege eq 'citizen' ? $gb::social_constructs : {}),
		public_channels => $channel_list,
		channel_key => $channel_key,
		channel_public => $channel_public,
		mail_contact => $c->param('mail_contact'),
		mail_phone => $phone,
		mail_email => $email,
		config => &subs::config_reader(),
		settings => $settings,
		list => $list,
		me => $me,
		incoming_data => $incoming_data,
		main_title => $main_title,
		chatbot_models => $chatbot_models
	};

	my $contents = $c->render_to_string(
		%{$combined_data}
	);

	return { contents => $contents, mail => $mails };
}

get '/manager/mail/config' => sub ($c) {
	my $uuid = $c->param('uuid');

	my $configure = eval { return decode_json &subs::setting_grabber({ app => 'mail', setting => 'mail_config' }) } || {};
	my $returner = { config => $configure->{$uuid} };
	if ($configure->{$uuid}->{'qr'}) {
		my $qr = $configure->{$uuid}->{'qr'};
		$qr = `qrencode -o - $qr`;
		$configure->{$uuid}->{'qr_image'} = 'data:image/png;base64,' . encode_base64($qr);
	}
	$returner->{'html'} = $c->render_to_string(
		template => 'mail/config',
		configure => $configure->{$uuid},
		uuid => $uuid
	);
	$c->render(json => $returner);
};

post '/manager/mail/config' => sub ($c) {
	my $uuid = $c->param('uuid');
	my $setting = $c->param('setting');
	my $value = $c->param('value');

	my $configure = eval { return decode_json &subs::setting_grabber({ app => 'mail', setting => 'mail_config' }) } || {};
	$configure->{$uuid}->{$setting} = $value;
	my $jset = encode_json $configure;

	&subs::setting_setter({ app => 'mail', setting => 'mail_config', value => $jset });
	$c->render(json => $configure);
};

post '/manager/mail/delete_conversation' => sub($c) {
	my $uuid = $c->param('uuid');
	my $conversation_uuid = $c->param('conversation_uuid');
	if ($conversation_uuid) {
		&subs::db_delete('mailbox', { conversation_uuid => $conversation_uuid });
		$c->render(json => { 'status' => 'ok' });
	} else {
		my @selection = split '---', $uuid;
		&subs::db_query('delete from mailbox where account=? and club = ? and community = ? and person = ? and project = ? and team = ?',
			$selection[0],
			$selection[1],
			$selection[2],
			$selection[3],
			$selection[4],
			$selection[5],
		);
		my $configure = eval { return decode_json &subs::setting_grabber({ app => 'mail', setting => 'mail_config' }) } || {};
		delete $configure->{$uuid};
		my $jset = encode_json $configure;
		&subs::setting_setter({ app => 'mail', setting => 'mail_config', value => $jset });
		$c->render(json => \@selection);
	}

};

get '/manager/mail/qr_generator' => sub ($c) {
	my $uuid = $c->param('uuid');
	my $returner = {};
	my $configure = eval { return decode_json &subs::setting_grabber({ app => 'mail', setting => 'mail_config' }) } || {};
	my $rand = 0;
	until ($rand > 200) {
		$rand = rand(359);
	}

	$configure->{$uuid}->{'qr'} = $uuid . ' ' . &subs::random_string_creator($rand);

	my $jset = encode_json $configure;
	&subs::setting_setter({ app => 'mail', setting => 'mail_config', value => $jset });
	if ($configure->{$uuid}->{'qr'}) {
		my $qr = $configure->{$uuid}->{'qr'};
		$qr = `qrencode -o - $qr`;
		$configure->{$uuid}->{'qr_image'} = 'data:image/png;base64,' . encode_base64($qr);
	}
	$c->render(json => $configure->{$uuid});
};

get '/mail/homepage_form' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	$c->render('text' => &mail_checker($c)->{'contents'} ,timestamp => $timestamp	);
};

get '/manager/travel' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $contents = &travel_grabber($c);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'travel', contents => $contents }, $timestamp);
	$c->render(text => $website);
};

sub travel_grabber($c) {
	my $timestamp = $c->param('timestamp');


	my $home_plate = &subs::setting_grabber({ app => 'me', setting => 'home_plate' });
	my $settings = &subs::settings_grabber({ app => 'travel' });

	my $home_plate_enabled = $settings->{'home_plate_enabled'};
	$settings->{'maps'} = eval { return decode_json $settings->{'maps'} } || [];

	my $contents = $c->render_to_string(
		template => '/travel/travel',
		home_plate => $home_plate,
		home_plate_enabled => $home_plate_enabled,
		window_maker => $c->param('window_maker'),
		timestamp => $timestamp,
		settings => $settings
	);
	return $contents;
}

# A map's home plate is its anchor on the globe: a pixel at a latitude/longitude.
# Measuring can also leave it as a named legend instead ("county mall") - the
# home_plate setting of the app it names - so fold whichever exists into the
# map's home_plate, and the client has one shape to read. The map is modified in
# place; the resolved plate is returned.
sub travel_map_home_plate {
	my ($map) = @_;
	my $home_plate = $map->{'home_plate'} || {};
	if (!($home_plate->{'latitude'} && $home_plate->{'longitude'}) && $home_plate->{'legend'}) {
		my $plate = eval { return decode_json &subs::setting_grabber({ app => &subs::unformat_name($home_plate->{'legend'}), setting => 'home_plate' }) } || {};
		if ($plate->{'latitude'} && $plate->{'longitude'}) {
			$home_plate->{'latitude'} = $plate->{'latitude'};
			$home_plate->{'longitude'} = $plate->{'longitude'};
		}
	}
	$map->{'home_plate'} = $home_plate;
	return $home_plate;
}

# The ground bounds of a measured map: the latitude/longitude of its top-left and
# bottom-right image pixels, from its home plate and scale bar - the same
# arithmetic the client engine does (mapengine.js mapBounds), here so the server
# can reason about where the maps sit and what lies between them.
sub travel_map_bounds {
	my ($map) = @_;
	my $p = $map->{'home_plate'} || {};
	my $s = $map->{'scale'} || {};
	my $first = $s->{'first'} || {};
	my $last = $s->{'last'} || {};
	my $pi = 3.14159265358979;
	my $lat0 = 0 + ($p->{'latitude'} || 0);
	my $lon0 = 0 + ($p->{'longitude'} || 0);
	my $w = 0 + ($p->{'width'} || 0);
	my $h = 0 + ($p->{'height'} || 0);
	my $legend = 0 + ($s->{'legend'} || 0);
	return undef unless defined $p->{'latitude'} && defined $p->{'longitude'} && $w > 0 && $h > 0 && $legend > 0;
	# the scale bar was recorded in its own pixel space; bring it into the home
	# plate's before measuring (they usually match, but not always)
	my $sdx = (0 + ($s->{'width'} || 0)) > 0 ? $w / (0 + $s->{'width'}) : 1;
	my $sdy = (0 + ($s->{'height'} || 0)) > 0 ? $h / (0 + $s->{'height'}) : 1;
	my $dx = ((0 + ($last->{'x'} || 0)) - (0 + ($first->{'x'} || 0))) * $sdx;
	my $dy = ((0 + ($last->{'y'} || 0)) - (0 + ($first->{'y'} || 0))) * $sdy;
	my $bar = sqrt(($dx * $dx) + ($dy * $dy));
	return undef unless $bar > 0;
	my $ppm = $bar / $legend;
	my $mpd = 6372800 * $pi / 180;
	my $mpd_lon = $mpd * cos($lat0 * $pi / 180);
	my $at = sub {
		my ($px, $py) = @_;
		return {
			lat => $lat0 + ((($p->{'y'} || 0) - $py) / $ppm) / $mpd,
			lon => $lon0 + (($px - ($p->{'x'} || 0)) / $ppm) / $mpd_lon
		};
	};
	return { nw => $at->(0, 0), se => $at->($w, $h) };
}

# The ground gap between two placed maps, when one axis overlaps and the other is
# apart: the rectangle between their facing edges, the side each map sits on, and
# the gap's length in metres. A diagonal pair (apart on both axes) returns nothing
# in this pass.
sub travel_gap_between {
	my ($a, $b) = @_;
	my $pi = 3.14159265358979;
	my $mpd = 6372800 * $pi / 180;
	my ($alat0, $alat1) = ($a->{'bounds'}->{'se'}->{'lat'}, $a->{'bounds'}->{'nw'}->{'lat'});
	my ($alon0, $alon1) = ($a->{'bounds'}->{'nw'}->{'lon'}, $a->{'bounds'}->{'se'}->{'lon'});
	my ($blat0, $blat1) = ($b->{'bounds'}->{'se'}->{'lat'}, $b->{'bounds'}->{'nw'}->{'lat'});
	my ($blon0, $blon1) = ($b->{'bounds'}->{'nw'}->{'lon'}, $b->{'bounds'}->{'se'}->{'lon'});
	my $lat0 = $alat0 > $blat0 ? $alat0 : $blat0;
	my $lat1 = $alat1 < $blat1 ? $alat1 : $blat1;
	my $lon0 = $alon0 > $blon0 ? $alon0 : $blon0;
	my $lon1 = $alon1 < $blon1 ? $alon1 : $blon1;
	my $mid_lat = ($lat0 + $lat1) / 2;
	# east-west: the latitudes overlap, the longitudes are apart
	if ($lat1 > $lat0 && $alon1 < $blon0) {
		return { axis => 'x', a => $a, b => $b, a_side => 'East', b_side => 'West', minLon => $alon1, maxLon => $blon0, minLat => $lat0, maxLat => $lat1, span => ($blon0 - $alon1) * $mpd * cos($mid_lat * $pi / 180) };
	}
	if ($lat1 > $lat0 && $blon1 < $alon0) {
		return { axis => 'x', a => $b, b => $a, a_side => 'East', b_side => 'West', minLon => $blon1, maxLon => $alon0, minLat => $lat0, maxLat => $lat1, span => ($alon0 - $blon1) * $mpd * cos($mid_lat * $pi / 180) };
	}
	# north-south: the longitudes overlap, the latitudes are apart
	if ($lon1 > $lon0 && $alat1 < $blat0) {
		return { axis => 'y', a => $a, b => $b, a_side => 'North', b_side => 'South', minLon => $lon0, maxLon => $lon1, minLat => $alat1, maxLat => $blat0, span => ($blat0 - $alat1) * $mpd };
	}
	if ($lon1 > $lon0 && $blat1 < $alat0) {
		return { axis => 'y', a => $b, b => $a, a_side => 'North', b_side => 'South', minLon => $lon0, maxLon => $lon1, minLat => $blat1, maxLat => $alat0, span => ($alat0 - $blat1) * $mpd };
	}
	return undef;
}

# A ground rectangle's area in square metres (the same equirectangular reading the
# bounds themselves are built with), used to prefer substantial maps when two
# candidate gaps are otherwise as long as each other.
sub travel_bounds_area {
	my ($bounds) = @_;
	my $pi = 3.14159265358979;
	my $mpd = 6372800 * $pi / 180;
	my $lat = ($bounds->{'nw'}->{'lat'} + $bounds->{'se'}->{'lat'}) / 2;
	my $x = ($bounds->{'se'}->{'lon'} - $bounds->{'nw'}->{'lon'}) * $mpd * cos($lat * $pi / 180);
	my $y = ($bounds->{'nw'}->{'lat'} - $bounds->{'se'}->{'lat'}) * $mpd;
	return $x * $y;
}

# The pair of placed maps with the largest gap between them (when a map is named,
# only the pairs it belongs to). Gaps within a whisker of the longest prefer the
# pair with the more substantial maps, so a sliver of a tiny tucked-in map does
# not name the guess when a real map faces the same corridor.
sub travel_widest_gap {
	my ($placed, $only) = @_;
	my @gaps;
	for (my $i = 0; $i < scalar @{$placed}; $i++) {
		for (my $j = $i + 1; $j < scalar @{$placed}; $j++) {
			next if $only && $placed->[$i]->{'uuid'} ne $only && $placed->[$j]->{'uuid'} ne $only;
			my $gap = &travel_gap_between($placed->[$i], $placed->[$j]);
			push @gaps, $gap if $gap;
		}
	}
	return undef unless @gaps;
	my $longest = 0;
	foreach my $gap ( @gaps ) { $longest = $gap->{'span'} if $gap->{'span'} > $longest; }
	my $best;
	foreach my $gap ( @gaps ) {
		next if $gap->{'span'} < $longest * 0.95;
		my $small = &travel_bounds_area($gap->{'a'}->{'bounds'});
		my $other = &travel_bounds_area($gap->{'b'}->{'bounds'});
		$small = $other if $other < $small;
		$gap->{'min_area'} = $small;
		$best = $gap if (!$best || $small > $best->{'min_area'});
	}
	return $best;
}

# The two facing edges of a gap, read by the Vision model into a paragraph the
# image model can draw from. Undef when no vision model is set or the read fails -
# the guess then rests on the map names alone.
sub travel_guess_describe_edges {
	my ($c, $a, $b, $gap_km) = @_;
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'visual_assistant' }) || &subs::setting_grabber({ app => '__president', setting => 'visual_assistant' });
	return undef unless $model;
	my @images;
	foreach my $side ( [ $a, $a->{'side'} ], [ $b, $b->{'side'} ] ) {
		my $map = $side->[0]->{'map'};
		my ($destination,$asset) = &subs::file_device_renamer({ file => $map->{'f'}, app => $map->{'app'}, type => $map->{'type'} });
		my $path = &subs::home($destination . $asset);
		next unless -e $path;
		my $bytes = &sealed_file_bytes($c->session('suds'), $path);
		next unless $bytes && length $bytes;
		my $tmp = '/tmp/jawn_guess_' . &subs::random_string_creator(8) . '.png';
		write_file($tmp, $bytes);
		my $strip = '/tmp/jawn_guess_' . &subs::random_string_creator(8) . '_edge.png';
		`magick "$tmp" -gravity $side->[1] -crop 20%x100%+0+0 +repage -resize '512x512>' "$strip" 2>/dev/null`;
		unlink $tmp;
		if (-e $strip) { push @images, MIME::Base64::encode_base64(read_file($strip), ''); unlink $strip; }
	}
	return undef unless scalar @images == 2;
	my $ask = 'The first image is the edge of a map of ' . &subs::format_name($a->{'name'}) . ', the second is the facing edge of a map of ' . &subs::format_name($b->{'name'}) . ', and about ' . $gap_km . ' km of ground lies between them. In one paragraph (no preamble, no lists), describe what most likely fills that ground, as a prompt for an image generator: terrain, land use (fields, forest, towns, industry), roads, water, season and the look of the imagery. Describe the ground between these two places, not somewhere else.';
	my ($text) = &subs::ai_chat($model, [ { role => 'system', content => 'You describe real places for a satellite-imagery image generator.' }, { role => 'user', content => $ask, images => \@images } ]);
	return $text;
}

# The measured maps, normalised for the client engine: a file URL the browser can
# open plus the two things that place the picture on the globe - the home_plate (a
# pixel at a latitude/longitude) and the scale bar (metres between two pixels).
# Shared by the travel viewer and the continent background. A map that cannot be
# placed (no plate, still ungeoreferenced) is left out rather than sent to be
# silently skipped.
sub travel_atlas_maps {
	my $maps = shift || [];
	my $out = [];
	foreach my $map ( @{$maps} ) {
		next unless $map->{'home_plate'} && $map->{'scale'};
		my $home_plate = &travel_map_home_plate($map);
		next unless $home_plate->{'latitude'} && $home_plate->{'longitude'};
		my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $map->{'f'}, app => $map->{'app'}, type => $map->{'type'} });
		my $f = $destination . $asset;
		my $file = '/file_open?timestamp=' . ($map->{'server_time'} || 0) . '&file=' . $f . '&app=' . ($map->{'app'} || '');
		# a guessed map has no appointment sealing its picture, so travel serves it
		# itself (session-guarded) rather than through /file_open
		$file = '/manager/travel/guess_image?uuid=' . $map->{'uuid'} if $map->{'guessed'};
		push @{$out}, {
			name => $map->{'name'} || $map->{'app'} || $map->{'uuid'},
			uuid => $map->{'uuid'},
			app => $map->{'app'},
			file => $file,
			guessed => ($map->{'guessed'} ? 1 : 0),
			guess_for => $map->{'guess_for'},
			home_plate => $home_plate,
			scale => $map->{'scale'},
			rotate => ($map->{'rotate'} || 0)
		};
	}
	return $out;
}

# The machine's current position - the single row several writers (the headless
# navigator, the browser, the tunnels, the reconnector) keep rewriting with type
# 'temporary'. Returns undef when none has been recorded.
sub travel_here_position {
	my $row = &subs::db_query('select * from continent where type = ? and latitude is not null order by server_time desc limit 1', 'temporary')->hashes->[0];
	return ($row && $row->{'latitude'}) ? { latitude => $row->{'latitude'} + 0, longitude => $row->{'longitude'} + 0, label => 'You are here' } : undef;
}

# Every place the continent has a fix for in a time range (or all of them), the
# same places the travel viewer shows. Repeated identical fixes collapse to one
# dot, so a walk reads as its points rather than a stack of samples.
sub travel_atlas_points {
	my ($start,$end) = @_;
	my $sql = 'select app, latitude, longitude, timestamp from continent where latitude is not null and (type is null or type != ?)';
	my @bind = ('temporary');
	if (defined $start && length $start && defined $end && length $end) {
		$sql .= ' and timestamp >= ? and timestamp <= ?';
		push @bind, $start, $end;
	}
	$sql .= ' order by timestamp desc';
	my $rows = &subs::db_query($sql, @bind)->hashes;
	my $points = [];
	my $seen = {};
	my %set_cache;
	foreach my $con ( @{$rows} ) {
		last if scalar @{$points} >= 1500;
		next if !$con->{'latitude'} || $con->{'latitude'} eq '';
		my $app = $con->{'app'};
		next if !$app;
		my $key = $app . '|' . $con->{'latitude'} . '|' . $con->{'longitude'};
		next if $seen->{$key}++;
		my $set = $set_cache{$app} ||= &subs::settings_grabber({ app => $app });
		next if $set->{'visible'} ne 'checked'; # the same places the travel viewer shows
		push @{$points}, {
			latitude => $con->{'latitude'} + 0,
			longitude => $con->{'longitude'} + 0,
			name => $set->{'name'} || $app,
			colour => $set->{'colour'}
		};
	}
	return $points;
}

# The appointments the view's time range holds: every app with a row whose span
# touches [start,end] (a running appointment reaches back past the window), each
# at its latest recorded fix, so a tap on the map can open its appointment
# window. The same visibility rule as travel_atlas_points applies - a thing
# marked not-visible is not drawn.
sub travel_atlas_appointments {
	my ($start,$end) = @_;
	return [] unless defined $start && length $start && defined $end && length $end;
	my $rows = &subs::db_raw(
		'select distinct app from appointments where app is not null and ((timestamp >= ? and timestamp <= ?) or (stop_timestamp >= ? and stop_timestamp <= ?) or (stop_timestamp is null and type in (?,?) and timestamp > 0 and timestamp <= ?))',
		$start, $end, $start, $end, 'start', 'record', $end);
	my @apps = map { $_->{'app'} } @{$rows};
	return [] unless @apps;
	my $sql = 'select app, latitude, longitude, timestamp from continent where latitude is not null and (type is null or type != ?) and app in (' . join(',', map { '?' } @apps) . ') and timestamp <= ? order by timestamp desc';
	my $fixes = &subs::db_raw($sql, 'temporary', @apps, $end);
	my $out = [];
	my $seen = {};
	my %set_cache;
	foreach my $fix ( @{$fixes} ) {
		next if $seen->{$fix->{'app'}}++;
		next if !$fix->{'latitude'} || $fix->{'latitude'} eq '';
		my $set = $set_cache{$fix->{'app'}} ||= &subs::settings_grabber({ app => $fix->{'app'} });
		next if $set->{'visible'} ne 'checked';
		push @{$out}, {
			app => $fix->{'app'},
			name => $set->{'name'} || $fix->{'app'},
			colour => $set->{'colour'},
			latitude => $fix->{'latitude'} + 0,
			longitude => $fix->{'longitude'} + 0
		};
	}
	return $out;
}

# Every home plate the machine knows, for the map's place markers: the plates are
# the fixed points a walk comes home to, and the same spot can hold several of
# them (one per device, or a place and the thing beside it), so the client groups
# them by where they sit.
sub travel_atlas_home_plates {
	my $rows = &subs::db_select('settings', undef, { setting => 'home_plate' })->hashes;
	my $out = [];
	my %seen;
	foreach my $row ( @{$rows} ) {
		my $hp = eval { return decode_json $row->{'value'} } || {};
		next unless $hp->{'latitude'} && $hp->{'longitude'};
		my $key = $row->{'app'} . '|' . $hp->{'latitude'} . '|' . $hp->{'longitude'};
		next if $seen{$key}++;
		my $set = &subs::settings_grabber({ app => $row->{'app'} });
		push @{$out}, {
			app => $row->{'app'},
			name => $set->{'name'} || &subs::format_name($row->{'app'}),
			colour => $set->{'colour'},
			latitude => $hp->{'latitude'} + 0,
			longitude => $hp->{'longitude'} + 0
		};
	}
	return $out;
}

get '/manager/travel/continent' => sub($c) {
	my $settings = &subs::settings_grabber({ app => 'travel' });
	my $maps = &travel_atlas_maps(eval { return decode_json $settings->{'maps'} } || []);
	my $points = &travel_atlas_points($c->param('start'), $c->param('end'));
	my $appointments = &travel_atlas_appointments($c->param('start'), $c->param('end'));
	my $home_plates = &travel_atlas_home_plates();
	my $here = &travel_here_position();
	$c->render(json => {
		maps => $maps,
		points => $points,
		appointments => $appointments,
		home_plates => $home_plates,
		here => $here,
		provider => $settings->{'map_provider'} || 'none',
		custom_url => $settings->{'map_custom_url'} || ''
	});
};

# Guess what lies between two measured maps: the Plat Image-generation model
# draws the gap, prompted with the maps' names and - when a Vision model is set -
# by a description of the two facing edges it reads first. The picture is filed
# as a travel map georeferenced to exactly the gap, dashed and named 'guess: ...'
# so it never passes for a measured map. A second guess for the same pair
# replaces the first, picture and all.
post '/manager/travel/guess_gap' => sub($c) {
	my $chosen = $c->param('map');
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my @placed;
	foreach my $map ( @{$maps} ) {
		&travel_map_home_plate($map);
		my $bounds = &travel_map_bounds($map);
		next unless $bounds;
		push @placed, { uuid => $map->{'uuid'}, name => ($map->{'name'} || $map->{'uuid'}), map => $map, bounds => $bounds };
	}
	unless (scalar @placed >= 2) { $c->render(json => { error => 'there are not yet two placed maps to bridge' }); return; }

	my $gap = &travel_widest_gap(\@placed, $chosen);
	unless ($gap) { $c->render(json => { error => 'no gap was found between the placed maps' }); return; }
	my ($a, $b) = ( { map => $gap->{'a'}->{'map'}, name => $gap->{'a'}->{'name'}, uuid => $gap->{'a'}->{'uuid'}, side => $gap->{'a_side'} },
		{ map => $gap->{'b'}->{'map'}, name => $gap->{'b'}->{'name'}, uuid => $gap->{'b'}->{'uuid'}, side => $gap->{'b_side'} } );
	my $a_name = &subs::format_name($a->{'name'});
	my $b_name = &subs::format_name($b->{'name'});
	my $gap_km = sprintf('%.1f', $gap->{'span'} / 1000);

	my $pi = 3.14159265358979;
	my $mpd = 6372800 * $pi / 180;
	my $min_lat = $gap->{'minLat'};
	my $max_lat = $gap->{'maxLat'};
	my $min_lon = $gap->{'minLon'};
	my $max_lon = $gap->{'maxLon'};
	my $mid_lat = ($min_lat + $max_lat) / 2;
	my $mpd_lon = $mpd * cos($mid_lat * $pi / 180);
	# never wider than four to one, so the model has a canvas it can draw on
	my $lon_metres = ($max_lon - $min_lon) * $mpd_lon;
	my $lat_metres = ($max_lat - $min_lat) * $mpd;
	# the canvas: the long side 768, the short side proportional but never under 256
	# (the image model refuses less) - and the ground box then matches the canvas
	# exactly, so the georeference never has to stretch the picture
	my ($px_lon, $px_lat);
	if (($gap->{'axis'} || '') eq 'x') {
		$px_lon = 768;
		$px_lat = int(((768 * $lat_metres / $lon_metres) / 64) + 0.5) * 64;
		$px_lat = 256 if $px_lat < 256;
		$px_lat = 768 if $px_lat > 768;
		my $want_lat = $lon_metres * $px_lat / 768;
		my $extra = ($want_lat - $lat_metres) / 2 / $mpd;
		$min_lat -= $extra; $max_lat += $extra; $lat_metres = $want_lat;
	}
	else {
		$px_lat = 768;
		$px_lon = int(((768 * $lon_metres / $lat_metres) / 64) + 0.5) * 64;
		$px_lon = 256 if $px_lon < 256;
		$px_lon = 768 if $px_lon > 768;
		my $want_lon = $lat_metres * $px_lon / 768;
		my $extra = ($want_lon - $lon_metres) / 2 / $mpd_lon;
		$min_lon -= $extra; $max_lon += $extra; $lon_metres = $want_lon;
	}
	# tuck a little under each neighbouring map, so no seam of bare canvas shows
	my $pad_lon = ($max_lon - $min_lon) * 0.04;
	my $pad_lat = ($max_lat - $min_lat) * 0.04;
	$min_lon -= $pad_lon; $max_lon += $pad_lon;
	$min_lat -= $pad_lat; $max_lat += $pad_lat;
	$lon_metres += 2 * $pad_lon * $mpd_lon;
	$lat_metres += 2 * $pad_lat * $mpd;

	# the vision read of the two facing edges, when one is set - the drawn gap is
	# meant to sit between them in the same imagery style
	my $described = &travel_guess_describe_edges($c, $a, $b, $gap_km);
	my $prompt = 'A seamless top-down aerial satellite photograph of the open ground between ' . $a_name . ' and ' . $b_name . '.';
	$prompt .= ' ' . $described if $described;
	$prompt .= ' One continuous map tile of the countryside: no borders, no labels, no text, no icons, no arrows.';

	my ($bytes, $mime, $err) = &subs::ai_text_to_image({
		prompt => $prompt,
		negative_prompt => 'text, labels, letters, watermark, border, frame, user interface, legend',
		width => $px_lon,
		height => $px_lat
	});
	unless ($bytes) { $c->render(json => { error => $err || 'the image model returned nothing' }); return; }

	# where it is filed: the travel folder, the one the atlas reader resolves to
	my $photo = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $device }) || 'Pictures';
	my $folder = &subs::home($photo) . '/travel';
	`mkdir -p "$folder"`;
	my $guess_uuid = &subs::random_string_creator(15);
	my $file_path = $folder . '/guess_' . $guess_uuid . '.png';
	write_file($file_path, $bytes);

	my ($w, $h) = (0, 0);
	open(my $identify, '-|', 'magick', 'identify', '-format', '%w %h', $file_path);
	if ($identify) { my $line = <$identify>; close $identify; ($w, $h) = split ' ', ($line || ''); }
	($w, $h) = ($px_lon, $px_lat) unless $w && $h;

	my $centre_lat = ($min_lat + $max_lat) / 2;
	my $centre_lon = ($min_lon + $max_lon) / 2;
	my $bar_metres = int(($lon_metres / 4) + 0.5);
	$bar_metres = 1 if $bar_metres < 1;
	my $pair = join '|', sort ($a->{'uuid'}, $b->{'uuid'});
	my $entry = {
		uuid => $guess_uuid,
		app => 'travel',
		type => 'image',
		function => 'map',
		name => 'guess: ' . $a_name . ' to ' . $b_name,
		'f' => $file_path,
		guessed => 1,
		guess_for => $pair,
		guess_of => [ $a->{'uuid'}, $b->{'uuid'} ],
		guess_prompt => $prompt,
		guessed_by => &subs::setting_grabber({ app => 'mail', setting => 'text_to_image_assistant' }),
		server_time => &subs::rightNow(),
		home_plate => {
			x => $w / 2, y => $h / 2, width => $w, height => $h,
			latitude => $centre_lat, longitude => $centre_lon,
			legend => 'guessed', formatted_legend => 'guessed'
		},
		scale => {
			first => { x => $w * 0.1, y => $h - 12 },
			last => { x => ($w * 0.1) + ($w / 4), y => $h - 12 },
			width => $w, height => $h,
			legend => $bar_metres, formatted_legend => $bar_metres . ' m'
		},
		rotate => 0
	};
	# a second guess for the same pair replaces the first, picture and all
	foreach my $old ( @{$maps} ) {
		next unless $old->{'guessed'} && ($old->{'guess_for'} || '') eq $pair;
		unlink $old->{'f'} if $old->{'f'} && $old->{'f'} =~ m{/travel/guess_[^/]+\.png$};
	}
	@{$maps} = grep { !($_->{'guessed'} && ($_->{'guess_for'} || '') eq $pair) } @{$maps};
	push @{$maps}, $entry;
	&subs::setting_setter({ app => 'travel', setting => 'maps', value => encode_json $maps });
	$c->render(json => { uuid => $guess_uuid, name => $entry->{'name'}, from => $a_name, to => $b_name, prompt => $prompt, width => $w, height => $h });
};

# The picture behind a guessed map (session-guarded, like every manager route).
get '/manager/travel/guess_image' => sub($c) {
	my $uuid = $c->param('uuid');
	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my ($map) = grep { $_->{'uuid'} eq $uuid && $_->{'guessed'} } @{$maps};
	unless ($map && $map->{'f'} && -e $map->{'f'}) { $c->rendered(404); return; }
	my $data = read_file($map->{'f'});
	$c->res->headers->content_type('image/png');
	$c->res->headers->cache_control('private, max-age=60');
	$c->render(data => $data);
};

get '/manager/travel/viewer' => sub($c) {
	if ($c->param('settings')) {
		my $set = eval { return decode_json $c->param('settings') } || {};
		foreach my $s ( keys %{$set} ) {
			if ( $set->{$s} ) {
				&subs::setting_setter({ app => 'travel', setting => $s, value => $set->{$s} });
			}
			else {
				&subs::setting_deleter({ app => 'travel', setting => $s });
			}
		}
	}

	my $settings = &subs::settings_grabber({ app => 'travel' });
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $time_scope = $c->param('time_scope') ? $c->param('time_scope') : '5minute';
	my $t = &subs::time_span($time_scope, $timestamp); #timestamp at beginning
	my $t1 = ($timestamp - $t);
	my $t2 = ($t1 + $timestamp);
	if ($settings->{'start_time'}) {
		$t = $settings->{'start_time'};
	}
	if ($settings->{'end_time'}) {
		$t2 = $settings->{'end_time'};
	}

	my $map = $c->param('map');

	my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
	my ($main_map,$home_bases);
	@{$main_map} = grep { $_->{'uuid'} eq $map } @{$maps};

	my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $main_map->[0]->{'f'}, app => $main_map->[0]->{'app'}, type => $main_map->[0]->{'type'} });
	$main_map = $main_map->[0];
	$main_map->{'f'} = $destination . $asset;
	&travel_map_home_plate($main_map);

	$main_map->{'original_scale'} = $main_map->{'scale'}->{'last'}->{'x'} - $main_map->{'scale'}->{'first'}->{'x'};

	$main_map->{'ppm'} = $main_map->{'original_scale'} / $main_map->{'scale'}->{'legend'};
	$main_map->{'mpp'} = $main_map->{'scale'}->{'legend'} / $main_map->{'original_scale'};
	my $proxies = {
		current_map => $main_map,
		near => [],
		far => [],
		here => {},
		scope => $time_scope,
		start_time => $t,
		end_time => $t2
	};
	# every measured map for the pan-able engine, and the machine's current
	# position (the 'temporary' row) so the view opens on it when there is one
	$proxies->{'all_maps'} = &travel_atlas_maps($maps);
	$proxies->{'position'} = &travel_here_position();
	my $locations = [];
	if ($settings->{'home_plate_enabled'} eq 'enabled') {
		my $home_plates = &subs::db_select('settings', undef, { setting => 'home_plate' })->hashes;

		foreach my $hp ( @{$home_plates} ) {
			my $ho = eval { return decode_json $hp->{'value'} } || {};
			$ho->{'app'} = $hp->{'app'};
			push @{$locations}, $ho;
		}
	}
	else {
		my $q;
		if ($settings->{'search'}) {
			$q = &subs::db_query('select * from continent where timestamp >= ? and timestamp <= ? and app like ?', $t, $t2, '%' . &subs::unformat_name($settings->{'search'}));
		} else {
			$q = &subs::db_query('select * from continent where timestamp >= ? and timestamp <= ?', $t, $t2);
		}
		$locations = $q->hashes;
	}

  sub NESW { deg2rad($_[0]), deg2rad(90 - $_[1]) }
	&subs::setting_setter({ app => 'travel', setting => 'time_scope', value => $time_scope });

	my $universal_settings = {};
	$main_map->{'home_plate'}->{'app'} = $main_map->{'home_plate'}->{'legend'};
	my @home_plate = NESW($main_map->{'home_plate'}->{'longitude'}, $main_map->{'home_plate'}->{'latitude'});

	foreach my $sl (@{$locations}) {
		$universal_settings->{$sl->{'app'}} = &subs::settings_grabber({ app => $sl->{'app'} }) unless $universal_settings->{$sl->{'app'}};
		$sl->{'settings'} = $universal_settings->{$sl->{'app'}};
		next if $sl->{'settings'}->{'visible'} ne 'checked';
		my $radius = 6372.8;
		my @visitor = NESW($sl->{'longitude'}, $sl->{'latitude'});
		$sl->{'rad'} = clone \@visitor;
		$sl->{'rad'}->[2] = 2;
		my $distance = great_circle_distance(@home_plate, @visitor, $radius);
		my $metres = $distance * 1000;
		my $direction = great_circle_direction(@home_plate, @visitor);

		my @destination = great_circle_destination(@home_plate,$distance,$direction);

		$sl->{'direction'} = rad2deg($direction);

		$sl->{'destination'} = \@destination;
		$sl->{'distance'} = sprintf("%.2f", $metres);
		$sl->{'home_plate'} = $main_map->{'home_plate'};




		my ($x,$y);
		$sl->{'map_coordinates'} = {
			'x' => $x,
			'y' => $y
		};

		push @{$proxies->{'near'}}, $sl;
	}

	push @{$proxies->{'near'}}, $main_map->{'home_plate'};
	$proxies->{'here'} = $main_map->{'home_plate'};

	$proxies->{'html'} = $c->render_to_string(
		template => 'travel/proxy',
		proxies => $proxies,
		start_time => $t,
		end_time => $t2,

	);
	$proxies->{'settings'} = $settings;
	$c->render(json => $proxies);
};


get '/manager/handbook/:chapter' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $chapter = $c->stash('chapter') || 'handbook';
	my $type = $c->param('type');
	my $windows = eval { return decode_json $c->param('windows') } || {};

	my $settings = &subs::settings_grabber({ app => 'handbook' });
	$settings->{'diagrams'} = eval { return decode_json $settings->{'diagrams'} } || [];
	my $pseudonyms = &pseudonym_maker('viewer', '');
	my $page = $c->param('page') || 'i';
	my $template = 'handbook/handbook';
	my $contents = $c->render_to_string(
		template => $template,
		layout => 'handbook',
		page => $page,
		chapter => $chapter,
		window_maker => $c->param('window_maker'),
		windows => $windows,
		type => $type,
		pseudonyms => $pseudonyms
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'handbook', contents => $contents }, $timestamp);
	$c->render(text => $website);
};

# The Help app: a window into the topic registry (help.pl). /manager/help wraps
# the contents in a window like every other app; /manager/help/body returns just
# the contents, so a topic click or a search swaps the pane in place without
# rebuilding (and re-raising) the whole window.
get '/manager/help' => sub($c) {
	my $timestamp = $c->param('timestamp');
	# the model list the guide's dropdown is built from — the same agents the
	# mailbox's Pen offers, so the choice is made in one place
	my $models = &subs::pen_model_list();
	push @{$models}, @{ &subs::cloudflare_model_list() };
	my $selected_model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	my $contents = $c->render_to_string(
		template => 'apps/help',
		topic => $c->param('topic'),
		search => $c->param('search'),
		models => $models,
		selected_model => $selected_model
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'help', contents => $contents }, $timestamp);
	$c->render(text => $website);
};

get '/manager/help/body' => sub($c) {
	my $html = $c->render_to_string(
		template => 'apps/help',
		topic => $c->param('topic'),
		search => $c->param('search'),
		models => undef,
		selected_model => ''
	);
	$c->render(text => $html);
};

# The Help agent: the topic's own entry, plus what the reader was looking at,
# becomes the system prompt; the question is the turn. The answer is read whole
# through the same helper the evaluation uses, so there is one model wire.
post '/manager/help/ask' => sub($c) {
	my $topic = $c->param('topic');
	my $question = $c->param('question') || 'Walk me through this step by step.';
	my $model = $c->param('model');
	my $context = eval { decode_json $c->param('context') } || {};
	if (!$model) {
		$c->render(json => { error => 'No model is selected for the guide.' });
		return;
	}
	my $t = $topic ? &help::get($topic) : undef;
	my $system = "You are the built-in guide inside JawnOS, a self-hosted personal desktop environment. "
		. "You are helping the person who uses it. Be warm, concrete and brief. When they ask how to do something, "
		. "answer with numbered, click-by-click steps, naming the buttons and panels as they appear. "
		. "Use only the material given below; never invent a feature that is not described. "
		. "Never repeat, guess or invent the person's private data (amounts, names, addresses) - speak about how to "
		. "do the thing, not about their figures. If you are unsure, say what to look for rather than guessing. "
		. "If a 'CURRENT UI' inventory is given below, treat it as the truth about what is on screen and prefer it over the prose where they disagree.\n\n";
	$system .= 'The reader opened help for: ' . ($t ? $t->{'title'} : 'the Help index') . ".\n";
	$system .= &help::briefing($topic) . "\n" if $topic;
	# the generated inventory is current even when the prose is not; the guide is
	# told to prefer it, so a tidied-up UI still gets accurate directions
	$system .= &help::inventory($topic) . "\n" if $topic;
	if ($context->{'title'}) {
		$system .= 'They are looking at the window \'' . $context->{'title'} . '\'';
		$system .= ' (view: ' . $context->{'view'} . ')' if $context->{'view'};
		$system .= ' (appointment: ' . $context->{'appointment'} . ')' if $context->{'appointment'};
		$system .= ".\n";
	}
	$system .= "\nAnswer in plain text. Keep it under about 180 words unless they ask for more.";
	my ($text, $err) = &subs::evaluation_model_call($model, $system, $question);
	if ($err || !$text) {
		$c->render(json => { error => $err || 'the guide returned nothing readable' });
		return;
	}
	$c->render(json => { answer => $text });
};

# Speech in from the browser: the Guide's mic button records a clip and posts the
# raw bytes here, and the same whisper pipeline the watch uses turns it into text
# for the question box. The clip is short, so the call is bounded; '' on failure.
post '/manager/help/listen' => sub($c) {
	my $raw = $c->req->body;
	$raw = $raw->slurp if ref $raw;
	unless (defined $raw && length $raw) {
		$c->render(json => { error => 'I did not catch any audio.' });
		return;
	}
	my $text = &subs::whisper_transcribe($raw);
	if (!length $text) {
		$c->render(json => { error => 'I could not make out any words.' });
		return;
	}
	$c->render(json => { text => $text });
};

# The verdict on a guide answer - the person's "was that good?" signal. Kept in
# one setting as a bounded ring so a machine can read the recent run back without
# a table of its own.
post '/manager/help/feedback' => sub($c) {
	my $rows = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'guide_feedback' }) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	push @{$rows}, {
		ts => &subs::rightNow(),
		topic => substr($c->param('topic') || '', 0, 200),
		question => substr($c->param('question') || '', 0, 500),
		answer => substr($c->param('answer') || '', 0, 1000),
		good => ($c->param('good') ? 1 : 0),
		device => &subs::device_setter()
	};
	splice @{$rows}, 0, scalar(@{$rows}) - 200 if scalar @{$rows} > 200;
	&subs::setting_setter({ app => '__president', setting => 'guide_feedback', value => encode_json $rows });
	$c->render(json => { ok => 1 });
};

# One turn of the acting guide: the model picks the next action, the browser runs
# it. The vocabulary is closed - anything the model returns outside it becomes a
# plain reply, so a model can never reach past the client's fixed verbs.
post '/manager/help/act' => sub($c) {
	my $model = $c->param('model');
	my $topic = $c->param('topic');
	# Mojo hands params back as character strings, but decode_json wants UTF-8
	# bytes: a single non-ASCII character (an em dash in the guide's own wording,
	# say) would make the decode fail, leaving an empty thread for every turn
	# after the first. Encode back to bytes before decoding.
	my $context_json = $c->param('context') // '';
	utf8::encode($context_json) if utf8::is_utf8($context_json);
	my $context = eval { decode_json $context_json } || {};
	my $transcript_json = $c->param('transcript') // '';
	utf8::encode($transcript_json) if utf8::is_utf8($transcript_json);
	my $transcript = eval { decode_json $transcript_json } || [];
	if (!$model) {
		$c->render(json => { error => 'No model is selected for the guide.' });
		return;
	}
	my $t = $topic ? &help::get($topic) : undef;
	my $system = &help::actions_prompt() . "\n\n";
	# the guide is given the wall clock so it can turn "last year", "yesterday" and
	# "next Friday" into the absolute dates where_when and create need
	$system .= 'Right now it is ' . localtime(&subs::rightNow() / 1000)->strftime('%A, %B %d %Y, %I:%M%P') . ".\n";
	$system .= 'The reader opened help for: ' . ($t ? $t->{'title'} : 'the Help index') . ".\n";
	$system .= &help::briefing($topic) . "\n" if $topic;
	$system .= &help::inventory($topic) . "\n" if $topic;
	if ($context->{'title'}) {
		$system .= 'They are looking at the window \'' . $context->{'title'} . '\''
			. ($context->{'view'} ? ' (view: ' . $context->{'view'} . ')' : '')
			. ($context->{'appointment'} ? ' (appointment: ' . $context->{'appointment'} . ')' : '') . ".\n";
	}
	my @lines;
	foreach my $m ( @{$transcript} ) {
		my $role = $m->{'role'} || 'user';
		# the guide's own earlier words are shown to the person but left out here:
		# served back as "ASSISTANT:" turns they flip the model into chat mode and
		# it greets instead of acting. Only what the person said and what the
		# actions reported carry the thread.
		next if $role eq 'assistant';
		my $label = $role eq 'tool' ? 'OBSERVATION' : 'USER';
		push @lines, $label . ': ' . ($m->{'content'} || '');
	}
	push @lines, '', 'Reply with the single next JSON action.';
	my ($text, $err) = &subs::evaluation_model_call($model, $system, join("\n", @lines));
	if ($err || !$text) {
		$c->render(json => { error => $err || 'the guide returned nothing readable' });
		return;
	}
	my $action = eval { decode_json $text };
	unless ($action && $action->{'action'}) {
		if ($text =~ /(\{.*\})/s) { $action = eval { decode_json $1 }; }
	}
	# the allow-list is the same registry the prompt is built from, plus the
	# runtime (learned) verbs, so the guide may pick either
	my $allowed = &help::live_verb_names();
	if ($action && $action->{'action'} && $allowed->{ $action->{'action'} }) {
		$c->render(json => { action => $action, raw => $text });
	}
	else {
		$c->render(json => { action => { action => 'say', text => $text } });
	}
};

# What the guide's find action sees: appointments whose app, file or notes match,
# summarised as the apps involved and a few matching file names.
get '/manager/help/find' => sub($c) {
	my $q = $c->param('q') // '';
	if (!length $q) {
		$c->render(json => { query => $q, count => 0, apps => [], files => [] });
		return;
	}
	my $like = '%' . join('%', split /\s+/, $q) . '%';
	my $rows = &subs::db_query('select app, uuid, file, notes from appointments where (app like ? or file like ? or notes like ?) limit 80', $like, $like, $like)->hashes;
	my (%apps, %files);
	my $visible_count = 0;
	my $fpat = join('.*', map { quotemeta } split /\s+/, lc $q);
	foreach my $r ( @{$rows} ) {
		next unless help_app_visible($r->{'app'});
		$visible_count++;
		$apps{ $r->{'app'} }++ if $r->{'app'};
		my $fl = eval { decode_json $r->{'file'} } || [];
		foreach my $f ( @{$fl} ) {
			# the file list stores each entry as {f => <path>, ...}; older rows used name
			my $n = $f->{'name'} || $f->{'f'};
			next unless $n && lc($n) =~ /$fpat/i;
			$n =~ s{.*/}{};
			$files{ $n } = 1;
		}
	}
	my @apps = map { { app => $_, count => $apps{$_} } } sort { $apps{$b} <=> $apps{$a} } keys %apps;
	my @all = sort keys %files;
	@all = @all[0 .. 7] if @all > 8;
	# when the person asks "when did I last see X", the answer is the newest match:
	# hand the guide that one row's date along with the matches
	my $last_rows = &subs::db_query('select app, timestamp from appointments where (app like ? or file like ? or notes like ?) order by timestamp desc limit 60', $like, $like, $like)->hashes;
	my $last;
	foreach my $lr ( @{$last_rows} ) {
		next unless help_app_visible($lr->{'app'});
		if ($lr->{'timestamp'} && $lr->{'timestamp'} =~ /^\d+$/) {
			my $when = eval { localtime($lr->{'timestamp'} / 1000)->strftime('%A %B %d, %Y') };
			$last = { app => $lr->{'app'}, when => $when } if $when;
		}
		last;
	}
	$c->render(json => { query => $q, count => $visible_count, apps => \@apps, files => \@all, last => $last });
};

# ---- what the acting guide reads to answer, instead of guessing --------
# These turn the model's words into an answer from data already on the machine
# (the place fixes, the home plates, the logged measurements), so the guide can
# say where, how far, and when without reaching the network or inventing a number.

# kilometres between two latitude/longitude pairs, in the app's own units
sub help_distance_km($lat1, $lon1, $lat2, $lon2) {
	return 0 unless defined $lat1 && defined $lon1 && defined $lat2 && defined $lon2;
	return great_circle_distance(deg2rad($lon1), deg2rad(90 - $lat1), deg2rad($lon2), deg2rad(90 - $lat2), $gb::planet_radius);
}

# The current place's rating - 1 at home (private), 2 out (public), 3 dangerous.
# A lost fix reads as public, so an unknown place denies rather than reveals.
sub help_site_rating {
	my $sig = &subs::signatorial_designer();
	my $nav = eval { &subs::navigation_information({ signatorial => $sig, cache => 'yes' }) } || {};
	return $nav->{$sig}->{'site_rating'} // 2;
}
sub help_at_home { return help_site_rating() <= 1 ? 1 : 0; }

# Whether a media padlock (gallery, music or folders) is open: the same unlock
# those apps read.
sub help_media_unlocked {
	my $sightings = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'padlock_contexts' }) } || [];
	foreach my $ctx ( qw/gallery music folders/ ) {
		next unless &subs::setting_grabber({ app => $ctx, setting => 'combo_unlock' });
		return 1 if grep { $_ eq $ctx } @{$sightings};
	}
	return 0;
}

# A thing the person marked not-visible is shown only when its padlock is open
# AND we are at home - so a hidden album can never be opened out in public.
sub help_media_revealed { return (help_media_unlocked() && help_at_home()) ? 1 : 0; }

# An app is hidden when any device marks it not visible: a thing hidden anywhere
# is hidden everywhere (the toggle syncs, so the phone gets it too).
sub help_app_hidden($app) {
	return 0 unless defined $app && length $app;
	my $rows = &subs::db_select('settings', ['value'], { app => $app, setting => 'visible' })->hashes;
	return 0 unless scalar @{$rows};
	foreach my $r ( @{$rows} ) { return 1 unless (($r->{'value'} // '') eq 'checked'); }
	return 0;
}

# What the guide may reach: an app it is not hidden, or the reveal rule holds.
sub help_app_visible($app) {
	return 1 unless help_app_hidden($app);
	return help_media_revealed();
}

# the nearest thing we have measured, for naming a fix
sub help_nearest_place($lat, $lon, $within_km = 0.15) {
	my $rows = &subs::db_query("select app, value from settings where setting = 'home_plate' and value like '%latitude%' limit 400")->hashes;
	my ($best, $best_km);
	foreach my $r ( @{$rows} ) {
		my $hp = eval { decode_json $r->{'value'} } || {};
		next unless $hp->{'latitude'} && $hp->{'longitude'};
		my $d = help_distance_km($lat, $lon, $hp->{'latitude'}, $hp->{'longitude'});
		($best, $best_km) = ($r->{'app'}, $d) if !defined $best_km || $d < $best_km;
	}
	return undef unless defined $best_km && $best_km <= $within_km;
	return { app => $best, km => $best_km };
}

# the distance walked between two moments, read from the walk app's own fixes.
# A step is only counted between fixes close in time and at a walking pace, so
# the quiet hours between two walks do not read as one long stride.
sub help_walk_distance_km($start, $end) {
	my $rows = &subs::db_query("select latitude, longitude, timestamp from continent where app = 'walk' and cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != '' order by cast(timestamp as integer) asc", $start, $end)->hashes;
	my ($total, $prev) = (0, undef);
	foreach my $r ( @{$rows} ) {
		next unless $r->{'latitude'} =~ /^-?[0-9.]+$/ && $r->{'longitude'} =~ /^-?[0-9.]+$/;
		my ($lat, $lon) = ($r->{'latitude'} + 0, $r->{'longitude'} + 0);
		if ($prev) {
			my $dt = ($r->{'timestamp'} - $prev->{'timestamp'}) / 1000;
			my $km = help_distance_km($prev->{'lat'}, $prev->{'lon'}, $lat, $lon);
			$total += $km if $dt > 0 && $dt <= 1200 && (($km / $dt) * 3600) <= 15;
		}
		$prev = { lat => $lat, lon => $lon, timestamp => $r->{'timestamp'} };
	}
	return ($total, scalar @{$rows});
}

# the person's weight trend, read from their logged measurements, projected to a
# target: a line through the recent readings, taken to where it meets the budget
sub help_weight_projection($app, $target) {
	my $rows = &subs::db_query('select timestamp, measures from appointments where app = ? and measures like ? order by cast(timestamp as integer) asc', $app, '%"weight"%')->hashes;
	my @pts;
	foreach my $r ( @{$rows} ) {
		next unless ($r->{'measures'} || '') =~ /"weight":"?([0-9.]+)"?/;
		push @pts, [ $r->{'timestamp'} + 0, $1 + 0 ];
	}
	return { readings => 0 } unless @pts;
	# the pace is the recent weeks, not all time: a turn only shows there
	my $cutoff = $pts[-1][0] - (90 * 86400 * 1000);
	my @recent = grep { $_->[0] >= $cutoff } @pts;
	@recent = @pts if scalar @recent < 3;
	my ($n, $sx, $sy, $sxx, $sxy) = (0, 0, 0, 0, 0);
	my $t0 = $recent[0][0];
	foreach my $p ( @recent ) {
		my $x = ($p->[0] - $t0) / 86400000;  # days
		my $y = $p->[1];
		$n++; $sx += $x; $sy += $y; $sxx += $x * $x; $sxy += $x * $y;
	}
	my $latest = $pts[-1][1];
	my $den = $n * $sxx - $sx * $sx;
	return { readings => scalar @pts, latest => $latest } unless $den;
	my $slope = ($n * $sxy - $sx * $sy) / $den;  # per day
	my ($days, $when);
	if (defined $target && $target ne '' && abs($slope) > 0.00001) {
		my $d = ($target - $latest) / $slope;
		if ($d > 0) {
			$days = int($d + 0.5);
			$when = localtime(($pts[-1][0] + $d * 86400000) / 1000)->strftime('%B %d, %Y');
		}
	}
	return { readings => scalar @pts, latest => $latest, target => $target,
		slope_per_week => sprintf('%.3f', $slope * 7), days => $days, when => $when };
}

# "where was I at a moment" - the newest fix at or before it, named if we can
sub help_where($when) {
	my $target;
	if (defined $when && $when =~ /^\d{10,}$/) { $target = $when + 0; }
	else { my $t = eval { str2time($when // '') }; $target = $t ? $t * 1000 : undef; }
	return { error => "I could not read the time '" . ($when // '') . "'." } unless $target;
	my $now = &subs::rightNow();
	$target = $now if $target > $now;
	my $row = &subs::db_query('select latitude, longitude, timestamp from continent where cast(timestamp as integer) <= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != ? order by cast(timestamp as integer) desc limit 1', $target, $now, '')->hash;
	return { when => $target, found => 0 } unless $row && $row->{'latitude'};
	my $at = localtime($row->{'timestamp'} / 1000)->strftime('%A, %B %d %Y at %I:%M%P');
	my $near = help_nearest_place($row->{'latitude'}, $row->{'longitude'});
	return {
		found => 1, latitude => $row->{'latitude'}, longitude => $row->{'longitude'},
		timestamp => $row->{'timestamp'}, at => $at,
		place => ($near ? &subs::format_name($near->{'app'}) : undef),
		place_km => ($near ? sprintf('%.3f', $near->{'km'}) : undef)
	};
}

get '/manager/help/where' => sub($c) {
	$c->render(json => help_where($c->param('when')));
};

# "show me a place" - resolve a name to coordinates we already hold: a home
# plate of something named for it (an exact app wins), else the middle of all of
# them (every "democity" pin, together, stands in for Demo City). No geocoder.
get '/manager/help/place' => sub($c) {
	my $q = $c->param('q') // '';
	$q =~ s/^\s+//; $q =~ s/\s+$//;
	if (!length $q) { $c->render(json => { error => 'no place named' }); return; }
	my $like = '%' . join('%', split /\s+/, $q) . '%';
	my $rows = &subs::db_query("select app, value from settings where setting = 'home_plate' and app like ? limit 300", $like)->hashes;
	my @pts;
	foreach my $r ( @{$rows} ) {
		my $hp = eval { decode_json $r->{'value'} } || {};
		next unless $hp->{'latitude'} && $hp->{'longitude'};
		push @pts, { app => $r->{'app'}, lat => $hp->{'latitude'} + 0, lon => $hp->{'longitude'} + 0 };
	}
	if (!@pts) {
		# a place that only exists as a tracked fix
		my $crows = &subs::db_query("select app, latitude, longitude from continent where app like ? and latitude is not null and latitude != '' limit 300", $like)->hashes;
		foreach my $r ( @{$crows} ) {
			next unless $r->{'latitude'} =~ /^-?[0-9.]+$/ && $r->{'longitude'} =~ /^-?[0-9.]+$/;
			push @pts, { app => $r->{'app'}, lat => $r->{'latitude'} + 0, lon => $r->{'longitude'} + 0 };
		}
	}
	if (!@pts) { $c->render(json => { place => $q, found => 0, error => 'I have no measured place by that name.' }); return; }
	my $exact = &subs::unformat_name($q);
	my ($sel) = grep { $_->{'app'} eq $exact } @pts;
	my ($lat, $lon, $label);
	if ($sel) { ($lat, $lon, $label) = ($sel->{'lat'}, $sel->{'lon'}, &subs::format_name($exact)); }
	else {
		my ($sx, $sy) = (0, 0);
		foreach my $p ( @pts ) { $sx += $p->{'lat'}; $sy += $p->{'lon'}; }
		$lat = $sx / scalar @pts; $lon = $sy / scalar @pts;
		$label = &subs::format_name($exact);
	}
	my ($near, $nd);
	foreach my $p ( @pts ) {
		next if $sel && $p->{'app'} eq $exact;
		my $d = help_distance_km($lat, $lon, $p->{'lat'}, $p->{'lon'});
		($near, $nd) = ($p, $d) if !defined $nd || $d < $nd;
	}
	$c->render(json => {
		place => $label, found => 1, latitude => $lat, longitude => $lon,
		count => scalar @pts, near => ($near ? &subs::format_name($near->{'app'}) : undef),
		near_km => (defined $nd ? sprintf('%.3f', $nd) : undef)
	});
};

# "how far did I walk" and "when will I be <target>" - read from the fixes and
# the logged measurements, answered in the guide's own voice
sub help_measure($measure, $period, $target) {
	$measure = lc($measure // '');
	$period = lc($period // 'month');
	my $now = &subs::rightNow();
	if ($measure =~ /walk|distance|km|steps?|far/) {
		my $unit = ($period =~ /^(day|week|month|year)$/) ? $period : 'month';
		my ($start) = &subs::period_bounds($unit, $now);
		my ($km, $fixes) = help_walk_distance_km($start, $now);
		my $label = { day => 'today', week => 'this week', month => 'this month', year => 'this year' }->{$unit};
		my $text = sprintf('You have walked about %.1f km %s', $km, $label) . ($fixes ? ' (from ' . $fixes . ' place fixes).' : '.');
		return { measure => 'walk', period => $unit, km => sprintf('%.2f', $km), fixes => $fixes, text => $text };
	}
	if ($measure =~ /weight|pounds?|lbs?|kilos?|kg|mass/) {
		my $person = &subs::unformat_name(&subs::setting_grabber({ app => 'me', setting => 'my_name' }) || '');
		return { error => 'I do not know whose weight to read.' } unless $person;
		my $settings = &subs::settings_grabber({ app => $person });
		my $unit = 'lb';
		my $units = &subs::db_select('settings', ['value'], { app => $person, setting => 'unit' })->hashes;
		foreach my $u ( @{$units} ) {
			my $v = $u->{'value'};
			if ($v && $gb::measures->{$v} && grep { $_ eq 'weight' || $_ eq 'mass' } @{ $gb::measures->{$v}->{'types'} || [] }) { $unit = $v; last; }
		}
		if (!$target) {
			my $budgets = &subs::db_select('settings', ['value'], { app => $person, setting => 'budget' })->hashes;
			foreach my $b ( @{$budgets} ) {
				if (($b->{'value'} || '') =~ /([0-9.]+)\s*weight/i) { $target = $1; last; }
			}
		}
		my $proj = help_weight_projection($person, $target);
		my $text;
		if (!$proj->{'readings'}) { $text = 'I have no weight readings logged yet.'; }
		else {
			my $latest = $proj->{'latest'};
			my $rate = abs($proj->{'slope_per_week'} + 0);
			my $dir = $proj->{'slope_per_week'} >= 0 ? 'gaining' : 'losing';
			if (defined $target && $target ne '' && $proj->{'days'}) {
				$text = sprintf("You are at %.1f %s and %s about %.1f %s a week. At that pace you would reach %s %s around %s (about %d days).", $latest, $unit, $dir, $rate, $unit, $target, $unit, $proj->{'when'}, $proj->{'days'});
			}
			elsif (defined $target && $target ne '') {
				$text = sprintf("You are at %.1f %s. The trend has been flat or moving away from %s %s recently, so I cannot say when you would reach it.", $latest, $unit, $target, $unit);
			}
			else {
				$text = sprintf("You are at %.1f %s, %s about %.1f %s a week.", $latest, $unit, $dir, $rate, $unit);
			}
		}
		return { measure => 'weight', unit => $unit, target => $target, %{$proj}, text => $text };
	}
	return { error => 'I can only measure walking distance and weight so far.' };
}

get '/manager/help/measure' => sub($c) {
	$c->render(json => help_measure($c->param('measure'), $c->param('period'), $c->param('target')));
};

# "play <x>" - run the music app's own folder walk (Music::music_search) over
# every known location, then keep the files that contain all the words asked for,
# best match first (a "The Test Band" album folder and a "Mess" track are the
# same request). Hands back the one file to play. Shared by the guide's route and
# the remote command channel.
sub help_music_file($c, $q) {
	$q = '' unless defined $q;
	$q =~ s/^\s+//; $q =~ s/\s+$//;
	return { q => $q, found => 0 } unless length $q;
	my $settings = &subs::settings_grabber({ app => 'music' });
	$settings->{'artist'} = eval { decode_json $settings->{'artist'} } || [];
	$settings->{'album'} = eval { decode_json $settings->{'album'} } || [];
	my $misc = &misc_setting_list();
	my $device = &subs::device_setter();
	my @every = sort grep { /_location$/ } keys %{ $misc->{$device} || {} };
	my $port = $c->req->url->base->port;
	my $res = &music_search({ settings => $settings, c => $c, now_playing => {}, port => $port, misc_settings => $misc, return_files => 1, folders => \@every });
	my @files = @{ $res->{'files'} || [] };
	my @words = grep { length } split /\s+/, lc $q;
	my @hits;
	foreach my $f ( @files ) {
		my $lf = lc $f;
		my $ok = 1;
		my $last = -1;
		foreach my $w ( @words ) {
			my $at = index($lf, $w);
			if ($at < 0) { $ok = 0; last; }
			$last = $at if $at > $last;
		}
		next unless $ok;
		push @hits, { file => $f, last => $last };
	}
	return { q => $q, found => 0 } unless @hits;
	# the words landing earliest in the path is the tighter match (the album folder
	# holds the artist, the track name holds the song); a shorter path breaks a tie
	my ($best) = sort { $a->{'last'} <=> $b->{'last'} || length($a->{'file'}) <=> length($b->{'file'}) } @hits;
	my $file = $best->{'file'};
	my $title = $file;
	$title =~ s{.*/}{};
	$title =~ s/\.[a-z0-9]+$//i;
	return { q => $q, found => scalar @hits, file => $file, title => $title };
}

get '/manager/help/music' => sub($c) {
	my $q = $c->param('q') // '';
	if (!length $q) { $c->render(json => { error => 'no music named' }); return; }
	$c->render(json => help_music_file($c, $q));
};

get '/manager/help/permitted' => sub($c) {
	my $app = &subs::unformat_name($c->param('app') || '');
	$c->render(json => { app => $app, permitted => (help_app_visible($app) ? 1 : 0) });
};

# ---- the remote verb channel ------------------------------------------------
# A peer can be told what to do in the words the person used (text, parsed by
# that machine's own guide, so it stays offline) or as a structured verb from the
# same registry the local guide offers. Client effects are broadcast to the
# peer's own tabs over its websocket; questions are answered here and handed back.
sub remote_command_run($c, $data) {
	my $text = $data->{'text'} // '';
	my $verb = $data->{'verb'} // '';
	my $args = $data->{'args'};
	$args = eval { decode_json $args } if !ref $args && defined $args && length $args;
	$args = {} unless ref $args eq 'HASH';
	my $action;
	if ($verb) {
		my $live = &help::live_verb_names();
		return { ok => 0, error => 'unknown verb: ' . $verb } unless $live->{$verb};
		$action = { action => $verb, %{$args} };
	}
	elsif (length $text) {
		# the peer's own guide reads it, so the command stays on that machine
		my $model = $data->{'model'} || &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
		return { ok => 0, error => 'no agent on this machine to read that' } unless $model;
		# Only the verbs this executor actually runs are offered, so the peer's guide
		# cannot pick an action whose effect has nowhere to go.
		my %remote_verbs = map { $_ => 1 } qw/open_app play_music measure where_when say ask done/;
		my $system = &help::actions_prompt(\%remote_verbs) . "\n\nRight now it is " . localtime(&subs::rightNow() / 1000)->strftime('%A, %B %d %Y, %I:%M%P') . ".\n";
		my ($out) = &subs::evaluation_model_call($model, $system, 'USER: ' . $text . "\n\nReply with the single JSON action.");
		$action = $out ? eval { decode_json $out } : undef;
		if (!$action && $out && $out =~ /(\{.*\})/s) { $action = eval { decode_json $1 }; }
		return { ok => 0, error => 'the guide returned nothing readable' } unless $action && $action->{'action'};
	}
	else {
		return { ok => 0, error => 'send text, or a verb' };
	}
	my $obs = remote_command_execute($c, $action);
	return { ok => 1, action => $action, observation => $obs };
}

# Run one action here. Client effects go to our own tabs over the websocket;
# anything that is only words is answered directly.
sub remote_command_execute($c, $action) {
	my $a = $action->{'action'};
	# a runtime (learned) verb runs through the same primitive executor
	return guide_verb_execute($c, $action) if grep { $_->{'name'} eq ($a // '') } @{ &help::learned_verbs() };
	if ($a eq 'open_app' && $action->{'app'}) {
		my $js = 'if (typeof appWindowOpener === "function") { appWindowOpener(' . encode_json($action->{'app'}) . ', Date.now(), {}); }';
		&Websocket::send('server', { console => $js });
		return 'opened the ' . $action->{'app'} . ' window';
	}
	if ($a eq 'play_music' && $action->{'query'}) {
		my $r = help_music_file($c, $action->{'query'});
		return 'found nothing to play for "' . $action->{'query'} . '"' unless $r->{'found'};
		my $js = 'if (typeof musicToggle === "function") { musicToggle([' . encode_json($r->{'file'}) . ']); }';
		&Websocket::send('server', { console => $js });
		return 'now playing ' . $r->{'title'};
	}
	if ($a eq 'measure') {
		my $r = help_measure($action->{'measure'}, $action->{'period'}, $action->{'target'});
		return $r->{'text'} || $r->{'error'} || 'I measured nothing.';
	}
	if ($a eq 'where_when') {
		my $r = help_where($action->{'when'});
		return $r->{'error'} if $r->{'error'};
		return 'I have no place fix for ' . ($action->{'when'} // 'then') . '.' unless $r->{'found'};
		return 'The nearest fix before then was at ' . $r->{'at'} . ($r->{'place'} ? (', by ' . $r->{'place'}) : '') . '.';
	}
	return $action->{'text'} || ('did ' . ($a // 'nothing'));
}

# The peer half: a known remote_machine may tell us what to do.
post '/manager/remote_command' => sub($c) {
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm) { $c->rendered(403); return; }
	my $result = remote_command_run($c, {
		text => $c->param('text'), verb => $c->param('verb'), args => $c->param('args'),
		target => $c->param('target'), model => $c->param('model')
	});
	$c->render(json => $result);
};

# The local half: this machine sends a command to a peer.
sub remote_command_send($data) {
	my $uuid = $data->{'uuid'};
	my $rm = &subs::remote_machine_lister({ uuid => $uuid, limit => 1 });
	return { ok => 0, error => 'no such machine' } unless $rm && $rm->{'uuid'};
	$rm = &remote_useragent_maker({ signatorial => $rm->{'signatorial'}, rm => $rm });
	return { ok => 0, error => 'that machine is not reachable' } unless $rm->{'ua'};
	my $url = $rm->{'manager'} . '/manager/remote_command';
	my $res = eval {
		$rm->{'ua'}->inactivity_timeout(30)->post($url => form => {
			signatorial => &subs::signatorial_designer(),
			text => $data->{'text'} || '',
			verb => $data->{'verb'} || '',
			args => (ref $data->{'args'} ? encode_json($data->{'args'}) : ($data->{'args'} || '')),
			target => $data->{'target'} || ''
		})->result;
	};
	return { ok => 0, error => 'no reply from ' . ($rm->{'hostname'} || $rm->{'fqdn'} || $uuid) } unless $res && $res->is_success;
	my $parsed = eval { decode_json $res->body };
	# a login gate coming back means the peer no longer trusts our session
	return { ok => 0, error => ($rm->{'hostname'} || $rm->{'fqdn'} || $uuid) . ' did not accept the sign-in (a fresh ticket there would renew it)' } unless $parsed && ref $parsed eq 'HASH';
	return $parsed;
}

post '/manager/remote_command/send' => sub($c) {
	my $uuid = $c->param('remote_uuid');
	# a command can name the machine in words ("the table", "the phone") instead of by uuid
	if (!$uuid && $c->param('machine')) {
		my $want = lc $c->param('machine');
		$want =~ s/^\s*(?:the|my|a)\s+//;
		$want =~ s/\s+$//;
		my $fuzzy;
		foreach my $rm ( @{ &subs::remote_machine_lister() } ) {
			my @names = grep { defined && length } ( lc($rm->{'hostname'} // ''), lc($rm->{'fqdn'} // ''), lc($rm->{'ip'} // '') );
			# a machine the hub knows arrives as "X (mirror)"; match on its real name
			my @labels = map { my $x = $_; $x =~ s/\s*\(mirror\)$//; $x =~ s/\..*$//; $x } @names;
			if (grep { $_ eq $want } (@names, @labels)) { $uuid = $rm->{'uuid'}; last; }
			$fuzzy ||= $rm if grep { index($_, $want) >= 0 || index($want, $_) >= 0 } @labels;
		}
		$uuid = $fuzzy->{'uuid'} if !$uuid && $fuzzy;
	}
	unless ($uuid) { $c->render(json => { ok => 0, error => 'no machine selected' }); return; }
	$c->render(json => remote_command_send({
		uuid => $uuid, text => $c->param('text'), verb => $c->param('verb'), args => $c->param('args')
	}));
};

# ---- the Guide's write path: stage, then promote or drop ------------------
# The Guide never writes an appointment straight in. It stages a proposal, the
# person sees it, and only a promote turns it into a real appointment.
# The Guide's write path as named subs, so the routes and the voice brain share
# one implementation: a proposal staged by a spoken "remind me to ..." lands in
# the same staged_appointments row a typed one would.
sub guide_resolve_when($when) {
	my $now = &subs::rightNow();
	return $now unless defined $when && length $when;
	return $when + 0 if $when =~ /^\d{10,}$/;
	my $s = lc $when;
	$s =~ s/^\s+|\s+$//g;
	# the browser's helpResolveWhen takes "in 3 hours"; a spoken reminder uses
	# the same shape, and str2time would not read it
	if ($s =~ /^in\s+(\d+)\s*(minute|min|hour|hr|day|week)s?$/) {
		my ($n, $u) = ($1, $2);
		my $mult = ($u =~ /^min/) ? 60000 : ($u =~ /^h/) ? 3600000 : ($u =~ /^d/) ? 86400000 : 604800000;
		return $now + $n * $mult;
	}
	return $now if $s eq 'now';
	my $t = eval { str2time($when) };
	return $t ? $t * 1000 : $now;
}

sub guide_stage_appointment($c, $params) {
	my $uuid = &subs::random_string_creator(40);
	my $now = &subs::rightNow();
	my $app = &subs::unformat_name($params->{'app'} || '');
	my $type = $params->{'type'} || 'usual';
	my $timestamp = $params->{'timestamp'} || $now;
	my $title = $params->{'title'} || '';
	my $notes = $params->{'notes'} || '';
	my $data = $params->{'data'} || '';
	&subs::db_insert('staged_appointments', {
		uuid => $uuid, staged_time => $now, source => ($params->{'source'} || 'guide'),
		app => $app, type => $type, timestamp => $timestamp, title => $title,
		notes => $notes, data => $data, device => ($params->{'device'} || &subs::device_setter()), status => 'pending'
	});
	return { staged => $uuid, app => $app, type => $type, timestamp => $timestamp, title => $title };
}

sub guide_promote_staged($c, $uuid) {
	my $row = &subs::db_select('staged_appointments', undef, { uuid => $uuid })->hash;
	return { error => 'no such staged appointment' } unless $row;
	my $real_uuid = &subs::random_string_creator(40);
	my $notes = $row->{'title'} ? ($row->{'title'} . ($row->{'notes'} ? (" \x{2014} " . $row->{'notes'}) : '')) : $row->{'notes'};
	# Write through appointment_writer, not straight to the table. A bare insert
	# left the app's model/options empty, and the details view then met a string
	# where it wanted a hash; the writer works those out, fires the header, alarms
	# and budget, and stamps the row. source 'guide' marks it as the Guide's own,
	# so its auto-made appointments can be told apart from the person's.
	my $appt = {
		uuid => $real_uuid,
		app => $row->{'app'},
		type => ($row->{'type'} || 'usual'),
		timestamp => $row->{'timestamp'},
		server_time => &subs::rightNow(),
		notes => $notes,
		source => 'guide',
		device => $row->{'device'} || &subs::device_setter(),
	};
	# only hand data on when it is real JSON; an empty string is not
	$appt->{'data'} = $row->{'data'} if defined $row->{'data'} && $row->{'data'} =~ /^\s*[\[\{]/;
	&Manager::appointment_writer($c, $appt);
	&subs::db_update('staged_appointments', { status => 'promoted' }, { uuid => $uuid });
	return { promoted => $uuid, uuid => $real_uuid, app => $row->{'app'} };
}

post '/manager/help/stage' => sub($c) {
	$c->render(json => guide_stage_appointment($c, {
		app => $c->param('app'), type => $c->param('type'), timestamp => $c->param('timestamp'),
		title => $c->param('title'), notes => $c->param('notes'), data => $c->param('data'),
		source => $c->param('source')
	}));
};

post '/manager/help/promote' => sub($c) {
	$c->render(json => guide_promote_staged($c, $c->param('uuid')));
};

post '/manager/help/discard' => sub($c) {
	my $uuid = $c->param('uuid');
	&subs::db_update('staged_appointments', { status => 'discarded' }, { uuid => $uuid });
	$c->render(json => { discarded => $uuid });
};

get '/manager/help/staged' => sub($c) {
	my $rows = &subs::db_select('staged_appointments', undef, { status => 'pending' })->hashes;
	$c->render(json => { staged => $rows });
};

# ---- runtime (learned) verbs: the executor --------------------------------
# Run one learned verb. Its row (help::learned_verbs) names a closed primitive
# and the parameters; the model's own args may fill {placeholders} or override a
# declared argument. It can never reach anything the primitive list does not name.

sub _guide_fill {
	my ($v, $args) = @_;
	return $v if ref $v || !defined $v;
	$v =~ s/\{([a-z0-9_]+)\}/defined $args->{$1} ? $args->{$1} : ''/ge;
	return $v;
}

sub guide_verb_execute($c, $action) {
	my $name = $action->{'action'} // '';
	my ($verb) = grep { $_->{'name'} eq $name } @{ &help::learned_verbs() };
	return 'no such command: ' . $name unless $verb;
	my %p;
	foreach my $k ( keys %{ $verb->{'params'} || {} } ) {
		my $v = $verb->{'params'}->{$k};
		$p{$k} = ref $v eq 'ARRAY' ? [ map { _guide_fill($_, $action) } @{$v} ] : _guide_fill($v, $action);
	}
	# an argument the model supplied for a declared arg wins over the literal
	foreach my $k ( keys %{ $verb->{'args'} || {} } ) {
		$p{$k} = $action->{$k} if defined $action->{$k} && $action->{$k} ne '';
	}
	my $prim = $verb->{'primitive'};
	if ($prim eq 'say') {
		return $p{'text'} // $action->{'text'} // 'done';
	}
	if ($prim eq 'open_app') {
		my $app = $p{'app'} // '';
		return 'no app named' unless length $app;
		my $js = 'if (typeof appWindowOpener === "function") { appWindowOpener(' . encode_json($app) . ', Date.now(), {}); }';
		&Websocket::send('server', { console => $js });
		return 'opened the ' . $app . ' window';
	}
	if ($prim eq 'set_setting') {
		my ($app, $setting, $value) = ($p{'app'}, $p{'setting'}, $p{'value'});
		return 'no setting named' unless $app && $setting;
		&subs::setting_setter({ app => $app, setting => $setting, value => $value });
		return 'set ' . $app . ' ' . $setting . ' to ' . (defined $value && length $value ? $value : '(blank)');
	}
	if ($prim eq 'run_command') {
		my $app = $p{'app'} // '';
		my $command = $p{'command'};
		$command = &subs::setting_grabber({ app => $app, setting => 'command' }) if !defined $command || !length $command;
		return 'no command configured' unless $app && defined $command && length $command;
		&subs::run_command($app, $command, &subs::rightNow());
		return 'ran the ' . $app . ' command';
	}
	if ($prim eq 'toggle') {
		my $app = $p{'app'} // '';
		return 'no app named' unless length $app;
		my $on = (($p{'state'} // 'on') !~ /^(?:off|stop|no|0)$/i);
		&Manager::appointment_writer($c, { app => &subs::unformat_name($app), type => ($on ? 'start' : 'stop'), timestamp => &subs::rightNow(), server_time => &subs::rightNow() });
		return ($on ? 'started ' : 'stopped ') . $app;
	}
	if ($prim eq 'stage') {
		my $app = &subs::unformat_name($p{'app'} || '');
		return 'no app named' unless length $app;
		my $uuid = &subs::random_string_creator(40);
		&subs::db_insert('staged_appointments', {
			uuid => $uuid, staged_time => &subs::rightNow(), source => 'guide',
			app => $app, type => ($p{'type'} || 'usual'), timestamp => ($p{'when'} || &subs::rightNow()),
			title => ($p{'title'} || ''), notes => ($p{'notes'} || ''), data => '',
			device => &subs::device_setter(), status => 'pending'
		});
		return 'staged a "' . ($p{'title'} || $app) . '" appointment (not saved yet)';
	}
	if ($prim eq 'find') {
		my $q = $p{'query'} // '';
		return 'no search given' unless length $q;
		my $like = '%' . join('%', split /\s+/, $q) . '%';
		my $rows = &subs::db_query('select app from appointments where (app like ? or file like ? or notes like ?) group by app limit 12', $like, $like, $like)->hashes;
		my @apps = map { $_->{'app'} } @{$rows};
		return @apps ? ('found in: ' . join(', ', @apps)) : ('nothing found for "' . $q . '"');
	}
	if ($prim eq 'play_music') {
		my $r = help_music_file($c, $p{'query'});
		return 'found nothing to play' unless $r->{'found'};
		my $js = 'if (typeof musicToggle === "function") { musicToggle([' . encode_json($r->{'file'}) . ']); }';
		&Websocket::send('server', { console => $js });
		return 'now playing ' . $r->{'title'};
	}
	return 'unknown primitive: ' . $prim;
}

# The runtime verb list, and one verb run on its own (the client's fallback when
# the guide picks a verb it does not itself implement). The list is a setting, so
# it syncs to every machine - all of them learn the verb.
get '/manager/help/verbs' => sub($c) {
	$c->render(json => { verbs => (&subs::setting_grabber({ app => '__president', setting => 'guide_verbs', device => 'all' }) || '[]'), list => &help::learned_verbs() });
};

post '/manager/help/verbs' => sub($c) {
	my $raw = $c->param('verbs') // '';
	utf8::encode($raw) if utf8::is_utf8($raw);
	my $rows = eval { decode_json $raw };
	unless (ref $rows eq 'ARRAY') { $c->render(json => { ok => 0, error => 'that is not a JSON list of commands' }); return; }
	my @clean;
	foreach my $v ( @{$rows} ) {
		next unless ref $v eq 'HASH';
		next unless ($v->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/;
		next unless ($v->{'primitive'} // '') =~ /^(?:say|open_app|set_setting|run_command|toggle|stage|find|play_music)$/;
		push @clean, $v;
	}
	# device 'all': one shared row every machine reads, whatever its device class
	&subs::setting_setter({ app => '__president', setting => 'guide_verbs', device => 'all', value => encode_json \@clean });
	$c->render(json => { ok => 1, count => scalar @clean });
};

post '/manager/help/verb' => sub($c) {
	my $action = eval { decode_json($c->param('action') // '') } || {};
	unless (ref $action eq 'HASH' && ($action->{'action'} // '')) { $c->render(json => { ok => 0, error => 'no command given' }); return; }
	$c->render(json => { ok => 1, observation => guide_verb_execute($c, $action) });
};

# ---- the Coding agent: the Guide's self-healing half ---------------------
# A closed-vocabulary agent that edits the repo and ships the change: read and
# write files, run one checked command, bump the version, commit, push, restart.
# Every verb is a fixed operation with its own guardrail (paths stay inside the
# repo, commands are allow-listed), so the model can never reach a raw shell. It
# runs server-side because git and the release routine have to.

sub coding_repo { return &subs::home('~/jawnos'); }

# Resolve a repo-relative path, refusing anything that climbs out of the tree or
# reaches state the agent must not touch (git internals, local config, the blob
# stores whose files are large binaries kept out of git).
sub coding_path($rel) {
	$rel = '' unless defined $rel;
	$rel =~ s{^\./+}{};
	$rel =~ s{^/+}{};
	return undef if $rel =~ /(^|\/)\.\.(\/|$)/;
	return undef if $rel =~ /[\x00-\x1f"`\\]/;
	return undef if $rel =~ m{^(?:\.git|\.president|releases|voices)(?:/|$)};
	return undef if $rel eq 'config.json';
	return &coding_repo() . ($rel eq '' ? '' : '/' . $rel);
}

# The repo-relative form of a path, for recording what the agent touched.
sub coding_rel($rel) {
	$rel = '' unless defined $rel;
	$rel =~ s{^\./+}{};
	$rel =~ s{^/+}{};
	return $rel;
}

# Run one coding action and hand back its observation as plain text. The verbs
# are the same ones help::coding_prompt offers (gb::coding_tools).
sub coding_execute($c, $action, $touched) {
	my $a = $action->{'action'} // '';
	if ($a eq 'list') {
		my $abs = coding_path($action->{'path'});
		return 'refused: that path is outside the repo or not allowed' unless $abs;
		return 'no such folder' unless -d $abs;
		opendir(my $dh, $abs) or return 'could not read that folder';
		my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
		closedir($dh);
		@names = map { -d "$abs/$_" ? "$_/" : $_ } @names;
		@names = @names[0 .. 199] if @names > 200;
		return join("\n", @names);
	}
	if ($a eq 'read') {
		my $abs = coding_path($action->{'path'});
		return 'refused: that path is outside the repo or not allowed' unless $abs;
		return 'no such file' unless -f $abs;
		my $text = eval { read_file($abs) } // '';
		$text =~ s/\x00//g;
		if (length $text > 40000) { $text = substr($text, 0, 40000) . "\n... [trimmed]"; }
		return length($text) ? $text : '(empty file)';
	}
	if ($a eq 'write') {
		my $abs = coding_path($action->{'path'});
		return 'refused: that path is outside the repo or not allowed' unless $abs;
		my $content = $action->{'content'};
		$content = '' unless defined $content;
		require File::Basename;
		my $dir = File::Basename::dirname($abs);
		if (!-d $dir) { require File::Path; File::Path::make_path($dir); }
		eval { write_file($abs, $content) };
		return 'could not write that file' if $@;
		$touched->{ coding_rel($action->{'path'}) } = 1 if $touched;
		return 'wrote ' . length($content) . ' bytes to ' . ($action->{'path'} // '');
	}
	if ($a eq 'run') {
		my $cmd = $action->{'command'} // '';
		$cmd =~ s/^\s+|\s+$//g;
		return 'refused: only perl -c, perl scripts/*, prove and read-only git are allowed here'
			unless $cmd =~ m{^(?:perl\s+-c\s+[\w./-]+|perl\s+scripts/[\w./-]+(?:\s+[^\n;|&]*)?|prove(?:\s+[^\n;|&]*)?|git\s+(?:status|diff|log|show|rev-parse|branch|remote)(?:\s+[^\n;|&]*)?)$};
		my $repo = coding_repo();
		my $out = `cd "$repo" && $cmd 2>&1`;
		$out = '' unless defined $out;
		if (length $out > 8000) { $out = substr($out, 0, 8000) . "\n... [trimmed]"; }
		return $out =~ /\S/ ? $out : '(no output)';
	}
	if ($a eq 'bump') {
		my $repo = coding_repo();
		my $v = `cd "$repo" && perl scripts/version_bump.pl 2>&1`;
		chomp $v;
		return $v =~ /^\d+\.\d+\.\d+$/ ? "bumped to $v" : ('bump failed: ' . ($v || 'no output'));
	}
	if ($a eq 'commit') {
		my $msg = $action->{'message'} // 'coding agent change';
		$msg =~ s/["`\$\\]/ /g;
		$msg =~ s/\s+/ /g;
		$msg =~ s/^\s+|\s+$//g;
		my $v = &subs::jawn_version();
		my $repo = coding_repo();
		# stage only what the agent actually wrote (plus the version file), so a
		# commit it makes never sweeps in someone else's work-in-progress
		my @files = map { '"' . $_ . '"' } sort keys %{ $touched || {} };
		push @files, '"VERSION"' if -f "$repo/VERSION";
		return 'nothing to commit' unless @files;
		my $cmd = 'cd "' . $repo . '" && git add -- ' . join(' ', @files) . ' 2>&1 && git commit -m "v' . $v . ' - ' . $msg . '" 2>&1';
		my $out = `$cmd`;
		$out = '' unless defined $out;
		if (length $out > 4000) { $out = substr($out, 0, 4000); }
		return $out =~ /\S/ ? $out : '(committed)';
	}
	if ($a eq 'push') {
		my $repo = coding_repo();
		my $out = `cd "$repo" && git push 2>&1`;
		$out = '' unless defined $out;
		if (length $out > 4000) { $out = substr($out, 0, 4000); }
		return $out =~ /\S/ ? $out : '(pushed)';
	}
	if ($a eq 'restart') {
		write_file(&subs::home('~/.president/status'), 'restart');
		return 'asked the tree to restart';
	}
	if ($a eq 'learn') {
		# teach the Guide a runtime verb: saved to the shared setting, so every
		# machine (and the remote channel) learns it too
		my $name = $action->{'name'} // '';
		my $prim = $action->{'primitive'} // '';
		return 'refused: a command needs a lowercase name' unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
		return 'refused: unknown primitive (say, open_app, set_setting, run_command, toggle, stage, find, play_music)'
			unless $prim =~ /^(?:say|open_app|set_setting|run_command|toggle|stage|find|play_music)$/;
		my @rows = @{ &help::learned_verbs() };
		@rows = grep { $_->{'name'} ne $name } @rows;
		push @rows, {
			name => $name,
			desc => ($action->{'desc'} // 'a learned command'),
			primitive => $prim,
			args => (ref $action->{'args'} eq 'HASH' ? $action->{'args'} : {}),
			params => (ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {})
		};
		&subs::setting_setter({ app => '__president', setting => 'guide_verbs', device => 'all', value => encode_json \@rows });
		return 'taught the Guide the "' . $name . '" command';
	}
	if ($a eq 'say' || $a eq 'done') {
		return $action->{'text'} // '';
	}
	return 'unknown action: ' . $a;
}

# The Coding agent's protocols: the baked, tracked copy first (so every machine
# carries them, even though AGENTS.md itself is gitignored), else a local AGENTS.md
# if there is one. Cached by mtime so a run does not re-read it every turn.
our $coding_protocols;
our $coding_protocols_mtime;
sub coding_system_prompt {
	my $system = &help::coding_prompt();
	my $repo = &subs::home('~/jawnos');
	my $path = -f "$repo/docs/coding_agent_protocols.md" ? "$repo/docs/coding_agent_protocols.md"
		: (-f "$repo/AGENTS.md" ? "$repo/AGENTS.md" : '');
	if (length $path) {
		my $mtime = (stat($path))[9] // 0;
		if (!defined $coding_protocols || ($coding_protocols_mtime // 0) != $mtime) {
			my $text = eval { read_file($path) } // '';
			if (length $text > 20000) { $text = substr($text, 0, 20000) . "\n... [trimmed]"; }
			$coding_protocols = $text;
			$coding_protocols_mtime = $mtime;
		}
		$system .= "\n\nCodebase protocols (follow these):\n" . $coding_protocols . "\n";
	}
	$system .= "\nRight now it is " . localtime(&subs::rightNow() / 1000)->strftime('%A, %B %d %Y, %I:%M%P') . '.';
	return $system;
}

# A named conversation's recent turns, kept in one setting so the agent remembers
# what it did last time without a table of its own.
sub coding_conversation_load($name) {
	my $rows = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'coding_conversation_' . $name }) } || [];
	return ref $rows eq 'ARRAY' ? $rows : [];
}
sub coding_conversation_save($name, $rows) {
	splice @{$rows}, 0, scalar(@{$rows}) - 20 if scalar @{$rows} > 20;
	&subs::setting_setter({ app => '__president', setting => 'coding_conversation_' . $name, value => encode_json $rows });
}

# One bounded run of the Coding agent: the model picks the next action, the server
# runs it, repeat until done or the step cap. The whole thread comes back so the
# person sees every change, check and ship.
post '/manager/coding/heal' => sub($c) {
	my $task = $c->param('task') // '';
	$task =~ s/^\s+|\s+$//g;
	unless (length $task) { $c->render(json => { error => 'Tell me what to change.' }); return; }
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' })
		|| &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	unless ($model) { $c->render(json => { error => "No Coding model is set (Configure \x{2192} Platform)." }); return; }
	# which thread this belongs to, so the same chatbox remembers across turns
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my $remembered = coding_conversation_load($conversation);
	my @lines;
	foreach my $m ( @{$remembered} ) {
		next unless $m->{'content'};
		push @lines, (($m->{'role'} || 'user') eq 'user' ? 'USER: ' : 'AGENT: ') . $m->{'content'};
	}
	push @lines, 'TASK: ' . $task;
	my %touched;
	my @steps;
	my $final = '';
	my $tries = 0;
	while ($tries++ < 12) {
		my $system = coding_system_prompt();
		my ($text, $err) = &subs::evaluation_model_call($model, $system, join("\n", @lines) . "\n\nReply with the single next JSON action.");
		if ($err || !$text) { push @steps, { action => { action => 'error' }, observation => ($err || 'the model returned nothing') }; last; }
		my $action = eval { decode_json $text };
		unless ($action && $action->{'action'}) {
			if ($text =~ /(\{.*\})/s) { $action = eval { decode_json $1 }; }
		}
		unless ($action && $action->{'action'}) { $final = $text; last; }
		my $obs = coding_execute($c, $action, \%touched);
		push @steps, { action => $action, observation => $obs };
		push @lines, 'ACTION: ' . encode_json($action);
		push @lines, 'OBSERVATION: ' . $obs;
		if ($action->{'action'} eq 'done' || $action->{'action'} eq 'say') { $final = $action->{'text'} // ''; last; }
	}
	push @{$remembered}, { role => 'user', content => $task };
	push @{$remembered}, { role => 'assistant', content => (length $final ? $final : 'done') };
	coding_conversation_save($conversation, $remembered);
	$c->render(json => { steps => \@steps, final => $final, version => &subs::jawn_version(), conversation => $conversation });
};

# Start a fresh conversation: forget the stored thread so the next run begins clean.
post '/manager/coding/forget' => sub($c) {
	my $conversation = $c->param('conversation') || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	coding_conversation_save($conversation, []);
	$c->render(json => { ok => 1, conversation => $conversation });
};

# ---- the guide looks an appointment over when it opens --------------------
# If the app's name and description do not match its pos (part of speech) or
# mab, the guide sets the right ones. It marks each app it has looked at in a
# cache, so a machine with no model (or a second open) never asks twice.
post '/manager/help/review' => sub($c) {
	my $app = &subs::unformat_name($c->param('app') || '');
	my $description = $c->param('description') || '';
	unless ($app) { $c->render(json => { ok => 0, error => 'no app' }); return; }
	# a built-in app is code, not an appointment the guide should re-read
	if ($gb::known_appts->{$app}) {
		$c->render(json => { app => $app, reviewed => 0, reason => 'built-in app' });
		return;
	}
	# the marker is a setting, so it survives a restart and a machine with no model
	# keeps the same "already looked at" as everyone else
	my $reviewed = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'guide_reviewed' }) } || [];
	$reviewed = [] unless ref $reviewed eq 'ARRAY';
	if (grep { $_ eq $app } @{$reviewed}) {
		$c->render(json => { app => $app, reviewed => 1, changed => 0 });
		return;
	}
	my $mark = sub {
		push @{$reviewed}, $app;
		&subs::setting_setter({ app => '__president', setting => 'guide_reviewed', value => encode_json $reviewed });
	};
	my $settings = &subs::settings_grabber({ app => $app });
	my $pos = $settings->{'pos'} || '';
	my $mab = $settings->{'mab'} || '';
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	if (!$model) {
		# no model on this machine: touch nothing and do not mark it, so a machine
		# that does carry one still gets the look
		$c->render(json => { app => $app, reviewed => 0, changed => 0, reason => 'no model' });
		return;
	}
	my @poses = sort keys %{$gb::pos};
	my $system = 'You check one JawnOS appointment\'s part of speech. An appointment logs one kind of activity; its "pos" (part of speech) is what sort of thing it is, and "mab" (might also be) names a second reading when the name is ambiguous. The valid pos values are: '
		. join(', ', @poses) . '. Given the app\'s name and any description, reply with EXACTLY ONE JSON object and nothing else: {"pos":"<a valid pos>"} to correct it, or {"pos":"' . $pos . '","keep":true} when the current one already fits. Add "mab":"<a valid pos>" only if a second reading clearly applies.';
	my $user = 'App: ' . $app . '\nCurrent pos: ' . $pos . '\nCurrent mab: ' . $mab . ($description ? ('\nDescription: ' . $description) : '');
	my ($text, $err) = &subs::evaluation_model_call($model, $system, $user);
	my $action;
	if ($text) { $action = eval { decode_json $text }; }
	if (!$action || ($action->{'keep'} && !$action->{'mab'})) {
		# the answer was unreadable or said it already fits: mark it and move on
		$mark->();
		$c->render(json => { app => $app, reviewed => 1, changed => 0 });
		return;
	}
	my $changed = 0;
	if ($action->{'pos'} && grep { $_ eq $action->{'pos'} } @poses && $action->{'pos'} ne $pos) {
		&subs::setting_setter({ app => $app, setting => 'pos', value => $action->{'pos'} });
		$changed = 1;
	}
	if ($action->{'mab'} && grep { $_ eq $action->{'mab'} } @poses && $action->{'mab'} ne $mab) {
		&subs::setting_setter({ app => $app, setting => 'mab', value => $action->{'mab'} });
		$changed = 1;
	}
	$mark->();
	$c->render(json => { app => $app, reviewed => 1, changed => $changed, pos => $action->{'pos'}, mab => $action->{'mab'} });
};

post '/manager/handbook/settings' => sub ($c) {
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $app = $c->param('app');
	my $handbook_settings = eval { return decode_json &subs::setting_grabber({ app => 'handbook', setting => $setting }) } || {};

	if ($handbook_settings->{$app} eq 'enabled') {
		undef $handbook_settings->{$app};
	}
	elsif ($setting eq 'favourites') {
		$handbook_settings->{$app} = 'enabled';
	}

	my $jsetting = encode_json $handbook_settings;
	&subs::setting_setter({ app => 'handbook', setting => $setting, value => $jsetting });

	$c->render(json => $handbook_settings);


};

get '/manager/security' => sub ($c) {
	my $contents = &security_initializer($c);
	my $timestamp = $c->param('timestamp');

	if ($c->param('window_maker')) {
		$contents->{'html'} = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'security', contents => $contents->{'html'} }, $timestamp);
	}

	$c->render(json => $contents);

};

sub security_initializer($c) {
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $neighbour_link = &subs::db_select('neighbour_link')->hashes;
	my $president = &subs::settings_grabber({ app => '__president' });
	if ($c->param('security_view')) {
		$president->{'security_view'} = $c->param('security_view');
	}
	$president->{'padlock_contexts'} = eval { return decode_json $president->{'padlock_contexts'} } || [];
	my $contents = $c->render_to_string(
		president => $president,
		template => 'security',
		window_maker => $c->param('window_maker'),
		neighbour_link => $neighbour_link,
		config => $config
	);
	my $padlocker = &subs::db_select('security', undef, { level => 'padlock' })->hashes || [];
	if (scalar @{$padlocker} == 0) {
		&subs::db_delete('settings', { app => '__president', setting => 'pl_time' });
		&subs::db_delete('settings', { app => '__president', setting => 'padlock_pulls' });
	}

	return { html => $contents, signatorial => $config->{'signatorial'} };
}

post '/manager/security/signatorial/selection' => sub($c) {
	my $file = $c->param('file');
	$config->{'signatorial'} = $file;
	my $jconfig = encode_json $config;
	write_file('./config.json', $jconfig);
	my $pp = `cat ./config.json | json_pp`;
	write_file('./config.json', $pp);

	my $contents = &security_initializer($c);
	$c->render(json => $contents);
};

post '/manager/security/neighbour_link_assign' => sub($c) {
	my $remote_address = $c->param('remote_address');
	my $local_address = $c->param('local_address');
	my $privilege = $c->param('privilege');
	my $name = $c->param('my_name');
	my $credential = $c->param('credential');
	my $data = {
		initiator => $remote_address,
		initiated => $local_address,
		server_time => &subs::rightNow(),
		name => $name,
		status => $privilege,
		uuid => &subs::random_string_creator(252),
		credential => &subs::encrypter($c->session('suds'),$credential)
	};
	&subs::db_insert('neighbour_link', $data);
	$c->render('text' => 'ok');
};

post '/manager/security/neighbour_link_privilege' => sub($c) {
	my $privilege = $c->param('privilege');
	my $uuid = $c->param('uuid');
	my $server_time = &subs::rightNow();
	if ($uuid) {
		&subs::db_update('neighbour_link', { status => $privilege, server_time => $server_time }, { uuid => $uuid });
	}
	$c->render(text => &security_initializer($c));
};

post '/manager/security/neighbour_link_delete' => sub($c) {
	my $uuid = $c->param('uuid');
	if ($uuid) {
		&subs::db_delete('neighbour_link', { uuid => $uuid });
	}
	$c->render(text => &security_initializer($c));
};

post '/manager/security/padlock' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $combo = $c->param('combo');
	my $pulled = $c->param('pulled');
	my ($j_pulled,$salt,$salty,$saved_pulled);
	my ($db) = &subs::database_grabber();
	my $padlocker = &subs::db_select('security', undef, { level => 'padlock' })->hashes || [];
	my $padlock = $padlocker->[0];
	$pulled = eval { return decode_json $pulled } || [];
	if (scalar @{$padlocker} > 0 && scalar @{$pulled} == 0) {

		$c->render(json => { status => 'failed cuz 0'});
	}
	if (scalar @{$pulled} > 0 && scalar @{$padlocker} > 0) {
		$j_pulled = eval { return encode_json $pulled };
		$salty = join '', @{$pulled};
		$saved_pulled = &subs::note_decrypter($salty . $c->session('suds') . $salty, $padlock->{'credential'});
	}
	if ((scalar @{$padlocker} == 0) || (secure_compare( $j_pulled, $saved_pulled )) ) {
		$combo = eval { return decode_json $combo };
		$salt = join '', @{$combo};
		my $combination = eval { return encode_json $combo };
		$combo = &subs::note_encrypter($salt . $c->session('suds') . $salt,$combination);
		my $activity_timeout = &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) || '2h';
		$activity_timeout = &subs::time_abbrev_translator($activity_timeout);
		$c->session('padlock', $activity_timeout);
		&subs::db_delete('security', { level => 'padlock' });
		&subs::db_insert('security', { level => 'padlock', credential => $combo, timestamp => $timestamp, server_time => &subs::rightNow(), uuid => &subs::random_string_creator(30) });
		$c->render(json => { status => 'saved' });
	}
	else {
		$c->render(json => { status => 'failed cuz different'});
	}
};

post '/manager/security/padlock/delete' => sub ($c) {
	&subs::db_delete('security', { level => 'padlock' });
	&subs::db_delete('settings', { app => '__president', setting => 'pl_time' });
	&subs::db_delete('settings', { app => '__president', setting => 'padlock_pulls' });
	$c->render(text => 'ok');
};

post '/manager/security/padlock_pull' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $mode = $c->param('mode');
	my $digits = eval { return decode_json $c->param('digits') } || [];
	my $salt = join '', @{$digits};

	my $padlock = &subs::db_select('security', undef, { level => 'padlock' })->hashes->[0];
	unless ($padlock->{'credential'}) {
		&subs::db_delete('settings', { app => '__president', setting => 'pl_time' });
		&subs::db_delete('settings', { app => '__president', setting => 'padlock_pulls' });
	}

	my $combo = &subs::note_decrypter($salt . $c->session('suds') . $salt, $padlock->{'credential'});
	my $attempts = &subs::note_decrypter($c->session('suds'), &subs::setting_grabber({ app => '__president', setting => 'padlock_pulls' })) || 0;
	$attempts += 1;

	if ($attempts > 5) {
			&Websocket::send('server', { console => 'leave()' });
	}
	if (my $combination = eval { return decode_json $combo }) {
		my $success = 0;
		for (my $n = 0; $n <= 2; $n++) {
			if ($digits->[$n] == $combination->[$n]) {
				$success = 1;
			}
			if ($success == 0) {
				last;
			}
		}
		if ($success == 1) {
			# a hidden thing's padlock may only be turned at home
			if ($mode =~ /^(?:gallery|music|folders)$/ && !help_at_home()) {
				$c->render(json => { status => 'fail' });
				return;
			}
			$attempts = 0;

			my $activity_timeout = &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) || '-2h';
			$activity_timeout = abs &subs::time_abbrev_translator($activity_timeout);
			my $new_timeout = &subs::rightNow() + $activity_timeout;
			$c->session('pl_time' => $new_timeout);
			if ($mode eq 'gallery') {
				my $combo_unlock = &subs::note_encrypter($c->session('suds'), &subs::random_string_creator(255));
				&subs::setting_setter({ app => 'gallery', setting => 'combo_unlock', value => $combo_unlock });
				&Websocket::send('server', { console => '$("#gallery").attr("unlock", "' . $combo_unlock .'")', browser_tab_id => $c->param('browser_tab_id') });
				&Websocket::send('server', { console => 'imageViewer({ "view":"home" })', browser_tab_id => $c->param('browser_tab_id') });
			}
			if ($mode eq 'music') {
				my $combo_unlock = &subs::note_encrypter($c->session('suds'), &subs::random_string_creator(255));
				&subs::setting_setter({ app => 'music', setting => 'combo_unlock', value => $combo_unlock });
				&Websocket::send('server', { console => '$("#music").attr("unlock", "' . $combo_unlock .'")', browser_tab_id => $c->param('browser_tab_id') });
				&Websocket::send('server', { console => 'searchMusic()', browser_tab_id => $c->param('browser_tab_id') });
			}
			if ($mode eq 'folders') {
				my $combo_unlock = &subs::note_encrypter($c->session('suds'), &subs::random_string_creator(255));
				&subs::setting_setter({ app => 'folders', setting => 'combo_unlock', value => $combo_unlock });
				&Websocket::send('server', { console => '$("#folders").attr("unlock", "' . $combo_unlock .'")', browser_tab_id => $c->param('browser_tab_id') });
				&Websocket::send('server', { console => 'if (typeof foldersOpener === "function") { foldersOpener(); }', browser_tab_id => $c->param('browser_tab_id') });
			}
			else {
				&Websocket::send('server', { console => '$(\'#padlock_frame\').html(\'\'); $(\'#padlock_frame\').hide();$(\'#everything\').show();'});
				&subs::setting_setter({ app => '__president', setting => 'pl_time', value => &subs::encrypter($c->session('suds'), $new_timeout) });
			}

			$c->render(json => { status => 'success', pulled => $combo });
 			&remote_relay_request($c);
		}
	}
	else {
		if ($device eq 'mobile') {
			$c->stash('app' => 'customs');
			&take_picture($c, {
				app => 'customs',
				camera => 1
			});
			&take_picture($c, {
				app => 'customs',
				camera => 0
			});
		}
		else {
			&take_picture($c, {
				app => 'customs',
				camera => 'webcam'
			});
		}
		$c->session('app' => undef);
		$c->render(json => { status => 'fail' });
	}

	$attempts = &subs::note_encrypter($c->session('suds'),$attempts);
	&subs::setting_setter({ app => '__president', setting => 'padlock_pulls', value => $attempts });
};

sub padlock_time_extender($c) {
#	&subs::subprocessor(sub {
		my $session_timeout = $c->session('pl_time');
		my $server_time = &subs::rightNow();
		my $padlock = &subs::db_select('security', undef, { level => 'padlock' })->hashes;
		if ($c->session('authentication') eq 'approved' && $session_timeout > $server_time && scalar @{$padlock} > 0) {
			my $attempts = &subs::note_decrypter($c->session('suds'), &subs::setting_grabber({ app => '__president', setting => 'padlock_pulls' }));
			if ($attempts < 5) {
				my $activity_timeout = &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) || '-2h';
				$activity_timeout = abs &subs::time_abbrev_translator($activity_timeout);
				my $padlock_time = &subs::decrypter($c->session('suds'), &subs::setting_grabber({ app => '__president', setting => 'pl_time' }) );
				if ($padlock_time > $server_time) {
					my $new_time = $server_time + $activity_timeout;
					&subs::setting_setter({ app => '__president', setting => 'pl_time', value => &subs::encrypter($c->session('suds'), $new_time) });
					$c->session('pl_time' => $new_time);
				}
			}
		}
#	}, { name => 'padlock time extender' });
}

sub sms_message_send($digits,$message) {
	$digits =~ s/\S\d(?=\d{10})//;
	if (&subs::device_setter() eq 'mobile') {
		if ( $digits ) {
			$message =~ s/\$/\\\$/gi;
			`termux-sms-send -n $digits "$message"`;
		}
	}
	else {
		&subs::subprocessor(sub {
	    Mojo::IOLoop->reset;

			my $remote_machines = &subs::db_query('select * from remote_machines where connection=? and device=?', 'active', 'mobile')->hashes;
			foreach my $rm ( @{$remote_machines} ) {
				$rm = &remote_useragent_maker({ ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'}, rm => $rm });
				my $res = $rm->{'ua'}->post($rm->{'manager'} . '/manager/sms/message?digits=' . $digits . '&message=' . uri_encode $message);
				if (eval {decode_json $res}) {
					next;
				}
			}
		}, { name => 'sms msg send' });
	}
	return ($digits,$message);
}

post '/manager/sms/message' => sub($c) {
	my $digits = $c->param('digits');
	my $message = $c->param('message');

	my $sms = &sms_message_send($digits,$message);

	$c->render(json => $sms);

};

get '/manager/configure/sms_list_check' => sub ($c) {
	my $returner = &subs::sms_list_check();
	$c->render(text => $returner);
};

post '/manager/delete_app' => sub($c) {
	my $app = $c->param('app');
	my $uuid = $c->param('uuid');
	my $timestamp = $c->param('timestamp');
	my $type = $c->param('type');
	my $server_time = $c->param('server_time');
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		&remote_relay_request($c, { dissemination => 'yes' });
	}, { name => 'delete app remote relay' });
	my $deleter = &delete_app($app,$uuid,$server_time,'manual delete');
	&padlock_time_extender($c);

	my $cv = &centre_view_grabber({ c => $c, app => &subs::unformat_name($app), timestamp => $timestamp, cached => 'no' });
	$c->render(json => { centre_view => $cv, deleter => $deleter });

};

sub delete_app($app,$uuid,$server_time,$reason) {
	# The rows are fetched before the websocket send, not after it: send dials the
	# database, and the kept handle finishes whatever statement was left unfetched
	# on its way past, so a result read after it comes back empty. Fetched late,
	# this sub only ever removed the appointment from the page, never the table.
	my $appts = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes;
	&Websocket::send($app, { console => '$(\'appointment_detail[app="' . $app . '"][uuid="' . $uuid . '"]\').remove();'});
	my $status = '';
	if (scalar @{$appts} > 0) {

		# a transaction that paid an invoice left a payment on the invoice's
		# data; deleting the transaction takes the payment back out with it,
		# or the invoice stays paid by a row that no longer exists
		foreach my $app ( @{$appts} ) {
			&invoice_payment_deleter($app->{'uuid'});
		}

		foreach my $app ( @{$appts} ) {
			&subs::db_update('appointments', { status => 'deleting' }, { uuid => $app->{'uuid'}, app => $app->{'app'} });
			$status = $app->{'type'};
			&subs::db_delete('continent', { app => $app->{'app'}, uuid => $app->{'uuid'} });
			&subs::db_query('delete from continent where app = ? and uuid like ?', $app->{'app'}, $app->{'uuid'} . '%' );

			if ($app->{'file'} && $app->{'source'} ne 'music' && $app->{'account'} ne 'gallery' && $app->{'type'} ne 'view' && $app->{'type'} ne 'listen') {
				my $filings = eval { return decode_json $app->{'file'} } || [];
				foreach my $f (@{$filings}) {
					my $filing = $f->{'f'};
					&delete_file({ app => $app->{'app'}, app_uuid => $uuid, file_uuid => $f->{'uuid'}, reason => 'delete_app' });
					if ($f->{'mail_uuid'}) {
						$log->info('got the mail_uuid ' . $f->{'mail_uuid'});

						&subs::db_delete('mailbox', { uuid => $f->{'mail_uuid'} });
						&Websocket::send('tab', { console => '$(\'.mailbox_message[uuid="' . $f->{'mail_uuid'} . '"]\').remove();' });
					#	&subs::deletion_registration({ table => 'mailbox', uuid => $f->{'mail_uuid'}, scope => 'single', server_time => $f->{'server_time'} });
					}
				}
			}
			&subs::db_delete('appointments', { uuid => $app->{'uuid'} });
			# a deleted row takes its warehouse rows with it - the money move, the
			# balance anchor, and the stock movement it recorded (each is keyed to the
			# source uuid, so nothing else is touched)
			&subs::db_query('delete from warehouse where kind = ? and uuid = ?', 'money', $app->{'uuid'});
			&subs::db_query("delete from warehouse where kind = 'inventory' and app_uuid = ?", $app->{'uuid'});
			&subs::db_query("delete from warehouse where kind = 'stock' and app_uuid = ?", $app->{'uuid'});
		}

		&embedded_app_deleter({ appt_uuid => $uuid });
		my $sources = &subs::db_select('appointments', undef, { source_uuid => $uuid })->hashes;
		my %so_seen;
		foreach my $so ( @{$sources} ) {
			next if $so_seen{ $so->{'uuid'} }++;
			&embedded_app_deleter({ appt_uuid => $so->{'uuid'} });
			&delete_app($so->{'app'},$so->{'uuid'},$so->{'server_time'},'source deletion');
		}
		&Websocket::send('tab', { console => '$(\'.appointment_detail[app="' . $app . '"][uuid="' . $uuid . '"]\').remove();'});
		&deletion_registration({ table => 'appointments', app => $app, uuid => $uuid, scope => 'single', server_time => $server_time });
		&subs::vacuum($app);
		&subs::log_writer('deletion ' . $app . ' '  . $reason);

		&budget_runner($app);
		&centre_view_grabber({ c => &subs::controller_builder(), app => $app, timestamp => &subs::rightNow(), cached => 'no' });
	}
	return { appts => $appts, status => $status };
}

sub invoice_payment_deleter($uuid) {
	# called when an appointment is deleted: if it was the transaction a
	# payment on an invoice points at, the payment is unwound - removed from
	# the invoice's payments and its amount put back on the balance, and a
	# document marked completed reopens
	my $invoices = &subs::db_query("select * from appointments where type = ? and data like ?", 'invoice', '%' . $uuid . '%')->hashes;
	foreach my $inv ( @{$invoices} ) {
		my $data = eval { return decode_json $inv->{'data'} } || {};
		my $payments = $data->{'payments'} || [];
		my @kept = grep { ($_->{'appt_uuid'} || '') ne $uuid } @{$payments};
		next if scalar @kept == scalar @{$payments};
		my $reversed = 0;
		foreach my $p ( @{$payments} ) {
			$reversed += $p->{'amount'} if ($p->{'appt_uuid'} || '') eq $uuid && defined $p->{'amount'};
		}
		$data->{'payments'} = \@kept;
		$data->{'numbers'}->{'balance'} = ($data->{'numbers'}->{'balance'} || 0) + $reversed;
		my $inv_status = $inv->{'status'};
		$inv_status = 'open' if $inv_status eq 'completed' && $data->{'numbers'}->{'balance'} > 0;
		# encode_json is a list operator: without its own parentheses it eats the
		# rest of the hash, so status and server_time were never sent and the
		# balance was restored without the document reopening.
		&subs::db_update('appointments', { data => encode_json($data), status => $inv_status, server_time => &subs::rightNow() }, { app => $inv->{'app'}, uuid => $inv->{'uuid'} });
		$log->info('payment of ' . $reversed . ' reversed on ' . $inv->{'app'} . ' ' . $inv->{'uuid'} . ' (deleted ' . $uuid . ')');
		&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $inv->{'app'} . '\',\'' . $inv->{'uuid'} .'\');' });
	}
}

sub is_folder_empty {
	my $dirname = shift;
	opendir(my $dh, $dirname);# or die "Not a directory";
	return scalar(grep { $_ ne "." && $_ ne ".." } readdir($dh)) == 0;
}

sub delete_file($data) {
	my $file_uuid = $data->{'file_uuid'};
	return unless $data->{'file_uuid'};
	my $app_uuid = $data->{'app_uuid'};
	my $app = $data->{'app'};

	my $appt = &subs::db_select('appointments', undef, { app => $app, uuid => $app_uuid })->hashes->[0];
	my $files = eval { return decode_json $appt->{'file'} } || [];
	foreach my $file ( grep { $_->{'uuid'} eq $file_uuid } @{$files} ) {
		my $filing = $file->{'f'};
		my $thumb = $file->{'thumb'};
		if ($file->{'att'}) {
			my $att_file = &subs::db_select($file->{'att'}, undef, { uuid => $file->{'att_uuid'}, app => $appt->{'app'} })->hashes->[0];

			my $atf = eval { return decode_json $att_file->{'file'} } || [];
			@{$atf} = grep { $_->{'uuid'} ne $file->{'uuid'} } @{$atf};

			my $jaf = encode_json $atf;
			&subs::db_update($file->{'att'}, { file => $jaf, server_time => &subs::rightNow() }, { uuid => $att_file->{'uuid'}, app => $att_file->{'app'} });
		}

		if ($file->{'function'} eq 'signatorial') {
			my $signatorials = eval { return decode_json &subs::setting_grabber({ app => 'customs', setting => 'signatorials' }) } || [];
			@{$signatorials} = grep { $_->{'uuid'} ne $file->{'uuid'} } @{$signatorials};
			my $jsignatorials = encode_json $signatorials;
			&subs::setting_setter({ app => 'customs', setting => 'signatorials', value => $jsignatorials });
		}
		elsif ($file->{'function'} eq 'receipt') {
			my $receipts = eval { return decode_json &subs::setting_grabber({ app => 'budget', setting => 'receipts' }) } || [];
			@{$receipts} = grep { $_->{'uuid'} ne $file->{'uuid'} } @{$receipts};
			my $jreceipts = encode_json $receipts;
			&subs::setting_setter({ app => 'budget', setting => 'receipts', value => $jreceipts });
		}
		elsif ($file->{'function'} eq 'map') {
			my $maps = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps' }) } || [];
			@{$maps} = grep { $_->{'uuid'} ne $file->{'uuid'} } @{$maps};
			my $jmaps = encode_json $maps;
			&subs::setting_setter({ app => 'travel', setting => 'maps', value => $jmaps });
		}
		elsif ($file->{'function'} eq 'diagram') {
			my $diagrams = eval { return decode_json &subs::setting_grabber({ app => 'handbook', setting => 'diagrams' }) } || [];
			@{$diagrams} = grep { $_->{'uuid'} ne $file->{'uuid'} } @{$diagrams};
			my $jdiagrams = encode_json $diagrams;
			&subs::setting_setter({ app => 'handbook', setting => 'diagrams', value => $jdiagrams });
		}
		elsif ($file->{'function'} eq 'background') {
			my $backgrounds = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
			@{$backgrounds} = grep { $_->{'uuid'} ne $file->{'uuid'} } @{$backgrounds};
			my $jbackgrounds = encode_json $backgrounds;
			&subs::setting_setter({ app => 'marker', setting => 'background', value => $jbackgrounds });
		}

		if ($thumb && -e $thumb) {
			`shred -u $thumb`;
			my @folder = split '/', $thumb;
			pop @folder;
			my $folder = join '/', @folder;
			if (&is_folder_empty($folder)) {
				rmdir( $folder );
			}
		}

		if (-e $filing) {
			my $file = $filing;
			`shred -u $file`;
			my @folder = split '/', $file;
			pop @folder;
			my $folder = join '/', @folder;

			my $thumb_folder = $folder . '/thumbs';
			if (-e $thumb_folder) {
				if (&is_folder_empty($thumb_folder)) {
					rmdir( $thumb_folder );
				}
			}

			if (&is_folder_empty($folder)) {
				rmdir( $folder );
			}
		}
	}
	@{$files} = grep { $_->{'uuid'} ne $file_uuid } @{$files};
	my $jfiles = encode_json $files;
	if (scalar @{$files} == 0 && $data->{'reason'} ne 'delete_app' && grep { $appt->{'type'} eq $_ } qw/image video scan/) {
		&delete_app($app,$app_uuid,$appt->{'server_time'},'file deletion');
	}
	&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $jfiles }, { app => $app, uuid => $app_uuid });
	&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $app_uuid .'\');'});
	&deletion_registration({ table => 'appointments', app => $app, uuid => $app_uuid, file_uuid => $file_uuid, scope => 'file', server_time => $appt->{'server_time'} });
}

post '/manager/delete_file' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	&delete_file({ app => $app, file_uuid => $file_uuid, app_uuid => $app_uuid });

	$c->render(json => { app => $app, file_uuid => $file_uuid, app_uuid => $app_uuid });
};

sub deletion_registration($data) {
	# Record one durable tombstone. It stays in sync_log until every remote
	# machine has confirmed reading past it, so an offline machine still learns
	# of the deletion whenever it next connects.
	&subs::tombstone_writer({
		table => $data->{'table'}, app => $data->{'app'},
		uuid => $data->{'uuid'}, scope => $data->{'scope'},
		additional => $data->{'additional'},
	});
	my $app = $data->{'app'};
	my $uuid = $data->{'uuid'};
	my $scope = $data->{'scope'};
	my $table = $data->{'table'};
	my $server_time = $data->{'server_time'};
	my $additional = $data->{'additional'};
	my $remote_machines = &subs::db_select('remote_machines')->hashes;
	foreach my $rm ( @{$remote_machines} ) {
		my $deletions = eval { return decode_json $rm->{'deletions'} } || [];
		push @{$deletions}, { table => $table, app => $app, uuid => $uuid, scope => $scope, initialization => &subs::rightNow(), server_time => $server_time, additional => $additional };
		my $del = encode_json $deletions;
		&subs::db_update('remote_machines', { deletions => $del }, { uuid => $rm->{'uuid'}, ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'} });
	}
}

sub deletion_performer($json) {
	my $deletions = eval { return decode_json $json } || [];
	my $returner = [];
	if (scalar @{$deletions} == 0) { return []; }
	foreach my $deletion ( @{$deletions} ) {
		if ($deletion->{'table'} eq 'appointments') {
			if ($deletion->{'scope'} eq 'single') {
				&delete_app($deletion->{'app'},$deletion->{'uuid'},$deletion->{'server_time'},'deletion performer single');
			}
			elsif ( $deletion->{'scope'} eq 'vacuum' ) {
				&subs::vacuum_app($deletion->{'app'});
			}
			elsif ( $deletion->{'scope'} eq 'file' ) {
				&delete_file({ app => $deletion->{'app'}, app_uuid => $deletion->{'uuid'}, file_uuid => $deletion->{'file_uuid'} });
			}
		}
	#	elsif ($deletion->{'table'} eq 'settings') {
	#		if ($deletion->{'subsetting'}) {
	#			&subs::setting_deleter({ app => $deletion->{'app'}, setting => $deletion->{'setting'}, subsetting => $deletion->{'subsetting'} });
	#		}
	#		else {
	#			&subs::setting_deleter({ app => $deletion->{'app'}, setting => $deletion->{'setting'} });
	#		}
	#	}
		else {
			&subs::db_delete($deletion->{'table'}, { uuid => $deletion->{'uuid'} });
		}
		push @{$returner}, $deletion;
	}
	return $returner;
}

get '/manager/edit_app' => sub($c) {
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $select = &subs::db_select('appointments', undef, { app => $app, uuid => $uuid, timestamp => $timestamp })->hashes->[0];
	my $s = $c->session('suds');
	foreach my $note_type (qw/start_notes notes end_notes/) {
		$select->{$note_type} = &subs::note_decrypter($s, $select->{$note_type},$select->{'ost'}) if eval { &subs::note_decrypter($s, $select->{$note_type},$select->{'ost'}) };
	}
	my $appts = &log_reader({ app => $app, view => 'appointment_display' });
	$c->render(template => 'apps/edit_app', app => $select, appts => $appts);
};

post '/manager/edit_app' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
#	&subs::cache_delete({ app => $app, context => 'template' });
	my $server_time = &subs::rightNow();
	my $uuid = $c->param('uuid');
	my $app_name = &subs::unformat_name($c->param('app_name'));
	my $account = &subs::unformat_name($c->param('account'));
	my $project = &subs::unformat_name($c->param('project'));
	my $timestamp = $c->param('timestamp');
	my $duration = &subs::time_abbrev_translator($c->param('duration'));
	my $warranty = $c->param('warranty');
	my $movement = $c->param('movement');
	my $amount = $c->param('amount');
	my $tax = $c->param('tax');
	my $aux = $c->param('aux');
	my $aux_description = $c->param('aux_description');
	my $has_tax = $c->param('has_tax');
	my $has_totes = $c->param('has_totes');
	my $state = $c->param('state');
	my $total = $c->param('total');
	my $manufacturer = $c->param('manufacturer');
	my $vendor = $c->param('vendor');
	my $unit = $c->param('unit');
	my $quantity = $c->param('quantity');
	my $item = $c->param('item');
	my $model = $c->param('model');

	my $init = &subs::setting_initializer($app_name,$server_time);
	$app_name = $init->{'app'};
	my ($start_notes,$notes,$end_notes);
	$start_notes = &subs::note_encrypter($c->session('suds'),$c->param('start_notes')) if $c->param('start_notes');
	$notes = &subs::note_encrypter($c->session('suds'),$c->param('notes')) if $c->param('notes');
	$end_notes = &subs::note_encrypter($c->session('suds'),$c->param('end_notes')) if $c->param('end_notes');
	my $seen = 'yes';
	if ($timestamp > $server_time) {
		$seen = undef;
	}
	my $data = {
		timestamp => $timestamp,
		duration => $duration,
		warranty => $warranty,
		seen => $seen,
		app => $app_name,
		account => $account,
		project => $project,
		start_notes => $start_notes,
		notes => $notes,
		end_notes => $end_notes,
		movement => $movement,
		amount => $amount,
		tax => $tax,
		aux => $aux,
		aux_description => $aux_description,
		total => $total,
		manufacturer => $manufacturer,
		vendor => $vendor,
		unit => $unit,
		quantity => $quantity,
		item => $item,
		model => $model,
		has_tax => $has_tax,
		has_totes => $has_totes,
		'state' => $state,
		server_time => $server_time
	};
	my $sdata = {};
	my $appt = &subs::db_select('appointments', undef, { uuid => $uuid })->hashes->[0];
	if ($appt->{'uuid'}) {
		foreach my $k ( keys %{$data} ) {
			if ($appt->{$k} ne $data->{$k}) {
				$sdata->{$k} = $data->{$k};
			}
		}

		&subs::db_update('appointments', $sdata,
		{
			uuid => $uuid,
			app => $app
		});
	}

	my $cv = &centre_view_grabber({ c => $c, app =>&subs::unformat_name($app), timestamp => $timestamp, cached => 'no' });
	&budget_runner($app);
	&padlock_time_extender($c);
	&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $app . '\',\'' . $uuid .'\');'});
	$c->render(text => 'ok');
};

get '/manager/configure/adopt_app' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $timestamp = $c->param('timestamp');
	my $scope = $c->param('scope') || 'h';
	my $bt = &subs::ago_calc($scope, $timestamp);
	my $misc_settings = &misc_setting_list();
	my $html;
	$c->param('duty' => 'adoption');
	my @seen_files;
	foreach my $ms ( keys %{$misc_settings->{$device}} ) {
		if ($ms =~ /_location$/) {
			my $folder_name = $ms;
			$folder_name =~ s/_location$//gi;
			my $folder = &subs::home($misc_settings->{$device}->{$ms} . '/' . $app);

			my @files = split /\n/, `ls $folder`;

			if (scalar @files > 0) {
				$html .= '<h3>' . &subs::format_name($folder_name) . ':</h3> ' . $folder . '<br>';
				foreach my $file ( @files ) {
					next if grep { $_ eq $file } @seen_files;
					push @seen_files, $file;
					my $full_file = $folder . '/' . $file;
					my $file_q = &subs::db_query('select * from appointments where app = ? and file like ? and file is not null', $app, '%' . $file . '%')->hashes;
					if (scalar @{$file_q} == 0) {
						$c->param('file' => $full_file);
						my $job = &rock_and_roll($c);
						if ($file =~ /\.jpg|\.png|\.bmp/) {
							my $image = $job->{'image'};
							$html .= '<img class="gigantic_thumb adopt_file" type="image" app="' . $app . '" timestamp="' . $job->{'timestamp'} . '" file="' . $full_file . '" src="' . $image . '">';
						}
						elsif ($file =~ /\.mpg|\.webm|\.mp4/) {
							$c->param('file' => $full_file);
							my $job = &rock_and_roll($c);
							my $image = $job->{'image'};
							$html .= '<video controls loop class="gigantic_thumb adopt_file" type="video" app="' . $app . '" timestamp="' . $job->{'timestamp'} . '" file="' . $full_file . '" src="/file_open?timestamp=' . $job->{'timestamp'} . '&file=' . $full_file . '"></video>';
						}
					}
				}
			}
		}
	}
	$html .= '<br><br><img src="/images/decipherable/adopt.png" class="medium_thumb" app="' . $app . '" id="adopt_app_confirm">&nbsp;&nbsp;<img src="/images/make believe/cancel_button.png" id="alert_cancel" class="medium_thumb">';
	$c->render('text' => $html);
};

post '/manager/configure/adopt_app_confirm' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $files = $c->param('files');
	my $timestamp = $c->param('timestamp');

	$files = eval {return decode_json $files } || [];
	my $push_files = [];
	my $upload_type;
	foreach my $file ( @{$files} ) {
		my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $file->{'file'}, app => $app, type => $file->{'type'}, is_thumb => 1 });
		my $data = { server_time => $file->{'timestamp'}, f => $file->{'file'}, uuid => &subs::random_string_creator(8), type => $file->{'type'}, thumb => $destination . $asset };
		$data = &thumbnail_creator($data);
		push @{$push_files}, $data;
		$upload_type = $file->{'type'};

	}
	my $jfiles = encode_json $push_files;
	&appointment_writer($c,{
		app => $app,
		file => $jfiles,
		timestamp => $timestamp,
		type => $upload_type
	});
	$c->render('text' => 'ok');
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });
};

get '/manager/clothesline' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $project = &subs::unformat_name($c->param('project'));
	my $account = &subs::unformat_name($c->param('account'));
	my $time_plinkos = &clothesline_calculator($app);
	my $cl = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'clothesline' })} || {};
	my $html = $c->render_to_string(template => 'apps/clothesline', app => $app, cl => $cl , time_plinkos => $time_plinkos );
	&subs::hang_to_dry();
	$c->render(json => { html => $html});
};


post '/manager/clothesline' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	if ($c->param('is_json')) {
		$value = eval { return decode_json $value } || [];
	}
	my $cl = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'clothesline' })} || {};
	$cl->{$setting} = $value;
	my $jcl = encode_json $cl;
	&subs::setting_setter({ app => $app, setting => 'clothesline', value => $jcl });
	&subs::hang_to_dry();
	$c->render(json => $cl);
};

sub clothesline_calculator($app) {
#	my $appts = &subs::db_select('appointments', undef, { app => $app })->hashes;
	my $appts = &subs::db_query('select * from appointments where app = ? order by timestamp desc limit 1000', $app)->hashes;
	my $time_plinkos = clone $gb::time_plinkos;

	foreach my $appt ( @{$appts} ) {
		my $time = localtime($appt->{'timestamp'} / 1000);
		for (my $n = 0; $n <= 8; $n++) {
			my $ft = $time->[$n];
			if ($n == 2) {
				if ($ft == 0) {
					$ft = '12am';
				}
				elsif ($ft >= 12) {
					if ($ft == 12) { $ft = 24; }
					$ft = ($ft - 12) . 'pm';
				}
				elsif ($time->[$n] > 0 && $time->[$n] < 13) {
					$ft .= 'am';
				}
			}
			if ($n == 4) { $ft = $time->monname; }
			if ($n == 5) { $ft += 1900; }
			if ($n == 6) { $ft = $time->wdayname; }
			push @{$time_plinkos->[$n]->{'clothes'}}, { formatted => $ft, value => $time->[$n] };
		}
	}
	foreach my $tp ( @{$time_plinkos} ) {
		foreach my $cl ( @{$tp->{'clothes'}} ) {
			my @seen = grep { $_->{'formatted'} eq $cl->{'formatted'} } @{$tp->{'clothes'}};
			if (scalar @seen >= 2) {
				$tp->{'reoccuring'}->{$cl->{'formatted'}} = [] unless $tp->{'reoccuring'}->{$cl->{'formatted'}};
				push @{$tp->{'reoccuring'}->{$cl->{'formatted'}}}, $cl;
			}
		}
	}
	&subs::hang_to_dry();
	return $time_plinkos;
}


get '/manager/volume_control' => sub($c) {
	my $return_volume = '[]';
	my $stream = $c->param('stream');
	my $volume = $c->param('volume');
	my $max = $c->param('max');
	my $card = $c->param('device');
	my $remote_machines = &subs::db_select('remote_machines', undef, { connection => 'active' })->hashes;
	my ($json_vol,$md);

	if ($card && lc $card ne 'local' && grep { $_->{'uuid'} eq $card } @{$remote_machines}) {
		$c->param('device', 'local');
		$c->param('remote_uuid', $card);
		my $jdata = &remote_relay_request($c);
		my $data = eval { return decode_json $jdata } || {};
		$json_vol = $data->{'volumes'};
		$md = eval { return decode_json $data->{'md'} } || {};
	}
	else {
		if ($stream && $volume) {
			if ($device eq 'mobile') {
				$stream = lc $stream;
				`termux-volume $stream $volume`;
			}
			else {
				`amixer set $stream $volume%`;
			}
		}
		if ($device eq 'mobile') {
			$return_volume = `termux-volume`;
		}
		else {
			foreach my $control ( qw/Master Capture/ ) {
				my $amixer = `amixer get $control`;
				my @lines = split /\n/, $amixer;

				my $volume;
				foreach my $l ( @lines ) {
					if ($l =~ /Left:/gi) {
						my @p = split ' ', $l;
						my $p = $p[-2];
						$p =~ s/[^0-9]//gi;
						$volume = $p;
					}
				}
				push @{$json_vol}, { stream => $control, volume => $volume, max_volume => 100 };
			}

		}
		if ($device eq 'mobile') {
			$json_vol = decode_json $return_volume;
		}

		foreach my $j ( @{$json_vol} ) {
			$j->{'stream'} = &subs::format_name($j->{'stream'});
		}
		my $ws_watcher = &subs::home('~/.president/ws_watcher');
		$md = eval { return decode_json read_file($ws_watcher) } || {};
	}

	$c->render( json => { volumes => $json_vol, remote_machines => $remote_machines, md => $md });

};

post '/manager/clothesline' => sub($c) {
	my $app = $c->param('app');
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $timestamp = $c->param('timestamp');
	my $cl = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'clothesline' })} || {};

	$c->render(json => $cl);
};

post '/manager/calculate' => sub($c) {
	my $formula = $c->param('formula');
	if ($formula =~ /=/gi) {
		my @formulas = split '=', $formula;
		$formula = $formulas[-1];
	}
	my ($evaluation,$uom,$format);
	($formula,$evaluation,$uom,$format) = &formula_calculator($formula);

	$c->render(json => { format => $format, formula => $formula, evaluation => $evaluation, uom => $uom });
};

sub formula_calculator($formula) {
	my @formula = split / /, $formula;
	my ($evaluation,$uom,$format);
	my $formulas = [];
	if ($formula =~ /[a-zA-Z]/) {
		for (my $n = 0; $n <= scalar @formula; $n++ ) {
			if ($formula[$n] eq 'to') {
				my $pre = $formula[$n - 1];
				my $pre_unit = $pre;
				my $pre_number = $pre;
				$pre_number =~ s/[A-Za-z]//gi;
				$pre_unit =~ s/[0-9.-]//gi;

				my $post = $formula[$n + 1];
				my $post_number = $post;
				my $post_unit = $post;

				$post_number =~ s/[A-Za-z]//gi;
				$post_unit =~ s/[0-9.-]//gi;

				my $post_measure = $gb::measures->{$post_unit};
				unless ($post_measure) {
					foreach my $pu ( ( lc $post_unit, uc $post_unit ) ) {
						$post_measure = $gb::measures->{$pu};
						if ($post_measure->{'name'}) { last; }
					}
				}



				foreach my $for ( @{$gb::measures->{$pre_unit}->{'formulas'}} ) {
					if ($for =~ /\Q$post_unit/gi) {
						$for =~ s/x/\Q$pre_number/gi;
						$for =~ s/\Q$post_unit//gi;
						$for =~ s/\\//gi;

						push @{$formulas}, $for;
						$evaluation = eval  $for;
						last if $post_unit eq $post;
						if ($gb::measures->{$post_unit}->{'format'}) {
							$format = $gb::measures->{$post_unit}->{'format'};
						}
						else {
							$format = '0.000';
						}
						$uom = $post_unit;
					}
				}

#				foreach my $for ( @{$gb::measures->{$post_unit}->{'formulas'}} ) {
#					if ($for =~ /\Q$pre_unit/gi) {
#						$for =~ s/x/\Q$pre_number/gi;
#						$for =~ s/\Q$pre_unit//gi;
#						$for =~ s/\\//gi;
#						push @{$formulas}, $for;
#						$evaluation = eval { $for };
#						if ($gb::measures->{$post_unit}->{'format'}) {
#							$format = $gb::measures->{$post_unit}->{'format'};
#						}
#						else {
#							$format = '0.000';
#						}
#						$uom = $post_unit;
#					}
#				}
			}
		}
	}
	else {
		$evaluation = eval $formula;
	}
	return ($formula,$evaluation,$uom,$format);
}


post '/manager/keyboard' => sub($c) {
	my $toggle = $c->param('toggle');
	my $remote_uuid = $c->param('remote_uuid');
	my $remoted = $c->param('remoted');
	my $mirror = $c->param('mirror');
	my $remote_control = &subs::setting_grabber({ app => 'me', setting => $toggle . '_machine' });
	my $remote_machines = &subs::remote_machine_lister();
	my ($remote_kb,$kb);
	if ($remote_uuid && !$remoted || $remote_control) {


		$remote_uuid = $remote_uuid && scalar @{$remote_machines} ? $remote_uuid : $remote_control;
		my $jremote = encode_json $remote_machines;

		$remote_kb = eval { return &Manager::remote_relay_request($c, { remote_uuid => $remote_uuid }) };
	}
	$kb = &keyboard_maker($c);

	$c->render(json => { keyboard => $kb, remote_keyboard => $remote_kb });
};

sub keyboard_maker($c) {
	my $timestamp = $c->param('timestamp');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $remote_machines = $c->param('remote_machines');
	my $remote_control = $c->param('remote_control');
	my $toggle = $c->param('toggle');
	my $accts = [];
	my $projs = [];
	my $accounts = &subs::db_query("select * from settings where (setting = ? or setting =?) and value=?",'pos', 'mab', 'account');
	my $acc = $accounts->hashes;
	my $keys = {};
	my $measures = clone $gb::measures;
	if ($toggle eq 'keyboard' || $toggle eq 'calculator') {
		foreach my $key (@{$gb::inputs}) {
			$keys->{$key->{'c'}} = &subs::random_string_creator();
		}
		foreach my $key (keys %{$measures}) {
			if ( $keys->{$key} ) {
				my $data = clone $measures->{$key};
				$key = '_' . $key;
				$measures->{$key} = $data;
			}
			$keys->{$key} = $key;
		}
		my $key_cutter = &subs::encrypter($c->session('suds'), encode_json($keys));
		&subs::setting_setter({ app => 'keyboard', setting => $toggle, value => $key_cutter, timestamp => $timestamp, browser_tab_id => $browser_tab_id });
	}
	if ($toggle eq 'delorean') {
		foreach my $a ( reverse @{$acc} ) {
			push @{$accts},$a unless grep { $_->{'app'} eq $a->{'app'}} @{$accts};
			$a->{'formatted_name'} = &subs::format_name($a->{'app'});
		}
		my $projects = &subs::db_query("select * from settings where (setting = ? or setting = ?) and value=?",'pos', 'mab', 'project');
		my $proj = $projects->hashes;

		foreach my $a ( reverse @{$proj} ) {
			push @{$projs},$a unless grep { $_->{'app'} eq $a->{'app'}} @{$projs};
			$a->{'formatted_name'} = &subs::format_name($a->{'app'});
		}
	}

	my ($av_data);
	if ($c->param('avData') && $toggle eq 'walkboy') {
		$av_data = decode_json($c->param('avData'));

		foreach my $av (@{$av_data}) {
			if ($av->{'kind'} eq 'audioinput') {
				$av->{'icon'} = 'microphone';
			}
			elsif ($av->{'kind'} eq 'videoinput') {
				if ($av->{'label'} =~ /front/gi) {
					$av->{'icon'} = 'camera front';
				}
				else {
					$av->{'icon'} = 'camera back';
				}

			}
			elsif ($av->{'kind'} eq 'audiooutput') {
				$av->{'icon'} = 'speaker';
			}
		}
	}
	my $websockets;
	if ($toggle eq 'sessions' || $toggle eq 'controller') {
		my $web_query = &subs::db_query('select * from websockets where browser_tab_id = ?',$browser_tab_id);
		$websockets = $web_query->hashes;
	}
	my $notifications;
	if ($toggle eq 'notifications') {
		$notifications = &notification_grabber({});
	};
	my $config = &subs::config_reader();
	my $remote_connect = $gb::ws;
	my $kb = $c->render_to_string(
		browser_tab_id => $browser_tab_id,
		accounts => $accts,
		projects => $projs,
		template => 'keyboard',
		'keys' => $keys,
		toggle => $toggle,
		device => $device,
		av_data => $av_data,
		websockets => $websockets,
		notifications => $notifications,
		remote_machines => $remote_machines,
		remote_control => $remote_control,
		config => $config,
		manager_file => &manager_file_maker($c->session('name')),
		pseudonyms => &pseudonym_maker('viewer', ''),
		measures => $measures,
		ws => $gb::ws,
	);
	return $kb;
}

get '/manager/keyboard/config' => sub($c) {
	my $toggle = $c->param('toggle');
	my $remote_uuid = $c->param('remote_uuid');
	my $remoted = $c->param('remoted');
	my $returner = {};
	if ($remote_uuid && !$remoted) {
		$returner = &Manager::remote_relay_request($c);
		$returner = eval { return decode_json $returner } || {};
	}
	else {

		$returner->{'html'} = $c->render_to_string(
			template => 'keyboard_config',
			toggle => $toggle,
			remote_uuid => $remote_uuid
		);
	}
	$c->render(json => $returner);
};

sub manager_file_maker($session_name = '') {
	my ($my_name,$computer_name,$hostname,$hostnamer,$database_name);
	my ($db,$database) = &subs::database_grabber();
	$hostname = `hostname`;
	chomp $hostname;
	$hostnamer = eval { return &subs::db_select('devices', ['name'], { hostname => $hostname } )->hash->{name} };
	$my_name = $session_name || &subs::setting_grabber({ app => 'me', setting => 'my_name' });
	$computer_name = &subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' });
	$database_name = $database;
	$database_name =~ s/^database\///;
	$database_name =~ s/.db$//gi;
	my @database_name = split '/', $database_name;
	$database_name = $database_name[-1];

	return ($my_name || $hostnamer || $hostname) . '@' . $database_name . '.' . ($computer_name || $hostname);

};

get '/manager/keyboard_alias' => sub($c) {
	my $key = $c->param('key');
	my $toggle = $c->param('toggle');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $value = &subs::db_select('settings', ['value','timestamp'], { app => 'keyboard', setting => $toggle, browser_tab_id => $browser_tab_id })->hash;
	my $key_cutter = &subs::decrypter($c->session('suds'),$value->{'value'});
	$key_cutter = decode_json $key_cutter;
	foreach my $k (keys %{$key_cutter}) {
		if ($key_cutter->{$k} eq $key) {
			$key = $k;
		}
	}
	my $path = './public/icons/lettering/' . $key . '.png';
	if (! -e $path) {
		$path = './public/icons/lymeboard' . $key . '.png';
		if (! -e $path) {
			my @b = grep { $_->{'c'} eq $key } @{$gb::inputs};
			if ($b[0]->{'img'}) {
				$path = './public/icons/lymeboard/' . lc $b[0]->{'img'} . '.png';
			}
		}
	}
	my $paths = Mojo::File->new($path);
	$c->render_file('filepath' => $paths->to_string);
};

post '/manager/keyboard_presser' => sub($c) {

	my $key = $c->param('key');
	my $toggle = $c->param('toggle');
	my $shift = $c->param('shift');
	my $ctrl = $c->param('ctrl');
	my $cushion = $c->param('cushion');
	my $fn = $c->param('fn');
	my $timestamp = $c->param('timestamp');
	my $destination = $c->param('destination');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $value = &subs::db_select('settings', ['value','timestamp'], { app => 'keyboard', setting => $toggle, browser_tab_id => $browser_tab_id })->hash;
	my $key_cutter = &subs::decrypter($c->session('suds'),$value->{'value'});
	$key_cutter = decode_json $key_cutter;
	foreach my $k (keys %{$key_cutter}) {
		if ($key_cutter->{$k} eq $key) {
			$key = $k;
			$key = uc $key if $shift eq 'yes';
		}
	}
	if ($cushion) {
		$key = $cushion . $key . $cushion;
	}
	&Websocket::send('server', { key => $key, origin => $browser_tab_id, destination => $destination, toggle => $toggle, timestamp => $timestamp });
  $c->render(json => { key => $key });
};


get '/manager/say_it' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $words = $c->param('words');
	my $voice = $c->param('voice');
	&subs::say_it($words, $voice);
	$c->render(text => 'said ' . $words);
	&Websocket::send('server', { json => { type => 'command', command => 'say_it', params => $words, timestamp => $timestamp } });
};



sub lock_screen($c) {
	if ($c) {
		my $authentication = $c->session('authentication');
		if (-e $database && $device eq 'mobile') {
		}
	}
}


sub unlock_screen($c) {
	my $authentication = $c->session('authentication');
	if (-e $database && $device eq 'mobile') {
		my $finger = `termux-fingerprint`;
		if (my $fingerprint = eval { return decode_json $finger }) {
			if ($fingerprint->{'auth_result'} eq 'AUTH_RESULT_SUCCESS') {
				$c->session('authentication' => 'approved');
			}
			else {
				$c->session('authentication' => 'rejected');
			}
		}
	}
}



sub notification_sender($m,$db) {
	my $origin = &subs::format_name(&subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' })) ||&subs::shorthand_name(`hostname`);

	my $message = $m->{'message'};
	my ($database,$sql);
	($db,$database,$sql) = &subs::database_grabber();
	my $app = &subs::unformat_name($m->{'app'} || '');
	$m->{'settings'} = &subs::settings_grabber({ app => $app, settings => [
		'start_notification_text', 'stop_notification_text', 'budget_notification_text', 'notification_text',
		'start_notification_sound', 'stop_notification_sound', 'budget_notification_sound', 'notification_sound'
	] }) unless $m->{'settings'};
	my $title = ($origin) . ': ' . $m->{'title'};

	$m->{'timestamp'} = &subs::rightNow();
	# the uuid has to exist before the live notification is rendered: the X button
	# carries it and the stored row is keyed by it, and they have to match. Callers
	# that do not supply one used to land here with uuid "", so the rendered X had
	# nothing to remove and the row could not be cleared
	$m->{'uuid'} ||= &subs::random_string_creator(20);
	my $sound = $m->{'sound'} || 'ding.mp3';
	my $sound_file = $m->{'settings'}->{$m->{'type'} . '_notification_sound'} || './public/sounds/notifications/' . $sound;
	my $words = $m->{'words'} || $m->{'message'} || $m->{'settings'}->{$m->{'type'} ? $m->{'type'} . '_notification_text' : 'notification_text'};
	if ($m->{'synth'}) {
		&subs::subprocessor(sub {
			&subs::run_command($m->{'synth'} . ' &');
			if ($m->{'words'}) {
				&subs::say_it($m->{'words'});
			}
		}, { name => "Audio file player" });
	}
	else {
		&subs::subprocessor(sub {
			if ($sound) {
				my $co = 'play -q ' . $sound_file;
				`$co`;
			}
			if ($words) {
				&subs::say_it($words);
			}
		}, { name => "Synth player" });
	}

	my $image;
	my $pwd = `pwd`;
	chomp $pwd;
	if ($m->{'image'}) {
		$image = $pwd . '/public' . $m->{'image'};
	}
	else {
		$image = &subs::setting_grabber({ app => &subs::unformat_name($m->{'title'}), setting => 'main_image' });
		unless (-e $image) {
			$image = $pwd . '/public/images/jonathans/logo red yellow.png';
		}
	}
	$image =~ s/ /\\ /gi;
	if ($device eq 'mobile') {
		my $id = &subs::random_string_creator();
		my $url = 'https://127.0.0.1:' . $ENV{PORT_AHOY} . '/manager?app=' . $m->{'app'} . '&timestamp=' . $m->{'timestamp'};
		`echo "$message" | termux-notification -i $id -t "$title" --vibrate "200,150,200,150" --image-path $image`;# --action termux-open "$url"`;# --on-delete "$pwd/scripts/app_displayer.pl '$app' close"`;
	}
	elsif ( eval { $sql->db } && $sql->dsn !~ /:$/) {

		my $c = &subs::controller_builder();
		my $content = $c->render_to_string(
			n => $m,
			template => 'notification',
		);
		if ($m->{'role'} ne '0') {
			&Websocket::send('server', {
				app => $m->{'app'},
				type => 'notification',
				title => $m->{'title'},
				role => $m->{'role'} || 'guest',
				message => $m->{'message'},
				icon => $m->{'image'},
				timestamp => $m->{'timestamp'},
				html => $content
			});
		}

	}
	foreach my $embedded (qw/ watch teletype /) {
		my $watch = &subs::device_lister($m->{'timestamp'},$embedded);
		if (eval {$watch->{'ip'}}) {

			my $ping = 'timeout .2 ping -c 1 ' . $watch->{'ip'};
			my $ping_test = `$ping`;
			if ($ping_test =~ /ttl/gi) {
				my $ua = Mojo::UserAgent->new();
				$ua->connect_timeout(1);
				my $watch_home = 'http://' . $watch->{'ip'} . ':' . $config->{'port'} . '/notification?title=' . $title .
					'&notification=' . $message . '&sound=/' . $sound . '&sound_file=' . $sound_file;
				&subs::subprocessor(sub {
					my $res = eval { return $ua->insecure(1)->get($watch_home)->result };
				}, { name => "Watch notification sender" });
			}
		}
	}
	if (eval { $sql->db } && $sql->dsn !~ /:$/) {
		my $db = $sql->db;

		&subs::db_insert('notifications', {
			app => $m->{'app'},
			role => $m->{'role'} || 3,
			title => $m->{'title'},
			image => $m->{'image'},
			message => $m->{'message'},
			timestamp => $m->{'timestamp'},
			uuid => $m->{'uuid'}
		});
	}

}

sub authentication_passer($c) {
	my $server_time = &subs::rightNow();

	my $authentication = $c->session('authentication') || 'revoked';
	if ($c->session('authentication') eq 'denial' || $c->session('reject_count') > 3 || ($c->stash('no') && $c->stash('no') == 1)) {
		my $denial = $c->render(template => 'guest_layouts/denial', message => '... and fuck you too!');
		$c->session('authentication' => 'fuck you');
		$authentication = 'denial';
		$c->rendered;
		return;
	}
	elsif ($authentication eq 'approved' && $c->session('server_time') > $server_time - 5100) {
		$c->session('server_time' => $server_time);
		return $authentication;
	}

	$c->session('server_time' => $server_time);
	my $suds = $c->session('suds');
	my $dob = $c->session('database');
	my $name = $c->param('name');
	my $warranty = $c->session('warranty');

	my $visitor = $c->tx->local_address eq $c->tx->remote_address ? 'Me' : ($c->param('manager_file') || $c->tx->remote_address);
	my $string = $c->tx->req->url->to_string;
	unless ($c->stash('browser_tab_id') && ($authentication eq 'approved' || $authentication eq 'revoked')) {
		# Not every retry deserves a Dingaling: a browser reconnecting after a
		# network change hammers this, so alert at most once per visitor per
		# few minutes. The cache row is the throttle stamp (local, unsynced).
		my ($db,$database) = &subs::database_grabber();
		my $now = &subs::rightNow();
		my $seen = $db ? &subs::db_query('select server_time from cache where context=? and uuid=? order by server_time desc limit 1', 'dingaling', $visitor)->hashes->[0] : undef;
		unless ($seen->{'server_time'} && $seen->{'server_time'} > $now - 300000) {
			if ($db) {
				&subs::db_query('delete from cache where context=? and uuid=?', 'dingaling', $visitor);
				&subs::db_query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)', $visitor, 'dingaling', '__president', $now, $now);
			}
			&notification_sender({ app => 'customs', role => 'citizen', type => 'authentication', title => 'Dingaling', message => $visitor . ' ' . $string, image => "/images/make believe/lock.png" },$dob);
		}
	}
	if (! -e $dob) {
		$authentication = "revoked";
	}
	else {
		my ($db,$database,$sql) = &subs::database_grabber();
		my $hardness;
		$hardness = &subs::decrypter($suds,&subs::db_select('security', ['credential'], { level => 1 })->hash->{credential});
		unless (secure_compare $hardness, $suds) {
			$authentication = 'revoked';
		}
		my $pres_settings = &subs::settings_grabber({ app => '__president', settings => [ 'padlock_contexts', 'pl_time' ] });
		my $padlock_sightings = eval { return decode_json $pres_settings->{'padlock_contexts'} } || [];
		my $padlock = [];
		my $padlock_time = $server_time;
		if ( grep { $_ eq 'general' } @{$padlock_sightings} ) {
			$padlock = &subs::db_select('security', undef, { level => 'padlock' })->hashes;

			my $activity_timeout = &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) || '-2h';
			$activity_timeout = &subs::time_abbrev_translator($activity_timeout);

			$padlock_time = &subs::decrypter($c->session('suds'), $pres_settings->{'pl_time'} ) || 0;

			$c->stash('pl_time' => $padlock_time);
		}

		if ($c->session('authentication') eq 'approved' && $server_time > $padlock_time && scalar @{$padlock} > 0) {
			&lock_session($c);
		}
		elsif ($c->session('source') eq 'ticket' && $c->session('authentication') eq 'approved') {
			my $tick = &subs::db_query('select * from tickets where uuid=?', $c->session('ticket_uuid') );
			my $ticket = $tick->hashes->[0];
			$c->stash('debriefer' => $ticket->{'debriefer'});
			if ($c->session('server_time') < $ticket->{'server_time'}) {
				my $secretive = $ticket->{'secret'};
				my $ver = url_unescape `echo "$secretive" | base64 --decode`;
				my $ts = &subs::note_decrypter($ticket->{'password'},$ver);
				my $sj = decode_json $ts;
				my $suds = &subs::note_decrypter($sj->{'p'}, $ticket->{'suds'});
				chomp $suds;
				$c->session('suds' => $suds);
				$c->session('server_time' => $server_time);
				$authentication = 'approved';
			}
			if ($ticket->{'warranty'} <= $server_time || $ticket->{'status'} ne 'active') {
				$authentication = 'revoked';
			}
			else {
				$c->session('warranty' => $ticket->{'warranty'});
			}

		}
		elsif ($c->session('warranty') < $server_time) {
			$authentication = 'revoked';
		}
	}
	unless ($authentication eq 'approved') {
		$c->session('authentication' => 'revoked');
		$c->session('bti', $c->stash('browser_tab_id'));
		my $restore_list = [];
		$c->session('database' => undef);
		$c->session('suds' => undef);
		unless (-e $database) {
			if ($c->param('restore_list')) {
				my $list = $c->param('restore_list');
				$restore_list = &subs::restore_list($list);
				@{$restore_list} = grep { $_->{'filename'} =~ /enc$/gi } @{$restore_list};
			}
		}
		my $start_dir = $config->{'start_dir'};
		if ($c->param('neighbour')) {
			$c->render(json => { name => $name, purpose => $device, 'restore_list' => $restore_list, signatorial => &subs::signatorial_designer() });
		}
		else {
			$c->render(
				template => 'gate',
				layout => 'gate',
				restore_list => $restore_list,
				start_dir => $start_dir,
				config => { 'gate' => {'background_colour' => $config->{'gate'}->{'background_colour'} } },
			);
		}
	}
	return $authentication;
}

post '/manager/configure/password_update' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $server_time = &subs::rightNow();
	my ($db,$database,$sql) = &subs::database_grabber();
	$c->param('reason' => 'password_update');
	&subs::backup_now($c);
	my $numerics = &password_maker($c);
	if ($numerics eq 'noway') {
		$c->render(json => { result => 'ok' });
		$c->rendered;
		return;
	}
	my $secret = &subs::decrypter($c->session('suds'),&subs::db_select('security', ['credential'], { level => 1 })->hash->{credential});
	my $credential = &subs::encrypter($numerics,$numerics);

	my $cred_hunt = &subs::db_select('security', ['credential','level','server_time','timestamp'], { });
	my $creds = $cred_hunt->hashes;
	@{$creds} = grep { $_->{'level'} ne 'padlock' } @{$creds};
	if (secure_compare $c->session('suds'), $secret) {
		foreach my $cr ( @{$creds} ) {
			my $credjawntial = &subs::decrypter($secret,$cr->{'credential'});
			my $newjawntial = &subs::encrypter($numerics,$credjawntial);
			my $level = 2;
			if ($level eq 'padlock') {
				$level = 'padlock';
			}
			&subs::db_update('security', { level => $level, credential => $newjawntial }, { timestamp => $cr->{'timestamp'}, server_time => $cr->{'server_time'} });
		}
		&subs::db_insert('security', { level => 1, database => $database, credential => $credential, timestamp => $timestamp, server_time => $server_time, uuid => &subs::random_string_creator(30) });
		$c->session('suds' => $numerics);
		&subs::db_delete('security', { level => 'padlock' });
		&subs::db_delete('settings', { app => '__president', setting => 'pl_time' });
		&subs::db_delete('settings', { app => '__president', setting => 'padlock_pulls' });
		$c->render(json => { result => 'ok' });
		&subs::say_it('Password has been updated');
	}
	else {
		&subs::say_it('no dice mister!');
		$c->render(json => { result => 'fail' });
	}
};



post '/manager/embedded/tauthorization' => sub ($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $tauthorization = $c->param('tauthorization');
	my $chip_id = $c->param('chip_id');
	my $patience = &subs::random_string_creator(25);
	&subs::setting_setter({ app => $edt, setting => 'patience', value => $patience, timestamp => $timestamp });

	my $auth = &subs::note_encrypter($patience,$tauthorization);
	$tauthorization = `(echo $auth) | base64 -w 0`;
	my $set = &subs::setting_setter({ app => $edt, setting => 'tauthorization', value => $tauthorization });
	$c->render(json => { settings => $set });
};

post '/manager/teletype/enable_tty' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $enabled = $c->param('enabled');
	my $chip_id = $c->param('chip_id');
	my $saved_enabled = &subs::setting_grabber({ app => $edt, setting => 'enabled', subsetting => $chip_id });
	if ($saved_enabled == 1) {
		$saved_enabled = 0;
	}
	else {
		$saved_enabled = 1;
	}
	my $set = &subs::setting_setter({ app => $edt, setting => 'enabled', value => $saved_enabled, timstamp => $timestamp, subsetting => $chip_id });
	$c->render(json => { enabled => $saved_enabled });
};

get '/manager/teletype/wifi_update' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $chip_id = $c->param('chip_id');
	my $json_wifi = &subs::setting_grabber({ app => $edt, setting => 'wifi', subsetting => $chip_id }) || '{}';

	my $wifi = decode_json $json_wifi;
	$c->render(text => $json_wifi);
};

post '/manager/embedded/setting' => sub($c) {
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $timestamp = $c->param('timestamp');
	my $op_d = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });

	my $op = eval { return decode_json $op_d } || {};
	$op->{'__specs'}->{$setting} = $value;
	my $jop = encode_json $op;
	&subs::setting_setter({ app => $edt, setting => 'operator_door', subsetting => $chip_id, value => $jop });

	$c->render(json => { $setting => $value });

};

post '/manager/teletype/appearance' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $field = $c->param('field');
	my $value = $c->param('value');
	my $chip_id = $c->param('chip_id');
	my $op_d = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $op = eval { return decode_json $op_d } || {};
	if ($field =~ /colour/gi) {
		my $colour = $value;
		$colour =~ s/^#//gi;
		my @rgb = map $_ , unpack 'C*', pack 'H*', $colour;
		$op->{'__specs'}->{$field . '_rgb'} = \@rgb;
	}
	$op->{'__specs'}->{$field} = $value;
	delete $op->{$field};
	$op_d = encode_json $op;
	my $done = &subs::setting_setter({ app => $edt, setting => 'operator_door', value => $op_d, subsetting => $chip_id });
	$c->render(json => $done);

};

post '/manager/teletype/wifi_config' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $field = $c->param('field');
	my $value = $c->param('val');
	my $chip_id = $c->param('chip_id');
	my $json_wifi = &subs::setting_grabber({ app => $edt, setting => 'wifi', subsetting => $chip_id }) || '{}';
	my $wifi = decode_json $json_wifi;
	$wifi->{$field} = $value;
	$json_wifi = encode_json $wifi;

	my $returner = &subs::setting_setter({ app => $edt, setting => 'wifi', value => $json_wifi, subsetting => $chip_id });
	my $teletype = &subs::device_lister($timestamp, $edt);

	$c->render(json => $returner);
};

post '/manager/teletype/wifi_update' => sub($c) {
	my $edt = $c->param('edt') || 'watch';
	my $timestamp = $c->param('timestamp');
	my $chip_id = $c->param('chip_id');
	# Prefer the Bluetooth bridge: this button exists to hand a device credentials
	# it does not have yet, so it usually cannot be reached over the network it is
	# trying to join. Read the stored wifi setting back and push it over BLE.
	my $json_wifi = &subs::setting_grabber({ app => $edt, setting => 'wifi', subsetting => $chip_id }) || '{}';
	my $wifi = eval { decode_json $json_wifi } || {};
	if ($wifi->{'ssid'} && &subs::bluetooth_sender({
		intent => 'com.jawn.president.bt.connect',
		chip_id => $chip_id,
		edt => $edt,
		message => { type => 'wifi', data => {
			ssid => $wifi->{'ssid'}, password => $wifi->{'password'},
			ap_ssid => $wifi->{'ap_ssid'}, ap_password => $wifi->{'ap_password'},
		} }
	})) {
		$c->render(text => 'pushed over bluetooth');
		return;
	}
	# else the device is on the network already: tell it to pull its own copy
	my $teletype = &subs::device_lister($timestamp, $edt, undef, $chip_id);
	my $wifi_url = 'http://' . $teletype->{'ip'} . ':' . $config->{'port'} . '/wifi_update';
	my $ua = Mojo::UserAgent->new();
	my $res = $ua->insecure(1)->get($wifi_url)->result;
	$c->render(text => $res->body);
};

post '/manager/embedded/now_me' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $ip = $c->param('ip');
	my $chip_id = $c->param('chip_id');
	my $name = &subs::format_name($c->param('name'));
	my $res = &now_me({ c => $c, timestamp => $timestamp, edt => $edt, ip => $ip, name => $name, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id') });
	$c->render('text' => $res);
};

post '/manager/embedded/bt_now_me' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $chip_id = $c->param('chip_id');
	my $bt_mac = $c->param('bt_mac');
	my $ip = $c->param('ip');
	my $name = $c->param('name');
	$log->info('Got bt now me');
	$log->info($bt_mac);

	my $res = &now_me({ c => $c, timestamp => $timestamp, edt => $edt, ip => $ip, name => $name, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id'), method => 'bluetooth' });
	$c->render('text' => $res);
};

get '/teletype/neighbours' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $devices = &subs::device_lister($timestamp, '');
	$c->render(json => $devices);
};

get '/manager/embedded' => sub($c) {
	my $timestamp = $c->param('timestamp');

	my $returner = &embedded_grabber($c,$timestamp);
	$returner->{'html'} = &window_maker({ user_agent => $c->param('user_agent'), app => 'Embedded', timestamp => $timestamp, contents => $returner->{'contents'} }, $timestamp);
	$c->render(json => $returner);
};

sub embedded_grabber($c,$timestamp) {
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $view = $c->param('view') || 'everything';
	my $embedded = &subs::device_lister($timestamp,$edt,undef,$chip_id);
	$timestamp = $c->param('timestamp');
	my $tty_enabled = &subs::setting_grabber({ app => $edt, setting => 'enabled' });
	my $pseudonyms = &pseudonym_maker($edt, '');
	my $json_wifi = &subs::setting_grabber({ app => $edt, setting => 'wifi', subsetting => $chip_id }) || '{}';
	my $wifi = decode_json $json_wifi;

	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id } );
	my $op_d = eval { return decode_json $od } || {};
	my $room_count = 	$op_d->{'__specs'}->{'room_count'} || &subs::setting_grabber({'app' => 'me', setting => 'room_count', subsetting => $chip_id }) || $op_d->{'__specs'}->{'room_count'} || 2;
	$op_d->{'__specs'}->{'room_count'} = $room_count;
	my $room_max = 2;
	my $components = $gb::embedded_components;
	my $start_n = 0;
	if ($edt eq 'teletype') {
		$room_max = 8;
		$start_n = 1;
		$components = { 'button' => $gb::embedded_components->{'button'} };
	}
	elsif ($edt eq 'watch') {
		$room_max = 6;
		$start_n = 1;
		$components = { 'button' => $gb::embedded_components->{'button'} };
	}
	else {
		$room_count = 1;
		$op_d->{'__specs'}->{'room_count'} = $room_count;
		$room_max = 28;
	}

	my $embedded_scope = &subs::setting_grabber({ app => $edt, setting => 'watch_scope', subsetting => $chip_id });
	my $settings;
	my $syl_count = 10;
	$syl_count = 1 unless $edt eq 'microcontroller';
	foreach my $component ( keys %{$components} ) {
		my $syl = &subs::shorthand_name($component, $syl_count);
		for (my $n = $start_n; $n <= $room_count * $room_max; $n++) {
			my $app = $op_d->{$syl . $n}->{'app'} || '';
			my $mov = $op_d->{$syl . $n}->{'movement'} || 'command';
			my $aset = &subs::settings_grabber({ app => $app });
			my $toggle = $aset->{'toggle' } eq 'on' ? 1 : 0;
			my $tog = !$toggle || $toggle eq 'off' ? 1 : 0;
			$aset->{'measures'} = eval { return decode_json $aset->{'app_measures'} } || {};
			$aset->{'seen_measures'} = eval { return decode_json $aset->{'seen_measures'} } || [];
			$settings->{$syl . $n} = {
				app => $app,
				toggle => $tog,
				formatted_name => &subs::format_name($app),
				movement => $mov,
				inverted => $op_d->{$syl . $n}->{'inverted'},
				toggle => $toggle,
				settings => $aset,
				direction => $components->{$component}->{'direction'},
				measure => $op_d->{$syl . $n}->{'measure'},
				threshold => $op_d->{$syl . $n}->{'threshold'},
				named_measure => $op_d->{$syl . $n}->{'named_measure'},
				comparison => $op_d->{$syl . $n}->{'comparison'},
				name => $op_d->{$syl . $n}->{'name'}
			};
		}
	}

	my $movements = {};
	foreach my $m ( qw/usual command kill record start toggle measure/ ) {
		$movements->{$m} = {
			formatted_name => &subs::format_name($m),
			mov => $m
		};
	}
	my $tauthorization = &subs::setting_grabber({ app => $edt, setting => 'tauthorization' });

	my $chip_ids = [];
	foreach my $chip ( @{&subs::db_select('devices')->hashes}) {
		$chip->{'chip_ids'} = eval { return decode_json $chip->{'chip_ids'} } || [{}];
		push @{$chip_ids}, @{$chip->{'chip_ids'}};
	}

	my $returner = {
		template => 'embedded/embedded',
		embedded => $embedded,
		window_maker => 'yes',
		settings => $settings,
		movements => $movements,
		room_count => $room_count,
		room_max => $room_max,
		embedded_scope => $embedded_scope,
		tauthorization => $tauthorization,
		tty_enabled => $tty_enabled,
		pseudonyms => $pseudonyms,
		wifi => $wifi,
		operator_door => $op_d,
		device_type => $edt,
		components => $components,
		chip_ids => $chip_ids,
		chip_id => $chip_id,
		edt => $edt,
		start_n => $start_n,
		view => $view
	};
	$returner->{'contents'} = $c->render_to_string(
		%{$returner}
	);
	return $returner;
}

get '/manager/embedded/device_query' => sub($c) {
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $embedded = &subs::device_lister($timestamp,$edt,undef,$chip_id);
	my $query = &embedded_device_query($embedded);
	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id } );
	my $op_d = eval { return decode_json $od } || {};
	my $html = $c->render_to_string(
		template => 'embedded/device_query',
		query => $query,
		embedded => $embedded,
		edt => $edt,
		chip_id => $chip_id,
		op_d => $op_d
	);
	$c->render(json => { query => $query, html => $html });
};

sub embedded_device_query($embedded) {
	my $manager = 'http://' . $embedded->{'ip'} . ':' . ($embedded->{'PORT_DOCK'} || $ENV{PORT_DOCK}) .  '/device_query';
	my $ua = Mojo::UserAgent->new();
	my $res = eval { $ua->insecure(1)->get($manager) };
	if (eval { $res->result->body }) {
		if (eval { decode_json $res->result->body }) {
			my $rb = decode_json $res->result->body;
			my $od = &subs::setting_grabber({ app => $rb->{'purpose'}, setting => 'operator_door', subsetting => $rb->{'chip_id'} } );
			my $op_d = eval { return decode_json $od } || {};
			if (eval { scalar @{$rb->{'wigi'}} } ) {
				foreach my $w ( @{$rb->{'wigi'}} ) {
					my $room = $w->{'room'};
					my $room_count = $op_d->{'__specs'}->{'room_count'};
					my $room_max = $op_d->{'__specs'}->{'room_max'};
					$w->{'button'} = (($room -1 ) * $room_max) + $w->{'button'};
					my $server_time = &subs::rightNow();
					my $syl_count = 10;
					$syl_count = 1 unless $rb->{'purpose'} eq 'microcontroller';
					my $button = &subs::shorthand_name('button', $syl_count) . $w->{'button'};
					my $b = $op_d->{$button} || {};

					$w->{'movement'} = &subs::format_name($b->{'movement'});
					$w->{'app'} = &subs::format_name($b->{'app'});
					$w->{'data'} = $b;
				}
			}
			if (eval { scalar @{$rb->{'files'}} } ) {
				my $ua = Mojo::UserAgent->new();
				foreach my $a ( @{$rb->{'files'}} ) {
					my $params = {
						file => $a->{'directory'} eq '/' ? '/' . $a->{'name'} : $a->{'directory'} . '/' . $a->{'name'},
						authorization => $op_d->{'__specs'}->{'authorization'}
						};
					my $req = Mojo::URL->new("http://$embedded->{ip}:$config->{port}/get_file")
						->query($params)
						->to_string;

					my $res = $ua->insecure(1)->get($req)->result;
					if ($res->is_success) {
						my $data = $res->body;
						$a->{'data'} = encode_base64 $data;
					}
				}
			}
			$rb->{'uptime'} = &subs::duration_sayer($rb->{'uptime'} / 1000);
			$rb->{'purpose'} = &subs::format_name($rb->{'purpose'});
			return $rb;
		}
	}
	return {};
}

post '/manager/embedded/files/delete' => sub($c) {
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp');
	my $embedded = &subs::device_lister($timestamp,$edt,undef,$chip_id);
	my $file = $c->param('file');
	if ($embedded->{'ip'}) {
		my $op_d = eval { return decode_json &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $embedded->{'chip_id'} }) } || {};
		my $params = {
			file => $file,
			authorization => $op_d->{'__specs'}->{'authorization'}
		};

		my $returner;
		$returner->{'req'} = Mojo::URL->new("http://$embedded->{ip}:$config->{port}/delete_file")
			->query($params)
			->to_string;
		my $ua = Mojo::UserAgent->new();
		$returner->{'res'} = $ua->insecure(1)->get($returner->{'req'})->result;
		$log->info(Dumper $returner);
		$c->render(json => $returner);
	} else {
		$c->render(json => {});
	}
};

get '/manager/embedded/pin_grabber' => sub($c) {
	my $edt = $c->param('edt');
	my $numero = $c->param('numero');
	my $pin = $c->param('pin') || $numero;
	my $form = $c->param('form');
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp');
	my $returner = &embedded_pin_grabber({
		edt => $edt,
		numero => $numero,
		pin => $pin,
		form => $form,
		chip_id => $chip_id,
		timestamp => $timestamp
	});
	$c->render(json => $returner);
};
sub embedded_pin_grabber($data) {
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $chip_id = $data->{'chip_id'};
	my $form = $data->{'form'};
	my $numero = $data->{'numero'};
	my $pin = $data->{'pin'} || $data->{'numero'};
	my $edt = $data->{'edt'};
	my $device_type = $data->{'edt'};
	my $current_component = $data->{'component'};
	my $embedded = &subs::device_lister($timestamp,$edt,undef,$chip_id);
	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id } );
	my $op_d = eval { return decode_json $od } || {};
	my $returner;
	my $components = $gb::embedded_components;
	my $settings;
	my $movements;
	foreach my $m ( qw/usual command kill record start toggle measure/ ) {
		$movements->{$m} = {
			formatted_name => &subs::format_name($m),
			mov => $m
		};
	}
	my $syl_count = 10;
	$syl_count = 1 unless $edt eq 'microcontroller';
	foreach my $component ( keys %{$components} ) {
		if ($current_component && $current_component ne $component) {
			next;
		}
		my $syl = &subs::shorthand_name($component, $syl_count);
		my $n = $numero;
		my $app = $op_d->{$syl . $n}->{'app'} || '';
		my $mov = $op_d->{$syl . $n}->{'movement'} || 'command';
		my $aset = &subs::settings_grabber({ app => $app });
		my $toggle = $aset->{'toggle' } eq 'on' ? 1 : 0;
		my $tog = !$toggle || $toggle eq 'off' ? 1 : 0;
		$aset->{'measures'} = eval { return decode_json $aset->{'app_measures'} } || {};
		$aset->{'seen_measures'} = eval { return decode_json $aset->{'seen_measures'} } || [];
		$settings->{$syl . $n} = {
			app => $app,
			toggle => $tog,
			formatted_name => &subs::format_name($app),
			movement => $mov,
			inverted => $op_d->{$syl . $n}->{'inverted'},
			toggle => $toggle,
			settings => $aset,
			direction => $components->{$component}->{'direction'},
			measure => $op_d->{$syl . $n}->{'measure'},
			threshold => $op_d->{$syl . $n}->{'threshold'},
			named_measure => $op_d->{$syl . $n}->{'named_measure'},
			comparison => $op_d->{$syl . $n}->{'comparison'},
			name => $op_d->{$syl . $n}->{'name'}
		};

		my $c = &subs::controller_builder();
		$returner->{'html'} .= $c->render_to_string(
			template => 'embedded/component',
			n => $numero,
			component => $component,
			settings => $settings,
			components => $components,
			embedded => $embedded,
			movements => $movements,
			device_type => $device_type,
			source => 'grabber',
			pin => $pin,
			name => $op_d->{$syl . $n}->{'name'}
		);
	}

	my @embedded_ports;
	if ($device eq 'computer' || $device eq 'server') {
		my $embedded_ports = `ls /dev/ttyACM*`;
		@embedded_ports = split /\n/, $embedded_ports;
	}

	my $chip_ids = [];
	foreach my $chip ( @{&subs::db_select('devices')->hashes}) {
		$chip->{'chip_ids'} = eval { return decode_json $chip->{'chip_ids'} } || [{}];
		push @{$chip_ids}, @{$chip->{'chip_ids'}};
	}

	return $returner;
};

get '/manager/embedded/wigi' => sub($c) {
	my $ip = $c->param('ip');
	my $timestamp = $c->param('timestamp');
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $data = {
		ip => $ip,
		timestamp => $timestamp,
		edt => $edt,
		chip_id => $chip_id
	};
	&subs::embedded_wigi($data);
	$c->render(text => 'ok');
};

sub embedded_app_deleter($data) {
	my $appt_uuid = $data->{'appt_uuid'};
	my $timestamp = &subs::rightNow();
	my $chip_id = $data->{'chip_id'} || 'all';
	my $chips = &subs::device_lister($timestamp, 'microcontroller', undef, $chip_id);
  &subs::subprocessor(sub {
    Mojo::IOLoop->reset;


		foreach my $watch ( @{$chips} ) {
			if ($watch->{'ip'}) {
				my $od = &subs::setting_grabber({ app => 'microcontroller', setting => 'operator_door', subsetting => $watch->{'chip_id'} });
				my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
				my $watch_home = 'http://' . $watch->{'ip'} . ':' . $config->{'port'} . '/delete_job' . '?appt_uuid=' . $appt_uuid . '&authorization=' . $op_d->{'__specs'}->{'authorization'} . '&timestamp=' . $timestamp;

				my $ua = Mojo::UserAgent->new();
				my $ping = 'timeout .2 ping -c 1 ' . $watch->{'ip'};
				my $ping_test = `$ping`;
				if ($ping_test =~ /ttl/gi) {
					my $res = $ua->insecure(1)->get($watch_home)->result;
				}
			}
		}
	}, { name => 'embedded app deleter' });
}

post '/manager/embedded/toggle' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $component = $c->param('component');
	my $pin = $c->param('pin');
	my $ip = $c->param('ip');
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp');
	my $state = $c->param('state');

	my $returner = &embedded_toggle({
		app => $app,
		pin => $pin,
		ip => $ip,
		edt => $edt,
		component => $component,
		timestamp => $timestamp,
		'state' => $state,
		'when' => 'now',
		chip_id => $chip_id
	});
	$c->render(json => $returner);
};

sub embedded_toggle($data) {
	my $app = $data->{'app'};
	my $pin = $data->{'pin'};
	my $ip = $data->{'ip'};
	my $edt = $data->{'edt'};
	my $state = $data->{'state'};
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $component = $data->{'component'};
	my $uuid = $data->{'uuid'} || &subs::random_string_creator();
	my $appt_uuid = $data->{'appt_uuid'};
	my $chip_id = $data->{'chip_id'};

	my $measure = $data->{'measure'};
	my $when = $data->{'when'} || 'now';
	my $ebc = $gb::embedded_components->{$component};



	my $syl_count = 10;
	$syl_count = 1 unless $edt eq 'microcontroller';
	my $syl = &subs::shorthand_name($component, $syl_count);
	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
	my $inverted = $op_d->{$syl . $pin}->{'inverted'};
	my $save_state = $state;
	if ($inverted && $inverted == 1) {
		if ($state eq 'on') {
			$state = 'off';
			$save_state = 'on';
		}
		elsif ($state == 1) {
			$state = 'off';
			$save_state = 'on';
		}
		else {
			$state = 'on';
			$save_state = 'off';
		}
	}
	elsif (!$state && !$data->{'measure'}) {
		$state = &subs::setting_grabber({ app => $app, setting => 'toggle' });
		if ($state eq 'on') {
			$state = 'off';
			$save_state = 'off';
		}
		elsif ($state eq 'off') {
			$state = 'on';
			$save_state = 'on';
		}
		elsif ($state == 1) {
			$state = 'off';
			$save_state = 'off'
		}
		else {
			$state = 'on';
			$save_state = 'on';
		}
	}

	if ($component eq 'servo' && $appt_uuid) {
		$state = ($state / 100) * 180;
	}

	if ($state !~ /[0-9]/) {
		# the enabler is drawn through icon_path in the wrapper; use the set's own
		# glyph here too rather than the hand-drawn fallback
		my $toggle_src = &subs::icon_path($save_state, '/images/decipherable/' . $save_state . '.png');
		&Websocket::send('tab', { console => '$(\'.appointment[app="' . $app . '"]\').find(\'.enabler[type="toggle"\').attr(\'status\',\'' .$save_state . '\').attr(\'src\', \'' . $toggle_src . '\');' });
		&subs::setting_setter({ app => $app, setting => 'toggle', value => $save_state, source => 'toggle' }) if $data->{'counted'} == 0 || !$data->{'counted'};
	}

  &subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		eval {
			my $watch = &subs::device_lister($timestamp, $edt, undef, $chip_id);

			my $watch_home = 'http://' . $watch->{'ip'} . ':' . $config->{'port'} . '/' . $component . '?appt_uuid=' . $appt_uuid . '&uuid=' . $uuid . '&when=' . $when . '&pin=' . $pin . '&state=' . $state . '&component=' . $component . '&authorization=' . $op_d->{'__specs'}->{'authorization'} . '&timestamp=' . $timestamp . '&measure=' . $measure;
			my $ua = Mojo::UserAgent->new();

			my $res = $ua->insecure(1)->get($watch_home)->result;
			if (eval { $res->result->body }) {
				if (eval { decode_json $res->result->body }) {
					my $rb = decode_json $res->result->body;
					$state = $rb->{'state'};
					$pin = $rb->{'pin'};
				}
			}
			my $number_state = $state eq 'on' ? 1 : 0;
		};
	}, { name => 'embedded toggle sender' });
	my $number_state = $state eq 'on' ? 1 : 0;
	my $returner = { 'state' => $number_state, formatted_state => $state };

	return $returner;
}

post '/manager/embedded/ota_uploader' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');

	if ($edt eq 'microcontroller') {
		my $watch = &subs::device_lister($timestamp, $edt, undef, $chip_id);
		my $file = './jp/alarmclock/build/rp2040.rp2040.rpipico2w/alarmclock.ino.bin';
		my $total_size = -s $file;

		my $watch_home = 'http://' . $watch->{'ip'} . ':' . $config->{'port'} . '/upload/alarmclock.bin?total_size=' . $total_size;
		my $ua = Mojo::UserAgent->new();
    $ua->transactor->add_generator(stream => sub ($transactor, $tx, $path) {
      $tx->req->content->asset(Mojo::Asset::File->new(path => $file));
    });
		&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_wait\').show()', browser_tab_id => $c->param('browser_tab_id') });
		&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_fail\').hide()', browser_tab_id => $c->param('browser_tab_id') });
		&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_success\').hide()', browser_tab_id => $c->param('browser_tab_id') });
		$ua->inactivity_timeout(120000);
    my $res = $ua->insecure(1)->post($watch_home  => stream => $file )->result;

		if ($res->is_success) {
			&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_wait\').hide()', browser_tab_id => $c->param('browser_tab_id') });
			&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_success\').show()', browser_tab_id => $c->param('browser_tab_id') });
		}
		else {
			&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_wait\').hide()', browser_tab_id => $c->param('browser_tab_id') });
			&Websocket::send('tab', { console => '$(\'#embedded_ota_uploader_fail\').show()', browser_tab_id => $c->param('browser_tab_id') });
		}




		$c->render(text => 'yes');
	}
	else {
		$c->render(text => 'no');
	}


};

# the esp32 boards have no build path baked into the manager the way the pico
# does: the panel hands over whatever .bin was picked, we stream it to the
# board's own /update and the board flashes itself and reboots.
post '/manager/embedded/ota_uploader_wifi' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $ip = $c->param('ip');
	my $firmware = $c->req->upload('firmware');

	if (!$ip || !$firmware) {
		return $c->render(json => { success => 0, result => 'needs a board ip and a .bin' });
	}

	my $image = $firmware->slurp;
	my $boundary = '----jawnos' . int(rand(1000000000));
	my $body =
		"--$boundary\r\n" .
		"Content-Disposition: form-data; name=\"firmware\"; filename=\"" . ($firmware->filename || 'firmware.bin') . "\"\r\n" .
		"Content-Type: application/octet-stream\r\n\r\n" .
		$image . "\r\n--$boundary--\r\n";

	my $ua = Mojo::UserAgent->new();
	$ua->inactivity_timeout(180000);
	my $res = $ua->post('http://' . $ip . '/update' => { 'Content-Type' => "multipart/form-data; boundary=$boundary" } => $body)->result;
	my $result = $res->is_success ? $res->body : ($res->error ? $res->error->{message} : 'board said ' . $res->code);

	$c->render(json => { success => $res->is_success ? 1 : 0, code => $res->code, result => $result });
};

# ---- USB flashing -----------------------------------------------------------
# The esp32 boards are plugged into this machine, so the panel cannot flash them
# itself: it asks the manager, which runs the PlatformIO upload and then polls the
# log for esptool's percentage lines.

sub usb_ports_grabber {
	my %by_id;
	foreach my $link ( glob('/dev/serial/by-id/*') ) {
		my $target = readlink($link);
		next unless $target;
		$target =~ s{.*/}{};
		my $label = $link;
		$label =~ s{.*/}{};
		$label =~ s{-if\d+.*$}{};
		$label =~ s{[_-]}{ }g;
		$by_id{'/dev/' . $target} = &subs::format_name($label);
	}
	my @ports;
	foreach my $path ( glob('/dev/ttyACM*'), glob('/dev/ttyUSB*') ) {
		push @ports, {
			path => $path,
			label => $by_id{$path} || $path,
			acm => ($path =~ /ttyACM/) ? 1 : 0
		};
	}
	return \@ports;
}

get '/manager/embedded/usb_ports' => sub($c) {
	$c->render(json => { ports => &usb_ports_grabber() });
};

post '/manager/embedded/usb_upload' => sub($c) {
	my $edt = $c->param('edt') || 'watch';
	my $chip_id = $c->param('chip_id');
	my $port = $c->param('port');

	my ($project, $environment, $prefer_acm) = $edt eq 'teletype' ? ('./jt', 'deck', 0) : ('./jw', 'watch', 1);

	if ($port && $port !~ m{^/dev/(ttyACM|ttyUSB)\d+$}) {
		return $c->render(json => { started => 0, result => 'that port does not look right' });
	}

	# the watch speaks native USB (ttyACM), the deck sits behind its bridge (ttyUSB);
	# auto-pick when there is exactly one candidate of the right kind
	my $ports = &usb_ports_grabber();
	if (!$port) {
		my @preferred = grep { $_->{'acm'} == $prefer_acm } @{$ports};
		if (@preferred == 1) {
			$port = $preferred[0]->{'path'};
		}
		elsif (scalar @{$ports} == 1) {
			$port = $ports->[0]->{'path'};
		}
	}
	if (!$port) {
		return $c->render(json => { started => 0, result => (scalar @{$ports} ? 'pick a port' : 'no board is plugged in'), ports => $ports });
	}

	my $pio = (-x &subs::home('~/.platformio/penv/bin/pio')) ? &subs::home('~/.platformio/penv/bin/pio') : 'pio';
	my $log = &subs::home('~/.jawnos_usb_upload.log');
	my $project_path = Mojo::File->new($project)->to_abs_path;
	Mojo::File->new($log)->spurt("usb upload to $port starting...\n");
	my $command = 'cd ' . $project_path . ' && exec ' . $pio . ' run -j 4 -e ' . $environment . ' -t upload --upload-port ' . $port;
	system("nohup sh -c '" . $command . "' > " . $log . " 2>&1 &");

	$c->render(json => { started => 1, port => $port, project => $project });
};

get '/manager/embedded/usb_upload_status' => sub($c) {
	my $log = &subs::home('~/.jawnos_usb_upload.log');
	my $text = -e $log ? read_file($log) : '';
	$text = substr($text, -6000) if length($text) > 6000;
	my @percent = ($text =~ m{\((\d+(?:\.\d+)?) %\)}g);
	@percent = ($text =~ m{(\d+(?:\.\d+)?)%}g) unless @percent;
	my $success = ($text =~ m{\[SUCCESS\]}) ? 1 : 0;
	my $failed = (!$success && $text =~ m{\[FAILED\]|error:}) ? 1 : 0;
	my @lines = grep { /\S/ } map { my $l = $_; $l =~ s/^\s+//; $l =~ s/\s+$//; $l } split m{\n}, $text;
	$c->render(json => {
		running => ($success || $failed) ? 0 : 1,
		success => $success,
		failed => $failed,
		percent => (@percent ? $percent[-1] : ''),
		tail => (@lines ? $lines[-1] : '')
	});
};

get '/manager/embedded/teletype_backup' => sub($c) {
	my $ip = $c->param('ip');
	my $mac = $c->param('mac');
	my $timestamp = $c->param('timestamp');
	my $teletype = &subs::device_lister($timestamp,'teletype');
	my $chip_id = $c->param('chip_id');
	$c->param('reason' => 'teletype_backup');
  &subs::subprocessor(sub {
    Mojo::IOLoop->reset;

		if ($teletype->{'ip'} && !$teletype->{'uuid'} && $teletype->{'ip'} eq $ip) {
			my $ping = 'timeout .2 ping -c 1 ' . $teletype->{'ip'};
			my $ping_test = `$ping`;
			my $backup = &subs::backup_now($c);
			$backup = encode_json $backup;
			if ($ping_test =~ /ttl/gi) {
				my $teletype_url = 'http://' . $teletype->{'ip'} . ':' . $config->{'port'} . '/backup?backup=' . $backup . '&timestamp=' . $timestamp;
				my $ua = Mojo::UserAgent->new();
				my $res = $ua->insecure(1)->get($teletype_url)->result;
			}
		}
	}, { name => 'teletype backup' });
};

get '/manager/embedded/jobs' => sub($c) {
	my $ip = $c->param('ip');
	my $mac = $c->param('mac');
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp');
	my $mc = &subs::device_lister($timestamp, $edt, undef, $chip_id);

	my $wat_set = &subs::setting_grabber({ app => $edt, setting => 'operator_door', device => $device, subsetting => $chip_id });;
	my $watch_settings = eval { return decode_json $wat_set } || {};

	my $auth = $watch_settings->{'__specs'}->{'authorization'};
	my $author = `echo $auth | base64 --decode`;
	my $authorization = &subs::note_decrypter($watch_settings->{'__shutup'}->{'patience'}, $author);





	my $url = 'http://' . $mc->{'ip'} . ':' . $config->{'port'} . '/jobs?authorization=' . $authorization;
	my $ua = Mojo::UserAgent->new();
	my $res = $ua->insecure(1)->get($url)->result;
	my $returner = {};
	if ($res->is_success) {
		my $jobs = eval { return decode_json $res->body } || {};
		$returner->{'jobs'} = $jobs;
		$returner->{'html'} = $c->render_to_string(
			template => 'embedded/jobs',
			jobs => $jobs,
			op_d => $watch_settings
		);
	}

	$c->render(json => $returner);

};

post '/manager/embedded/delete_job' => sub($c) {
	my $appt_uuid = $c->param('appt_uuid');
	my $chip_id = $c->param('chip_id');
	my $uuid = $c->param('uuid');
	&embedded_app_deleter({ appt_uuid => $appt_uuid, $chip_id });
	$c->render(json => { uuid => $uuid, appt_uuid => $appt_uuid });
};

post '/manager/watch/assign' => sub($c) {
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
		name => $op_d->{$syl . $numero}->{'name'}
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
		component => $component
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
	my $res = &now_me({ c => $c, timestamp => $timestamp, edt => $edt, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id') });
	$c->render('json' => { app => $app, formatted_name => &subs::format_name($app ), html => $returner->{'html'} });
};

post '/manager/watch/setting' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $numero = $c->param('numero');
	my $movement = $c->param('movement');
	my $setting = $c->param('setting');
	my $component = $c->param('component');
	my $syl_count = 10;
	my $chip_id = $c->param('chip_id');
	my $percentage = $c->param('percentage');
	$syl_count = 1 unless $edt eq 'microcontroller';
	my $syl = &subs::shorthand_name($component, $syl_count);
	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
	my $app = $op_d->{$syl . $numero}->{app};
	$op_d->{$syl . $numero}->{$setting} = $movement;
	if ($percentage) {
		$op_d->{$syl . $numero}->{$setting . '_percentage'} = $percentage;
	}
	my $json_od = encode_json $op_d;
	&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $json_od, timestamp => $timestamp, subsetting => $chip_id });
	my $jia = &subs::setting_grabber({ app => $app, setting => 'ia' });
	if ($jia) {
		my $ia = eval { return decode_json $jia } || {};
		$ia->{$chip_id}->{$numero}->{$setting} = $movement;
		if ($percentage) {
			$ia->{$chip_id}->{$numero}->{$setting . '_percentage'} = $percentage;
		}
		my $jia = encode_json $ia;
		&subs::setting_setter({ app => $app, setting => 'ia', value => $jia });
	}
	my $returner = &embedded_pin_grabber({
		edt => $edt,
		numero => $numero,
		component => $component,
		chip_id => $chip_id,
		timestamp => $timestamp
	});
	my $res = &now_me({ c => $c, timestamp => $timestamp, edt => $edt, chip_id => $chip_id, browser_tab_id => $c->param('browser_tab_id') });
	$c->render(json => $returner );
};

get '/manager/watch/diagram' => sub($c) {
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
};

post '/manager/watch/diagram' => sub($c) {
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
};


post '/manager/watch/measure' => sub($c) {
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
	if ($jia) {
		my $ia = eval { return decode_json $jia } || {};
		$ia->{$chip_id}->{$numero}->{'measure'} = $measure;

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
};

sub send_telephone($app,$msg) {
	my $timestamp = &subs::rightNow();
	foreach my $w ( qw/teletype watch microcontroller/ ) {
		my $chips = &subs::device_lister($timestamp,$w,undef, 'all');
		foreach my $watch ( @{$chips} ) {
			my $od = &subs::setting_grabber({ 'app' => $watch->{'purpose'}, 'setting' => 'operator_door', subsetting => $watch->{'chip_id'}  });
			my $op_d = (eval { decode_json $od }) ? decode_json $od : {};
			if ($watch->{'ip'} && !$watch->{'uuid'}) {
				my $ping = 'timeout .2 ping -c 1 ' . $watch->{'ip'};
				my $ping_test = `$ping`;


				if ($ping_test =~ /ttl/gi) {
					my $watch_home = 'http://' . $watch->{'ip'} . ':' . $config->{'port'} . '/send_telephone?app=' . $app . '&msg=' .
					&subs::unformat_name($msg) . '&timestamp=' . $timestamp;
			    &subs::subprocessor(sub {
				    Mojo::IOLoop->reset;

						my $ua = Mojo::UserAgent->new();
						my $res = $ua->insecure(1)->get($watch_home)->result;
					}, { name => 'send telephone' });
				}
				sleep 2;
			}
		}
	}
}

sub now_me($data) {
	my $timestamp = $data->{'timestamp'};
	my $edt = $data->{'edt'};
	my $ip = $data->{'ip'};
	my $chip_id = $data->{'chip_id'};
	my $name = $data->{'name'};
	my $method = $data->{'method'};
	# an explicit homebase: the address a BLE bridge is re-homing the watch to.
	# now_me's own choice trusts the watch's LAN, where two machines share a /24
	# and cannot be told apart, so the bridge names the address instead.
	my $forced_home = $data->{'homebase'};
	my $server_time = time();



	my $watch = &subs::device_lister($timestamp, $edt, undef, $chip_id);
	my $watch_port = $ENV{PORT_ARM};

	my $ws_port = $ENV{PORT_MSG};
	my $od = &subs::setting_grabber({ app => $edt, setting => 'operator_door', device => $device, subsetting => $chip_id });
	my $op_d = eval { decode_json $od } || {};
	$name = $op_d->{'__specs'}->{'name'} unless $data->{'name'};
	my $address = &subs::network_interface_reporter();
	unless (&subs::same_net_test($watch->{'homebase'},$ip,'127.0.0.1') eq 'yes') {
		foreach my $nic ( keys %{$address} ) {
			if (&subs::same_net_test($address->{$nic}->{'ip'},$ip,'override') eq 'yes') {
				$watch->{'homebase'} = $address->{$nic}->{'ip'};
			}
		}
	}
	$ip = $watch->{'homebase'};# unless $ip;

	$op_d->{'__specs'}->{'room_count'} = $op_d->{'__specs'}->{'room_count'} || &subs::setting_grabber({'app' => 'me', setting => 'room_count'}) || $op_d->{'__specs'}->{'room_count'} || 2;
	$op_d->{'__specs'}->{'homebase'} = ($forced_home || $watch->{'homebase'}) . ':' . $watch_port;
	$op_d->{'__specs'}->{'ip'} = $forced_home || $watch->{'homebase'};
	$op_d->{'__specs'}->{'edt'} = $edt;
	$op_d->{'__specs'}->{'name'} = $name;
	my @t = localtime(time);
	# $offset already carries DST: timelocal() honours the zone's DST rules, so
	# it is -4 h in summer and -5 h in winter here. The old winter branch added
	# 1000*3600 (the milliseconds in an hour) to a seconds epoch -- about 42
	# days, not an hour -- so it never did what it looked like; drop it.
	my $offset = timegm(@t) - timelocal(@t);
	$op_d->{'__specs'}->{'time'} = {
		sec => $t[0],
		min => $t[1],
		hour => $t[2],
		day => $t[3],
		month => $t[4] + 1,
		year => $t[5] + 1900
	};
	my $computer_name = &subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' });
	$op_d->{'__specs'}->{'computer'} = &manager_file_maker() || $op_d->{'__specs'}->{'homebase'};
	my $room_count = $op_d->{'__specs'}->{'room_count'};
	if ($edt eq 'watch') {
		$op_d->{'__specs'}->{'room_max'} = 6;
	}
	elsif ($edt eq 'teletype') {
		$op_d->{'__specs'}->{'room_max'} = 8;
	}
	else {
		$op_d->{'__specs'}->{'room_max'} = 1;
	}
	my $room_max = $op_d->{'__specs'}->{'room_max'};
	my $screen_timeout = ($op_d->{'__specs'}->{'screen_timeout'} || 20) * 1000;
	# the authorization rotates on every Now Me, bluetooth included now that the
	# bridge can deliver it; reusing the stored one left the phone and the watch
	# disagreeing whenever the panel ran anywhere else
	my $patience = &subs::random_string_creator(36);
	my $au = &subs::random_string_creator(27);
	my $auth = &subs::note_encrypter($patience, $au );
	my $authorization = `(echo $auth) | base64 -w 0`;
	$op_d->{'__shutup'}->{'patience'} = $patience;
	$op_d->{'__specs'}->{'authorization'} = $authorization;

	my $params = {
		name           => $name,
		ip             => $watch->{ip},
		homebase       => ($forced_home || $watch->{homebase}) . ":$watch_port",
		screen_timeout => $screen_timeout,
		timestamp      => $server_time,
		offset         => $offset,
		authorization  => $authorization,
		room_count     => $room_count,
		browser_tab_id => $data->{browser_tab_id},
		room_max       => $room_max,
		# how the watch should start a voice capture: off / vad / a wake word. The
		# watch defaults to off when it is absent.
		voice_trigger  => $op_d->{'__specs'}->{'voice_trigger'},
		twshomebase    => "$watch->{homebase}:$ENV{PORT_COMS}",
		thomebase      => "$watch->{homebase}:$ENV{PORT_BESTOW}",
	};

	my $watch_home = Mojo::URL->new("http://$watch->{ip}:$config->{port}/now_me")
		->query($params)
		->to_string;

	# Bounded: a watch off its LAN has a dead IP, and an unbounded blocking fetch
	# used to sit on the whole request until the connect gave up, which the panel
	# showed as a stalled/red Now Me. A fast local device answers well inside these.
	my $ua = Mojo::UserAgent->new(connect_timeout => 3, inactivity_timeout => 5);
	foreach my $gah ( qw/project person community club team/ ) {
		my $pros = &subs::db_query('select * from settings where (setting=? or setting =?) and value=?', 'pos','mab',$gah);
		my $professionals = $pros->hashes;
		$op_d->{'__specs'}->{'chat'}->{$gah} = "";
		foreach my $sc ( keys %{$gb::social_constructs} ) {
			if ($gb::social_constructs->{$sc}->{'sing'} eq $gah) {
				$op_d->{'__specs'}->{'chat'}->{$gah} .= $gb::social_constructs->{$sc}->{'def'} . "\n";
			}
		}

		foreach my $pro ( @{$professionals} ) {
			$op_d->{'__specs'}->{'chat'}->{$gah} .= &subs::format_name($pro->{'app'}) . "\n";
		}
	}
	my $contacters = &subs::db_query('select * from tickets where status = ?', 'active' );
	my $contacts = $contacters->hashes;
	$op_d->{'__specs'}->{'chat'}->{'contacts'} = "";
	foreach my $conmen ( @{$contacts} ) {
		$op_d->{'__specs'}->{'chat'}->{'contacts'} .= $conmen->{'name'} . "\n";
	}
	$ip = $watch->{'ip'};
	my $json_op = encode_json $op_d;

	&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $json_op, subsetting => $chip_id });
	# Which link actually carries this Now Me? An explicit 'bluetooth' asks for the
	# bridge; otherwise the watch's own LAN is tried, and a watch that answers is
	# fetched over HTTP. A watch bridged over BLE and off its access point cannot
	# answer that ping, and the push used to be dropped in silence - the Embedded
	# panel then red-dotted and the button never landed. When this machine can
	# drive the bridge and the device carries a bluetooth address, fall through to
	# the very push bt_now_me sends.
	my $link = $method && $method eq 'bluetooth' ? 'bluetooth' : undef;
	unless ($link) {
		my $ping = 'timeout .2 ping -c 1 ' . $watch->{'ip'};
		my $ping_test = `$ping`;
		$link = 'http' if $ping_test =~ /ttl/gi;
		$link = 'bluetooth' if !$link && &subs::ble_bridge_capable() && $watch->{'mac_addresses'}->{'bluetooth'};
	}
	if ($link && $link eq 'bluetooth') {
		my $returner = &subs::bluetooth_sender({
			intent => 'com.jawn.president.bt.connect',
			chip_id => $chip_id,
			edt => $edt,
			message => { type => 'now_me', data => $params }
		});
		# the buttons follow the params, so the watch draws without any network
		my $room_payload = &subs::watch_room_payload({ edt => $edt, chip_id => $chip_id });
		if ($room_payload) {
			&subs::bluetooth_sender({
				intent => 'com.jawn.president.bt.connect',
				chip_id => $chip_id,
				edt => $edt,
				message => { type => 'room', data => { room => 1, payload => $room_payload } }
			});
		}
	}
	elsif ($link && $link eq 'http') {
		my $res = $ua->insecure(1)->get($watch_home)->result;
		if ($edt eq 'microcontroller') {
			if (eval { $res->result->body }) {
				if (eval { decode_json $res->result->body }) {
					my $rb = decode_json $res->result->body;
					foreach my $info ( keys %{$rb} ) {
						$op_d->{'__specs'}->{$info} = $res->{$info};
					}
				}
			}
			$json_op = encode_json $op_d;
			&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $json_op, subsetting => $chip_id });
		}
		return $res;
	}
	return {};
}

get '/manager/watch/set_proxy' => sub ($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $lat_calc = 110.574;
	my $long_calc = (111.320 * cos($lat_calc));
	my $scope = $c->param('scope') || 20;
	my $chip_id = $c->param('chip_id');
	my $q = &subs::db_query('select * from continent where uuid = ? and timestamp=?',$uuid, $timestamp);
	my $locations = $q->hashes;

	&subs::setting_setter({ app => $edt, setting => 'watch_scope', value => $scope, subsetting => $chip_id });
	my $proxies = { near => $locations, far => [], here => {}, scope => $scope };
	foreach my $l ( @{$locations} ) {
		my $operator_door = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
		my $od = decode_json $operator_door;
		my $operator = $od->{'b1'}->{'app'};
		&subs::db_update('continent', {
			operator => $operator,
			operator_door => $operator_door,
			type => 'proxy_set',
			scope => $scope
		},{ uuid => $l->{'uuid'}, timestamp => $timestamp });
		my $sloop = &subs::db_query('select * from continent where timestamp=? and uuid=?',$timestamp, $l->{'uuid'});
		my $slur = $sloop->hashes;
		my $sl = $slur->[0];
		$proxies->{'here'} = $sl;
	}

	$c->render(json => $proxies);
};

get '/manager/watch/list_proxy' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $chip_id = $c->param('chip_id');
	my $q = &subs::db_query('select * from continent where uuid = ? and timestamp=?',$uuid,$timestamp);
	my $locations = $q->hashes;
	my $scope = $c->param('scope') ? $c->param('scope') : 20;
	&subs::setting_setter({ app => $edt, setting => 'watch_scope', value => $scope, subsetting => $chip_id });
	my $proxies = { near => [], far => [], here => {}, scope => $scope };
	my $operator_door = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $od = decode_json $operator_door;
	foreach my $l (@{$locations}) {

		my $operator = $od->{'b1'}->{'app'};
		&subs::db_update('continent',{
			operator => $operator,
			operator_door => $operator_door,
			type => 'proxy_load'
		}, {
			uuid => $l->{'uuid'}, timestamp => $l->{'timestamp'}
		});

		my $similar = &subs::db_query('select * from continent where type=?', 'proxy_set');

		foreach my $sl (@{$similar->hashes}) {
			my $lat = ($sl->{'longitude'} - $l->{'longitude'});
			my $long = ($sl->{'longitude'} - $l->{'longitude'});
			my $radius = 6372.8;
			my @BNA = (deg2rad($l->{'longitude'}), deg2rad(90 - $l->{'latitude'}));
			my @LAX = (deg2rad($sl->{'longitude'}), deg2rad(90 - $sl->{'latitude'}));

			my $distance = great_circle_distance(@BNA, @LAX, $radius);
			my $metres = $distance * 1000;

			$sl->{'distance'} = sprintf("%.2f", $metres);
			$sl->{'ago'} = &subs::duration_sayer(($timestamp - $sl->{'timestamp'}) / 1000);

			if ($metres <= $scope) {
				push @{$proxies->{'near'}}, $sl;
			}
		}
		push @{$proxies->{'near'}}, $l;
		$proxies->{'here'} = $l;
	}
	$proxies->{'html'} = $c->render_to_string(
		template => 'embedded/proxy',
		proxies => $proxies,
	);

	$c->render(json => $proxies);
};


post '/manager/watch/proxy_load' => sub($c) {
	my $edt = $c->param('edt');
	my $uuid = $c->param('uuid');
	my $chip_id = $c->param('chip_id');
	my $timestamp = $c->param('timestamp');
	my $locations = &subs::db_query('select * from continent where uuid=?', $uuid)->hashes;
	my $location = $locations->[0];

	my $operator_door = decode_json $location->{'operator_door'};
	&subs::setting_setter({ app => $edt, setting => 'operator_door', value => $location->{'operator_door'}, subsetting => $chip_id });

	$c->render('text' => &embedded_grabber($c,$timestamp));
};

post '/manager/watch/proxy_here' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $chip_id = $c->param('chip_id');
	my $locations = &subs::db_query('select * from continent where timestamp=?', $timestamp)->hashes;
	my $location = $locations->[0];
	&subs::db_update('continent', {
		latitude => $location->{'latitude'},
		longitude => $location->{'longitude'},
	}, {
		uuid => $uuid
	});
	$locations = &subs::db_query('select * from continent where uuid=?', $uuid)->hashes;
	$location = $locations->[0];
	$c->render(json => $location);
};

post '/manager/watch/proxy_save' => sub($c) {
	my $edt = $c->param('edt');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $chip_id = $c->param('chip_id');
	my $room_max = &subs::setting_grabber({ app => 'me', setting => 'room_max' });

	my $op = &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id });
	my $watch_settings = eval { return decode_json $op } || {};
	my $room_count = $watch_settings->{'__specs'}->{'room_count'} || &subs::setting_grabber({ app => 'me', setting => 'room_count' });
	for (my $n = 1; $n <= $room_max * $room_count; $n++) {
		my $app = $watch_settings->{"b" . $n}->{'app'};
		my $colour = $watch_settings->{"b" . $n}->{'colour'};
		my $movement = $watch_settings->{"b" . $n}->{'movement'};
		$colour =~ s/^#//gi;
		my @rgb = map $_ , unpack 'C*', pack 'H*', $colour;
		$watch_settings->{"b" . $n} = {
			'colour' => $colour,
			rgb => \@rgb,
			shorthand_name => &subs::shorthand_name(&subs::format_name($app)),
			app => $app,
			movement => $movement,
			numero => $n
		};
	}
	my $json_watch = encode_json $watch_settings;
	my $q = &subs::db_update('continent', {
		timestamp => $timestamp,
		operator_door => $json_watch,
		operator => $watch_settings->{'b1'}->{'app'}
	}, {
		uuid => $uuid
	});
	$c->render(text => $uuid);
};

post '/manager/watch/delete_proxy' => sub($c) {
	if ($c->param('uuid')) {
		&subs::db_delete('continent', { uuid => $c->param('uuid') });
	}
	$c->render(text => $c->param('uuid') );
};



get '/manager/past_life_recall' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $direction = $c->param('direction');
	my $room_check = $c->param('room_check');
	my $report = {};
	my $query = 'select * from websockets where app= ? and timestamp < ? ORDER BY timestamp DESC LIMIT 1';
	my $results;
	if ($direction eq 'load') {
		$query = 'select * from websockets where app= ? and timestamp = ?';
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	elsif ($direction eq 'forget') {
		$query = 'delete from websockets where app= ? and timestamp = ?';
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	elsif ($direction eq 'ff') {
		$query = 'select * from websockets where app= ? and timestamp > ? order by timestamp ASC LIMIT 1';
		if ($room_check eq 'true') {
			$query = 'select * from websockets where app= ? and timestamp > ? and room is not null order by timestamp ASC LIMIT 1';
		}
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	elsif ($direction eq 'rew') {
		if ($room_check eq 'true') {
			$query = 'select * from websockets where app= ? and timestamp < ? and room is not null order by timestamp DESC LIMIT 1';
		}
		$results = &subs::db_query($query, 'tab', $timestamp);
	}
	my $rooms = $results->hashes;

	foreach my $room  ( @{$rooms} ) {
		my $drawings = &subs::db_query('select * from appointments where browser_tab_id=? and file is not null',$room->{'browser_tab_id'})->hashes;
		my $portfolio = [];
		foreach my $d ( @{$drawings} ) {
			my $files = eval { return decode_json $d->{'file'} } || [];
			foreach my $f ( grep { $_->{'type'} eq 'image' || $_->{'type'} eq 'video' } @{$files} ) {
				push @{$portfolio}, $f;
			}
		}

		my $lifetime = localtime( $room->{'timestamp'} / 1000 )->strftime('%a %B %d %Y %I:%M:%S%P');
		my $windows = eval { return decode_json $room->{'windows'} } || {};
		my $appt_count = scalar %{$windows};
		my $playbook = ($room->{'room'} || $room->{'browser_tab_id'} ) . "<br>$lifetime<br><br>";
	#	next unless scalar keys %{$windows} > 0;
		foreach my $w ( keys %{$windows} ) {
			$playbook .= '<span class="room_appt" app="' . $windows->{$w}->{'app'} . '">' . &subs::format_name($windows->{$w}->{'app'}) . '</span><br>';
		}
		$report = {
			room => $room->{'room'},
			timestamp => $room->{'timestamp'},
			user_agent => $room->{'user_agent'},
			lifetime => $lifetime,
			json_windows => $room->{'windows'},
			windows => $windows,
			appt_count => $appt_count,
			playbook => $playbook,
			browser_tab_id => $room->{'browser_tab_id'},
			portfolio => $portfolio
		};
	}

	$c->render(json => $report);
};

get '/manager/marker' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app') || 'marker';
	my $browser_tab_id = $c->param('browser_tab_id');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $q = &subs::db_query('select * from appointments where app = ? and file is not null', $app);
	my $drawings = $q->hashes;

	my $settings = &subs::settings_grabber({ app => 'marker' });

	my $contents = $c->render_to_string(
		template => 'marker',
		window_maker => 'yes',
		drawings => $drawings,
		settings => $settings
	);

	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'marker', contents => $contents }, $timestamp);
	$c->render(text => $website);
};

post '/manager/snapshot_save' => sub($c) {
	my $timestamp = $c->param('timestamp');
	my $app = &subs::unformat_name($c->param('app'));
	my $snapshot = $c->param('snapshot');
	my @snapshot = split ',', $snapshot;
	shift @snapshot;
	$snapshot = join ',', @snapshot;
	$snapshot = decode_base64($snapshot);
	my $folder = &subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } );
	my $location = &subs::home($folder) . '/' . $app;
	my $filename = $location . '/' . $timestamp . '.png';
	write_file($filename,$snapshot);
	my $jfile = encode_json [{ server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(8), type => 'image' }];
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		type => 'image',
		file => $jfile,
		uuid => &subs::random_string_creator(20),
		duration => '1'
	};
	&appointment_writer($c,$write);
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });

	$c->render(json => $write);
};

post '/manager/marker/save' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $marker = $c->param('marker');
	my $image = $c->param('img');
	my $paper = $c->param('paper');
	my $app = &subs::unformat_name($c->param('app'));
	my $browser_tab_id = $c->param('browser_tab_id');
	my ($db,$database,$sql) = &subs::database_grabber();

	my @image = split ',', $image;
	shift @image;
	$image = join ',', @image;
	$image = decode_base64($image);
	my $folder = &subs::setting_grabber( { app => 'misc', setting => 'photo_location', device => $device } );
	my $location = &subs::home($folder) . '/' . $app;
	my $filename = $location . '/' . $timestamp . '.png';
	write_file($filename,$image);
	my $uuid = &subs::random_string_creator(20);
	my $jfile = encode_json [{ server_time => &subs::rightNow(), f => $filename, uuid => &subs::random_string_creator(18), type => 'image' }];
	my $write = {
		timestamp => $timestamp,
		app => &subs::unformat_name($app),
		type => 'image',
		file => $jfile,
		uuid => $uuid,
		duration => '1',
		browser_tab_id => $browser_tab_id
	};
	&appointment_writer($c,$write);
	&subs::file_encrypter({ app => $app, timestamp => $timestamp, suds => $c->session('suds') });

	my $q = &subs::db_query('select * from appointments where app = ? and file is not null',$app);
	my $drawings = $q->hashes;
	my $json = encode_json $drawings || [];
	$c->render(json => $json);
};

post '/manager/marker/delete' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $file_uuid = $c->param('file_uuid');
	my $app_uuid = $c->param('app_uuid');
	my $app = $c->param('app');
	my $server_time = $c->param('server_time');

	&delete_file({ app => $app, app_uuid => $app_uuid, file_uuid => $file_uuid });

	$c->render(text => 'ok');
};

get '/manager/marker/gallery' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $drawings;
	if ($app) {
		$drawings = &subs::db_select('drawings', undef, { app => $app })->hashes;
	}
	else {
		$drawings = &subs::db_select('drawings')->hashes;
	}
	my $returner = { app => $app, timestamp => $timestamp, drawings => $drawings };
	$returner->{'html'} = '<h2>' . &subs::format_name($app || 'All') . '<img src="/images/make believe/cancel_button.png" id="alert_cancel"  class="medium_thumb"><div id="marker_exhibition">';
	foreach my $drawing ( @{$drawings} ) {
		$returner->{'html'} .= '<img id="' . $drawing->{'paper'} . '" timestamp="' . $drawing->{'timestamp'} . '" class="paper huge_thumb ' . $drawing->{'paper'} . '" src="' . $drawing->{'image'} . '">';
		$returner->{'html'} .= '<button class="marker_delete ' . $drawing->{'paper'} . '_delete" server_time="' . $drawing->{'server_time'} . '" uuid="' . $drawing->{'uuid'} . '" timestamp="' . $drawing->{'timestamp'} . '" paper="' . $drawing->{'paper'} . '" id="' . $drawing->{'paper'} . '_delete">D</button>';
	}
	$returner->{'html'} .= '</div>';
	$c->render(json => $returner);
};

# ---- marker sessions ---------------------------------------------------
# A session is one cache row (context 'sessions', subcontext = the session
# id) holding every marker layer as a PNG data URL, so a drawing outlives the
# window and can be recalled from the sessions panel. The cache table lives in
# the encrypted database, so nothing here needs the network or the filesystem.
sub marker_sessions($app) {
	my $filter = $app || '';
	my @sessions;
	my $q = &subs::db_query('select * from cache where app = ? and context = ? order by server_time desc', 'marker', 'sessions');
	foreach my $row ( @{$q->hashes} ) {
		my $session = eval { return decode_sereal $row->{'data'} } || {};
		next unless $session->{'uuid'};
		next unless $session->{'layers'};
		# the working copy autosaves the board in progress; it is not a session
		next if $session->{'working'};
		my $session_app = $session->{'app'} || 'marker';
		next if ($filter && $session_app ne $filter);
		push @sessions, {
			uuid => $session->{'uuid'},
			name => $session->{'name'},
			app => $session_app,
			layers => scalar @{$session->{'layers'}},
			server_time => $row->{'server_time'},
			thumbnail => $session->{'thumbnail'}
		};
	}
	return \@sessions;
}

sub marker_session_store($session) {
	my $timestamp = &subs::rightNow();
	# One statement, so the autosave arriving twice at once - it fires every few
	# seconds while drawing and again as the page goes away - cannot have both
	# saves delete and then both insert. The second insert met the unique key,
	# the constraint error was printed, and the drawing was quietly left at its
	# older self. The row is found by its subcontext and its uuid is the
	# session, so replacing it lets the newer words win.
	&subs::db_query(
		'insert or replace into cache (uuid,app,context,subcontext,data,timestamp,server_time,warranty,device,ost) values (?,?,?,?,?,?,?,?,?,?)',
		$session->{'uuid'}, 'marker', 'sessions', $session->{'uuid'},
		encode_sereal $session, $timestamp, $timestamp,
		&subs::ago_calc('-5y', $timestamp), '', $timestamp
	);
}

post '/manager/marker/session/save' => sub ($c) {
	my $app = $c->param('app');
	$app = &subs::unformat_name($app) if $app;
	$app = 'marker' unless $app;
	my $layers = eval { return decode_json $c->param('layers') } || [];
	if (scalar @{$layers} == 0) {
		$c->render(json => { success => 0 });
		return;
	}
	my $session = {
		uuid => $c->param('session_uuid') || &subs::random_string_creator(20),
		name => $c->param('name') || 'session',
		app => $app,
		working => $c->param('working') ? 1 : 0,
		origin_uuid => $c->param('origin_uuid'),
		origin_name => $c->param('origin_name'),
		thumbnail => $c->param('thumbnail'),
		timestamp => $c->param('timestamp') || &subs::rightNow(),
		layers => $layers
	};
	&marker_session_store($session);
	$c->render(json => { success => 1, uuid => $session->{'uuid'}, sessions => &marker_sessions($app) });
};

get '/manager/marker/session/list' => sub ($c) {
	my $app = $c->param('app');
	$app = &subs::unformat_name($app) if $app;
	$c->render(json => { sessions => &marker_sessions($app) });
};

get '/manager/marker/session/load' => sub ($c) {
	my $session_uuid = $c->param('session_uuid');
	my $q = &subs::db_query('select * from cache where app = ? and context = ? and subcontext = ?', 'marker', 'sessions', $session_uuid);
	my $session = eval { return decode_sereal $q->hashes->[0]->{'data'} } || {};
	$c->render(json => $session);
};

post '/manager/marker/session/delete' => sub ($c) {
	my $session_uuid = $c->param('session_uuid');
	my $app = $c->param('app');
	$app = &subs::unformat_name($app) if $app;
	&subs::db_delete('cache', { app => 'marker', context => 'sessions', subcontext => $session_uuid });
	$c->render(json => { success => 1, sessions => &marker_sessions($app) });
};

post '/manager/room_namer' => sub ($c) {
	my $timestamp = $c->param('timestamp');
	my $room_name = $c->param('room_name');
	my $app = $c->param('app');
	my $browser_tab_id = $c->param('browser_tab_id');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $uuid = &subs::random_string_creator(29);
	my $up = &subs::db_update('websockets', { room => $room_name }, { app => 'tab', browser_tab_id => $browser_tab_id });
	my $room = { browser_tab_id => $uuid, formatted_name => &subs::format_name($room_name), room_name => $room_name, timestamp => $timestamp };
	$c->render(json => $room);
};

post '/manager/new_room' => sub ($c) {
	my $uuid = &subs::random_string_creator(29);

	my $room = {
		timestamp => $c->param('timestamp'),
		room_name => $c->param('room_name'),
		app => $c->param('app'),
		browser_tab_id => $uuid
	};
	$c->render(json => $room);
};

get '/manager/update_database' => sub ($c) {
	$c->render('text' => 'no updates');
	&update_database($c);
};

# The code this machine is running: a content fingerprint of the source tree,
# plus the git commit when there is one. Lets any machine (or the device list)
# see whether a peer is on the same code - the remotes have no .git, so the
# fingerprint is what actually detects drift.
get '/manager/version' => sub ($c) {
	$c->render(json => &subs::code_revision());
};


# A lot of the migration list below predates the schema, so on a database built from
# database/schema.sql the column or index it wants to add is already there and
# SQLite refuses the statement ("duplicate column name", "index ... already
# exists"). Those refusals are warnings, not errors, so they never reached the eval
# around the runner -- they just filled the log on every unlock, and a real failure
# would have been one line among dozens. Statements that are already satisfied are
# skipped now, and everything that still runs is worth looking at.
sub migration_already_applied($command) {
	if ($command =~ /^\s*alter\s+table\s+(\w+)\s+add\s+column\s+(\w+)/i) {
		my ($table, $column) = ($1, $2);
		return &subs::db_query('select 1 from pragma_table_info(?) where name=?', $table, $column)->hashes->[0] ? 1 : 0;
	}
	elsif ($command =~ /^\s*alter\s+table\s+(\w+)\s+drop\s+column\s+(\w+)/i) {
		my ($table, $column) = ($1, $2);
		# dropping a column that is already gone is just as old news
		return &subs::db_query('select 1 from pragma_table_info(?) where name=?', $table, $column)->hashes->[0] ? 0 : 1;
	}
	elsif ($command =~ /^\s*create\s+(?:unique\s+)?index\s+(?:if\s+not\s+exists\s+)?(\w+)/i) {
		return &subs::db_query('select 1 from sqlite_master where type=? and name=?', 'index', $1)->hashes->[0] ? 1 : 0;
	}
	elsif ($command =~ /^\s*drop\s+table\s+(?:if\s+exists\s+)?(\w+)/i) {
		# a table that is already gone (firewall) is the same kind of old news
		return &subs::db_query('select 1 from sqlite_master where type=? and name=?', 'table', $1)->hashes->[0] ? 0 : 1;
	}
	elsif ($command =~ /^\s*drop\s+index\s+(?:if\s+exists\s+)?(\w+)/i) {
		# an index that is already gone has nothing left to drop
		return &subs::db_query('select 1 from sqlite_master where type=? and name=?', 'index', $1)->hashes->[0] ? 0 : 1;
	}
	return 0;
}

sub update_database($data) {
	&subs::cache_delete({ app => 'me', context => 'pseudonyms' });
	my $commands = [
		# Notes are their own store now, not appointments: one plain row per note.
		# The server_time column is what puts it on the generic peer sync and backup,
		# so a note still reaches every machine.
		'CREATE TABLE IF NOT EXISTS notes (uuid VARCHAR(255) unique, timestamp VARCHAR(255), server_time VARCHAR(255), app VARCHAR(255), device VARCHAR(255), text LONGTEXT, ost VARCHAR(25))',
		'CREATE INDEX IF NOT EXISTS idx1_notes on notes (timestamp)',
		'CREATE INDEX IF NOT EXISTS idx2_notes on notes (uuid)',
		'alter table appointments add column subtype VARCHAR(255)',
		'alter table mailbox add column sender VARCHAR(25)',
		'alter table mailbox add column email_server VARCHAR(255)',
		'drop table firewall',
		# ssh credentials are gone: transports, deploy and backup are all
		# password-less http/websocket now.
		'alter table remote_machines drop column username',
		'alter table remote_machines drop column password',
		'create table if not exists tunnels (
			server_time VARCHAR(255),
			ost VARCHAR(255),
			device VARCHAR(255),
			timestamp VARCHAR(255),
			ip VARCHAR(255),
			in_port VARCHAR(5),
			out_port VARCHAR(5),
			name VARCHAR(255),
			warranty VARCHAR(255),
			priority VARCHAR(5),
			status VARCHAR(25),
			process_id VARCHAR(10),
			signatorial VARCHAR(500),
			direction VARCHAR(7),
			uuid VARCHAR(50)
		)',
		'alter table tunnels add column batch_uuid VARCHAR(255)',
		'alter table tunnels add column failures INT',
		'alter table tunnels add column domain VARCHAR(255)',
		'alter table remote_machines add column tunnel VARCHAR(25)',
		'alter table remote_machines drop column tunnels',
		'alter table tunnels add column host VARCHAR(500)',
		'alter table remote_machines drop column sync_log',
		'alter table remote_machines add column mirrors LONGTEXT',
		'alter table remote_machines add column network LONGTEXT',
		'alter table remote_machines add column pseudonyms LONGTEXT',
		'alter table remote_machines add column dock_port VARCHAR(15)',
		'alter table remote_machines add column archive LONGTEXT',
		'alter table remote_machines add column archive_dir VARCHAR(255)',
		'alter table remote_machines add column sync_cursor VARCHAR(50)',
		'alter table remote_machines add column version VARCHAR(25)',
		# the Guide writes here, not into appointments: a staged row is a proposal a
		# person can look over and promote (or drop) before it becomes real
		'create table if not exists staged_appointments (
			uuid VARCHAR(255) unique,
			staged_time VARCHAR(255),
			server_time VARCHAR(255),
			ost VARCHAR(25),
			source VARCHAR(255),
			app VARCHAR(500),
			type VARCHAR(500),
			timestamp VARCHAR(25),
			title VARCHAR(500),
			notes LONGTEXT,
			data LONGTEXT,
			device VARCHAR(255),
			status VARCHAR(25)
		)',
		'alter table staged_appointments add column server_time VARCHAR(255)',
		'alter table staged_appointments add column ost VARCHAR(25)',
		'create index if not exists idx1_staged on staged_appointments (status, staged_time)',
		'create table if not exists sync_log (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			server_time VARCHAR(255),
			signatorial VARCHAR(500),
			tbl VARCHAR(255),
			app VARCHAR(255),
			uuid VARCHAR(255),
			scope VARCHAR(255),
			additional LONGTEXT
		)',
		'create table if not exists sync_cursors (
			signatorial VARCHAR(500) PRIMARY KEY,
			cursor VARCHAR(50)
		)',
		'alter table continent add column signatorial VARCHAR(500)',
		'alter table continent add column speed VARCHAR(25)',
		'alter table continent add column altitude VARCHAR(25)',
		'create table if not exists warehouse (
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			item VARCHAR(500),
			model LONGTEXT,
			options LONGTEXT,
			uuid VARCHAR(500),
			ost VARCHAR(255),
			device VARCHAR(100),
			quantity VARCHAR(25),
			unit VARCHAR(255),
			data LONGTEXT,
			serial_number VARCHAR(1000),
			batch_uuid VARCHAR(255),
			app_uuid VARCHAR(255)
		)',
		'alter table mailbox add column conversation_uuid VARCHAR(255)',
		'alter table mailbox drop column artificial_intelligence',
		'alter table warehouse add column place VARCHAR(500)',
		'alter table warehouse add column type VARCHAR(25)',
		'alter table warehouse add column project VARCHAR(255)',
		'alter table warehouse add column account VARCHAR(255)',
		'alter table warehouse add column warranty VARCHAR(25)',
		# the warehouse is the ledger for money as well as stock now: a money move
		# carries the same fields the transaction did, so the budget can read it
		# without knowing it moved. kind names the three faces (stock/money/inventory)
		# so a row's purpose no longer rests on whether it happens to name an account.
		'alter table warehouse add column kind VARCHAR(25)',
		'alter table warehouse add column app VARCHAR(255)',
		'alter table warehouse add column movement VARCHAR(25)',
		'alter table warehouse add column vendor VARCHAR(255)',
		'alter table warehouse add column manufacturer VARCHAR(255)',
		'alter table warehouse add column currency VARCHAR(25)',
		'alter table warehouse add column amount VARCHAR(25)',
		'alter table warehouse add column tax VARCHAR(25)',
		'alter table warehouse add column aux VARCHAR(25)',
		'alter table warehouse add column total VARCHAR(25)',
		'alter table warehouse add column duration VARCHAR(25)',
		'alter table warehouse add column notes LONGTEXT',
		'alter table warehouse add column state VARCHAR(25)',
		'alter table warehouse add column source_uuid VARCHAR(255)',
		# The websocket connect writes the running code revision so a tab can reload
		# when it changes, but the column was never added to the table: every connect
		# failed with "table websockets has no column named revision", retried to the
		# driver's limit and left the tab unrecorded. Add it here for existing installs
		# (schema.sql carries it for a database built fresh).
		'alter table websockets add column revision VARCHAR(255)',
		'CREATE INDEX IF NOT EXISTS idx6_warehouse on warehouse (kind)',
		'CREATE INDEX idx1_tunnels on tunnels (signatorial)',
		'CREATE INDEX idx2_settings on settings (setting,device)',
		'CREATE INDEX idx3_settings on settings (setting,value)',
		'CREATE INDEX idx4_settings on settings (setting,device,value)',
		'CREATE INDEX idx2_appts on appointments (app,timestamp)',
		'CREATE INDEX idx7_appts on appointments (timestamp,seen)',
		'CREATE INDEX idx8_appts on appointments (timestamp, stop_timestamp, seen, stop_seen)',
		'CREATE INDEX idx9_appts on appointments (stop_timestamp,stop_seen)',
		'CREATE INDEX idx10_appts on appointments (duties,next_duty)',
		'CREATE INDEX idx11_appts on appointments (app,server_time,status)',
		'CREATE INDEX idx1_ws on websockets (app,browser_tab_id)',
		'CREATE INDEX idx3_ws on websockets (app,browser_tab_id,remote_address)',
		'CREATE INDEX idx2_ws on websockets (browser_tab_id)',
		'CREATE INDEX idx1_continent on continent (app)',
		'CREATE INDEX idx2_continent on continent (app,uuid)',
		# navigation_information asks continent for the current (type='temporary')
		# positions on every centre-view poll; with only (app) indexed that was a
		# full scan of the whole position history - 116k rows and growing - on
		# every tick. (type, signatorial, warranty) turns it into a lookup.
		'CREATE INDEX IF NOT EXISTS idx6_continent on continent (type, signatorial, warranty)',
		'CREATE INDEX idx1_security on security (level)',
		'CREATE INDEX idx2_security on security (level,server_time)',
		'CREATE INDEX idx1_cache on cache (app,device,context,subcontext)',
		'CREATE INDEX idx1_backups on backups (signatorial,recipient)',
		'CREATE INDEX idx1_mailbox on mailbox (contact)',
		'CREATE INDEX idx2_mailbox on mailbox (community,club,team,project,account,person)',
		'CREATE INDEX idx1_backups on backups (recipient,signatorial,ost)',
		'CREATE INDEX idx2_backups on backups (recipient,signatorial)',
		'CREATE INDEX idx3_backups on backups (recipient,signatorial,ost,reason)',
		'CREATE INDEX idx4_backups on backups (recipient,signatorial,reason)',
		# warehouse: stock/money lookups by item, place, source document and account
		'CREATE INDEX IF NOT EXISTS idx1_warehouse on warehouse (item)',
		'CREATE INDEX IF NOT EXISTS idx2_warehouse on warehouse (place)',
		'CREATE INDEX IF NOT EXISTS idx3_warehouse on warehouse (app_uuid)',
		'CREATE INDEX IF NOT EXISTS idx4_warehouse on warehouse (account)',
		'CREATE INDEX IF NOT EXISTS idx5_warehouse on warehouse (place,item)',
		# item catalog lookups are all "where app = ?"
		'CREATE INDEX IF NOT EXISTS idx1_model on model (app)',
		'CREATE INDEX IF NOT EXISTS idx1_option on option (app)',
		'CREATE INDEX IF NOT EXISTS idx1_option_category on option_category (app)',
		'CREATE INDEX IF NOT EXISTS idx1_subcategory on subcategory (app)',
		# settings_grabber reads by (app,device); setters read by (app,setting)
		'CREATE INDEX IF NOT EXISTS idx5_settings on settings (app,device)',
		'CREATE INDEX IF NOT EXISTS idx6_settings on settings (app,setting)',
		# transactions pull their documents by (type,app)
		'CREATE INDEX IF NOT EXISTS idx12_appts on appointments (type,app)',
		# inventory_details matches appointments by app or model; without an index
		# on model the model half of that or scans the whole table
		'CREATE INDEX IF NOT EXISTS idx13_appts on appointments (model)',
		# the peer sync check counts appointments above a watermark; server_time is
		# not a prefix of idx11 (app,server_time,status), so that count was a full
		# scan of the whole table on every two-minute tick
		'CREATE INDEX IF NOT EXISTS idx14_appts on appointments (server_time)',
		# remote machines are looked up by connection state and ip
		'CREATE INDEX IF NOT EXISTS idx1_remote_machines on remote_machines (connection)',
		'CREATE INDEX IF NOT EXISTS idx2_remote_machines on remote_machines (ip)',
		# mailbox reads by uuid, by (email,status), and by pen conversations
		'CREATE INDEX IF NOT EXISTS idx3_mailbox on mailbox (uuid)',
		'CREATE INDEX IF NOT EXISTS idx4_mailbox on mailbox (email,status)',
		'CREATE INDEX IF NOT EXISTS idx5_mailbox on mailbox (contact,conversation_uuid)',
		# Redundant indexes retired after a plans-and-usage audit: byte-for-byte
		# duplicates, prefixes of an index that is kept, or shapes the planner never
		# chose. The creates are gone from this list on purpose - leave one behind and
		# it would be recreated on the next run because migration_already_applied
		# checks sqlite_master rather than a ledger.
		'DROP INDEX IF EXISTS idx1_settings',
		'DROP INDEX IF EXISTS idx1_appts',
		'DROP INDEX IF EXISTS idx3_appts',
		'DROP INDEX IF EXISTS idx4_appts',
		'DROP INDEX IF EXISTS idx5_appts',
		'DROP INDEX IF EXISTS idx6_appts',
		'DROP INDEX IF EXISTS idx3_continent',
		'DROP INDEX IF EXISTS idx4_continent',
		'DROP INDEX IF EXISTS idx5_continent'
	];
	foreach my $t ( qw/model option option_category subcategory/) {
		foreach my $h ( qw/month day hour wday/ ) {
			push @{$commands}, 'alter table ' . $t . ' add column def_' . $h . ' VARCHAR(500)';
		}
	}
	if ($data->{'commands'}) {
		$commands = $data->{'commands'};
	}
	if ($data->{'duty'} eq 'list') {
		return $commands;
	}
	else {
		my ($db,$database,$sql) = &subs::database_grabber();
		foreach my $command (@{$commands}) {
			next if &migration_already_applied($command);
			eval { &subs::db_query($command) };
		}
		# Deliberately no pragma tuning here. The handle is shared by the whole
		# process for its lifetime now, and the tuning that used to live here
		# (no busy timeout, no mmap, a 200MB page cache) ran after the commands
		# anyway - it could not have sped the migration up, it just left the
		# process failing every later contended write with "database is locked".
		# A one-off migration that wants its own settings should open its own
		# Mojo::SQLite, not borrow this one.
		# Statistics are the exception: after schema or index changes the planner's
		# numbers describe a database that no longer exists, and optimize only
		# re-runs ANALYZE where they are stale or missing. The alarm haircut carries
		# the same pair, for installs that have that utility switched on.
		eval { $db->query('PRAGMA analysis_limit=400;'); };
		eval { $db->query('PRAGMA optimize;'); };
		# data backfills ride the schema migration: any machine that receives the
		# new code runs the ones it has not recorded, at its next login / merge.
		&subs::run_backfills();
	}

	if (1 == 0) {
		my $settings = &subs::db_select('settings', undef, { setting => 'home_plate' })->hashes;
		foreach my $set ( grep { $_->{'app'} ne 'me' } @{$settings} ) {
			my $con = eval { return decode_json $set->{'value'} } || {};
			if ($con->{'latitude'}) {
				my $location = &subs::db_select('continent', undef, { app => $set->{'app'}, uuid => $con->{'uuid'} })->hashes->[0];
				if ($location->{'uuid'}) {
					&subs::db_update('continent', { type => 'home_plate' }, { uuid => $location->{'uuid'} });
				}
			}
		}
	}
	if ( 1 == 0 ) {
		my $settings = &subs::db_select('settings', undef, { setting => 'public' })->hashes;
		foreach my $set ( @{$settings} ) {
			&subs::db_update('settings', { value => 'on', server_time => &subs::rightNow() }, { app => $set->{'app'}, setting => $set->{'setting'}, uuid => $set->{'uuid'} });
		}
	}
	if (1 == 1) {
		my $q = &subs::db_query('select type from pragma_table_info(?) where name=?', 'cache', 'data')->hashes->[0]->{'type'};
		if ($q eq 'LONGTEXT') {
			&subs::db_query('ALTER TABLE cache ADD COLUMN s_data BLOB');
			my $caches = &subs::db_select('cache', undef, { s_data => undef })->hashes;
			foreach my $cache ( @{$caches} ) {
				my $d = eval { decode_json $cache->{'data'} };
        if ($@ || !$d) {
            next; # Skip to the next row safely
        }
				my $sd = eval { encode_sereal $d };
				&subs::db_update('cache', { s_data => $sd }, { uuid => $cache->{'uuid'}, app => $cache->{'app'} });
			}
			&subs::db_query('ALTER TABLE cache DROP COLUMN data');
			&subs::db_query('ALTER TABLE cache RENAME COLUMN s_data TO data');
		}
	}
}

post '/manager/setting_setter' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $setting = $c->param('setting');
	my $value = $c->param('value');
	my $subsetting = $c->param('subsetting');
	my $timestamp = $c->param('timestamp');
	# the settingSetter() client already carries a device when one is asked for
	# (the Guide's associate saves its Confirm tick with device 'all' so every
	# machine reads the one shared row); the route used to drop it and store the
	# value against this device class instead
	my $device = $c->param('device');
	my $s = &subs::setting_setter({ app => $app, setting => $setting, value => $value, timestamp => $timestamp, subsetting => $subsetting, device => $device });
	$c->render(json => $s);
};

get '/manager/setting_grabber' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $s = &subs::setting_grabber({ app => $app, setting => $c->param('setting'), subsetting => $c->param('subsetting') });
	$c->render(json => $s);
};

post '/manager/setting_deleter' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $s = &subs::setting_deleter({ app => $app, setting => $c->param('setting'), device => $c->param('device') });
	$c->render(json => $s);
};

get '/manager/settings_grabber' => sub($c) {
	my $app = &subs::unformat_name($c->param('app'));
	my $device = &subs::unformat_name($c->param('device'));
	my $s = &subs::settings::grabber({ app => $app, device => $device });
	$c->render(json => $s);
};

get '/manager/ago' => sub ($c) {
	my $ago = $c->param('ago');
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	$timestamp = &subs::ago_calc($ago,$timestamp);
	$c->render(text => $timestamp);
};

post '/manager/assistant' => sub($c) {
	my $image = $c->param('image');
	my $audio = $c->param('audio');
	my $id = $c->param('id');
	my $title = $c->param('title') || 'Assistant';
	my $uuid = &subs::random_string_creator(45);
	&subs::subprocessor(sub {
		if ($audio) {
	    $audio =~ s/^data:audio\/[a-zA-Z0-9]+;base64,//;

	    $audio =~ s/[^A-Za-z0-9\+\/\=]//g;

			$log->info(Dumper $audio);
			my $raw_wav = decode_base64 $audio;
			use IPC::Open3;
			use Symbol 'gensym';

			 my ($stdin, $stdout, $stderr);
				$stderr = gensym;

				# 1. Resolve your absolute home directory paths first so they pass smoothly into the shell string
				my $whisper_bin   = &subs::home('~/whisper.cpp/build/bin/whisper-cli');
				my $whisper_model = &subs::home('~/whisper.cpp/models/ggml-base.bin');

				my $pipeline_cmd = sprintf(
					'ffmpeg -loglevel error -i - -blocksize 4096 -f wav -ar 16000 -ac 1 -acodec pcm_s16le - | %s -m %s --output-txt --file -',
					$whisper_bin,
					$whisper_model
				);

				# 3. Spawn the execution bridge using shell evaluation
				my $pid = open3($stdin, $stdout, $stderr, 'sh', '-c', $pipeline_cmd);

				# 4. Stream your raw decoded payload directly into FFmpeg's standard input
				binmode($stdin);
				print $stdin $raw_wav;
		    $stdin->flush();

				close($stdin);

				# 5. Read the transcription text coming out of stdout
				my $transcription = '';
				my $temp_trans = '';
				while (my $line = <$stdout>) {
				  $transcription .= $line;
					$temp_trans = $transcription;
					$transcription =~ s/^\s+|\s+$//g;
					$transcription =~ s/\n/<br>/gi;
					$transcription =~ s/'/\\'/gi;
					&Websocket::send('tab', {
						console => '$(\'.assistant_content[uuid="' . $uuid . '"]\').html(\'' . $transcription . '\');'
					});
					$transcription = $temp_trans;
				}
				close($stdout);
        my $error_output = '';
        while (my $err_line = <$stderr>) {
            $error_output .= $err_line;
        }
        close($stderr);

        waitpid($pid, 0);

        if ($error_output) {
            $log->error("Pipeline Stderr Logs:\n" . $error_output);
        }

					# Clean up formatting whitespace
					$transcription =~ s/^\s+|\s+$//g;
					$log->info($transcription);
					$transcription =~ s/\n/<br>/gi;
					$transcription =~ s/'/\\'/gi;

					# 6. Return transcription back to your client application
#					return $c->render(json => { text => $transcription });




		} elsif ($image) {
			my $m = {
				system_msg => 'This is an image',
				msg => 'What do you see?',
				images => [ $image ],
				type => 'assistant',
				uuid => $uuid,
				mail_contact => 'assistant'
			};
			my ($response_text,$attachments) = &subs::pen_message($m);
		}
	}, { name => 'Assistant' });

	my $returner = {
		uuid => $uuid,
		id => $id,
		title => $title
	};
	$c->render(json => $returner);
};


websocket '/observer/ws' => sub ($c) {
	my $browser_tab_id = $c->param('browser_tab_id');
	$gb::paperboy->{$browser_tab_id} = $c->tx;
	$c->on(message => sub ($ows, $msg) {
		my $m = decode_json $msg;
		if ($m->{'type'} eq 'heartbeat') {
			$ows->send($msg);
		}
		elsif ($m->{'type'} eq 'refresher') {
			my ($db,$database,$sql) = &subs::database_grabber();
			my $server_time = &subs::rightNow();
			my $q = &subs::db_query('select * from magazine where timestamp >= ? and timestamp <= ? and status=?', $m->{'last_paper_delivered'},$server_time,'publish');
			my $papers = $q->hashes;
			foreach my $p ( @{$papers} ) {
				my $papes = encode_json $p;
				$ows->send($papes);
			}
		}
	});
	$c->on(close => sub ($ows, $msg) {
		$gb::paperboy->{$browser_tab_id} = undef;
	});
};

websocket '/mail/ws' => sub ($c) {
	my $me = &manager_file_maker($c->session('name'));
	my $browser_tab_id = $c->param('browser_tab_id');

	my $picker = eval { return decode_json $c->param('picker') } || {};
	# One entry per browser tab, carrying the address it is watching: a phone
	# number, an email address, a contact, a guest's ticket, or the six social
	# constructs a dial or list tab picked. The old registry nested the
	# constructs as hash levels - people->accounts->projects->teams->clubs->
	# communities - which left a sender no way to tell one shape from another;
	# the address keeps that nest as plain data instead.
	$gb::mailws->{$browser_tab_id} = {
		tx => $c->tx,
		address => &mailws_address($c, $picker)
	};
	my $name = $c->session('name');
	$c->on(message => sub ($mws, $msg) {
		my $m = decode_json $msg;
		$m->{'uuid'} = &subs::random_string_creator(35);

		if ($m->{'type'} eq 'heartbeat') {
			if ($c->session('privilege') eq 'citizen') {
				my ($db,$database,$sql) = &subs::database_grabber();
				&mail_depublicizer($c);
			}
			if ($c->session('privilege') eq 'guest') {
				# a tune is re-checked for as long as it is held: the house may
				# have taken the advertised dial back, and a guest then slides
				# home to their ticket rather than keeping the channel
				my $entry = $gb::mailws->{$browser_tab_id};
				if ($entry && $entry->{'address'}->{'picker'} && !&mail_public_channel_allows($entry->{'address'}->{'picker'})) {
					$entry->{'address'} = { ticket => $c->session('ticket_uuid') };
				}
			}
			if (scalar @{$m->{'decrypteds'}} > 0) {

				foreach my $d ( @{$m->{'decrypteds'}} ) {
					my $dm = &subs::db_query('select * from mailbox where uuid = ?', $d)->hashes->[0];
					$dm->{'body'} = &subs::note_decrypter($c->session('suds'),$dm->{'body'},$dm->{'ost'});

					$dm->{'decrypted'} = 'yes';
					my $content = $c->render_to_string(
						template => 'mail/message',
						'm' => $dm,
						me => $me
					);
					&Websocket::send('mailbox', {  type => 'mailbox_message', selector => '.mailbox_message[uuid="' . $dm->{'uuid'} . '"]', content => $content, browser_tab_id => $c->param('browser_tab_id') });
				}
			}
			$mws->send($msg);
		}
		elsif ($m->{'type'} eq 'delete') {
			# only a trusted session may unsend: a visitor's browser can drop
			# what it is showing, but not the house's record of it
			if (&mailws_trusted($c) && $m->{'msg'}->{'uuid'}) {
				&subs::db_delete('mailbox', { uuid => $m->{'msg'}->{'uuid'} });
				my $message = &subs::db_select('mailbox', undef, { uuid => $m->{'msg'}->{'uuid'} })->hashes->[0];
				&deletion_registration({ table => 'mailbox', uuid => $message->{'uuid'}, scope => 'single', server_time => $message->{'server_time'} });
				&Websocket::send('tab', { console => '$(\'.email_message[uuid="' . $m->{'msg'}->{'uuid'} . '"]\').remove();$(\'.mailbox_message[uuid="' . $m->{'msg'}->{'uuid'} . '\').remove();' });
			}
		}
		elsif ($m->{'type'} eq 'message') {
			$m->{'decrypted'} = 'yes';
			foreach my $strip ( qw/msg manager_file/ ) {
				my $hs = HTML::Strip->new();
				$m->{$strip} = $hs->parse( $m->{$strip} );
				$hs->eof;
			}
			my $manager_file = &manager_file_maker($name);
			$m->{'manager_file'} = $manager_file;
			if ($c->session('privilege') eq 'guest') {
				# a guest may write to a dial the house advertises; any other
				# address falls back to the ticket - the one thread the house
				# opened for them. A guest speaks through the box, never through
				# a phone number, a mailbox server or the Pen.
				my $dialled = eval { return decode_json $m->{'picker'} } || {};
				if (&mail_public_channel_allows($dialled)) {
					$m->{'picker'} = encode_json $dialled;
					$m->{'mail_contact'} = undef;
				}
				else {
					$m->{'mail_contact'} = $c->session('ticket_uuid');
					delete $m->{'picker'};
				}
				$m->{'phone'} = undef;
				$m->{'email'} = undef;
			}
			my $trusted = &mailws_trusted($c);
			# the one thread a guest was invited into - their ticket - is filed
			# like correspondence, while the rooms stay heard-not-kept (below)
			my $filed = $trusted || ($c->session('privilege') eq 'guest' && $m->{'mail_contact'} && $m->{'mail_contact'} eq $c->session('ticket_uuid'));
			if (!$trusted) {
				# a guest's words are not filed, so they are bounded: a length
				# cap and a per-ticket pace that a flood cannot pass
				$m->{'msg'} = substr($m->{'msg'} || '', 0, 4000);
				unless (&mailws_untrusted_throttle($c->session('ticket_uuid') || $browser_tab_id)) {
					$log->info('mail throttle: dropped a guest message on ' . ($browser_tab_id || '?'));
					return;
				}
			}
			$m->{'body'} = $m->{'msg'};
			$m->{'msg'} =~ s/\n/<br>/gi;
			my $e_msg = &subs::note_encrypter(&subs::suds_grabber(),$m->{'msg'});

			my $picker = eval { return decode_json $m->{'picker'} } || {};
			# the six social constructs are defaulted the way the mailbox reads
			# them, so a message sent from a tab with its pickers hidden still
			# lands on the thread the reader will open; a message addressed to a
			# phone, an email or a contact keeps its construct columns empty
			my $constructs = &mailws_constructs($picker);
			if ($m->{'mail_contact'} || $m->{'phone'} || $m->{'email'}) { $constructs = {}; }
			my ($db,$database,$sql) = &subs::database_grabber();
			my $msg = {
				uuid => $m->{'uuid'},
				timestamp => $m->{'timestamp'},
				server_time => &subs::rightNow(),
				body => $e_msg,
				project => $constructs->{'projects'},
				account => $constructs->{'accounts'},
				club => $constructs->{'clubs'},
				team => $constructs->{'teams'},
				community => $constructs->{'communities'},
				manager_file => $m->{'manager_file'},
				status => 'sent',
				contact => $m->{'mail_contact'},
				phone => $m->{'phone'},
				email => $m->{'email'},
				person => $constructs->{'people'},
				conversation_uuid => $m->{'conversation_uuid'}
			};
			# filed words are stored; a visitor's room words are only ever heard
			# live by whoever is tuned in, so they are never written down
			&subs::db_insert('mailbox', $msg) if $filed;
			$m->{'ephemeral'} = 'yes' unless $filed;
			$m->{'envelope'} = $c->render_to_string(
				template => 'mail/message',
				'm' => $m,
				'me' => $me
			);
			# one sender carries the message to every address shape the registry
			# can hold: a phone number, an email address, a contact (a ticket or
			# the pen), a guest's ticket, or the nested social construct chain a
			# dial or list tab is watching
			&mailws_sender($m);
			if ($trusted && $m->{'phone'}) {
				&sms_message_send($m->{'phone'},$m->{'msg'});
			}
			if ($m->{'mail_contact'} && $m->{'mail_contact'} eq 'pen') {
				my $mesg = {
					uuid => &subs::random_string_creator(25),
					conversation_uuid => $m->{'conversation_uuid'},
					timestamp => &subs::rightNow(),
					server_time => &subs::rightNow(),
					manager_file => &subs::manager_file_maker('pen'),
					status => 'public',
					contact => 'pen'
				};
				&subs::db_query('delete from mailbox where contact = ? and conversation_uuid is null', 'pen');
				&subs::db_insert('mailbox', $mesg);
				&subs::subprocessor(sub {
					$m->{'msg_data'} = $mesg;
					$m->{'uuid'} = $mesg->{'uuid'};
					my ($response_text,$attachments) = &subs::pen_message($m);
					&subs::db_update('mailbox', {
						body => $response_text,
						status => 'public',
						server_time => &subs::rightNow(),
						attachments => encode_json $attachments
					}, { uuid => $mesg->{'uuid'} });
					# the envelope delivered now must wear the reply: the template reads
					# $mesg (not the row just written), so without this the live reply
					# is blank and only the depublicizer's later pass carries the text
					$mesg->{'body'} = $response_text;
					$mesg->{'decrypted'} = 'yes';
					$log->info(Dumper $mesg);
					my $returner = encode_json $mesg;
					print $returner;
					$mesg->{'envelope'} = $c->render_to_string(
						template => 'mail/message',
						'm' => $mesg,
						'me' => $me
					);
					$mesg->{'type'} = 'message';
					&Websocket::mail_send($mesg);

					&subs::db_query('delete from mailbox where contact = ? and conversation_uuid is null', 'pen');

				}, { name => 'Mail Assistant' });
				$mesg->{'envelope'} = $c->render_to_string(
					template => 'mail/message',
					'm' => $mesg,
					'me' => $me
				);
				$mesg->{'type'} = 'message';
				# the placeholder wears the pen's own contact address; the reply
				# comes back from the forked worker over the mail socket
				&mailws_sender($mesg);
			}
			elsif (!$m->{'phone'} && !$m->{'email'} && !$m->{'mail_contact'}) {
				my $mail_msg = {
					uuid => $m->{'uuid'},
					timestamp => $m->{'timestamp'},
					server_time => &subs::rightNow(),
					body => $m->{'msg'},
					project => $constructs->{'projects'},
					account => $constructs->{'accounts'},
					club => $constructs->{'clubs'},
					team => $constructs->{'teams'},
					community => $constructs->{'communities'},
					manager_file => $m->{'manager_file'},
					status => 'public',
					contact => $m->{'mail_contact'},
					phone => $m->{'phone'},
					email => $m->{'email'},
					person => $constructs->{'people'},
					# an unfiled letter travels the mesh marked ephemeral: the
					# machines that catch it deliver it live and keep nothing
					ephemeral => ($trusted ? undef : 'yes')
				};
				my $remote_machines = &subs::db_select('remote_machines', undef, { connection => 'active' })->hashes;
				my $form_data = {
					signatorial => &subs::signatorial_designer(),
					msg => encode_json $mail_msg
				};
				foreach my $rm ( @{$remote_machines} ) {
					&subs::subprocessor(sub {
				    Mojo::IOLoop->reset;

						$rm = &remote_useragent_maker({ ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'}, rm => $rm });
						my $url = $rm->{'manager'} . '/mail/msg';
						my $res = $rm->{'ua'}->post($url => form => $form_data)->result;
						if ($res->is_success) {

						}
					}, { name => 'embedded mail msg' });
					if ($trusted && &subs::setting_grabber({ app => 'mail', setting => 'lora_toggle' }) eq 'on') {
						foreach my $device_type ( qw/watch teletype microcontroller/ ) {
							my $chips = &subs::device_lister(&subs::rightNow(), $device_type, undef, 'all');
							foreach my $watch ( @{$chips} ) {
								if (eval {$watch->{'ip'} }) {
									my $watch_port = $ENV{PORT_ARM};
									my $ws_port = $ENV{PORT_MSG};
									my $od = &subs::setting_grabber({ app => 'watch', setting => 'operator_door' });
									my $op_d = eval { decode_json $od } || {};
									my $secret = &subs::note_encrypter($op_d->{'__shutup'}->{'patience'}, $c->session('suds'));
									$secret = `echo "$secret" | base64 -w 0`;
									my $watch_home = 'http://' . $watch->{'ip'} . ':' . $config->{'port'} . '/chat_received?s=' . $secret . '&timestamp=' . $m->{'timestamp'} . '&uuid=' . $m->{'uuid'};

									my $ping = 'timeout .2 ping -c 1 ' . $watch->{'ip'};
									my $ping_test = `$ping`;
									if ($ping_test =~ /ttl/gi) {
										&subs::subprocessor(sub {
									    Mojo::IOLoop->reset;

											my $ua = Mojo::UserAgent->new();
											my $res = $ua->insecure(1)->get($watch_home)->result;
										}, { name => 'lora embedded sender' });
									}
								}
							}
						}
					}
				}

			}
			&mail_depublicizer($c) if $trusted;
		}
		elsif ($m->{'type'} eq 'refresher') {
			my ($db,$database,$sql) = &subs::database_grabber();
			# the tab's own address is the thread to catch up on - the client
			# sends nothing but the timestamp of the last message it saw
			my $address = $gb::mailws->{$browser_tab_id}->{'address'} || {};
			my $picker = $address->{'picker'} || {};
			my $last_message = $m->{'last_message'} || 0;
			my $q;
			if ($address->{'phone'}) {
				$q = &subs::db_query('select * from mailbox where timestamp > ? and phone = ? order by timestamp desc LIMIT 20', $last_message, $address->{'phone'});
			}
			elsif ($address->{'email'}) {
				$q = &subs::db_query('select * from mailbox where timestamp > ? and email = ? order by timestamp desc LIMIT 20', $last_message, $address->{'email'});
			}
			elsif ($address->{'contact'} || $address->{'ticket'}) {
				my $contact = $address->{'contact'} || $address->{'ticket'};
				$q = &subs::db_query('select * from mailbox where timestamp > ? and contact = ? order by timestamp desc LIMIT 20', $last_message, $contact);
			}
			else {
				$q = &subs::db_query('select * from mailbox where timestamp > ? and project=? and account =? and community = ? and club = ? and team = ? and person = ? order by timestamp desc LIMIT 20',
					$last_message, $picker->{'projects'}, $picker->{'accounts'}, $picker->{'communities'}, $picker->{'clubs'}, $picker->{'teams'}, $picker->{'people'}
				);
			}
			my $messaging = $q->hashes;
			foreach my $mess ( @{$messaging} ) {
				if ($mess->{'status'} eq 'public' && $c->session('privilege') eq 'citizen') {
					&subs::db_query('update mailbox set status=?, body =? where uuid =?', 'sent', &subs::note_encrypter($c->session('suds'), $mess->{'body'}, $mess->{'timestamp'}), $mess->{'uuid'});
				}
				else {
					$mess->{'body'} = &subs::note_decrypter(&subs::suds_grabber(), $mess->{'body'}, $mess->{'ost'});
				}
				if ($mess->{'subject'}) {
					$mess->{'subject'} = &subs::note_decrypter($c->session('suds'), $mess->{'subject'}, $mess->{'ost'});
				}
				$mess->{'decrypted'} = 'yes';
				$mess->{'envelope'} = $c->render_to_string(
					template => 'mail/message',
					'm' => $mess,
					'me' => $me
				);
			}
			$mws->send(encode_json { messages => $messaging, 'type' => 'refresher' });
		}
	});
	$c->on(finish => sub ($c, $code, $reason) {
		# a reconnect - a wake, a new section - registers the new connection
		# before this older one is noticed to be gone: only the connection
		# still on duty may take the tab's entry away
		my $entry = $gb::mailws->{$browser_tab_id};
		if ($entry && $entry->{'tx'} && $entry->{'tx'} == $c->tx) {
			delete $gb::mailws->{$browser_tab_id};
		}
	});
};

post '/mail/msg' => sub($c) {
	my $msg = {};

	$msg = eval { return decode_json $c->param('msg') } || {};
	# a hand-over from the mesh must come from the mesh: a signatorial this
	# house knows, a live session, or the machine itself. Without one this is an
	# open insert into the mailbox - the one door that must stay shut, since a
	# message nobody sent is exactly what "not written down" promises against
	my $signatorial = $c->param('signatorial');
	my $local_door = $c->tx->remote_address eq $c->tx->local_address;
	my $known_neighbour = $signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0];
	unless ($local_door || $known_neighbour || $c->session('authentication') eq 'approved') {
		$log->info('mail hand-over refused from ' . $c->tx->remote_address . ' signatorial=' . ($signatorial || 'none'));
		$c->render(json => { ok => 0, error => 'unknown neighbour' });
		return;
	}
	if ($msg->{'uuid'}) {
		# an ephemeral letter is only ever heard live: the machine that catches
		# it delivers it to whoever is tuned in and writes nothing down
		if ($msg->{'ephemeral'}) {
			$msg->{'decrypted'} = 'yes';
			$msg->{'envelope'} = $c->render_to_string(
				template => 'mail/message',
				'm' => $msg,
				'me' => ''
			);
			&mailws_sender($msg);
			$c->render(json => $msg);
			return;
		}
		my $pre_msg = &subs::db_query('select uuid from mailbox where uuid=? and manager_file=?', $msg->{'uuid'}, $msg->{'manager_file'})->hashes->[0];
		unless ($pre_msg->{'uuid'}) {
			&subs::db_insert('mailbox', $msg);
			# a neighbour handed a message over: the browsers hear about it
			# here, not only on the machine the letter started from
			&subs::mail_arrival({ c => $c, %{$msg} });
			my $remote_machines = &subs::db_select('remote_machines', undef, { connection => 'active' })->hashes;
			my $form_data = {
				signatorial => &subs::signatorial_designer(),
				msg => encode_json $msg
			};
			foreach my $rm ( @{$remote_machines} ) {
				&subs::subprocessor(sub {
			    Mojo::IOLoop->reset;
					$rm = &remote_useragent_maker({ ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'}, rm => $rm });
					my $url = $rm->{'manager'} . '/mail/msg';
					my $res = $rm->{'ua'}->post($url => form => $form_data)->result;
					if ($res->is_success) {

					}
				}, { name => 'embedded mail msg' });
			}
		}
	}

	$c->render(json => $msg);
};



sub mail_depublicizer($c) {
	my $me = &manager_file_maker($c->session('name'));
	my $publics = &subs::db_query('select * from mailbox where status=?', 'public');
	my $public = $publics->hashes;
	foreach my $p ( @{$public} ) {
		my $enc_body = &subs::note_encrypter($c->session('suds'), $p->{'body'}, $p->{'timestamp'});
		&subs::db_query('update mailbox set status=?, body =? where uuid =?', 'sent', $enc_body, $p->{'uuid'});

		my $messenger = {
			# the client replaces a message whose uuid is already on screen,
			# so this envelope must wear the row's uuid or it only ever appends
			uuid => $p->{'uuid'},
			msg => $p->{'body'},
			timestamp => $p->{'timestamp'},
			type => 'message',
			mail_contact => $p->{'contact'},
			picker => {
				projects => $p->{'project'},
				accounts => $p->{'account'},
				clubs => $p->{'club'},
				teams => $p->{'team'},
				communities => $p->{'community'},
				people => $p->{'person'}
			},
			manager_file => $p->{'manager_file'},
			decrypted => 'yes'
		};
		$p->{'body'} = $p->{'body'};
		$p->{'decrypted'} = 'yes';
		$messenger->{'envelope'} = $c->render_to_string(
			template => 'mail/message',
			'm' => $p,
			'me' => $me
		);
		&mailws_sender($messenger);
	}

}

post '/manager/president' => sub($c) {
	my $command = $c->param('command');
	my $remote_signatorial = $c->param('signatorial');

	my $rm = &subs::db_select('remote_machines', undef, { signatorial => $remote_signatorial })->hashes->[0];
	$log->info('president route: command=' . ($command || '') . ' from=' . ($remote_signatorial || '') . ' ip=' . $c->tx->remote_address) if $log;
	if ($rm->{'signatorial'} && $command eq 'restart') {
		&president_restarter();
	}
	$c->render(json => { command => $command, remote_signatorial => $remote_signatorial });
};

post '/manager/president/restart' => sub($c) {
	&president_restarter();
	$c->render(text => 'restarting');
};

sub president_restarter() {
	my $trace = do { require Carp; Carp::longmess('president_restarter') };
	$log->info("president_restarter called from:\n" . $trace) if $log;
	my $status_file = &subs::home('~/.president/status');
	write_file($status_file, 'restart');
}


get '/manager/remote_auth_test' => sub($c) {

	my $ip = $c->tx->remote_address;
	my $home_ip = $c->tx->local_address;
	my $remote_domain = $c->param('domain') || $ip;
	my $chip_chyea = $c->param('chip_chyea');
	my $signatorial = $c->param('signatorial');
	if ($c->param('chip_chyea')) {
		&subs::setting_setter({ app => '__president', setting => 'chip_chyea', subsetting => $signatorial, value => $chip_chyea });
		$c->render(json => { chip_chyea => $chip_chyea });
	}
	elsif ($c->param('auth_test') eq 'yes') {
		my $rm = &subs::db_query('select ip,deletions,signatorial from remote_machines where signatorial = ?', $signatorial)->hashes;
		my $now = &subs::rightNow();
		my $appt = &subs::db_query('select server_time,app from appointments where (status is null or status != ?) and server_time < ? order by server_time DESC LIMIT 1', 'deleting', $now - 2500)->hashes->[0];
		if (scalar @{$rm} > 0) {
			if ($rm->[-1]->{'signatorial'}) {
				my @domain = split '\.', $config->{'domain'};
				shift @domain;
				my $domain = join '.', @domain;

				my $my_signatorial = &subs::signatorial_designer();

				my @ws_auth = (
					$ip, $my_signatorial
				);
				my $ws_joiner = join $universal_splitter, @ws_auth;
				my $pa = &subs::random_string_creator(25);
				my $ws_auth = &subs::encrypter($pa, $ws_joiner);
				&subs::setting_setter({ app => '__president', setting => 'ws_pa', value => $pa});

				my $merging =	&subs::setting_grabber({ app => '__president', setting => 'remote_upgrade' });

				my $location = &subs::db_query('select * from continent where signatorial=? and type=? and server_time >= ? order by server_time desc limit 1', $my_signatorial, 'temporary',&subs::rightNow() - (5 * 60 * 1000))->hashes->[0];

				# The caller handed us the watermark it already holds (?since=); this
				# is how many of our appointments sit above it, so the caller can tell
				# whether it is behind (and by how much) without pulling the export,
				# and can check the two machines' pictures against each other.
				my $pending = &subs::appointments_since($c->param('since'));
				# Everything deleted here above the caller's confirmed cursor; the
				# caller applies these and reports its new cursor on the next request.
				my $reader_cursor = $c->param('tombstone_cursor');
				my $tombstones = &subs::tombstones_since($reader_cursor);

				my $json = {
					server_time => $appt->{'server_time'},
					app => $appt->{'app'},
					port => $ENV{PORT_AHOY},
					ws_port => $ENV{PORT_MSG},
					signatorial => $my_signatorial,
					now => $now,
					me => $c->tx->local_address,
					you => $c->tx->remote_address,
					deletions => $rm->[-1]->{'deletions'},
					fqdn => $config->{'domain'},
					domain => $domain,
					ws_auth => $ws_auth,
					env => $ENV{PORT_ENV},
					merging => $merging,
					location => $location,
					same_net => &subs::same_net_test($home_ip,$ip),
					network => &subs::network_interface_reporter(),
					revision => &subs::code_revision(),
					version => &subs::jawn_version(),
					sync => &subs::appointment_watermark(),
					tombstones => $tombstones,
					sync_cursor => &subs::tombstone_max(),
					pending => $pending,
				};
				$c->render(json => $json);

				my $deletions = eval { return decode_json $rm->[-1]->{'deletions'} } || [];
				@{$deletions} = grep { $_->{'initialization'} + 60000 > &subs::rightNow() } @{$deletions};
				$deletions = eval { return encode_json $deletions };

				&subs::db_update('remote_machines', { deletions => $deletions }, { signatorial => $rm->[-1]->{'signatorial'} }) if eval { decode_json $rm->[-1]->{'deletions'} };

				# Advance this reader's confirmed cursor to what it last reported,
				# then drop any tombstone every machine has now read past.
				if (defined $reader_cursor && $reader_cursor =~ /^[0-9]+$/) {
					&subs::db_query('insert or replace into sync_cursors (signatorial, cursor) values (?, ?)', $rm->[-1]->{'signatorial'}, $reader_cursor);
				}
				&subs::tombstone_purge();


			}
		}
		else {
			$c->render(json => {});
		}
	} else {
		$c->render(json => {});
	}
};




sub remote_machine_reconnector($c) {


	&subs::setting_setter({ app => '__president', setting => 'remote_connect_timer', value => &subs::rightNow() });
	my $timestamp = &subs::rightNow();
	my $browser_tab_id = $c->param('browser_tab_id');
	my $browser_tab = $c->param('browser_tab');
	my $ws_auth;
	my $signatorial = &subs::signatorial_designer();
	eval {
		my $remote_machines = &subs::remote_machine_lister({ });

		my @accomplished;
		foreach my $rm ( @{$remote_machines} ) {
			# never a turn for ourselves: the 'me' pseudo and any self row that
			# slipped in would otherwise burn the tick (and decode the hub's own
			# giant data blob) before a real peer is reached.
			next if ($rm->{'signatorial'} || '') eq $signatorial;
			next if grep { $_ eq $rm->{'signatorial'} } @accomplished;
			eval {

				my $ip = $rm->{'ip'};
				my $ping_test;
				my $ping = &remote_machine_online({ rm => $rm, ip => $ip, port => $rm->{'port'}, signatorial => $rm->{'signatorial'} });

				if ($ping == 0) { $ping_test = 'no'; }

				my $auuid = &subs::random_string_creator();
				my $is_tunnel = $rm->{'tunnel'};

				if ($device ne 'server' && !$rm->{'tunnel'} && $ping =~ /127\.0\.0\.1/) {
					$ping = '';
					$rm->{'connection'} = 'inactive';
					$ping_test = 'no';
					if ($ping_test eq 'no' && $rm->{'pseudonyms'}) {
						($ping,$ping_test,$rm) = &remote_pseudonyms($rm);
					}
				}
				elsif ($ping_test eq 'no' && $rm->{'pseudonyms'}) {
					($ping,$ping_test,$rm) = &remote_pseudonyms($rm);
				}

				sub remote_pseudonyms($rm) {
					my $pseu = eval { return decode_json $rm->{'pseudonyms'} } || {};
					# No `my` on $ping/$ping_test here: shadowing them inside the block threw
					# the probe's answer away, so a reachable pseudonym still read as
					# no-answer and the full handshake below never ran on the new network.
					my ($ping,$ping_test);
					if ($pseu->{'ip'}) {
						$ping = &remote_machine_online({ rm => $rm, ip => $pseu->{'ip'}, port => $pseu->{'port'}, signatorial => $rm->{'signatorial'} });

						if ($ping == 0) {
							$ping_test = 'no';
						} else {
							# rebuild the manager in the base form the handshake expects
							# (host:port, no /manager path): the stored pseudonym carries the
							# peer's advertised `.../manager`, which would double up when the
							# handshake appends its own '/manager/remote_auth_test'.
							my $port = $pseu->{'port'} || $rm->{'port'};
							$rm->{'ip'} = $pseu->{'ip'};
							$rm->{'manager'} = 'https://' . $pseu->{'ip'} . ':' . $port;
							$rm->{'port'} = $port;
							$rm->{'ws_port'} = $pseu->{'ws_port'};
						}
					}
					return ($ping, $ping_test, $rm);
				}


				if ($ping == 1) {

					$ip = $rm->{'ip'};
					# Hand the peer the watermark we already hold from it, so its auth
					# route can say (with a count) whether it has anything newer instead
					# of our pulling its window on every tick.
					my $peer_watermark = &subs::db_query('select server_time from backups where reason=? and signatorial=? and recipient=? order by server_time DESC LIMIT 1', 'remote_upgraded', $rm->{'signatorial'}, $signatorial)->hashes->[0];
					$rm = &remote_useragent_maker({ signatorial => $rm->{'signatorial'}, rm => $rm, auth_test => 'yes', tombstone_cursor => ($rm->{'sync_cursor'} || 0), since => ($peer_watermark->{'server_time'} || 0) });
					my $manager = $rm->{'manager'};
					my $port = $rm->{'port'};
					my $port_dock = $rm->{'dock_port'};
					$manager =~ s/:$port/:$port_dock/gi;
					if (!$rm->{'res'}) {
						$ping_test = 'no';
					}
					if (!eval { return decode_json $rm->{'res'}->body }) {
						$ping_test = 'no';
						if ($rm->{'data'}->{'database'}) {
							my $auuid = &subs::random_string_creator();
							my $manager_file = &manager_file_maker($c->session('name'));
							my $html = '<h2>Reconnecting to ' . $ip . '</h2>';
							&Websocket::send('tab', { green => $html, uuid => $auuid });
							my $password = $c->session('suds');

							my $port = $rm->{'port'};
							my $manager = $rm->{'manager'};
							my $rdc = {
								manager => $manager,
								filename => $rm->{'data'}->{'database'},
								timestamp => $timestamp,
								ip => $ip,
								password => $password,
								name => $c->session('name'),
								browser_tab_id => $browser_tab_id,
								browser_tab => $browser_tab,
								port => $rm->{'port'},
								signatorial => $rm->{'signatorial'},
								nic => $rm->{'nic'},
								tunnel => $rm->{'tunnel'}
							};
							$rm->{'cookie'} = undef;
							my $returner = &remote_device_connect($rdc);
							if ($returner->{'body'}->{'signatorial'}) {
								$ping_test = 'ok';
							}
							else {
								$ping_test = 'no';
							}
						}
						else { $ping_test = 'ok'; }
					}
					else {
						my $rj = eval { return decode_json $rm->{'res'}->body };
						next if $rj->{'signatorial'} eq $signatorial;
						my $appt = &subs::db_query('select server_time,app from appointments order by server_time DESC LIMIT 1')->hashes->[0];
						if ($rj->{'fqdn'}) {
							my @domain = split '\.', $rj->{'fqdn'};
							my $subdomain = $domain[0];

							if ($rj->{'ws_auth'}) {
								$ws_auth = url_escape $rj->{'ws_auth'};
							}

						}
						$rm->{'port'} = $rj->{'port'};
						$rm->{'ws_port'} = $rj->{'ws_port'};
						$ping_test = 'ok';
						my $backup = &subs::db_query('select * from backups where reason=? and signatorial=? and recipient=? order by server_time DESC LIMIT 1',
							'remote_upgraded',$rj->{'signatorial'},$signatorial)->hashes->[0];
						if ($rj->{'deletions'}) {
							&deletion_performer($rj->{'deletions'});
						}
						# Apply the peer's durable tombstones and record how far we have
						# read its log, so its next purge can drop what we have seen.
						if ($rj->{'tombstones'}) {
							my @dels = map { { table => $_->{'tbl'}, app => $_->{'app'}, uuid => $_->{'uuid'}, scope => $_->{'scope'}, server_time => $_->{'server_time'} } } @{$rj->{'tombstones'}};
							&deletion_performer(encode_json \@dels) if scalar @dels;
							&subs::db_update('remote_machines', { sync_cursor => ($rj->{'sync_cursor'} || 0) }, { signatorial => $rj->{'signatorial'} });
						}
						# Refresh the live flags on every successful tick: connection/status
						# were only ever set on a full reconnect, so a row could read
						# 'inactive' while the peer was answering every handshake (the hub
						# showed that here). version rides along so "who is behind" is a
						# column, not a guess.
						my $flags = { connection => 'active', status => 'connected', server_time => &subs::rightNow() };
						$flags->{'version'} = $rj->{'version'} if $rj->{'version'};
						&subs::db_update('remote_machines', $flags, { signatorial => $rj->{'signatorial'} });
						if ($rj->{'location'}) {
							my $same_net = &subs::same_net_test($rj->{'you'},$rj->{'me'});
							my $location_source = &subs::remote_machine_lister({ signatorial => $rj->{'location'}->{'signatorial'}, mirrors => 'none', limit => 1 });
							if ($same_net eq 'yes' && $rj->{'same_net'} eq 'yes') {

								if (&remote_machine_online({ rm => $location_source }) == 1) {

									&subs::db_delete('continent', { type => 'temporary', signatorial => $rj->{'signatorial'} });
									my $tlocation = &subs::db_select('continent', undef, { type => 'temporary', signatorial => $signatorial })->hashes->[0];
									$rj->{'location'}->{'type'} = 'temporary';
									$rj->{'location'}->{'uuid'} = &subs::random_string_creator(12);
									$rj->{'location'}->{'app'} = '__president';
									&subs::db_insert('continent', $rj->{'location'});


									if (!$tlocation->{'latitude'}) {
										if (!$rj->{'location'}->{'server_time'} || $rj->{'location'}->{'server_time'} >= &subs::rightNow() - ( 5 * 60 * 1000)) {

											$rj->{'location'}->{'uuid'} = &subs::random_string_creator(22);
											$rj->{'location'}->{'signatorial'} = $signatorial;
											$rj->{'location'}->{'warranty'} = &subs::ago_calc('-5m', &subs::rightNow());
											&subs::db_delete('continent', { type => 'temporary', signatorial => $signatorial });
											&subs::db_insert('continent', $rj->{'location'});
										}
									}
								}
							}
						}
						if ($rj->{'network'}) {
							$rm->{'network'} = encode_json $rj->{'network'};
						}
						if ($device eq 'computer') {
							my $diff = ($rj->{'now'} - &subs::rightNow());
							if (abs $diff > 500 && $rj->{'now'}) {
								my $now = $rj->{'now'} / 1000;
								my $uc = 'sudo date -s @' . $now;
							#	my $update = `$uc`;
							}
						}
						# Pull when the peer's newest appointment sits above the watermark we
						# handed it, or when its `pending` count says it holds anything newer
						# (the peer computes that count from the watermark). A deep (nightly)
						# sync still runs - it reconciles a gap the watermark cannot see.
						my $deep = $c->session('gimme') || $c->param('gimme');
						my $has_new = $rj->{'server_time'} > $backup->{'server_time'};
						# pending can only ADD a pull: a peer on older code computes it with a
						# NULL-unsafe status filter (appointments_since) and can answer zero
						# while plainly holding newer appointments, so its zero must not
						# suppress the pull the timestamp comparison already wants.
						$has_new = 1 if (defined $rj->{'pending'} && ($rj->{'pending'}->{'count'} || 0) > 0);
						if (($has_new || $deep) && $rj->{'merging'} ne 'running') {
							my $whoami = `whoami`;
							chomp $whoami;
							my $hostname = `hostname`;
							chomp $hostname;
							my $gimme = $deep;
							my $params = {
								timestamp => $rj->{'now'},
								ip => $rm->{'ip'},
								ssh_port => $rm->{'data'}->{'ssh_port'} || $config->{'ssh_port'},
								database => $rm->{'data'}->{'database'},
								remote_signatorial => $rj->{'signatorial'},
								remote_device => $rm->{'data'}->{'device'},
								gimme => $gimme
							};
							if ($ENV{PORT_ENV} eq 'production' && $rj->{'env'} eq 'production') {
							#	&subs::subprocessor(sub {
									&remote_upgrade($c,$params);
							#	});
							}
						}
						else {
						}
					}
				}
				else {
					my $dev_info = &device_network_updater($rm);
				}
				&Websocket::send('tab', { green => ' ', 'close' => 'yes' });
				if ($ping_test eq 'no') {
					if ($rm->{'connection'} eq 'active') {
						my $appts = &subs::db_select('appointments', undef, { app => &subs::unformat_name($rm->{'hostname'}), type => 'start' })->hashes;
						foreach my $appt ( @{$appts} ) {
							&appointment_writer($c, {
								type => 'stop',
								uuid => $appt->{'uuid'},
								app => $appt->{'app'}
							});
							&subs::appt_header_printer({ app => $appt->{'app'} });
							&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $appt->{'app'} . '\',\'' . $appt->{'uuid'} .'\');'});
						}
					}
					$rm->{'connection'} = 'inactive';
				}
				else {
					push @accomplished, $rm->{'signatorial'};
					$rm->{'connection'} = 'active';
				}
				my $tuns = &subs::device_setter() eq 'server' ? &subs::tunnel_port_mapper({ ip => $rm->{'ip'} }) : {};

				&subs::db_update('remote_machines', { ws_auth => $ws_auth, network => $rm->{'network'}, ws_port => ($tuns->{'POST_MSG'} || $rm->{'ws_port'}), port => ($tuns->{'PORT_AHOY'} || $rm->{'port'}), connection => $rm->{'connection'} }, { ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'} });
			}
		}
	}
}


sub device_network_updater($rm) {
	my $srms = &subs::db_select('remote_machines', undef, { connection => 'active', device => 'server' })->hashes;
	my $remote_signatorial = $rm->{'signatorial'};
	my $signatorial = &subs::signatorial_designer();
	my $me = &subs::network_interface_reporter();

	my $you = {};
	foreach my $srm ( @{$srms} ) {
		my $mirrors = eval { return decode_json $srm->{'mirrors'} } || [];
		foreach my $mirror ( @{$mirrors} ) {
			if ($mirror->{'network'}) {
				my $network = $mirror->{'network'};

				if ($mirror->{'signatorial'} eq $remote_signatorial) {
					$you = $network;
				}
			}
		}
	}

	foreach my $nic ( keys %{$you} ) {
		next if $nic eq 'public_address';
		foreach my $nicc ( keys %{$me} ) {
			next if $nicc eq 'public_address';
			my $test = &subs::same_net_test($you->{$nic}->{'ip'},$me->{$nicc}->{'ip'});
			if ($test eq 'yes') {
				my $success = 0;
				my $ip = $you->{$nic}->{'ip'};
				$success = &remote_machine_online({ rm => $rm, ip => $you->{$nic}->{'ip'}, port => $you->{$nic}->{'port'}, signatorial => $remote_signatorial });
				if ($success == 1) {
					my $pseu = encode_json $you->{$nic};
					&subs::db_update('remote_machines', { connection => 'active', pseudonyms => $pseu }, { signatorial => $rm->{'signatorial'} });
				}
				elsif ($success == 0 && $rm->{'pseudonyms'}) {
					&subs::db_update('remote_machines', { connection => undef, pseudonyms => undef }, { signatorial => $rm->{'signatorial'} });
				}
			}
		}
	}
}

sub remote_machine_online($data) {
	my $rm = $data->{'rm'} || &subs::remote_machine_lister({ signatorial => $data->{'signatorial'}, mirror => $data->{'mirror'}, limit => 1 });
	my $ip = $data->{'ip'} =~ /[0-9a-z]/ ? $data->{'ip'} : $rm->{'ip'};
	my $port = $data->{'port'} =~ /[0-9]/ ? $data->{'port'} : $rm->{'port'};
	my $remote_signatorial = $data->{'signatorial'} =~ /[0-9a-zA-Z]/ ? $data->{'signatorial'} : $rm->{'signatorial'};
	my $success = 0;
	if ($ip && $port && $remote_signatorial) {
		my $ping = `timeout 1 ping -c 1 $ip`;
		if ($ping && $ping =~ /ttl/) {
			my $ua = Mojo::UserAgent->new();
			$ua->inactivity_timeout(15);
			my $rs = &subs::encrypter(&subs::shorthand_name(&subs::rightNow(), 5) . &subs::shorthand_name($remote_signatorial, 5), $remote_signatorial);
			# When we were handed a bare LAN address (a same-net probe, or a peer's
			# stored pseudonym), call THAT address. Its manager url is usually its
			# fqdn, which resolves back to us on a machine whose hosts/dnsmasq maps
			# the peer's name to loopback - the ping answers but the call lands on
			# ourselves, so the peer never answers with its own signatorial and the
			# two machines never meet on the new network.
			my $manager = ($ip =~ /^\d+\.\d+\.\d+\.\d+$/) ? 'https://' . $ip . ':' . $port : $rm->{'manager'};
			$manager .= '/?signatorial=' . url_escape $rs;
			my $user_agent = $remote_signatorial;
			my $res = $ua->insecure(1)->get($manager => {user_agent => $user_agent});
			if ( $res->result->is_success ) {
				if ($res->result->body eq $remote_signatorial) {
					$success = 1;
				}
			}
		}

	}
	if ($success == 0 && $rm->{'tunnel'} eq 'yes') {

		# tunnel work here
		foreach my $k ( keys %{$rm} ) {
			$log->info($k . ' ' . $rm->{$k}) if $k =~ /source/;
		}

	}
	return $success;
}

our $ws_server;

# Fill in the variables a text editor says: ${vape}->duration; becomes the
# setting itself, shown as an illusion that remembers what was written, so a
# click hands the words back. The name may wear braces and a dollar or neither
# - ${vape}->duration, $vape->duration and vape->duration all name the same app
# and setting, read the way the manager reads names. A dollar with a digit
# behind it - $5, $500 - is a number, not a name, and is left alone. A word
# whose setting does not exist is left exactly as it was written, never eaten.
# The whole text comes back with the token its spans wear, so the caret can be
# put back after the last one; the token is undefined when nothing was found.
#
# $self->total names the thing the editor is about rather than an app: the
# appointment it sits in, the quote/invoice and its customer the compose window
# was opened for, or the person a letter is addressed to and the newest thing
# they were sent. The context rides on the editor's magic_vars attribute; when
# it names no record - a template, before it belongs to a document - the words
# are left as written, because a template is where they are meant to wait.
#
# Two flourishes for fields that are not rich editors. 'plain' answers with the
# value itself, no illusion, and does not need the semicolon - it is for the
# compose subject, which cannot wear spans and is prose. 'self_only' refuses
# the app->setting spellings and only says $self: a subject is prose, and
# prose must not have its arrows eaten. Tags are stepped over, so an illusion
# already in the text keeps its remembrance of the words through a later pass.
sub text_area_magic($text, $context, $options = undef) {
	$options ||= {};
	my $plain = $options->{'plain'};
	my $self_only = $options->{'self_only'};
	my $terminator = $plain ? ';?' : ';';
	my $token = &subs::random_string_creator(10);
	my $found = 0;
	my @pieces = split /(<[^>]*>)/, $text;
	foreach my $piece ( @pieces ) {
		next if ($piece =~ /^</);
		# the name after a dollar must begin with a letter or an underscore, so
		# $5 and $500 are numbers and are never taken for names; an arrow the
		# browser serialised arrives as -&gt;
		$piece =~ s!
			(
				\$\{[^}&\n]+\}                       # ${vape}
				| \$?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*   # $vape or vape
			)
			(?:-&gt;|->)([A-Za-z0-9_]+)$terminator
		!
			my ($raw_app,$raw_set,$whole) = ($1,$2,$&);
			my $app = $raw_app;
			$app =~ s/^\$\{//; $app =~ s/\}$//; $app =~ s/^\$//;
			my $value;
			if ($app eq 'self') {
				$value = &text_editor_context_value($context, $raw_set);
			}
			else {
				$value = &subs::setting_grabber({
					app => &subs::unformat_name($app),
					setting => &subs::unformat_name($raw_set)
				}) unless ($self_only);
			}
			unless (defined $value) {
				$whole;
			}
			elsif ($plain) {
				$found++;
				$value;
			}
			else {
				$found++;
				my $shown = xml_escape $value;
				my $said = xml_escape html_unescape $whole;
				'<span class="text_editor_illusion" te_token="' . $token . '" original="' . $said . '" trick="' . $shown . '" displaying="trick">' . $shown . '</span>';
			}
		!gex;
	}
	my $magic = join '', @pieces;
	return ($magic, $found ? $token : undef);
}

# The context an upgraded text editor carries in its magic_vars attribute:
# comma separated key:value pairs. The keys name the kinds of thing an editor
# can be about - appointment, document, customer, template. It is deliberately
# small, and both sides of the wire build or read it in one line.
sub text_area_context($string) {
	my $context = {};
	foreach my $pair ( split ',', ($string || '') ) {
		my ($key,$value) = split ':', $pair, 2;
		next unless defined $key && length $key;
		$context->{$key} = defined $value ? $value : '';
	}
	return $context;
}

# The newest thing a customer was sent - whatever carries numbers, so a quote,
# invoice, receipt or the like - is what a letter about them is about. Only
# papers this house printed are asked for, by the numbers they carry.
sub text_editor_latest_document($app) {
	return unless $app;
	return &subs::db_query('select * from appointments where app = ? and data like ? order by timestamp desc limit 1', $app, '%"numbers"%')->hashes->[0];
}

# What $self->name and its brothers answer for a context. An appointment
# answers from itself and its settings, and names its app rather than a record -
# the newest record that app wrote is the one its numbers come from; a document
# answers from its numbers (total, balance, the id it printed under) and from
# its customer (name, email, phone, address); a letter to a customer answers
# the same way, with the newest document standing in for the one the words are
# about; a context that names no record answers nothing, so the words wait to
# be said by whoever applies them.
sub text_editor_context_value($context, $key) {
	my $lookup = &subs::unformat_name($key);
	my $appt;
	my $named_app;
	if ($context->{'appointment'}) {
		$named_app = &subs::unformat_name($context->{'appointment'});
		$appt = &subs::db_query('select * from appointments where app = ? order by timestamp desc limit 1', $named_app)->hashes->[0];
	}
	elsif ($context->{'document'}) {
		$appt = &subs::db_select('appointments', undef, { uuid => $context->{'document'} })->hashes->[0];
	}
	my $customer;
	if ($context->{'customer'}) {
		$customer = &subs::db_select('settings', undef, { setting => 'uuid', value => $context->{'customer'} })->hashes->[0];
		$appt = &text_editor_latest_document($customer->{'app'}) if ($customer && !$appt);
	}
	my $data = {};
	$data = eval { return decode_json($appt->{'data'}) } || {} if ($appt && $appt->{'data'});
	my $numbers = $data->{'numbers'};
	if ($numbers && defined $numbers->{$lookup}) {
		return $numbers->{$lookup};
	}
	if ($lookup eq 'id' && defined $data->{'id'}) {
		return $data->{'id'};
	}
	# a document is about its customer; an appointment is about itself
	my $about = $named_app || ($appt ? $appt->{'app'} : ($customer ? $customer->{'app'} : undef));
	$about = $customer->{'app'} if (defined $context->{'document'} && $customer);
	return unless $about;
	return &subs::format_name($about) if ($lookup eq 'name');
	if ($context->{'document'} || $context->{'customer'}) {
		my $settings = &subs::settings_grabber({ app => $about });
		return $settings->{$lookup};
	}
	return &subs::setting_grabber({ app => $about, setting => $lookup });
}

# The legend an upgraded text editor shows across its top: the names $self
# can say in this context, each with the value it would show right now when
# there is something to resolve it against. A template is shown the same
# names without values - they are what it will say once it belongs to a
# document, and seeing them is how a template is written at all.
sub text_editor_variables($context) {
	my @names;
	if ($context->{'appointment'}) {
		@names = qw/name ago duration quantity schedule warranty notes/;
		my $appt = &subs::db_query('select * from appointments where app = ? order by timestamp desc limit 1', &subs::unformat_name($context->{'appointment'}))->hashes->[0];
		my $data = {};
		$data = eval { return decode_json($appt->{'data'}) } || {} if ($appt && $appt->{'data'});
		if ($data->{'numbers'} || defined $data->{'id'}) {
			push @names, qw/id subtotal discount tax aux total balance/;
		}
	}
	elsif (defined $context->{'document'} || defined $context->{'template'}) {
		@names = qw/name email phone address id subtotal discount tax aux total balance/;
	}
	elsif ($context->{'customer'}) {
		@names = qw/name email phone address/;
		# the numbers of the newest document, when the customer has one
		my $newest = &text_editor_context_value($context, 'total');
		$newest = &text_editor_context_value($context, 'id') unless defined $newest;
		push @names, qw/id subtotal discount tax aux total balance/ if defined $newest;
	}
	else {
		return [];
	}
	my @variables;
	foreach my $name ( @names ) {
		my $value = &text_editor_context_value($context, $name);
		push @variables, {
			name => '$self->' . $name,
			value => (defined $value && length $value) ? $value : undef
		};
	}
	return \@variables;
}

websocket '/manager/ws' => sub ($c) {
	my $ug    = Data::UUID->new;
	my $uuid = $ug->create_str();
	my ($db,$database,$sql) = &subs::database_grabber();
	my $app = $c->param('app');
	unless ($ws_server->{$app}) {
		$ws_server->{$app} = &ws_server_socket({ app => $app });
	}
	my $remote_address = $c->tx->remote_address;
#	$c->render(template => 'guest_layouts/denial') unless $app eq 'music' || $app eq 'server' || $app eq 'tab';
	my $timestamp = $c->param('timestamp');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $browser_tab = $c->param('browser_tab');
	my $me_settings = &subs::settings_grabber({ app => 'me', settings => [ 'computer_name', 'log_me' ] });
	my $computer_name = &subs::config_reader()->{'name'} || $me_settings->{'computer_name'};
	my $log_me = $me_settings->{'log_me'};
	if ($c->param('browser_tab_id') eq '') {
		$c->render('text' => 'no');
		return;
	}
	my $user_agent = $c->param('user_agent') || $gb::user_agent;

	my $server_time = &subs::rightNow();
	my $hostname = `hostname`;
	chomp($hostname);
	my $connection_id = $c->tx;
	$connection_id = $connection_id->connection;
	my $code_rev = &subs::code_revision();
	my $init_data = {
		browser_tab_id => $browser_tab_id,
		browser_tab => $browser_tab,
		db => $database,
		'uuid' => $uuid,
		timestamp => $timestamp,
		connected => $timestamp,
		server_time => $server_time,
		type => 'connect',
		app => $app,
		hostname => $hostname,
		connection_id => $connection_id,
		user_agent => $user_agent,
		random_string => &subs::random_string_creator(25),
		# the code this machine is running; the client reloads when it changes
		revision => ($code_rev->{'commit'} || $code_rev->{'fingerprint'}),
		href => $c->param('href'),
		pathname => $c->param('pathname'),
		ticket_uuid => $c->session('ticket_uuid')
	};
	if ($c->param('remote') eq 'yes') {
		my @app = split /\@/, $app;
		my $sapp = $app[0];
		$gb::remote_ws->{$sapp}->{$browser_tab_id} = $c->tx;
	}
	else {

	}
	$gb::ws->{$app}->{$browser_tab_id} = $c->tx;
	$gb::ws->{$app}->{$browser_tab_id}->{'privilege'} = $c->session('privilege');
	my $tab_check = &subs::db_query('select * from websockets where browser_tab_id = ? and remote_address = ? and app = ?',$browser_tab_id, $remote_address, $app );
	my $existing_websockets = $tab_check->hashes;

	unless (scalar @{$existing_websockets} > 0) {
		my $app = $c->session('app');
		my $app_warranty = &subs::setting_grabber({ app => $app, setting => 'warranty' });
		my $warranty = &subs::ago_calc($app_warranty || &subs::setting_grabber({ app => 'me', setting => 'warranty' }), $server_time);
		$init_data->{'warranty'} = $warranty;
		&subs::db_insert('websockets', $init_data);

	}
	else {



	}



	&Websocket::send($app, $init_data);
	if ($c->param('app') eq 'music') {
		if ($log_me eq 'on') {
			my $appts = &subs::db_query('select * from appointments where source_uuid = ? and app = ? order by timestamp desc limit 30', $browser_tab, $computer_name)->hashes;
			my $resolved = 0;
			if (scalar @{$appts} > 0) {
				foreach my $appt ( @{$appts } ) {
					if ($appt->{'type'} eq 'stop') {
						if (($appt->{'timestamp'} - $appt->{'duration'}) > &subs::rightNow() - 120000) {
							$resolved = 1;
							&subs::db_update('appointments', { server_time => &subs::rightNow(), type => 'start' }, { uuid => $appt->{'uuid'}, app => $appt->{'app'} });
							&subs::intelligent_automation_toggle({ appt_uuid => $appt->{'uuid'}, app => $appt->{'app'}, 'state' => 'on', timestamp => $timestamp });
							&subs::appt_header_printer({ app => $appt->{'app'} });
							&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $appt->{'app'} . '\',\'' . $appt->{'uuid'} .'\');'});
							my $sources = &subs::db_select('appointments', undef, { source_uuid => $appt->{'uuid'} })->hashes;
							my %so_seen;
							foreach my $so ( @{$sources} ) {
								next if $so_seen{ $so->{'uuid'} }++;
								push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
								if ( $so->{'type'} eq 'stop' ) {
									my $dur = $so->{'timestamp'} - $timestamp;
									&subs::db_update('appointments', { stop_seen => 'yes', type => 'start', duration => $dur, server_time => $server_time }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
									&budget_runner($so->{'app'});
									&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'on', timestamp => $timestamp });
									&Websocket::send('tab', { console => 'appointmentDetailGrabber(\'' . $so->{'app'} . '\',\'' . $so->{'uuid'} .'\');'});
								}
							}
						}
					}
					elsif ($appt->{'type'} eq 'start') {
						$resolved = 1;
					}
				}
			}

			if ($resolved == 0) {
				my $jdata = encode_json { duty_time => $gb::duty_time };
				my $data = {
					app => $computer_name,
					type => 'start',
					data => $jdata,
					timestamp => $timestamp,
					source_uuid => $browser_tab
				};
				&appointment_writer($c,$data);
			}
		}
	}
#	$c->send({json => $init_data});
	if ($app eq 'server') {
		&Websocket::send('server', { magic_wand => $browser_tab_id, action => 'open', timestamp => $timestamp });



	}

	$c->on(message => sub ($ws, $msg) {
		my $data = eval { return decode_json $msg };
		my $app = $data->{'app'};
		my $apper = $data->{'app'};
		if ($app =~ /@/gi) {
			my @app = split /\@/, $app;
			$apper = $app[0];
		}
		unless ($ws_server->{$app}) {
			$ws_server->{$app} = &ws_server_socket({ app => $app });
		}
		my $remote_machines;
		if ($data->{'type'} eq 'stayingAlive') {
			my $server_time = &subs::rightNow();
			$timestamp = $data->{'timestamp'};
			my $connection = $ws->tx;
			my $connection_id = $connection->connection;
			my $local_address = $ws->tx->local_address;
			my $remote_address = $ws->tx->remote_address;
			if ($app eq 'music') {
				$data->{'music_data'} = encode_json $data->{'music_data'} if $data->{'music_data'};
			}
			if ($app eq 'server') {
				$data->{'jp_data'} = encode_json $data->{'jp_data'} if $data->{'jp_data'};
			#	my $remote_upgrade = &subs::setting_grabber({ app => '__president', setting => 'remote_upgrade' });
			#	my $remote_connect_timer =  &subs::setting_grabber({ app => '__president', setting => 'remote_connect_timer' });
			#	if ($remote_connect_timer + (60 * 7 * 1000) < $timestamp) {
			#		&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
			#	}
			#	if ($remote_upgrade ne 'running' && $remote_connect_timer + 30000 < $timestamp) {
			#		&remote_machine_reconnector($c);
			#	}
				if ($data->{'controller_visible'} eq 'yes') {
					my $remote_machine_query = &subs::db_query('select buttons,uuid,status,signatorial,ip,data,connection,fqdn from remote_machines' );
					$remote_machines = $remote_machine_query->hashes;
					foreach my $rm ( @{$remote_machines} ) {
						$rm->{'data'} = eval { return decode_json $rm->{'data'} } || {};
					}
				}

			}
			if ($app eq 'tab') {
				if ($data->{'windows'}) {
					my $windows = eval { return decode_json $data->{'windows'} } || [];

					foreach my $w ( keys %{$windows} ) {
						foreach my $set ( qw/scrollTop jopen/ ) {
							if ($set eq 'jopen') {
								$windows->{$w}->{$set} = encode_json $windows->{$w}->{$set};
							}
							&subs::setting_setter({ app => $windows->{$w}->{'app'}, setting => $set, value => $windows->{$w}->{$set} });
						}
						if ($windows->{$w}->{'headerUpdate'}) {
							my $header = &subs::db_query('select * from cache where app = ? and context = ? and timestamp > ?', $windows->{$w}->{'app'}, 'header', $windows->{$w}->{'headerUpdate'})->hashes;

							foreach my $head ( @{$header} ) {
								my $data = decode_sereal $head->{'data'};
								&Websocket::send($app, { type => 'header', app => $windows->{$w}->{'app'}, timestamp => $head->{'timestamp'}, header => $data->{'header'} });
							}
						}
					}
				}
			}
			# Only touch the heavy columns when the client actually sent them, so a
			# light heartbeat doesn't blank out the last known layout.
			my $ws_update = {
				timestamp => $timestamp,
				server_time => $server_time,
				type => $data->{'type'},
				connection_id => $connection_id,
				local_address => $local_address,
				remote_address => $remote_address,
				href => $data->{'href'},
				pathname => $data->{'pathname'}
			};
			foreach my $optional ( qw/windows music_data jp_data/ ) {
				$ws_update->{$optional} = $data->{$optional} if defined $data->{$optional};
			}
			my $ws_updated = &subs::db_update('websockets', $ws_update, {
				browser_tab_id => $browser_tab_id,
				app => $data->{'app'}
			});
			# The row can vanish underneath a live socket: stale-row sweeps,
			# warranty expiry while a tab slept, or older builds that deleted
			# too broadly. A heartbeat that matched no row means the controller
			# can no longer see this websocket, so put the row back.
			unless ($ws_updated && $ws_updated->rows) {
				# Same as the connect insert: warranty settings are negative
				# offsets ('-1d' puts the row a day ahead), so alarm_haircut
				# won't cull a freshly healed row.
				my $app_warranty = &subs::setting_grabber({ app => $c->session('app'), setting => 'warranty' });
				my $warranty = &subs::ago_calc($app_warranty || &subs::setting_grabber({ app => 'me', setting => 'warranty' }), $server_time);
				&subs::db_insert('websockets', {
					%{$ws_update},
					browser_tab_id => $browser_tab_id,
					browser_tab => $browser_tab,
					db => $database,
					'uuid' => $uuid,
					app => $data->{'app'},
					connected => $init_data->{'connected'} || $timestamp,
					hostname => $hostname,
					user_agent => $user_agent,
					random_string => &subs::random_string_creator(25),
					ticket_uuid => $c->session('ticket_uuid'),
					warranty => $warranty
				});
			}
			if ($data->{'debriefer'}) {
				if ($c->session('ticket_uuid')) {
					&subs::db_query('update tickets set debriefer = ? where uuid = ?', $data->{'debriefer'}, $c->session('ticket_uuid'));
				}
				if ($c->session('privilege') eq 'citizen') {
					my $hostname = `hostname`;
					chomp($hostname);
					&subs::setting_setter({ app => '__DEBRIEFING__', setting => $hostname, value => $data->{'debriefer'} });
				}
			}
			my $community = &subs::db_query('select * from websockets where ( app = ? or app like ? ) and type = ? and server_time >= ? order by server_time DESC',$app, $app . '@%', 'stayingAlive',$server_time - 5000);
			my $neighbours = $community->hashes;
			foreach my $n ( @{$neighbours} ) {
				my $neighbour_windows = $n->{'windows'};
				my $neighbourhood = eval { return decode_json $n->{'windows'} } || {};
				$n->{'user_agent'} = &subs::abbreviate_name($n->{'user_agent'});
				foreach my $nw ( keys %{$neighbourhood} ) {
					$neighbourhood->{$nw}->{'formatted_name'} = &subs::format_name($neighbourhood->{$nw}->{'app'});
					$neighbourhood->{$nw}->{'shorthand_name'} = &subs::shorthand_name($neighbourhood->{$nw}->{'formatted_name'});
				}
				$n->{'windows'} = encode_json $neighbourhood;
			}

			my $return_data = {
				browser_tab_id => $browser_tab_id,
				browser_tab => $browser_tab,
				'uuid' => $uuid,
				timestamp => $timestamp,
				app => $data->{'app'},
				neighbours => $neighbours,
				from => $hostname,
				connection_id => $connection_id,
				user_agent => $user_agent,
				type => $data->{'type'},
				local_address => $local_address,
				remote_address => $remote_address,
				input => $data->{'input'},
				remote => $remote_machines
			};
			if (-e './templates/websockets/' . $app . '.html.ep') {
				$return_data->{'template'} = $c->render_to_string(
					template => 'websockets/' . $app,
					ws => $return_data
				);
				if ($app eq 'server') { delete $return_data->{'remote'}; }
			}

			&Websocket::send($app,$return_data);

		}
		elsif ($data->{'pty'} && $app eq 'server') {
			my $keycode = $data->{'keyCode'};
			if ($keycode == 13) {
				$data->{'command'} .= "\n";
				$gb::terminal_forker->write($data->{'command'});
			}
			elsif ($data->{'input'} && $data->{'type'} eq 'input') {
				my $original_input = $data->{'input'};
				if ($data->{'input'} eq 'Enter') {
					$data->{'input'} = "\n";
				}
				elsif ($data->{'input'} eq 'Backspace') {
					$data->{'input'} = "\b";
				}
				elsif ($data->{'input'} eq 'ArrowUp') {
					$data->{'input'} = "\x1b[A";
				}
				elsif ($data->{'input'} eq 'ArrowDown') {
					$data->{'input'} = "\x1b[B";
				}
				elsif ($data->{'input'} eq 'ArrowLeft') {
					$data->{'input'} = "\x1b[D";
				}
				elsif ($data->{'input'} eq 'ArrowRight') {
					$data->{'input'} = "\x1b[C";
				}
				my $b64bytes = encode_base64 $data->{'input'};
				if ($data->{'input'} eq $original_input) {
					&Websocket::send('server', { terminal => $b64bytes, original_input => $original_input });
				}
				$gb::terminal_forker->write($data->{'input'});
			}
		}
		elsif ($data->{'type'} eq 'terminal_resize' && $app eq 'server') {
			if (my $pty = $gb::terminal_forker->read_handle) {
		    # 2. Update rows, columns, x-pixels, y-pixels on the system process
		    $pty->set_winsize($data->{rows}, $data->{cols}, 0, 0);
      }
		}
		elsif ($data->{'type'} eq 'synth' && $app eq 'music') {
			my $freq = $data->{'freq'};
			my $waveform = $data->{'waveform'};
			my $length = $data->{'length'};
      &subs::subprocessor(sub {
		    Mojo::IOLoop->reset;

				`play "|sox -n -p synth $length $waveform $freq " &`;
			}, { name => 'synth ws player' });
		}
		elsif ($data->{'method'} eq 'playerCache') {
			&subs::cache_set({ app => 'music', context => 'player' }, $data);
		}
		elsif ($data->{'method'} eq 'transmitter') {
			$data->{'browser_tab_id'} = $browser_tab_id;
			&subs::music_transmitter($c, $data);
		}
		elsif ($data->{'method'} eq 'textAreaMagic') {
			my $context = &text_area_context($data->{'magic_vars'});
			my ($magic,$token) = &text_area_magic($data->{'text'}, $context, { plain => $data->{'plain'} });
			if ($magic ne $data->{'text'}) {
				$data->{'text'} = $magic;
				$data->{'token'} = $token;
				&Websocket::send('tab', { textAreaMagic => $data });
			}
		}
		else {
			$data->{'not_me'} = 1;
			$data->{'browser_tab_id'} = $browser_tab_id;

			&Websocket::send($app, $data);
		}
	});
	$c->on(finish => sub ($c,$code,$reason) {
		# A resume that rebuilds sockets (a phone waking) can register a new
		# connection for the same tab before this older, silently dead one is
		# noticed to be gone. Only a connection still on duty may clear the tab
		# out and log the stop, or the fresh socket goes deaf.
		my $on_duty = $gb::ws->{$app}->{$browser_tab_id};
		if ($on_duty && $on_duty == $c->tx) {
			# A socket that is gone leaves no row behind unless it was parked in a
			# named room - the parking lot keeps those on purpose. It used to be
			# marked type=closed instead, and with a warranty years out those rows
			# were never culled (about 870 dead rows had piled up).
			&subs::db_query('delete from websockets where app = ? and browser_tab_id = ? and room is null', $app, $browser_tab_id);
			delete $gb::ws->{$app}->{$browser_tab_id};
			&Websocket::send('server', { magic_wand => $browser_tab_id, action => 'closed', timestamp => $timestamp });
			if ($app eq 'music') {
				if ($log_me eq 'on') {
					my $appts = &subs::db_query('select * from appointments where source_uuid = ? and app = ? and type = ? order by timestamp desc limit 30', $browser_tab, $computer_name,'start')->hashes;
					foreach my $appt ( @{$appts} ) {
						&appointment_writer($c, {
							type => 'stop',
							uuid => $appt->{'uuid'},
							app => $appt->{'app'}
						});
						&subs::appt_header_printer({ app => $appt->{'app'} });
						&Websocket::send('server', { console => 'appointmentDetailGrabber(\'' . $appt->{'app'} . '\',\'' . $appt->{'uuid'} .'\');'});
					}
				}
			}
		}
		&websocket_close($app);
		# Tidy stale rows for this tab only. This used to run against a
		# *future* timestamp, so closing any socket deleted every other
		# tab's rows too and the controller list stayed empty until the
		# next reconnect. ago_calc counts backwards: '1d' is yesterday,
		# '-1d' is tomorrow.
		my $stale = &subs::ago_calc('1d', &subs::rightNow());
		&subs::db_query('delete from websockets where room is null and browser_tab_id = ? and server_time < ?', $browser_tab_id, $stale)->hashes;
	});

	unless (1 == 0 && $c->param('remote') eq 'yes') {
		my $remote_machine_query = &subs::db_query('select * from remote_machines where connection=?','active' );
		my $remote_machines = $remote_machine_query->hashes;
		foreach my $rm ( @{$remote_machines} ) {
			my $id = '';
			my @ip = split /\./, $rm->{'ip'};
			if ($rm->{'ip'} =~ /[A-Za-z]/gi) {
				$id = $ip[0];
			}
			else {
				$id = $ip[-1];
			}
			my $command = { console => 'websocketStart(\''. $app . '@' . $id . '\',\'wss://' . $rm->{'ip'} . ':' . $rm->{'ws_port'} . '/manager/ws?remote=yes&app=' . $app . '@' . $id . '&browser_tab_id=' . $rm->{'signatorial'} . '&timestamp=' . &subs::rightNow() . '&ws_auth=' . $rm->{'ws_auth'} . '\');' };
			#&Websocket::send('server', $command);# if !grep { $_ eq $app } qw/music server tab/;
		}
	}
};


sub terminal_pty_runner() {
	my $fork = $gb::terminal_forker;
  $fork = Mojo::IOLoop::ReadWriteFork->new;


	$fork->conduit({raw => 1, type => "pty"});


  # 2. Handle output coming FROM the pseudo-terminal back TO the browser
  $fork->on(read => sub ($fork, $bytes) {
			my $b64bytes = encode_base64 $bytes;
			&Websocket::send('server', { terminal => $b64bytes });
  });

  # Handle process exit cleanup
  $fork->on(close => sub ($fork, $exit_code) {
  });

  # 4. Spawn the interactive shell process
  $fork->start({
		program => "bash",
		program_args => [ "-i" ],
    env          => {
        %ENV,
        INPUTRC        => '/dev/null',
        # Disables Ubuntu/Debian's automatic title bar injection macro
        PROMPT_COMMAND => '',
        TERM           => 'dumb'
    }
 });
	$gb::terminal_forker = $fork;
}

post 'manager/ws/remote_control' => sub($c) {
	my $destination = $c->param('destination');
	my $value = $c->param('value');
	my $app = &subs::unformat_name($c->param('app'));
	my $control = $c->param('control');
	&Websocket::send($app, {
		value => $value,
		app => $app,
		control => $control,
		destination => $destination,
		type => 'remote_control'
	});
	$c->render(text => 'ok');

};

get '/manager/remote_refresh' => sub ($c) {
	my $bti = $c->param('bti');
	my $browser_tab_id = $c->param('browser_tab_id');
	my $timestamp = $c->param('timestamp');
	&Websocket::send('server', { console => 'location.reload()', origin => $browser_tab_id, destination => $bti, timestamp => $timestamp });
};


sub paperRoute($msg) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $original_msg = $msg;
	if ( eval { encode_json $msg }) {
		my $m = encode_json $msg;
		if (eval { $sql->db } && $sql->dsn !~ /:$/) {
			my $server_time = &subs::rightNow();
			my $uuid = &subs::random_string_creator(20);
			&subs::db_insert('websocket_messages', {
				timestamp => $original_msg->{'timestamp'},
				message => $m,
				server_time => $server_time,
				uuid => $uuid,
				sent_count => 0,
				environment => 'papers'
			});
		}
	}
}

if ($ENV{PURPOSE} && ($ENV{PURPOSE} eq 'alarm' || ($ENV{PORT_ENV} eq 'development' && $ENV{PURPOSE} eq 'main'))) {
	#require './Alarm.pl';
	#&Alarm::alarm_clock();;
}


if ($ENV{PURPOSE} && ($ENV{PURPOSE} eq 'websocket' || ($ENV{PORT_ENV} eq 'development' && $ENV{PURPOSE} eq 'main'))) {
	&terminal_pty_runner();


	my %buffers;

	foreach my $ws ( @{$gb::ws_apps} ) {
		$ws_server->{$ws} = &ws_server_socket({ app => $ws });
	}

	Mojo::IOLoop->recurring(5 => sub {
		foreach my $ws ( keys %{$ws_server} ) {
		  my $is_running = defined Mojo::IOLoop->acceptor($ws_server->{$ws}) ? 1 : 0;
			if (!$is_running) {
				$ws_server->{$ws} = &ws_server_socket({ app => $ws });
			}
		}
	});
	sub ws_server_socket($data) {
		eval {
			my $app = $data->{'app'} || 'general';
			$app = $app;
			my $folder = $gb::tmp_dir . '/ws';
			`mkdir -p $folder` unless -e $folder;
			my $file = $folder . '/' . $app;
			unlink $file if -e $file;

			my $server = Mojo::IOLoop->server({ path => $file } => sub ($loop,$stream,$id) {
				$stream->handle->autoflush(1);
				$stream->high_water_mark(8 * 1024 * 1024);
				$buffers{$id} = '';
				$stream->on(read => sub ($stream, $bytes) {
					$buffers{$id} .= $bytes;


					while (1) {
						last if length($buffers{$id}) < 4;

			      my $payload_length = unpack('N', substr($buffers{$id}, 0, 4));

			      # If we don't have the full payload yet, wait for next event loop tick
			      last if length($buffers{$id}) < (4 + $payload_length);

			      # Extract header and data cleanly using 4-argument substr for speed
			      substr($buffers{$id}, 0, 4, '');
			      my $sereal_blob = substr($buffers{$id}, 0, $payload_length, '');

			      my $wsm = eval { $decoder->decode($sereal_blob) };

            if ($@) {
                warn "Worker $$: Failed to parse Sereal: $@";
                next;
            }
						&websocket_sender($wsm);



						$stream->write($wsm->{'uuid'}) if defined $wsm->{'uuid'} && $wsm->{'uuid'};
					}
				});
				$stream->on(close => sub {
					delete $buffers{$id};
				});
			});
			return $server;
		}

	}

	my $mailfile = $gb::tmp_dir . '/ws/mailws';

	my $mailws_server;
	my $mailws_listener = sub {
		unlink $mailfile if -e $mailfile;
		$mailws_server = Mojo::IOLoop->server({ path => $mailfile } => sub ($loop,$stream,$id) {
			$stream->handle->autoflush(1);
			$stream->high_water_mark(8 * 1024 * 1024);
			$buffers{$id} = '';
			$stream->on(read => sub ($stream, $bytes) {
				$buffers{$id} .= $bytes;


				while (1) {
					last if length($buffers{$id}) < 4;

			      my $payload_length = unpack('N', substr($buffers{$id}, 0, 4));

			      # If we don't have the full payload yet, wait for next event loop tick
			      last if length($buffers{$id}) < (4 + $payload_length);


			      # Extract header and data cleanly using 4-argument substr for speed
			      substr($buffers{$id}, 0, 4, '');
			      my $sereal_blob = substr($buffers{$id}, 0, $payload_length, '');
			      my $m = eval { $decoder->decode($sereal_blob) };
		        if ($@) {
		            warn "Worker $$: Failed to parse mail message: $@";
		            next;
		        }

					# one sender matches it against every tab's address
					my $count = &mailws_sender($m);

					# mail_arrival marked what the server just accepted: the tab socket
					# hears it for the start menu dot, and when no mailbox is watching
					# that thread the regular notification speaks
					if ($m->{'arrival'}) {
						&Websocket::send('tab', { type => 'mail_arrival', uuid => $m->{'uuid'}, message => $m->{'arrival_message'}, timestamp => $m->{'timestamp'} || &subs::rightNow() });
						unless ($count) {
							&notification_sender({ app => 'mailbox', role => 'all', title => 'Mail', message => $m->{'arrival_message'} || 'New mail', image => '/images/decipherable/envelope.png' });
						}
					}

				  $stream->write($m->{'uuid'});
				}
		    });
				$stream->on(close => sub {
						delete $buffers{$id};
				});
			});
	};
	$mailws_listener->();
	# like the per-app sockets above, the mail socket is put back up if it dies
	Mojo::IOLoop->recurring(5 => sub {
		my $is_running = defined Mojo::IOLoop->acceptor($mailws_server) ? 1 : 0;
		if (!$is_running) { $mailws_listener->(); }
	});
	sub websocket_close($app) {
		$app = $app;
		unless (grep { $app eq $_ } @{$gb::ws_apps}) {
			if (scalar keys %{$gb::ws->{$app}} == 0) {
				Mojo::IOLoop->remove($ws_server->{$app});
				my $folder = $gb::tmp_dir . '/ws';
				my $file = $folder . '/' . $app;
				`rm -R $file` if -e $file;
				delete $ws_server->{$app};
			}



		}
	}
}

sub websocket_sender($wsm) {
	my $returner;
	my $return_msg = { save => [] };
	if ($wsm->{'environment'} eq 'papers') {
		foreach my $subscriber ( keys %{$gb::paperboy} ) {
			$gb::paperboy->{$subscriber}->send($wsm->{'message'});
		}
	}
	else {
		my $original_msg = eval { return decode_json $wsm->{'message'} } || {};
		#return unless $original_msg->{'app'};
		if ($original_msg->{'pty'}) {
			my $b64bytes = encode_base64 $original_msg->{'input'};
			$gb::terminal_forker->write($original_msg->{'input'});
		}
		my $msg = $original_msg;
		my $app = $wsm->{'app'};
		my $server_time = $wsm->{'server_time'};
		my $timestamp = $wsm->{'timestamp'};
		my $count = 0;

		foreach my $ws ( $gb::ws, $gb::remote_ws ) {
			if ($count != 0) {
				my @app = split /\@/, $app;
				$app = $app[0];
			}
			else {

			}
			if ($original_msg->{'remote_only'}) {
				if ($original_msg->{'remote_only'} eq 'yes' && $count == 0) {
					next;
				}
			}
			if ( $original_msg->{'destination'}) {
				if ($ws->{$app}->{$wsm->{'destination'}}) {
					$ws->{$app}->{$wsm->{'destination'}}->send($wsm->{'message'});
				}
				elsif ($wsm->{'server_time'} > &subs::rightNow() - 10000) {
					push @{$return_msg->{'save'}}, $wsm;
				}
			}
			elsif ($original_msg->{'not_me'}) {
				foreach my $w ( keys %{$ws->{$app}} ) {
					if ($ws->{$app}->{$w} && $w ne $original_msg->{'browser_tab_id'}) {
						if ($msg->{'role'} && $msg->{'role'} ne 'all') {
							if ($msg->{'role'} ne $ws->{$app}->{$w}->{'privilege'}) {
								next;
							}
						}
						$returner = $ws->{$app}->{$w}->send($wsm->{'message'});
					}
				}
			}
			else {
				foreach my $w ( keys %{$ws->{$app}}) {
					if ($ws->{$app}->{$w}) {
						if ($msg->{'role'} && $msg->{'role'} ne 'all') {
							if ($msg->{'role'} ne $ws->{$app}->{$w}->{'privilege'}) {
								next;
							}
						}
						$returner = $ws->{$app}->{$w}->send($wsm->{'message'});
					}
				}
			}
			$count++;
		}

	}
	return $return_msg;
}

# The six social constructs with every value filled: what the client leaves
# out falls back to the same default the mailbox reader reaches for, so a tab
# with its pickers hidden (a phone) still has an address a message can find.
sub mailws_constructs($picker) {
	my $constructs = {};
	foreach my $k ( keys %{$gb::social_constructs} ) {
		my $value = $picker->{$k};
		$value = undef unless defined $value && length $value;
		$constructs->{$k} = $value || $gb::social_constructs->{$k}->{'def'};
	}
	return $constructs;
}

# The house's trust rule for words: a citizen or a resident holds a ticket
# this house issued and named, so what they write is filed - stored, synced
# and readable later like any mail. A guest is a visitor whose words are only
# ever heard live by whoever is tuned in: they are never written down.
# Moving a privilege between the two lists is the whole policy.
sub mailws_trusted($c) {
	my $privilege = $c->session('privilege');
	return ($privilege eq 'citizen' || $privilege eq 'resident') ? 1 : 0;
}

# A dialled picker: at least one social construct chosen by hand. A tab with
# an empty picker has no dial of its own - a guest on their ticket, say - not
# a tab dialled to the defaults.
sub mailws_picker_dialled($picker) {
	return 0 unless ref $picker eq 'HASH';
	foreach my $k ( keys %{$gb::social_constructs} ) {
		return 1 if defined $picker->{$k} && length $picker->{$k};
	}
	return 0;
}

# One tuple of six values names one thread; this is how two dials are
# compared, whatever order their keys arrived in.
sub mail_channel_key($constructs) {
	return join "\x1f", map { defined $constructs->{$_} ? $constructs->{$_} : '' } sort keys %{$gb::social_constructs};
}

# The dials this house advertises to guests, each filled to the same six
# values a message carries, so comparing one to a dial is comparing threads.
sub mail_public_channels() {
	my $channels = eval { return decode_json &subs::setting_grabber({ app => 'mail', setting => 'public_channels' }) } || [];
	my @out;
	foreach my $ch ( @{$channels} ) {
		push @out, &mailws_constructs($ch) if ref $ch eq 'HASH';
	}
	return \@out;
}

# A channel is public only when the house advertised exactly this tuple; a
# guest may watch or write to advertised dials and nothing else.
sub mail_public_channel_allows($picker) {
	return 0 unless &mailws_picker_dialled($picker);
	my $key = &mail_channel_key(&mailws_constructs($picker));
	foreach my $ch ( @{&mail_public_channels()} ) {
		return 1 if &mail_channel_key($ch) eq $key;
	}
	return 0;
}

# The human name of a dial: its six values in the order the dial lists them.
sub mail_channel_label($constructs) {
	return join ' ', map { &subs::format_name($constructs->{$_->{'name'}}) }
		sort { $a->{'order'} <=> $b->{'order'} } values %{$gb::social_constructs};
}

# An unfiled letter's pace: a guest speaks at most this many times a minute.
our %mailws_untrusted_rate = ();
sub mailws_untrusted_throttle($id) {
	my $now = time();
	my $entry = $mailws_untrusted_rate{$id};
	if (!$entry || $now - $entry->{'at'} > 60) {
		$entry = $mailws_untrusted_rate{$id} = { at => $now, count => 0 };
	}
	$entry->{'count'}++;
	return $entry->{'count'} <= 20 ? 1 : 0;
}

# What one mail tab is watching when it connects: a guest watches a dial the
# house advertises when they tuned one, and their ticket otherwise; everyone
# else watches whichever of a phone number, an email address, a contact or a
# social construct chain their section put in the url.
sub mailws_address($c, $picker) {
	my $address = {};
	if ($c->session('privilege') eq 'guest' && $c->session('ticket_uuid')) {
		if ($picker && &mail_public_channel_allows($picker)) {
			$address->{'picker'} = &mailws_constructs($picker);
		}
		else {
			$address->{'ticket'} = $c->session('ticket_uuid');
		}
	}
	else {
		my $phone = $c->param('phone');
		my $email = $c->param('email');
		my $contact = $c->param('mail_contact');
		if ($phone && $phone ne 'null' && $phone ne 'undefined') {
			$address->{'phone'} = $phone;
		}
		elsif ($email && $email ne 'null' && $email ne 'undefined') {
			$address->{'email'} = $email;
		}
		elsif ($contact && $contact ne 'null') {
			$address->{'contact'} = $contact;
		}
		else {
			$address->{'picker'} = &mailws_constructs($picker);
		}
	}
	return $address;
}

# The constructs a message is addressed to - undef when it wears a phone, an
# email or a contact instead.
sub mailws_message_constructs($m) {
	return undef if $m->{'phone'} || $m->{'email'} || $m->{'mail_contact'} || $m->{'contact'};
	my $picker = $m->{'picker'};
	$picker = eval { return decode_json $picker } unless ref $picker eq 'HASH';
	$picker = {} unless ref $picker eq 'HASH';
	return &mailws_constructs($picker);
}

sub mailws_address_matches($address, $m, $constructs) {
	return 0 unless $address;
	if ($m->{'phone'}) {
		return (defined $address->{'phone'} && $address->{'phone'} eq $m->{'phone'}) ? 1 : 0;
	}
	if ($m->{'email'}) {
		return (defined $address->{'email'} && lc $address->{'email'} eq lc $m->{'email'}) ? 1 : 0;
	}
	my $contact = $m->{'mail_contact'} || $m->{'contact'};
	if ($contact) {
		return 1 if defined $address->{'contact'} && $address->{'contact'} eq $contact;
		return 1 if defined $address->{'ticket'} && $address->{'ticket'} eq $contact;
		return 0;
	}
	return 0 unless $address->{'picker'} && $constructs;
	foreach my $k ( keys %{$constructs} ) {
		my $watched = $address->{'picker'}->{$k};
		return 0 unless defined $watched && $watched eq $constructs->{$k};
	}
	return 1;
}

# Deliver one mail message to every tab it is addressed to. The registry is
# flat now - one entry per browser tab - so the address does the matching
# instead of a hand-walked nest of hash levels, and every door a message can
# come through (a browser, the mail unix socket, the depublicizer) ends up
# here.
sub mailws_sender($m) {
	my $constructs = &mailws_message_constructs($m);
	my $pmsg = encode_json $m;
	my $sent = 0;
	foreach my $bti ( keys %{$gb::mailws} ) {
		my $entry = $gb::mailws->{$bti};
		next unless $entry && $entry->{'tx'};
		next unless &mailws_address_matches($entry->{'address'}, $m, $constructs);
		my $ok = eval { $entry->{'tx'}->send($pmsg); 1 };
		unless ($ok) {
			warn "Worker $$: mail send failed for $bti: $@";
			delete $gb::mailws->{$bti};
			next;
		}
		$sent++;
	}
	return $sent;
}


get '/manager/ws_close' => sub($c) {
	my $websocket = &subs::db_select('websockets', undef, { app => $c->param('app'), browser_tab_id => $c->param('browser_tab_id') })->hash;
	unless ($websocket->{'room'}) {
		&subs::db_delete('websockets', { app => $c->param('app'), browser_tab_id => $c->param('browser_tab_id') });
	}
	$c->render('text' => 'ok');
};


if ($ENV{PURPOSE} && ($ENV{PURPOSE} ne "alarm" && $ENV{PURPOSE} ne "watch" && $ENV{PURPOSE} ne "teletype")) {

	app->sessions->samesite('lax');
	$ENV{MOJO_MAX_MESSAGE_SIZE} = 1023423423473741824;
	app->renderer->cache->max_keys(0);
#	app->sessions->encrypted(1);
	app->secrets($gb::secret_maker);
	app->sessions->cookie_name($ENV{'cookie_name'});
	if ($config->{'environment'} eq 'production') {
		app->log->level('error');
	} else {
		app->log->level('debug');
	}

	app->start;
}
else {
	1;
}
