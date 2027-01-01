#!/usr/bin/perl

use strict;
no warnings;

package Alarm;

use Mojolicious::Lite;
use List::Util qw(shuffle);
use Mojo::Util qw/html_unescape term_escape/;
use Time::Duration;
use Date::Parse;
use Time::Piece;
use Crypt::Simple;
use File::Slurp;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::IOLoop;
use Data::Dumper;
use Time::HiRes qw(gettimeofday time);
BEGIN {
	require File::Basename;
	require Cwd;
	my $dir = Cwd::abs_path(File::Basename::dirname(__FILE__));
	unshift @INC, "$dir/../lib" if $dir && -d "$dir/../lib";
}
use JawnOS::Transport ();
use JawnOS::Log;
require "./perl/gb.pl";
require "./perl/subroutines.pl";
require "./perl/Manager.pl"; 
require "./perl/Websocket.pl";
no warnings 'uninitialized';
# the gb globals below live in gb.pl and are written or read from every
# corner of the house; a file that touches one only once is not a typo
no warnings 'once';
my $config_file = read_file(&subs::config_path());
my $config = decode_json $config_file;
our $logfile = &subs::home($config->{'logfile'});
write_file($logfile, '') if not -e $logfile;
our $log = JawnOS::Log->new(path => $logfile);
my $device = &subs::device_setter();
my $last_moment = &subs::rightNow();
my $last_paper_moment = &subs::rightNow();
our ($next_run,$alarm_id,$alarm_server);

sub alarm_clock() {
	my ($dber,$dot,$sql) = &subs::database_grabber('new');
	my ($alarm_count,$current_alarm);
	if ( $dber ) {
		# The open silent appointment is the authority for the whole house.
		# This pass starts or stops silence even with no Manager page open.
		eval { &subs::silence_tick(); };
		$log->error('silence tick: ' . $@) if $@;
		my $timestamp = &subs::rightNow();
		$last_moment = &subs::rightNow();
		# set when this pass starts or stops something: a running start/record can
		# change which appointment owns the desktop theme, so the manager is told
		# once, after every row in the pass has been written
		my $theme_movement = 0;
		# a start announced in this pass whose stop was already due gets one more
		# pass at once, so a short window still shows both ends
		my $retry_stop = 0;
		my $next_moment = $last_moment + (2 * 1000);
		# A daily measurement is a reading, not an appointment to announce. It is
		# left out here as well as on the start menu, so a future noon anchor can
		# never wake the house for a reading.
		my $query = &subs::db_query("select * from appointments where coalesce(type, '') <> 'measure' and ((timestamp <= ? and seen is null) or ((type = ? or type = ? or type = ? or type=? or type = ?) and stop_timestamp is not null and stop_timestamp <= ? and stop_seen is null )) order by timestamp",
			$next_moment, 'start','record','video','audio','screen',$next_moment);

		my $alarm = $query->hashes;
		my $duty_watch = &subs::db_query('select * from appointments where duties is not null and next_duty <= ? and next_duty is not null', $next_moment)->hashes;
		foreach my $dw ( @{$duty_watch} ) {

			my $duties = eval { return decode_json $dw->{'duties'} } || [];
			my @seen_duties;
			foreach my $duty ( @{$duties} ) {
				my $jduty = encode_json $duty;
				if ($duty->{'timestamp'} <= $next_moment) {
					push @{$alarm}, {
						app => $dw->{'app'},
						type => $duty->{'duty'},
						uuid => $dw->{'uuid'},
						data => $jduty,
						timestamp => $duty->{'timestamp'},
						duty => 1
					};
					if ($duty->{'timestamp'} <= $timestamp) {
						push @seen_duties, $duty->{'duuid'};
					}
					&subs::appt_toggle_checker($dw->{'app'});
				}
			}
			if (scalar @seen_duties > 0) {
				foreach my $sd ( @seen_duties ) {
					@{$duties} = grep { $_->{'duuid'} && $_->{'duuid'} ne $sd } @{$duties};
				}
				@{$duties} = grep { $_->{'duuid'} } @{$duties};
				@{$duties} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$duties};

				my $jduties = scalar @{$duties} ? encode_json $duties : undef;
				my $next_duty = scalar @{$duties} ? $duties->[0]->{'timestamp'} : undef;
				&subs::db_update('appointments', { duties => $jduties, next_duty => $next_duty }, { app => $dw->{'app'}, uuid => $dw->{'uuid'} });
			}
		}
		$alarm_count = scalar @{$alarm};
		$current_alarm = scalar @{$alarm};
		if ($alarm_count > 0) {
			@{$alarm} = grep {
				my $a = $_; 
				(( $_->{'timestamp'} <= $timestamp && $_->{'seen'} ne 'yes' ) ||
				( $_->{'stop_timestamp'} && $_->{'stop_timestamp'} <= $timestamp && $_->{'stop_seen'} ne 'yes' &&  grep { $a->{'type'} eq $_ } qw/start video audio screen record/) )
			} @{$alarm};
			# A record that names a machine is that machine's work. Every machine
			# reads the same row over the mesh, so only the named one may claim it
			# (and mark it seen) - otherwise whichever wakes first wins.
			@{$alarm} = grep {
				my $d = eval { decode_json $_->{'data'} } || {};
				my $m = $d->{'machine'} || '';
				$m eq '' || $m eq &subs::signatorial_designer();
			} @{$alarm};
			$current_alarm = scalar @{$alarm};
			my $interval = 'second';
			my $default_warranty = &subs::setting_grabber({ app => 'me', setting => 'warranty' }) || '-10d';

			my $warranty = &subs::ago_calc($default_warranty, $timestamp);
			my $t = &subs::time_span($interval, $timestamp);
			my $t1 = ($timestamp - $t);
			foreach my $a ( @{$alarm} ) {
				# A scheduled repeat is the routine's, not a one-off the person set for
				# this day. While an away period covers it, the row is spent without
				# running its command, recording, automation or notice. A one-off (its
				# source is not 'schedule') and an app on the keep list still run.
				my $routine_repeat = (lc($a->{'source'} || '') eq 'schedule') || $a->{'duty'};
				if ($routine_repeat && &subs::vacation_routine_skip($a->{'app'}, $a->{'timestamp'} || $timestamp)) {
					if ($a->{'duty'}) { next; }
					my %spent = ( seen => 'yes' );
					$spent{'stop_seen'} = 'yes' if $a->{'stop_timestamp'};
					# an open start/record inside the period is closed at its own start,
					# so it cannot accrue the vacation as duration
					if (($a->{'type'} || '') =~ /^(?:start|record)$/ && !$a->{'stop_timestamp'}) {
						$spent{'type'} = 'stop';
						$spent{'stop_timestamp'} = $a->{'timestamp'};
						$spent{'stop_seen'} = 'yes';
						$spent{'duration'} = 0;
					}
					&subs::db_update('appointments', \%spent, { app => $a->{'app'}, uuid => $a->{'uuid'} });
					next;
				}
#				&subs::db_query('update appointments set seen = ? where uuid=?', 'yes',$a->{'uuid'});
				# A start that has never been announced is announced before its own stop
				# is applied, even when a short window makes both due in the same pass.
				# Without this the stop branch below wins and the start never reaches
				# the screen (nor its notification) at all.
				my $unannounced_start = (($a->{'type'} eq 'start' || $a->{'type'} eq 'record')
					&& ($a->{'seen'} || '') ne 'yes'
					&& ($a->{'timestamp'} || 0) <= $timestamp) ? 1 : 0;
				$retry_stop = 1 if $unannounced_start && $a->{'stop_timestamp'} && $a->{'stop_timestamp'} <= $timestamp;
				# a duty is a child of the appointment, not the appointment: marking the
				# parent seen here consumed its own alarm, so a 14:00 picture silenced a
				# 15:00 start. The duties/next_duty rewrite above owns the duty's state
				&subs::db_update('appointments', { seen => 'yes' }, { app => $a->{'app'}, uuid => $a->{'uuid'} }) unless $a->{'duty'};
			#	&subs::cache_delete({ app => $a->{'app'}, context => 'template' });
				my $type = $a->{'type'};

				if (!$unannounced_start && $a->{'stop_timestamp'} && $a->{'stop_timestamp'} <= $timestamp && grep { $a->{'type'} eq $_ } qw/start video audio screen record/) {
					$theme_movement = 1;

					if ($a->{'type'} eq 'start' || $a->{'type'} eq 'record') {
						if ($a->{'type'} eq 'record') {
							my $data = eval { return decode_json $a->{'data'} } || {};
							my $recording_type = &subs::setting_grabber({ app => $a->{'app'}, setting => 'record' }) || 'system';
							if ($data->{'recorder'} eq 'security') {
								&Manager::record_video_stop({ app => $a->{'app'}, uuid => $a->{'uuid'}, timestamp => $a->{'timestamp'} });
							}
							elsif ($data->{'recorder'} eq 'system') {
								&Manager::record_audio_stop({ app => $a->{'app'}, uuid => $a->{'uuid'}, timestamp => $a->{'timestamp'} });
							}
							else {
								&Websocket::send('music', { console => &Websocket::console_command('jpStop', $a->{'app'}, $data->{'recorder'}, $a->{'uuid'})});
							}
						}
	#					&subs::db_query('update appointments set seen = ?,type=?, stop_seen=? where uuid=?', 'yes','stop', 'yes',$a->{'uuid'});
						# the appointment is spent either way, record and start alike, and
						# marking it is what keeps the alarm from reading it as stopped over
						# and over - each reading fired another jpStop into whatever recording
						# the next press had just begun
						&subs::db_update('appointments', { seen => 'yes', type => 'stop', stop_seen => 'yes' }, { uuid => $a->{'uuid'}, app => $a->{'app'} });
						&subs::intelligent_automation_toggle({ app => $a->{'app'}, 'state' => 'off', timestamp => $timestamp });
						$type = 'stop';

						my $sources = &subs::db_select('appointments', undef, { source_uuid => $a->{'uuid'} })->hashes;

						my %so_seen;
						foreach my $so ( @{$sources} ) {
							next if $so_seen{ $so->{'uuid'} }++;
							push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
							if ( $so->{'type'} eq 'start' && (!$so->{'stop_timestamp'} || $so->{'stop_timestamp'} <= $timestamp) ) {
								my $dur = $so->{'timestamp'} - $timestamp;
								&subs::db_update('appointments', { stop_seen => 'yes', type => 'stop', duration => $dur }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
								&Manager::budget_runner($so->{'app'});
								&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'off', timestamp => $timestamp });
								&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
							}
						}
						
					}
					else {
#						&subs::db_query('update appointments set seen = ?, stop_seen=? where uuid=?', 'yes', 'yes',$a->{'uuid'});
						&subs::db_update('appointments', { seen => 'yes', stop_seen => 'yes' }, { app => $a->{'app'}, uuid => $a->{'uuid'} });
					}
					&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $a->{'app'}, $a->{'uuid'})});

				}
				elsif ($a->{'type'} eq 'start' || $a->{'type'} eq 'record') {
					$theme_movement = 1;
					&subs::intelligent_automation_toggle({ app => $a->{'app'}, 'state' => 'on', timestamp => $a->{'timestamp'} });

					my $sources = &subs::db_select('appointments', undef, { source_uuid => $a->{'uuid'} })->hashes;

					my %so_seen;
					foreach my $so ( @{$sources} ) {
						next if $so_seen{ $so->{'uuid'} }++;
						push @{$sources}, @{&subs::db_select('appointments', undef, { source_uuid => $so->{'uuid'} })->hashes};
						if ( $so->{'type'} eq 'start' && (!$so->{'stop_timestamp'} || $so->{'stop_timestamp'} <= $timestamp) ) {
							&subs::db_update('appointments', { seen => 'yes' }, { source_uuid => $so->{'source_uuid'}, uuid => $so->{'uuid'}, app => $so->{'app'} });
							&budget_runner($so->{'app'});
							&subs::intelligent_automation_toggle({ appt_uuid => $so->{'uuid'}, app => $so->{'app'}, 'state' => 'on', timestamp => $timestamp });
							&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $so->{'app'}, $so->{'uuid'})});
						}
					}	
					if ($a->{'type'} eq 'record') {
						my $recording_type = &subs::setting_grabber({ app => $a->{'app'}, setting => 'record' }) || 'system';
						my $data = eval { return decode_json $a->{'data'} } || {};
						if ($data->{'recorder'} eq 'security') {
							&Manager::record_video({ app => $a->{'app'}, uuid => $a->{'uuid'}, timestamp => $a->{'timestamp'} });
						} elsif ($data->{'recorder'} eq 'system') {
							&Manager::record_audio({ app => $a->{'app'}, uuid => $a->{'uuid'}, timestamp => $a->{'timestamp'} });
						}
						elsif ($data->{'recorder'} eq 'screen') {
							my $screen_source = $data->{'screen'} || '';
							my $screen_name = $data->{'screen_name'} || '';
							&Websocket::send('music', { console => &Websocket::console_command('jpScreen', $a->{'app'}, $a->{'uuid'}, $screen_source, $screen_name)});
						}
						else {
							&Websocket::send('music', { console => &Websocket::console_command('jpStart', $a->{'app'}, $data->{'recorder'}, $a->{'uuid'})});
						}
					}



				}
				elsif ($a->{'type'} eq 'stop' || $a->{'type'} eq 'cancel') {
					$theme_movement = 1;
					&subs::intelligent_automation_toggle({ app => $a->{'app'}, 'state' => 'off', timestamp => $timestamp });
				}
				elsif ($a->{'type'} eq 'image') {
					my $data = decode_json $a->{'data'};
					my $c = &subs::controller_builder();
					$c->stash('app' => $a->{'app'});
					$c->session('timestamp' => $timestamp);
					my ($file,$ocr) = &Manager::take_picture($c,{ app => $a->{'app'}, timestamp => $timestamp, camera => $data->{'camera'}, uuid => $a->{'uuid'} });
				}
				elsif ($a->{'type'} eq 'scan') {
					my $scandata = decode_json $a->{'data'};
					my $c = &subs::controller_builder();
					$c->stash('app' => $a->{'app'});
					$c->stash('timestamp' => $a->{'timestamp'});
					my $file = &Manager::scan($c, $scandata);
				}


				my $cv = &Manager::centre_view_grabber({ app => $a->{'app'}, cached => 'no' });
				my $settings = &subs::settings_grabber({ app => $a->{'app'} }) || {};
				my $name = &subs::format_name($a->{'app'});
				my $app = &subs::unformat_name($a->{'app'});
				my $account = &subs::format_name($a->{'account'});
				# A live ring's appointment is written before the call ends. The
				# phone's own ringer plays the chosen sound, so the house notice
				# must stay quiet rather than ring twice. It still fires even when
				# the caller app's notification ability is off: a ringing call is
				# worth showing.
				my $appt_data = eval { decode_json($a->{'data'} || '') } || {};
				my $live_ring = (($a->{'subtype'} || '') eq 'phone' && ref $appt_data eq 'HASH' && $appt_data->{'live'}) ? 1 : 0;
				if (($settings->{'notification'} && $settings->{'notification'} eq 'on') || $live_ring) {
					# a call rings: the app's own start sound wins, else a phone call rings
					# (ring.mp3) and anything else keeps the house's usual ding
					my $default_sound = (($a->{'subtype'} || '') eq 'phone') ? 'ring.mp3' : 'crystal.mp3';
					# Every alarm worker reads the same synced row and announces it. A start
					# and a stop share the appointment's uuid, so the event is named by its
					# type and both stamps: still two notices, one row each on every machine.
					my $note_event = join '|', 'appointment', $a->{'uuid'} || '', $type || '',
						$a->{'timestamp'} || '', $a->{'stop_timestamp'} || '', $a->{'data'} || '';
					&Manager::notification_sender({
						app => $app,
						role => 'all',
						type => $type,
						message => ($settings->{'notification_text'} || ($live_ring ? &subs::ui('Incoming call') : '')),
						settings => $settings,
						sound => $default_sound,
						silent => $live_ring ? 1 : 0,
						# a call is the one appointment notice an away period must not
						# hold: the person may be waiting for it wherever they are.
						urgent => $live_ring ? 1 : 0,
						title => $name,
						dedupe => $note_event,
					},$dot);
				}
				# the record setting is the kind of recording (audio/video/screen), not
				# a command; running it exec'd 'audio' into nothing
				if ($a->{'type'} =~ /command|kill/) {
					my $command = $settings->{$a->{'type'}};
					my $resulter = &subs::run_command($app,$command);
					if ($a->{'type'} eq 'command') {
						&subs::setting_setter({ app => $app, setting => 'toggle', value => 'on' });
					}
					elsif ($a->{'type'} eq 'kill') {
						&subs::setting_setter({ app => $app, setting => 'toggle', value => 'off' });
					}
				}
				&subs::appt_toggle_checker($app);
			}
			&subs::appointment_theme_push() if $theme_movement;
		}

		my $clock_next = &subs::clock_tick();
		my $stage_next;
		eval {
			require JawnOS::Stage::Runner;
			JawnOS::Stage::Runner::stage_schedule_tick($timestamp);
			$stage_next = JawnOS::Stage::Runner::stage_schedule_next_time();
		};
		$log->error('stage schedule tick: ' . $@) if $@;
		# A show cue timed by the wall clock or a timecode fires on this same tick.
		eval {
			require JawnOS::Stage::Show;
			JawnOS::Stage::Show::stage_show_tick({ 'now' => $timestamp });
		};
		$log->error('stage show tick: ' . $@) if $@;
		my $next_data = &subs::next_appointment_time({ now => $last_moment });
		my $next_time = $next_data->{'next_time'};
		$next_run = $next_data->{'next_run'};
		# A stop that came due with an unannounced start was left for this pass;
		# wake again in the usual two seconds rather than waiting for the next
		# appointment, which next_appointment_time may put days away.
		if ($retry_stop) {
			$next_time = 0;
			$next_run = $last_moment;
		}
		# the clock app's own alarms and timers may be the next thing due, even
		# when no appointment is waiting
		$next_run = $clock_next if $clock_next && (!$next_run || $clock_next < $next_run);
		$next_run = $stage_next if $stage_next && (!$next_run || $stage_next < $next_run);
		# next_time is the delay that actually wakes this loop; next_run is what
		# the poke comparison reads. Deriving the sleep from the appointment alone
		# left a sooner alarm or timer waiting behind it, so the ring - and the
		# linked appointment it starts - began seconds late.
		$next_time = ($next_run - &subs::rightNow()) / 1000;
		return { next_run => $next_run, next_time => $next_time };
	}

}


sub alarm_haircut() {
	my ($dber,$dot,$sql) = &subs::database_grabber();

	return unless $dber;
	my $timestamp = &subs::rightNow();
	$last_moment = &subs::rightNow();
	my $ticket_query = &subs::db_query('select count(*) from tickets where status = ? and cast(warranty as integer) < cast(? as integer)', 'active', $timestamp);
	my $t_count = $ticket_query->text;
	if ($t_count > 0) {
		my $ticket_update_query = &subs::db_query('update tickets set status = ? where status = ? and cast(warranty as integer) < cast(? as integer)', 'expired', 'active', $timestamp);
		my $msg = { app => 'box_office', console => &Websocket::console_command('ticketList')};
		my $server_time = &subs::rightNow();
		&Websocket::send('server', $msg);
	}

	# Only a warranty that is a real moment ahead can expire. A row with none
	# (NULL), a blank one, or a value that is not a number casts to 0 - it is
	# unwarranted, not expired, and must not be culled the moment it is written
	# (the app history reads the same way, see name_change_history).
	my $warranty_query = &subs::db_query('select * from appointments where cast(warranty as integer) > 0 and cast(warranty as integer) < cast(? as integer)',$timestamp);
	my $haircut = $warranty_query->hashes;

	foreach my $h ( @{$haircut} ) {
		&Manager::delete_app($h->{'app'}, $h->{'uuid'},$h->{'server_time'},'alarm runner');
	}

	my $backups = [];#&subs::db_query('select * from backups where warranty < ?', $timestamp)->hashes;
	foreach my $b ( @{$backups} ) {
		if (-e $b->{'destination'}) {
			my $commander = 'shred -u ' . $b->{'destination'};
		#	`$commander`;
		}
		#&subs::db_delete('backups', { uuid => $b->{'uuid'} });
	}

	my $paper_q = &subs::db_query('select * from magazine where status=? and timestamp >= ? and timestamp <= ? and cast(warranty as integer) >= cast(? as integer)', 'publish',$last_paper_moment, $timestamp,$timestamp);
	my $papers = $paper_q->hashes;
	foreach my $paper ( @{$papers} ) {
		# Rows can predate the write-side clean (or arrive from a peer), so the
		# same allowlist runs again on the way out before the article is drawn.
		$paper->{'content'} = &subs::article_html_clean($paper->{'content'});
		my $c = &subs::controller_builder();
		$paper->{'art'} = $c->render_to_string(template => 'article', art => $paper);
		&Manager::paperRoute($paper);
	}
	$last_paper_moment = &subs::rightNow();
	&subs::db_query('delete from magazine where cast(warranty as integer) < cast(? as integer)', $timestamp);
	&subs::db_query('delete from continent where cast(warranty as integer) < cast(? as integer)', $timestamp);
	&subs::db_query('delete from websites where cast(warranty as integer) < cast(? as integer)', $timestamp);
	&subs::db_query('delete from cache where cast(warranty as integer) < cast(? as integer)', $timestamp);

	# The retained websocket sessions: a live row whose socket died silently is
	# retired first, then the closed rows whose month is up are deleted by row (a
	# live sibling on the same tab must survive).
	&subs::websocket_sessions_cull($timestamp);
	# The window transitions carry the same month's warranty, so they expire with
	# the sessions they were reported over.
	&subs::db_query('delete from window_events where cast(warranty as integer) < cast(? as integer)', $timestamp);
	# Pill opens are telemetry for the same month: when the person opened a
	# clothesline pill, and whether a press followed.
	&subs::db_query('delete from clothesline_opens where cast(warranty as integer) < cast(? as integer)', $timestamp);
	&subs::db_query('delete from clothesline_hangs where cast(warranty as integer) < cast(? as integer)', $timestamp);

	# Keep the planner's statistics honest. optimize only re-runs ANALYZE for tables
	# whose stats are stale or missing, and analysis_limit keeps each run bounded,
	# so this stays cheap even though it rides along with every haircut. Both on the
	# one handle on purpose: analysis_limit is a connection setting.
	eval { $dber->query('PRAGMA analysis_limit=400;'); };
	eval { $dber->query('PRAGMA optimize;'); };

	# Once a month, prove the sealed archives still open and pass the Doctor.
	# The setting is house-wide so every worker agrees on the due date; the
	# check runs in a subprocess because decrypting a snapshot is not a ten-minute
	# haircut's business.
	my $last_verify = &subs::setting_grabber({ app => '__president', setting => 'backup_verify_at', device => 'all' });
	unless (defined $last_verify && $last_verify =~ /^\d+$/ && $last_verify + (30 * 24 * 60 * 60 * 1000) > $timestamp) {
		&subs::setting_setter({ app => '__president', setting => 'backup_verify_at', value => $timestamp, device => 'all' });
		&subs::subprocessor(sub {
			my $report = eval { &subs::backup_verify_retained() } || { ok => 0, error => $@ };
			my $when = scalar localtime;
			my $note;
			if ($report->{'ok'}) {
				$note = &subs::ui('Backup verification passed') . ' - ' . ($report->{'checked'} || 0) . ' - ' . $when;
			}
			else {
				my $why = $report->{'error'} || '';
				if (!length $why && ref $report->{'reports'} eq 'ARRAY' && ref $report->{'reports'}->[0] eq 'HASH') {
					$why = $report->{'reports'}->[0]->{'error'} || '';
				}
				$why =~ s/\s+/ /g;
				$why = substr($why, 0, 200);
				$note = &subs::ui('Backup verification FAILED') . ($why ne '' ? ' - ' . $why : '') . ' - ' . $when;
				eval { &Manager::notification_sender({
					app => 'configure',
					role => 'all',
					type => 'warning',
					title => 'Backup verification',
					message => $note,
					dedupe => 'backup-verify-' . int($timestamp / 86400000),
				}) };
			}
			&subs::setting_setter({ app => '__president', setting => 'backup_verify_note', value => $note, device => 'all' });
			&subs::log_writer('backup verify: ' . $note) if $log;
		}, { name => 'backup verify' });
	}
}

# A budget notification filter is a JSON array written by Configure's multiple
# select. Absent or unparseable means "all" (a house before the picker had no
# such row); an explicit [] means "none", so a cleared picker stays silent.
sub budget_notification_filter {
	my ($raw, $normalize) = @_;
	return undef unless defined $raw;
	my $list = eval { decode_json $raw };
	return undef unless ref $list eq 'ARRAY';
	return [ map {
		my $value = "$_";
		if ($normalize) {
			$value = lc $value;
			$value =~ s/[^a-z0-9]+/_/g;
			$value =~ s/^_+|_+$//g;
		}
		$value;
	} grep { defined $_ && !ref $_ } @{$list} ];
}

sub budget_watcher() {
	my ($db,$database,$sql) = &subs::database_grabber('memory');
	unless (&subs::setting_grabber({ app => 'me', setting => 'budget_alarm', device => $device }) eq 'on') { return 0; }
	my $w_time = &subs::rightNow() + &subs::time_abbrev_translator('1m',&subs::rightNow());

	my $budgets = &subs::db_query('select distinct(app) as app,* from settings where setting = ? and device = ? and value is not null','budget', $device)->hashes;
	my $settings;
	foreach my $b ( @{$budgets} ) {
		my $app = $b->{'app'};
		my @buds = split /,/, $b->{'value'};
		my $scope;
		$settings->{$app} = &subs::settings_grabber({ app => $app }) unless $settings->{$app};
		# Every budget the app carries announces: the base readings, its special
		# budgets and its own measures, the same set budget_runner lights.
		my $special = eval { decode_json($settings->{$app}->{'special_budgets'} // '[]') } || [];
		my $measures = eval { decode_json($settings->{$app}->{'app_measures'} // '{}') } || {};
		my @budget_modes = ( (ref $special eq 'ARRAY' ? @{$special} : ()), keys %{$gb::budget_modes}, (ref $measures eq 'HASH' ? keys %{$measures} : ()) );
		my %seen_mode;
		@budget_modes = grep { !$seen_mode{$_}++ } @budget_modes;
		# The pickers default to all; an emptied picker is explicitly [] and
		# announces nothing. Statuses are stored as keys ("burnt_out") while the
		# row's text says "burnt out", so both sides are normalised.
		my $status_filter = &budget_notification_filter($settings->{$app}->{'budget_notification_statuses'}, 1);
		my $type_filter = &budget_notification_filter($settings->{$app}->{'budget_notification_types'}, 0);
		foreach my $circumstance ( @budget_modes ) {
			my $cache_budget = &subs::cache_get({ app => $app, context => 'budget', subcontext => $circumstance });
			if ($cache_budget->{'scope'}) {
				$scope = $cache_budget->{'scope'};
			}
			foreach my $bud ( @buds ) {
				my @bt = split '/', $bud;
				$scope = $bt[-1];
				if (1) {
					my $budget = &Manager::budget_calculator({
						app => $app,
						circumstance => $circumstance,
						scope => $scope,
						budget => $bud,
						settings => $settings->{$app}
					});
					if ($budget->{'is_scope'} && $circumstance eq $budget->{'circumstance'}) {
						my $server_time = &subs::rightNow();
						$budget->{'timestamp'} = &subs::rightNow();

						&subs::cache_delete({ app => $app, context => 'template' });
						&subs::cache_set({ app => $app, context => 'budget', subcontext => $circumstance }, $budget);

						my $status_changed = ($cache_budget->{'status'} ne $budget->{'status'});
						# A reading that moved is news too, but only an existing card is
						# rewritten: the first announcement is still the crossing.
						my $value_changed = (($cache_budget->{'formatted_value'} // '') ne ($budget->{'formatted_value'} // ''));
						# An away window is not a falling pace. A paused budget, a measure
						# with no reading, and a ceiling already at zero have nothing to
						# announce; the light still moves, so the panel shows the state.
						my $vacation_hold = ($budget->{'paused'} || $budget->{'no_data'} || $budget->{'vacation_zero'}) ? 1 : 0;
						if ($status_changed) {
							my $websockets = &subs::db_query('select * from websockets where app = ? and windows like ? and server_time > ? and windows is not null order by timestamp DESC',
								'tab', '%app":"' . $app . '%', $server_time - 5000)->hashes;
							if (scalar @{$websockets} > 0) {
								my $msg = { 
									app => $app, 
									type => 'budget', 
									budget => {
										colour => $budget->{'colour'},
										circumstance => $budget->{'circumstance'},
									}
								};
								&Websocket::send('tab', $msg);
								&Manager::centre_view_grabber({ app => &subs::unformat_name($app), timestamp => &subs::rightNow(), cached => 'no' });
							}
						}
						if (($status_changed || $value_changed) && !$vacation_hold) {
							my $message = &subs::format_name($app) . ' is ' . $budget->{'status'} . ' for ' . $circumstance . ': ' . $budget->{'formatted_value'} . '/' . ($budget->{'formatted_target'} || $budget->{'formatted_budgeted'});
							my $status_key = $budget->{'status'} || '';
							$status_key = lc $status_key;
							$status_key =~ s/[^a-z0-9]+/_/g;
							$status_key =~ s/^_+|_+$//g;
							# The light above is the app's own; only the announcement obeys
							# the per-app pickers.
							my $announce = ($status_filter && !grep { $_ eq $status_key } @{$status_filter}) ? 0 : 1;
							$announce = 0 if $type_filter && !grep { $_ eq $circumstance } @{$type_filter};
							if ($announce && &subs::setting_grabber({ app => $app, setting => 'notification', device => $device }) eq 'on') {
								# The crossing's name, shared by the whole house: app, budget type,
								# status and the calendar period it falls in. The instant the pass
								# ran is not in it - see subs::budget_event_name - so every device
								# names one crossing, and the next period speaks afresh.
								my $budget_event = &subs::budget_event_name({
									app => $app,
									circumstance => $circumstance,
									status => $budget->{'status'},
									scope => $budget->{'scope_name'},
									duration => $budget->{'duration'},
									timestamp => $server_time,
								});
								my $event_uuid = &subs::notification_event_uuid($budget_event);
								# The sync may have carried this event here already: then it is
								# the same card with a new reading, not a new notice.
								my $already = eval { &subs::db_query('select 1 from notifications where uuid = ? limit 1', $event_uuid)->hashes->[0] } || 0;
								if ($already || $status_changed) {
									&Manager::notification_sender({
										app => $app,
										role => 'all',
										title => &subs::format_name($app),
										synth => $budget->{'synth'},
										words => $app,
										message => $message,
										image => "/images/decipherable/chart.png",
										type => 'budget',
										uuid => $event_uuid,
										dedupe => $budget_event,
										($already ? (update => 1) : ()),
									},$database);
								}
							}
							#&Manager::budget_autocalc({ 
							#	app => $app, 
							#	circumstance => $circumstance,
							#});
						}
					}

				}
			}
		}
	}

	return 0;
}

# A cart held too long: if Market has a cart and the house is no longer at any of
# its vendors (or there is no fix at all), remind it to check out. At most once
# every six hours, cleared the moment the cart is emptied.
sub market_cart_watcher() {
	# A cart is a place the person is standing in. Away from the house there is
	# no cart to go back to, and the reminder is noise on a phone in another
	# country.
	return 0 if eval { &subs::vacation_active(&subs::rightNow()) };
	my $gate = &subs::setting_grabber({ app => 'market', setting => 'cart_reminder', device => 'all' });
	return 0 if defined $gate && $gate eq 'off';
	my $cart = [ grep { $_->{'cart'} } @{ &Manager::market_list() } ];
	my $seen = &subs::setting_grabber({ app => 'market', setting => 'cart_reminder_at', device => 'all' });
	unless (scalar @{$cart}) {
		&subs::setting_deleter({ app => 'market', setting => 'cart_reminder_at', device => 'all' }) if $seen;
		return 0;
	}
	# still at one of the cart's vendors? then nothing has been forgotten yet
	my $here = &Manager::market_here();
	if ($here) {
		foreach my $it ( @{$cart} ) {
			next unless $it->{'vendor'};
			my $place = &Manager::market_vendor_place($it->{'vendor'});
			next unless $place;
			my $km = &Manager::help_distance_km($here->{'latitude'}, $here->{'longitude'}, $place->{'latitude'}, $place->{'longitude'});
			return 0 if defined $km && $km <= 0.3;
		}
	}
	my $now = &subs::rightNow();
	return 0 if $seen && ($now - $seen) < 6 * 60 * 60 * 1000;
	&subs::setting_setter({ app => 'market', setting => 'cart_reminder_at', value => $now, device => 'all' });
	# Every alarm worker runs this watcher, and the shared marker can lag the
	# sync. Name the reminder by the marker (or 0 on a fresh sighting) and its
	# own six-hour window, so the machines write one row, not one each.
	my $cart_event = join '|', 'marketcart', $seen || 0, int($now / 21600000);
	&Manager::notification_sender({
		app => 'market',
		role => 'all',
		type => 'budget',
		title => 'Market',
		synth => 'play -v .2 "| sox -n -p synth .4 pluck 392"',
		message => 'Still holding a cart of ' . scalar(@{$cart}) . ' - check out?',
		image => $gb::known_appts->{'market'}->{'icon'},
		dedupe => $cart_event,
	});
	return 1;
}

sub housekeeping() {

	my ($db,$database,$sql) = &subs::database_grabber();
	my $server_time = &subs::rightNow();
	my $settings = &subs::settings_grabber({ app => '__president', device => $device });
	my @cache_folders = split /\n/, $settings->{'cache_folders'};
	foreach my $cf (@cache_folders) {
		if ($cf ne '/' && $cf ne &subs::home('~/') && $cf =~ /[a-z0-9A-Z]/) {
			my $folder = &subs::home($cf);
			# The folders come from a setting, but a setting is still text: list in
			# Perl, where a name is a name.
			my @doomed;
			if (opendir(my $dh, $cf)) {
				@doomed = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
				closedir($dh);
			}
			foreach my $doom ( @doomed ) {
				my $rip = $folder . '/' . $doom;
				unless ($doom eq '.' || $doom eq '..') {
				#	my $success = `shred -u $rip`;				
				}
			}	
		}
	}
	my $expiration = &subs::ago_calc('-1h', $server_time);
	my $websockets = &subs::db_query('delete from websockets where server_time < ? and room is not null', $expiration);

	

	return 0;
}


sub alarm_server() {
	my $file = $gb::tmp_dir . '/alarm';

	my %buffers;
	my $args = JawnOS::Transport::server_args('alarm', path => $file) or return undef;
	$alarm_server = Mojo::IOLoop->server($args => sub {
		my ($loop,$stream,$id) = @_;
		$stream->handle->autoflush(1); 
	  $buffers{$id} = '';

	  $stream->on(read => sub {
			my ($stream, $bytes) = @_;
			$buffers{$id} .= $bytes;
			while ($buffers{$id} =~ s/^(.*?)\n//) {
	      my $line = $1;
	      next unless $line =~ /\S/;
	      my $appt = eval { decode_json($line) };
	      if ($@) {
	          warn "Worker $$: Failed to parse JSON: $@";
	          next;
	      }
	      next unless ref $appt eq 'HASH';
	      next if JawnOS::Transport::tcp()
	          && !JawnOS::Transport::token_ok($appt->{'__transport_token'});
				#$log->info(Dumper $appt);
				my @times = sort { $a <=> $b } (
					$appt->{'timestamp'},
					$appt->{'stop_timestamp'},
					$appt->{'next_duty'}
				);
				# a just-gone moment still counts, so a recording born with the
				# poke fires now instead of waiting for its stop
				@times = grep { $_ && $_ >= &subs::rightNow() - 5000 } @times;
				if (grep { $_ < $next_run } @times) {
					Mojo::IOLoop->remove($alarm_id);
					$alarm_id = undef;
					my $next_time = ($times[0] - &subs::rightNow()) / 1000;
					&alarm_timer($next_time);
				}
				$stream->write($appt->{'uuid'}) if defined $appt->{'uuid'} && $appt->{'uuid'};
			}
	  });
		$stream->on(close => sub {
				delete $buffers{$id};
		});
	});
	return $alarm_server;
}


sub alarm_timer() {
	my ($next_time) = @_;
	# a poke can name a moment that has just gone by, and a negative delay must
	# not become a timer; either way the alarm stands its usual two seconds
	$next_time = 2 unless $next_time && $next_time > 0;
	$alarm_id = Mojo::IOLoop->timer($next_time => sub {
		my $alarm = &alarm_clock();

		&alarm_timer($alarm->{'next_time'});
	});
	return $alarm_id;
}

# This listener is a bell, not a page: nothing here renders templates, so a bare
# request used to reach dispatch with no action to run and Mojo answered a 500
# ("Route without action and nothing to render"). Answer a health probe at the
# root and give every other path a plain 404, so the port never reads as a
# broken server.
get '/' => sub {
	my $c = shift;
	$c->res->headers->content_type('text/plain;charset=UTF-8');
	$c->render(text => "alarm listener ok\n");
};

any '/*rest' => sub {
	my $c = shift;
	$c->res->code(404);
	$c->res->headers->content_type('text/plain;charset=UTF-8');
	$c->render(text => "not found\n");
};

if ($ENV{PURPOSE} eq "alarm") {
	app->sessions->samesite('lax');
	$ENV{MOJO_MAX_MESSAGE_SIZE} = 1023423423473741824;
	app->renderer->cache->max_keys(0);
	app->sessions->encrypted(1);
	app->secrets($gb::secret_maker);
	app->sessions->cookie_name($ENV{'cookie_name'});
	if ($config->{'environment'} eq 'production') {
		app->log->level('error'); 
	} else {
		app->log->level('debug'); 
	}
	
	$alarm_id = &alarm_timer();
	$alarm_server = &alarm_server();
	$log->info($alarm_server);
	Mojo::IOLoop->recurring(5 => sub {
		eval { &subs::silence_tick(); };
		$log->error('silence tick: ' . $@) if $@;
    my $is_running = defined Mojo::IOLoop->acceptor($alarm_server) ? 1 : 0;
		if (!$is_running) {
			$alarm_server = &alarm_server();
		}
		my $timer_running = Mojo::IOLoop->is_running($alarm_id);
		if (!$timer_running) {
			$alarm_id = &alarm_timer();
		}
	});
	# The phone's notification buttons and lock-screen gestures leave a small
	# request here rather than calling the manager; apply it as soon as it appears.
	# Two seconds keeps Dismiss and Snooze feeling immediate. The files are absent
	# nearly every time, so this is a stat, not a query.
	Mojo::IOLoop->recurring(2 => sub {
		eval { &subs::clock_control_apply(); };
		$log->error('clock control: ' . $@) if $@;
		eval { &subs::clock_skip_apply(); };
		$log->error('clock skip: ' . $@) if $@;
	});
	# a cart left behind is remembered: every five minutes, remind if a cart stands
	# and the house has left its vendors
	Mojo::IOLoop->recurring(300 => sub {
		eval { &market_cart_watcher(); };
		$log->error('market cart watcher: ' . $@) if $@;
	});
	# the warehouse check runs on a timer too: a due shelf becomes a need (or joins
	# the list) without the Market window being opened
	Mojo::IOLoop->recurring(600 => sub {
		eval { &Manager::market_sweep_needs(); };
		$log->error('market sweep: ' . $@) if $@;
	});
	# The phone's notification shade is the bank's own record of a payment, and a
	# notice the person swipes away is gone. Read it while it is still there; the
	# watcher books a matching payment through the same path Payables uses.
	Mojo::IOLoop->recurring(60 => sub {
		eval { &Manager::notification_watcher(); };
		$log->error('notification watcher: ' . $@) if $@;
		# The phone's accessibility snapshots feed the ledger check; a new Libro
		# screen becomes suggestions for the companion, not a speech bubble.
		eval { &Manager::accessibility_watcher(); };
		$log->error('accessibility watcher: ' . $@) if $@;
	});

	app->start;

}
else {
	1;
}